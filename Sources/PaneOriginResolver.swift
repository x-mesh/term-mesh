import Foundation
import PeerProto

/// Why a relay leaf that points at another machine cannot be shown here.
enum PaneOriginBlockReason: String, Equatable, Sendable, CaseIterable {
    case noMatchingHost
    case unverifiedHost
    case ownerSocketUnknown
    case unreachable
    case authRejected
    case machineMismatch
    case surfaceGone
    case ownerIdentityUnknown
    case exportDisabled
}

/// A host this Mac reaches with its own SSH profile.
struct PaneOriginCandidate: Equatable, Sendable {
    let hostID: String
    let label: String
    /// nil until a handshake with this host has reported its key.
    let machineKey: Data?
    let sshTarget: String
    let sshPort: Int?
    let identityFile: String?
    /// Sockets the host itself advertised to this Mac, preferred first.
    let ownSockets: [String]
}

enum PaneOriginResolution: Equatable, Sendable {
    case attach(hostID: String, spec: PeerPaneHostSpec, surfaceID: Data)
    case thisMac(surfaceID: Data)
    case blocked(PaneOriginBlockReason)
}

enum PaneOriginResolver {
    static func resolve(
        _ origin: Termmesh_Peer_V1_PaneOrigin,
        thisMachineKey: Data,
        candidates: [PaneOriginCandidate]
    ) -> PaneOriginResolution {
        switch origin.unavailable {
        case .none: break
        case .exportDisabled: return .blocked(.exportDisabled)
        case .ownerIdentityUnknown, .UNRECOGNIZED: return .blocked(.ownerIdentityUnknown)
        }
        let key = PeerMachineKey.validated(origin.machineKey)
        guard !key.isEmpty, !origin.surfaceID.isEmpty, origin.ownerSocket.hasPrefix("/") else {
            return .blocked(.ownerIdentityUnknown)
        }
        if PeerMachineKey.validated(thisMachineKey) == key {
            return .thisMac(surfaceID: origin.surfaceID)
        }

        let ordered = candidates.sorted { $0.hostID < $1.hostID }
        let sameMachine = ordered.filter { $0.machineKey == key }
        if !sameMachine.isEmpty {
            // The socket comes from the intermediary. Dialing it is only safe
            // when the owner told this Mac about the same socket itself;
            // otherwise the intermediary would choose what this Mac's SSH
            // account connects to on that machine.
            guard let host = sameMachine.first(where: { $0.ownSockets.contains(origin.ownerSocket) }) else {
                return .blocked(.ownerSocketUnknown)
            }
            return .attach(
                hostID: host.hostID,
                spec: .ssh(
                    target: host.sshTarget,
                    remoteSockPath: origin.ownerSocket,
                    port: host.sshPort,
                    identityFile: host.identityFile
                ),
                surfaceID: origin.surfaceID
            )
        }

        let hint = normalizedHostName(origin.displayNameHint)
        let sameName = ordered.filter {
            !hint.isEmpty && (normalizedHostName($0.label) == hint || normalizedHostName($0.sshTarget) == hint)
        }
        if sameName.contains(where: { $0.machineKey != nil }) {
            return .blocked(.machineMismatch)
        }
        if ordered.contains(where: { $0.machineKey == nil }) {
            return .blocked(.unverifiedHost)
        }
        return .blocked(.noMatchingHost)
    }

    static func normalizedHostName(_ name: String) -> String {
        let host = name.split(separator: "@").last.map(String.init) ?? name
        return host.trimmingCharacters(in: .whitespaces).lowercased()
    }
}

/// The machine key each registered host reported on its last handshake,
/// kept across launches so a relay pane can be matched before this launch
/// has reconnected to every host.
struct PeerHostMachineKeys: Equatable {
    static let defaultsKey = "peerHostMachineKeys"
    private(set) var byHost: [String: Data]

    init(stored: [String: String]) {
        byHost = stored.compactMapValues { hex in
            guard let data = Data(hexEncoded: hex) else { return nil }
            let key = PeerMachineKey.validated(data)
            return key.isEmpty ? nil : key
        }
    }

