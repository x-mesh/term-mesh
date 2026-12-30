import Foundation
import AppKit

/// The app's view of the daemon's mobile exposure registry.
///
/// `/rc on` and this store drive the same four RPCs (`remote.on`, `remote.off`,
/// `remote.status`, `remote.list`), so neither entry point can show a state the
/// other does not have. The daemon owns the registry; this only mirrors it.
///
/// It exists because the pane header needs to *draw* exposure state. That draw
/// happens inside a SwiftUI view body, where a blocking RPC would stall every
/// frame, so the header reads this and nothing else.
@MainActor
final class RemoteExposureStore: ObservableObject {
    /// One exposed surface, as the registry reports it.
    ///
    /// A subset of the daemon's `Entry`: the fields the app has any use for.
    /// `session_id` is `skip_serializing` on the daemon side and never arrives.
    struct Exposure: Equatable {
        let surfaceID: String
        let kind: String
        let title: String
        /// Unix seconds. The registry prunes on read, but a cached copy can
        /// outlive the entry it describes, so readers check this themselves.
        let expiresAt: TimeInterval
        /// Listed by "Show All Panes" rather than by a choice of this pane.
        var isAutomatic = false
    }

    /// What a completed `remote.on` said about reachability.
    ///
    /// Registering an exposure and being able to reach it are separate things:
    /// with the listener disabled the entry is real and the phone cannot open
    /// it. The distinction is the daemon's to report, not the app's to infer.
    struct ExposureResult: Equatable {
        let surfaceID: String
        let url: String?
        let listenerEnabled: Bool
        let listenerError: String?

        var isReachable: Bool { listenerEnabled && url != nil }
    }

    enum ExposureError: Error, Equatable {
        /// The daemon did not answer, or answered something unparseable.
        case unavailable
        /// The daemon rejected the request; the string is its own message.
        case rejected(String)
    }

    @Published private(set) var exposures: [String: Exposure] = [:]
    /// Bumped on every published change, so a view that cannot observe the
    /// dictionary itself still has one value to depend on.
    @Published private(set) var revision: Int = 0

    /// The registry is one per daemon, so mirroring it once per app keeps
    /// every workspace's headers agreeing without N copies polling it.
    static let shared = RemoteExposureStore(daemon: TermMeshDaemon.shared)

    private let daemon: any DaemonService
    private let now: () -> Date
    private var refreshTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    private var activationObserver: NSObjectProtocol?
    private var mutationGeneration: UInt64 = 0
    private let pollNanoseconds: UInt64

    init(
        daemon: any DaemonService,
        now: @escaping () -> Date = Date.init,
        pollNanoseconds: UInt64 = 2_000_000_000
    ) {
        self.daemon = daemon
        self.now = now
        self.pollNanoseconds = pollNanoseconds
    }

    // MARK: - Reading

    /// Whether this surface is exposed *and* has not expired.
    ///
    /// The expiry check is not redundant with the daemon's pruning. Pruning
    /// happens when the registry is read; between two refreshes this cache can
    /// name an entry the daemon would already have dropped, and drawing that as
    /// exposed would tell someone their pane is reachable when it is not.
    func isExposed(_ surfaceID: String) -> Bool {
        guard let exposure = exposures[surfaceID] else { return false }
        return exposure.expiresAt > now().timeIntervalSince1970
    }

    func exposure(_ surfaceID: String) -> Exposure? {
        isExposed(surfaceID) ? exposures[surfaceID] : nil
    }

    // MARK: - Refreshing

