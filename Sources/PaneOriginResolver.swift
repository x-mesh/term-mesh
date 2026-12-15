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

    private static func normalizedHostName(_ name: String) -> String {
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