    var stored: [String: String] { byHost.mapValues(\.hexEncoded) }

    /// True when `key` changed what is kept for `host`.
    mutating func record(_ key: Data, forHost host: String) -> Bool {
        let key = PeerMachineKey.validated(key)
        guard !key.isEmpty, byHost[host] != key else { return false }
        byHost[host] = key
        return true
    }
}

extension Data {
    fileprivate init?(hexEncoded hex: String) {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }

    fileprivate var hexEncoded: String { map { String(format: "%02x", $0) }.joined() }
}

/// One relay leaf that points at another machine, as a mirror tracks it
/// between layout pushes. Every attempt carries a number, so the result of
/// an attempt that a newer origin, retry or host change replaced is dropped.
struct PaneOriginCell: Equatable {
    enum State: Equatable {
        case connecting
        case attached
        case thisMac
        case blocked(PaneOriginBlockReason)
    }

    enum Effect: Equatable {
        case attach(spec: PeerPaneHostSpec, surfaceID: Data, attempt: UInt64)
        case show(State)
    }

    private(set) var origin: Termmesh_Peer_V1_PaneOrigin
    private(set) var resolution: PaneOriginResolution
    private(set) var state: State
    private(set) var attempt: UInt64

    init(origin: Termmesh_Peer_V1_PaneOrigin, resolution: PaneOriginResolution) {
        self.origin = origin
        self.resolution = resolution
        state = .connecting
        attempt = 0
        _ = apply(resolution)
    }

    var initialEffect: Effect { effect(for: resolution) }

    /// A layout push. Only a different origin starts over; the caller ends
    /// any session the cell had before acting on the effect.
    mutating func layoutChanged(
        _ origin: Termmesh_Peer_V1_PaneOrigin, resolution: PaneOriginResolution
    ) -> Effect? {
        guard origin != self.origin else { return nil }
        self.origin = origin
        return apply(resolution)
    }

    /// This Mac learned a host key or socket. A blocked cell tries again only
    /// when that changes the answer, so a host that keeps failing is not
    /// redialed on every unrelated host update.
    mutating func hostsChanged(resolution: PaneOriginResolution) -> Effect? {
        guard case .blocked = state, resolution != self.resolution else { return nil }
        return apply(resolution)
    }

    /// The attach for `attempt` learned this Mac's key before dialing and
    /// found the owner is this Mac. The cell resolved without that key, so it
    /// looked like a remote host; it shows this Mac's notice instead.
    mutating func ownerIsThisMac(attempt: UInt64, resolution: PaneOriginResolution) -> Effect? {
        guard attempt == self.attempt, state == .connecting, case .thisMac = resolution else { return nil }
        return apply(resolution)
    }

    mutating func retry(resolution: PaneOriginResolution) -> Effect? {
        guard case .blocked = state else { return nil }
        return apply(resolution)
    }

    /// True when `attempt` is still the one the cell waits on; a caller that
    /// gets false ends the session it opened.
    mutating func attachFinished(attempt: UInt64, failure: PaneOriginBlockReason?) -> Bool {
        guard attempt == self.attempt, state == .connecting else { return false }
        state = failure.map(State.blocked) ?? .attached
        return true
    }

    private mutating func apply(_ resolution: PaneOriginResolution) -> Effect {
        self.resolution = resolution
        attempt &+= 1
        switch resolution {
        case .attach: state = .connecting
        case .thisMac: state = .thisMac
        case .blocked(let reason): state = .blocked(reason)
        }
        return effect(for: resolution)
    }

    private func effect(for resolution: PaneOriginResolution) -> Effect {
        if case .attach(_, let spec, let surfaceID) = resolution {
            return .attach(spec: spec, surfaceID: surfaceID, attempt: attempt)
        }
        return .show(state)
    }
}

extension PaneOriginCell.State {
    var label: String {
        switch self {
        case .connecting: return "connecting"
        case .attached: return "attached"
        case .thisMac: return "this_mac"
        case .blocked: return "blocked"
        }
    }
}