    /// Start the one app-wide monitor used by every Workspace header.
    /// Idempotent: workspace churn never adds another observer or poller.
    func startMonitoring() {
        guard pollingTask == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        let pollNanoseconds = self.pollNanoseconds
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollNanoseconds)
                guard !Task.isCancelled, let self else { return }
                self.refresh()
            }
        }
        refresh()
    }

    /// `refresh()`, finished before it returns.
    func refreshNow() async {
        refresh()
        await refreshTask?.value
    }

    /// Re-read the registry.
    ///
    /// Coalesced: a refresh already running is left to finish rather than
    /// stacking another blocking call behind it. Callers fire this on window
    /// focus and after a toggle, not on a tight timer.
    func refresh() {
        guard refreshTask == nil else { return }
        let generation = mutationGeneration
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let entries = await Self.list(daemon: self.daemon)
            self.refreshTask = nil
            guard let entries else { return }
            guard self.mutationGeneration == generation else { return }
            self.publish(entries)
        }
    }

    /// Expose a surface and adopt whatever the daemon says came of it.
    ///
    /// The reply is the source of truth for the stored entry — the app does not
    /// re-derive the expiry from its own clock and the TTL it asked for, because
    /// the daemon clamps TTL to 60s-7d and would silently disagree.
    @discardableResult
    func expose(_ spec: [String: Any]) async -> Result<ExposureResult, ExposureError> {
        guard let surfaceID = spec["surface_id"] as? String, !surfaceID.isEmpty else {
            return .failure(.rejected("missing surface_id"))
        }
        let daemon = self.daemon
        let raw = await Task.detached {
            daemon.rpcCallRaw(method: "remote.on", params: spec)
        }.value
        guard let object = Self.decode(raw) else { return .failure(.unavailable) }
        if let error = object["error"] as? String { return .failure(.rejected(error)) }
        mutationGeneration &+= 1
        if let entry = (object["entry"] as? [String: Any]).flatMap(Self.exposure(from:)) {
            exposures[entry.surfaceID] = entry
            revision &+= 1
            scheduleExpiry()
        }
        return .success(ExposureResult(
            surfaceID: surfaceID,
            url: object["url"] as? String,
            listenerEnabled: object["listener_enabled"] as? Bool ?? false,
            listenerError: object["listener_error"] as? String
        ))
    }

    @discardableResult
    func unexpose(_ surfaceID: String) async -> Result<Void, ExposureError> {
        let daemon = self.daemon
        let raw = await Task.detached {
            daemon.rpcCallRaw(method: "remote.off", params: ["surface_id": surfaceID])
        }.value
        guard let object = Self.decode(raw) else { return .failure(.unavailable) }
        if let error = object["error"] as? String { return .failure(.rejected(error)) }
        // Drop it locally whether or not the daemon had it: `removed: false`
        // means it was already gone, which is the state being asked for.
        mutationGeneration &+= 1
        if exposures.removeValue(forKey: surfaceID) != nil { revision &+= 1 }
        scheduleExpiry()
        return .success(())
    }

    // MARK: - Internals

    private func publish(_ entries: [Exposure]) {
        let cutoff = now().timeIntervalSince1970
        let live = entries.filter { $0.expiresAt > cutoff }
        let next = Dictionary(live.map { ($0.surfaceID, $0) }) { first, _ in first }
        guard next != exposures else { return }
        exposures = next
        revision &+= 1
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let earliest = exposures.values.map(\.expiresAt).min() else {
            expiryTask = nil
            return
        }
        let delay = max(earliest - now().timeIntervalSince1970, 0)
        expiryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.expiryTask = nil
            self.pruneExpired()
        }
    }

    /// Internal seam used by the expiry task and deterministic tests.
    func pruneExpired() {
        let cutoff = now().timeIntervalSince1970
        let next = exposures.filter { $0.value.expiresAt > cutoff }
        guard next != exposures else {
            scheduleExpiry()
            return
        }
        exposures = next
        revision &+= 1
        scheduleExpiry()
    }

    #if DEBUG
    func stopMonitoringForTesting() {
        pollingTask?.cancel()
        pollingTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
            self.activationObserver = nil
        }
    }

    var monitoringForTesting: Bool { pollingTask != nil }
    #endif

    private static func list(daemon: any DaemonService) async -> [Exposure]? {
        // `rpcCallRaw` blocks for up to its timeout. Off-main, always.
        let raw = await Task.detached {
            daemon.rpcCallRaw(method: "remote.list", params: [:])
        }.value
        guard let object = decode(raw) else { return nil }
        guard let rows = object["entries"] as? [[String: Any]] else { return [] }
        return rows.compactMap(exposure(from:))
    }

    private static func decode(_ raw: String?) -> [String: Any]? {
        guard let raw, let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func exposure(from row: [String: Any]) -> Exposure? {
        guard let surfaceID = row["surface_id"] as? String, !surfaceID.isEmpty else {
            return nil
        }
        // An entry with no expiry is not treated as eternal: the registry always
        // sets one, so its absence means this row is not one we understand.
        guard let expires = (row["expires_at"] as? NSNumber)?.doubleValue else { return nil }
        return Exposure(
            surfaceID: surfaceID,
            kind: row["kind"] as? String ?? "pane",
            title: row["title"] as? String ?? "",
            expiresAt: expires,
            isAutomatic: row["auto"] as? Bool ?? false
        )
    }
}

// MARK: - The running daemon's mobile listener

extension RemoteExposureStore {
    /// What `remote.status` reports about the listener of the daemon that
    /// answers now. `enabled` is the setting the daemon has, not
    /// proof that its bind succeeded. `serving` says whether the bind held, and
    /// is nil from a daemon too old to report it.
    struct MobileListenerState: Equatable, Sendable {
        let enabled: Bool
        let addr: String?
        let serving: Bool?
        /// Whether `remote.configure` can change the listener while the daemon
        /// runs. False from a daemon too old to have it.
        let configurable: Bool

        init(enabled: Bool, addr: String?, serving: Bool? = nil, configurable: Bool = false) {
            self.enabled = enabled
            self.addr = addr
            self.serving = serving
            self.configurable = configurable
        }
    }

    enum MobileListenerMismatch: Equatable, Sendable {
        case consistent
        case daemonOff(expectedAddr: String)
        case daemonOn(actualAddr: String)
        case addressDiffers(expected: String, actual: String)
        case listenerFailed(addr: String)
    }

    nonisolated static func listenerState(fromStatusReply raw: String?) -> MobileListenerState? {
        guard let raw, let data = raw.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["error"] == nil,
              let enabled = object["listener_enabled"] as? Bool
        else { return nil }
        return MobileListenerState(
            enabled: enabled,
            addr: object["listener_addr"] as? String,
            serving: object["listener_serving"] as? Bool,
            configurable: object["listener_configurable"] as? Bool ?? false
        )
    }

    enum MobileListenerApplyOutcome: Equatable, Sendable {
        case applied
        /// The daemon has the call but did not take the settings.
        case refused
        /// Only a restart can apply the settings: the daemon is too old to
        /// change its listener, or is not running.
        case needsRestart
    }

    /// Give the running daemon the listener `expected` describes, nil for off,
    /// without ending the shells it runs. Blocks for the daemon's answer.
    nonisolated static func applyMobileListener(
        expected: [String: String]?,
        to daemon: (any DaemonService)?
    ) -> MobileListenerApplyOutcome {
        let reported = listenerState(fromStatusReply: daemon?.rpcCallRaw(method: "remote.status", params: [:]))
        guard let daemon, reported?.configurable == true else { return .needsRestart }
        var params: [String: Any] = ["enabled": expected != nil]
        if let expected {
            params["addr"] = expected["TERM_MESH_MOBILE_ADDR"] ?? ""
            params["auth"] = expected["TERM_MESH_MOBILE_AUTH"] ?? ""
            params["allowed_logins"] = expected["TERM_MESH_MOBILE_ALLOWED_LOGINS"] ?? ""
        }
        return daemon.rpcCallRaw(method: "remote.configure", params: params) == nil ? .refused : .applied
    }

    /// `expected` is the environment this app would hand a daemon it spawns,
    /// nil when it keeps the listener off. A daemon reports its default address
    /// even with the listener off, and a null address when the configured one
    /// did not parse, so only an enabled daemon with an address is serving,
    /// and only while its bind holds.
    nonisolated static func mobileListenerMismatch(
        expected: [String: String]?,
        reported: MobileListenerState
    ) -> MobileListenerMismatch {
        let expectedAddr = expected.map { normalizedListenerAddress($0["TERM_MESH_MOBILE_ADDR"] ?? "") }
        let bindFailed = reported.enabled && reported.serving == false
        let servingAddr = reported.enabled && !bindFailed ? reported.addr : nil
        switch (expectedAddr, servingAddr) {
        case (nil, nil):
            return .consistent
        case let (expectedAddr?, nil):
            return bindFailed
                ? .listenerFailed(addr: reported.addr ?? expectedAddr)
                : .daemonOff(expectedAddr: expectedAddr)
        case let (nil, actualAddr?):
            return .daemonOn(actualAddr: actualAddr)
        case let (expectedAddr?, actualAddr?):
            return expectedAddr == normalizedListenerAddress(actualAddr)
                ? .consistent
                : .addressDiffers(expected: expectedAddr, actual: actualAddr)
        }
    }

    /// The daemon trims `TERM_MESH_MOBILE_ADDR` and reports the parsed socket
    /// address, so the raw environment value can differ from the reply in
    /// surrounding spaces and a zero-padded port while naming the same listener.
    nonisolated static func normalizedListenerAddress(_ addr: String) -> String {
        let trimmed = addr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.lastIndex(of: ":"),
              let port = Int(trimmed[trimmed.index(after: colon)...]) else { return trimmed }
        return "\(trimmed[..<colon]):\(port)"
    }
}

// MARK: - Building the daemon's EnableSpec