extension PaneOriginBlockReason {
    /// The reason an attach to the owner failed with `error`.
    static func attachFailure(_ error: Error) -> PaneOriginBlockReason {
        switch error {
        case PeerSessionError.authRejected:
            return .authRejected
        case PeerSessionError.attachRejected(let reason) where reason.contains("surface not found"):
            return .surfaceGone
        case PeerSSHTunnelError.spawnFailed(let detail) where sshRefused(detail),
             PeerSSHTunnelError.socketNeverAppeared(let detail) where sshRefused(detail):
            return .authRejected
        default:
            return .unreachable
        }
    }

    private static func sshRefused(_ stderr: String) -> Bool {
        stderr.contains("Permission denied") || stderr.contains("Host key verification failed")
    }
}

enum PaneOriginNotice {
    /// Text another machine supplied, or an error's description, made safe to
    /// write into a terminal and a one-line label: no control sequences, one
    /// line, bounded.
    static func oneLine(_ text: String, limit: Int = 160) -> String {
        let cleaned = String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        }))
        let words = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count > limit ? String(words.prefix(limit - 1)) + "…" : words
    }

    static func owner(_ hint: String) -> String {
        let name = oneLine(hint, limit: 64)
        return name.isEmpty ? LanguageSettings.localized("another machine") : name
    }

    /// A blocked cell shows its banner over the top of the terminal (32pt,
    /// `GhosttySurfaceScrollView.layout`). Starting the body this many rows
    /// down keeps it below the banner for any cell at least 11pt tall.
    static let bannerRows = 3

    static func text(for state: PaneOriginCell.State, owner hint: String, cause: String? = nil) -> String {
        let owner = Self.owner(hint)
        func format(_ key: String) -> String { String(format: LanguageSettings.localized(key), owner) }
        let body: String
        var topRows = 1
        switch state {
        case .connecting: body = format("Connecting to %@ for this pane…")
        case .attached: return ""
        case .thisMac: body = LanguageSettings.localized("This pane runs on this Mac. Find it in this Mac's own workspaces.")
        case .blocked(let reason):
            body = Self.body(for: reason, format: format)
                + (cause.map { "\r\n\r\n" + String(format: LanguageSettings.localized("Cause: %@"), oneLine($0)) } ?? "")
                + "\r\n\r\n" + LanguageSettings.localized("Press Return to try again.")
            topRows = bannerRows
        }
        return "\u{1B}[2J\u{1B}[H" + String(repeating: "\r\n", count: topRows) + "  " + body.replacingOccurrences(of: "\n", with: "\n  ") + "\r\n"
    }

    private static func body(for reason: PaneOriginBlockReason, format: (String) -> String) -> String {
        switch reason {
        case .noMatchingHost:
            return format("This pane runs on %@, which is not a host on this Mac. Add it as a host to see this pane.")
        case .unverifiedHost:
            return format("This pane runs on %@. A host on this Mac may be that machine, but it has not been checked yet. Connect to it from this Mac.")
        case .ownerSocketUnknown:
            return format("This pane runs on %@, at a socket that machine has not told this Mac about. Connect to that host from this Mac.")
        case .unreachable:
            return format("Cannot reach %@.")
        case .authRejected:
            return format("%@ refused this Mac's connection. Check this Mac's SSH access to it.")
        case .machineMismatch:
            return format("The host named %@ on this Mac is a different machine from the one running this pane.")
        case .surfaceGone:
            return format("This pane was closed on %@.")
        case .ownerIdentityUnknown:
            return LanguageSettings.localized("Cannot tell which machine runs this pane. Update term-mesh on that machine.")
        case .exportDisabled:
            return LanguageSettings.localized("The host does not share where this pane runs.")
        }
    }
}

/// What a blocked cell's banner offers besides Retry.
enum PaneOriginAction: Equatable {
    case addHost
    /// Connect these saved hosts, so this Mac learns their key and sockets.
    case connectHosts([String])
}