extension RemoteExposureStore {
    /// What the app knows about a pane, reduced to what `EnableSpec` needs.
    ///
    /// A value type on purpose: building the spec is the part worth testing,
    /// and it should not need a Workspace, a TeamOrchestrator or a window.
    struct PaneIdentity: Equatable {
        let surfaceID: String
        let panelType: PanelType
        let title: String
        let cwd: String
        /// Set when this pane is a team's leader pane.
        var leaderTeamName: String?
        /// Set when this pane holds a team agent, native or terminal-backed.
        var agentTeamName: String?
        var agentName: String?
        var agentCLI: String = ""
        /// Set when this pane mirrors a surface on a peer host. Its session
        /// log lives there, so the transcript is fetched over the pane's own
        /// peer session rather than read locally.
        var isRemotePane: Bool = false
        var relayHost: String = ""
        /// The mirrored surface belongs to this Mac's own daemon.
        var isThisMac: Bool = false
        /// The daemon's own id of that surface, which its processes are tagged
        /// with; the panel id means nothing to them.
        var originSurface: String = ""
        var hasCustomTitle: Bool = false
    }

    /// How much the phone may send back to a terminal-backed pane.
    enum KeysPolicy: String, CaseIterable, Sendable {
        /// The fixed allowlist in docs/mobile-remote-control.md §6.
        case safe
        /// Read the screen, send nothing.
        case none
    }

    /// The daemon's `remote.on` parameters for this pane, or nil when the pane
    /// cannot be exposed at all.
    ///
    /// The kind comes from what the app holds — panel type and team membership
    /// — rather than from the environment variables `tm-agent` has to read,
    /// which is why an adopted leader needs no `--leader --team ws-<hex>` here.
    ///
    /// `chat_capable` is narrower from the app than from the CLI, and that is
    /// not an oversight. The CLI reads `CLAUDE_CODE_SESSION_ID` /
    /// `CODEX_THREAD_ID` out of its own process environment; the app clears
    /// exactly those variables when it builds a pane
    /// (`GhosttyTerminalView.removingInheritedCLISessionIdentity`) so each CLI
    /// starts its own session. A hand-run CLI's session id is therefore not
    /// the app's to know, and claiming chat for a pane whose transcript cannot
    /// be followed would show the phone an empty conversation. Such a pane is
    /// exposed as a terminal mirror; `/rc on` from inside it still offers Chat.
    static func enableSpec(
        for pane: PaneIdentity,
        appSocket: String,
        keys: KeysPolicy,
        ttlSeconds: Int?,
        owner: String?,
        leaderRequestToken: String? = nil
    ) -> [String: Any]? {
        guard !pane.surfaceID.isEmpty else { return nil }
        // A browser pane has no surface to mirror and no transcript to follow.
        guard pane.panelType != .browser else { return nil }

        let kind: String
        let chatCapable: Bool
        var remotePane = false
        if pane.leaderTeamName != nil {
            kind = "leader"
            chatCapable = true
        } else if pane.panelType == .agent, pane.agentName != nil {
            kind = "agent"
            chatCapable = true
        } else if pane.isRemotePane {
            // The host that owns the surface answers for its transcript, and
            // the daemon's local session resolver cannot see a process on
            // another machine. Claim chat here or the page never offers it.
            kind = "pane"
            chatCapable = true
            remotePane = true
        } else {
            kind = "pane"
            chatCapable = false
        }

        var spec: [String: Any] = [
            "surface_id": pane.surfaceID,
            "kind": kind,
            "chat_capable": chatCapable,
            "remote_pane": remotePane,
            "relay_host": pane.relayHost,
            "this_host": pane.isThisMac,
            "origin_surface": pane.isThisMac ? pane.originSurface : "",
            "custom_title": pane.hasCustomTitle,
            "agent_cli": pane.agentCLI,
            "title": pane.title,
            "cwd": pane.cwd,
            "app_socket": appSocket,
            "keys": keys.rawValue,
        ]
        // `kind = leader` needs the team whose request board receives the text,
        // and `kind = agent` needs team plus member. Carried whenever known, as
        // the CLI does, so a terminal-backed agent still names itself.
        if let team = pane.leaderTeamName ?? pane.agentTeamName {
            spec["team_name"] = team
        }
        if let agentName = pane.agentName {
            spec["agent_name"] = agentName
        }
        if let owner, !owner.isEmpty {
            spec["owner"] = owner
        }
        if let ttlSeconds {
            spec["ttl_secs"] = ttlSeconds
        }
        // Only a leader pane can spend it, and the daemon rejects a leader
        // target that cannot reach the request board.
        if kind == "leader", let leaderRequestToken, !leaderRequestToken.isEmpty {
            spec["leader_request_token"] = leaderRequestToken
        }
        return spec
    }
}