extension PaneOriginResolver {
    static func action(
        for reason: PaneOriginBlockReason,
        origin: Termmesh_Peer_V1_PaneOrigin,
        candidates: [PaneOriginCandidate]
    ) -> PaneOriginAction? {
        let key = PeerMachineKey.validated(origin.machineKey)
        let hint = normalizedHostName(origin.displayNameHint)
        let hosts: [PaneOriginCandidate]
        switch reason {
        case .noMatchingHost:
            return .addHost
        case .unverifiedHost:
            let unchecked = candidates.filter { $0.machineKey == nil }
            let named = unchecked.filter {
                !hint.isEmpty && (normalizedHostName($0.label) == hint || normalizedHostName($0.sshTarget) == hint)
            }
            hosts = named.isEmpty ? unchecked : named
        case .ownerSocketUnknown:
            hosts = candidates.filter { !key.isEmpty && $0.machineKey == key }
        case .machineMismatch:
            hosts = candidates.filter {
                !hint.isEmpty && (normalizedHostName($0.label) == hint || normalizedHostName($0.sshTarget) == hint)
            }
        case .unreachable, .authRejected, .surfaceGone, .ownerIdentityUnknown, .exportDisabled:
            return nil
        }
        let ids = hosts.map(\.hostID).sorted()
        return ids.isEmpty ? nil : .connectHosts(ids)
    }

    /// Saved hosts a blocked cell connects on its own. Only for a socket the
    /// owner has not told this Mac about: those hosts carry the owner's own
    /// key, and connecting one makes it advertise its sockets, which the
    /// resolve then checks as usual. Hosts picked by name are left to the
    /// user, since a name can match a different machine. A host is tried
    /// once, so an owner that is down does not get dialed on every layout.
    static func hostsToConnectWithoutAsking(
        for reason: PaneOriginBlockReason,
        origin: Termmesh_Peer_V1_PaneOrigin,
        candidates: [PaneOriginCandidate],
        alreadyTried: Set<String>
    ) -> [String] {
        guard reason == .ownerSocketUnknown,
              case .connectHosts(let ids) = action(for: reason, origin: origin, candidates: candidates)
        else { return [] }
        return ids.filter { !alreadyTried.contains($0) }
    }
}

extension PaneOriginBlockReason {
    /// Raised by an attach attempt, so the attempt's error explains it.
    var comesFromAttach: Bool {
        switch self {
        case .unreachable, .authRejected, .surfaceGone, .machineMismatch: return true
        case .noMatchingHost, .unverifiedHost, .ownerSocketUnknown, .ownerIdentityUnknown, .exportDisabled: return false
        }
    }

    var shortText: String {
        switch self {
        case .noMatchingHost: return LanguageSettings.localized("Not a host on this Mac")
        case .unverifiedHost: return LanguageSettings.localized("Host not checked yet")
        case .ownerSocketUnknown: return LanguageSettings.localized("Socket unknown to this Mac")
        case .unreachable: return LanguageSettings.localized("Cannot connect")
        case .authRejected: return LanguageSettings.localized("Access denied")
        case .machineMismatch: return LanguageSettings.localized("Different machine")
        case .surfaceGone: return LanguageSettings.localized("Pane closed")
        case .ownerIdentityUnknown: return LanguageSettings.localized("Owner unknown")
        case .exportDisabled: return LanguageSettings.localized("Not shared by the host")
        }
    }
}

/// The saved hosts one mirror's origin cells connected without asking. A host
/// is tried once, so an owner that is down is not dialed on every layout; a
/// cell attaching through it frees it, so a later drop gets one more try.
struct PaneOriginAutoConnectLedger: Equatable {
    private var tried: Set<String> = []

    mutating func hostsToConnect(
        for reason: PaneOriginBlockReason,
        origin: Termmesh_Peer_V1_PaneOrigin,
        candidates: [PaneOriginCandidate]
    ) -> [String] {
        let hostIDs = PaneOriginResolver.hostsToConnectWithoutAsking(
            for: reason, origin: origin, candidates: candidates, alreadyTried: tried
        )
        tried.formUnion(hostIDs)
        return hostIDs
    }

    mutating func attached(through hostID: String) {
        tried.remove(hostID)
    }
}
