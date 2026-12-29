import AppKit
import Foundation
import Combine
import os
import Security

/// Client for communicating with the term-meshd Rust daemon over Unix socket.
/// Uses JSON-RPC 2.0 (line-delimited) protocol.
// @unchecked: callers already use this from background queues. Request ids,
// runtime ownership and run intent each have their own lock. `daemonProcess`,
// `eventSubscription` and `worktreeEnabled` have none: start writes
// `daemonProcess` on `queue`, stop and quit on the caller's thread.
final class TermMeshDaemon: ObservableObject, @unchecked Sendable {
    static let shared = TermMeshDaemon()

    private var daemonProcess: Process?
    /// Set only after this process claims the daemon over its control socket.
    /// A failed adopter must never release another app's daemon on quit.
    private let runtimeOwnerLock = NSLock()
    private var ownsDaemonRuntimeStorage = false
    private var ownsDaemonRuntime: Bool {
        get {
            runtimeOwnerLock.lock()
            defer { runtimeOwnerLock.unlock() }
            return ownsDaemonRuntimeStorage
        }
        set {
            runtimeOwnerLock.lock()
            defer { runtimeOwnerLock.unlock() }
            ownsDaemonRuntimeStorage = newValue
        }
    }
    /// Whether a daemon is currently WANTED on this machine. `startDaemon`
    /// intends one; an explicit `stopDaemon` that actually proceeds does
    /// not. Read by the subscribe loop's watchdog, which must never respawn
    /// a daemon the user just stopped from Settings. Locked because start,
    /// stop, and the watchdog run on three different threads.
    private let intentLock = NSLock()
    private var daemonRunIntendedStorage = false
    var daemonRunIntended: Bool {
        get {
            intentLock.lock()
            defer { intentLock.unlock() }
            return daemonRunIntendedStorage
        }
        set {
            intentLock.lock()
            defer { intentLock.unlock() }
            daemonRunIntendedStorage = newValue
        }
    }
    private let queue = DispatchQueue(label: "term-mesh.daemon", qos: .utility)
    /// Telemetry reads that nothing waits on, kept off `queue`.
    ///
    /// `queue` is the daemon's control path — spawn, adopt, restart, stop — and
    /// it is serial. An RPC on it blocks for as long as the socket takes to
    /// answer, up to the receive timeout, so a periodic read landing there puts
    /// a recurring multi-second occupant in front of lifecycle work. The peer
    /// host stats push samples every couple of seconds, which is exactly that
    /// shape. Nothing sequences these reads against a spawn or a stop, so they
    /// do not belong in the same lane; concurrent is right for them, since each
    /// opens its own short-lived socket.
    private let telemetryQueue = DispatchQueue(
        label: "term-mesh.daemon.telemetry", qos: .utility, attributes: .concurrent
    )
    private var nextId: Int = 1
    /// Guards `nextId` alone.
    ///
    /// A lock rather than `queue.sync`: `rpcCall` runs both ON `queue` (from
    /// the lifecycle blocks) and off it, and a `sync` back onto a serial queue
    /// from within that queue deadlocks. The counter needs mutual exclusion,
    /// not the daemon's ordering.
    private let idLock = NSLock()

    /// Whether the running daemon is becoming the bundled binary in place
    /// (`daemon.replace`). That runs on `queue` and can take two minutes; a
    /// restore waiting for the daemon keeps waiting through it rather than
    /// running out of attempts.
    var isReplacingInPlace: Bool {
        replacingLock.withLock { replacement.isRunning }
    }
    /// Whether the daemon that answers now can be on its way out: it is being
    /// replaced, or a start has yet to decide whether to replace it.
    var mayBeReplacedInPlace: Bool {
        replacingLock.withLock { replacement.isRunning || startsDeciding > 0 }
    }
    private var startsDeciding = 0
    private var replacement = ReplacementWindow()
    private let replacingLock = NSLock()

    /// The time a daemon spends becoming the bundled binary. Its control
    /// socket is gone for a moment while it execs, and a daemon spawned into
    /// that moment takes the sockets the new image needs: the new image then
    /// closes every shell it was handed.
    struct ReplacementWindow: Equatable {
        private(set) var isRunning = false
        private var stoppedOnPurpose = false

        /// No start may spawn a daemon — not the watchdog's, not a caller
        /// that only saw a missed ping. A stop is the one exception: whoever
        /// stopped the daemon ended those shells already and needs a new one.
        var blocksSpawn: Bool { isRunning && !stoppedOnPurpose }

        mutating func begin() {
            isRunning = true
            stoppedOnPurpose = false
        }

        mutating func end() { isRunning = false }

        mutating func daemonStopped() { stoppedOnPurpose = true }
    }

    /// What became of the last update that had to keep the running daemon's
    /// shells. Settings shows it with a way to restart the daemon instead.
    @Published private(set) var inPlaceUpdate: InPlaceUpdateState = .idle

    /// Runs `daemon.replace` and its retries off `queue`. A replacement can
    /// take two minutes and a refusal waits for its cause to clear; on `queue`
    /// either held up every start, stop and restart behind it.
    private let replaceQueue = DispatchQueue(label: "term-mesh.daemon.replace", qos: .utility)
    private lazy var inPlaceUpdater = InPlaceUpdater(
        queue: replaceQueue,
        retryInterval: Self.inPlaceUpdateRetryInterval,
        hooks: InPlaceUpdater.Hooks(
            status: { [weak self] in
                guard case .success(let response)? = self?.rpcCallResult(
                    method: "daemon.status", params: [:], timeout: 2
                ), let response = response as? [String: Any] else { return nil }
                return Self.daemonStatusSnapshot(from: response)
            },
            stillNeeded: { [weak self] status in
                guard let self, self.daemonRunIntended else { return false }
                return Self.supportsInPlaceReplacement(status)
                    && Self.daemonRequiresUpgrade(
                        runningVersion: status.version, appVersion: Self.appMarketingVersion
                    )
            },
            replace: { [weak self] before in
                guard let self, let binaryPath = self.daemonBinaryPath() else { return .notReplaced }
                let outcome = self.replaceDaemonInPlace(before: before, binaryPath: binaryPath)
                Self.logInPlaceReplacement(outcome, before: before)
                return outcome
            },
            publish: { [weak self] state in
                DispatchQueue.main.async { self?.inPlaceUpdate = state }
            }
        )
    )
    static let inPlaceUpdateRetryInterval: DispatchTimeInterval = .seconds(60)

    /// The update notice once a start settled on a daemon. One at the app's
    /// version, adopted or spawned, has nothing left to update, whatever
    /// got it there: a restart, or a deferred update that ran once its
    /// shells were gone.
    static func inPlaceUpdate(
        _ current: InPlaceUpdateState, afterStartWithCurrentDaemon daemonIsCurrent: Bool
    ) -> InPlaceUpdateState {
        daemonIsCurrent ? .idle : current
    }

    private func settleInPlaceUpdate(daemonIsCurrent: Bool) {
        DispatchQueue.main.async {
            self.inPlaceUpdate = Self.inPlaceUpdate(
                self.inPlaceUpdate, afterStartWithCurrentDaemon: daemonIsCurrent
            )
        }
    }

    // The events.subscribe stream and its reconnect loop.
    private var eventSubscription: DaemonEventSubscription?

    /// Whether worktree sandboxing is enabled for new tabs.
    @Published var worktreeEnabled: Bool = false

    // MARK: - Dashboard Settings (UserDefaults)

    /// Whether the HTTP dashboard is enabled.
    static let dashboardEnabledKey = "termMeshDashboardEnabled"
    /// Whether to bind to localhost only (true) or 0.0.0.0 (false).
    static let dashboardLocalhostOnlyKey = "termMeshDashboardLocalhostOnly"
    /// Dashboard port.
    static let dashboardPortKey = "termMeshDashboardPort"
    /// Dashboard password (empty = no auth).
    static let dashboardPasswordKey = "termMeshDashboardPassword"

    var isDashboardEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.dashboardEnabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.dashboardEnabledKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.dashboardEnabledKey) }
    }

    var isLocalhostOnly: Bool {
        get {
            // Default to true (localhost only) for security — 0.0.0.0 requires explicit opt-in
            if UserDefaults.standard.object(forKey: Self.dashboardLocalhostOnlyKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.dashboardLocalhostOnlyKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.dashboardLocalhostOnlyKey) }
    }

    var dashboardPort: Int {
        get {
            let port = UserDefaults.standard.integer(forKey: Self.dashboardPortKey)
            return port > 0 ? port : 9876
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.dashboardPortKey) }
    }

    var dashboardPassword: String {
        get { Self.keychainLoadPassword() }
        set { Self.keychainSavePassword(newValue) }
    }

    // MARK: - Mobile Remote Control Settings (UserDefaults)
    // docs/mobile-remote-control.md §4.4. The listener is opt-in and loopback
    // only; the tailnet reaches it through Tailscale Serve. Process-environment
    // TERM_MESH_MOBILE_* values (reload.sh tags, E2E runners) override these.

    /// Whether the mobile remote-control listener is enabled. Default off.
    static let mobileEnabledKey = "termMeshMobileEnabled"
    /// Loopback port for the listener. Default 9877.
    static let mobilePortKey = "termMeshMobilePort"
    /// Auth mode: "tailscale" (default, fail closed) or "loopback" (dev only).
    static let mobileAuthKey = "termMeshMobileAuth"
    /// Comma-separated tailnet logins allowed in tailscale mode.
    static let mobileAllowedLoginsKey = "termMeshMobileAllowedLogins"
    static let defaultMobilePort = 9877

    var isMobileEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.mobileEnabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.mobileEnabledKey) }
    }

    var mobilePort: Int {
        get {
            let port = UserDefaults.standard.integer(forKey: Self.mobilePortKey)
            return (1...65535).contains(port) ? port : Self.defaultMobilePort
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.mobilePortKey) }
    }

    var mobileAuthMode: String {
        get {
            let raw = UserDefaults.standard.string(forKey: Self.mobileAuthKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return raw == "loopback" ? "loopback" : "tailscale"
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.mobileAuthKey) }
    }

    var mobileAllowedLogins: String {
        get { UserDefaults.standard.string(forKey: Self.mobileAllowedLoginsKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: Self.mobileAllowedLoginsKey) }
    }

    /// Daemon environment for the mobile listener, or nil when it stays off.
    /// A tagged build without an explicit TERM_MESH_MOBILE_ADDR is left off so
    /// it can never take production's port; reload.sh supplies a tag port.
    func mobileListenerEnvironment(
        processEnv: [String: String],
        isTaggedBuild: Bool
    ) -> [String: String]? {
        let envEnabled = processEnv["TERM_MESH_MOBILE_ENABLED"]
            .map { $0 == "1" || $0.lowercased() == "true" }
        let enabled = envEnabled ?? isMobileEnabled
        guard enabled else { return nil }
        let addr: String
        if let explicit = processEnv["TERM_MESH_MOBILE_ADDR"], !explicit.isEmpty {
            addr = explicit
        } else if isTaggedBuild {
            _ = Self.logTaggedListenerOff
            return nil
        } else {
            addr = "127.0.0.1:\(mobilePort)"
        }
        return [
            "TERM_MESH_MOBILE_ENABLED": "1",
            "TERM_MESH_MOBILE_ADDR": addr,
            "TERM_MESH_MOBILE_AUTH": processEnv["TERM_MESH_MOBILE_AUTH"] ?? mobileAuthMode,
            "TERM_MESH_MOBILE_ALLOWED_LOGINS": processEnv["TERM_MESH_MOBILE_ALLOWED_LOGINS"] ?? mobileAllowedLogins,
        ]
    }

    /// Once per run: the pane sync asks for this environment every two seconds.
    private static let logTaggedListenerOff: Void = NSLog(
        "[TermMeshDaemon] mobile listener stays off: tagged build without TERM_MESH_MOBILE_ADDR"
    )

    /// The listener environment a daemon spawned by this app now would get,
    /// from the same inputs the spawn uses.
    func expectedMobileListenerEnvironment() -> [String: String]? {
        mobileListenerEnvironment(
            processEnv: ProcessInfo.processInfo.environment,
            isTaggedBuild: termMeshEnv("TAG") != nil
        )
    }

    /// An adopted daemon keeps the listener environment it was started with:
    /// a daemon an untagged DEV build spawned ran without the production
    /// listener for hours while Settings showed it on. Only a restart applies
    /// the settings, and that ends live sessions, so this warns instead.
    private func warnIfAdoptedMobileListenerDiffersFromSettings() {
        telemetryQueue.async { [weak self] in
            guard let self else { return }
            let expected = self.expectedMobileListenerEnvironment()
            let reported = RemoteExposureStore.listenerState(
                fromStatusReply: self.rpcCallRaw(method: "remote.status", params: [:], timeout: 2)
            )
            let apply = "restart the daemon from Settings > Mobile Remote Control to apply the settings"
            guard let reported else {
                if expected != nil {
                    RemoteWorkLog.warningOffMain(
                        "Could not confirm the adopted daemon's mobile listener; if phones cannot connect, \(apply)"
                    )
                }
                return
            }
            switch RemoteExposureStore.mobileListenerMismatch(expected: expected, reported: reported) {
            case .consistent:
                return
            case .daemonOff(let expectedAddr):
                RemoteWorkLog.warningOffMain(
                    "The adopted daemon has no mobile listener, but settings expect one at \(expectedAddr); \(apply)"
                )
            case .daemonOn(let actualAddr):
                RemoteWorkLog.warningOffMain(
                    "The adopted daemon serves a mobile listener at \(actualAddr) although settings turn it off; \(apply)"
                )
            case let .addressDiffers(expectedAddr, actualAddr):
                RemoteWorkLog.warningOffMain(
                    "The adopted daemon serves its mobile listener at \(actualAddr), but settings expect \(expectedAddr); \(apply)"
                )
            case .listenerFailed(let addr):
                RemoteWorkLog.warningOffMain(
                    "The adopted daemon's mobile listener at \(addr) did not start; another process may hold the port. See the daemon log, then \(apply)"
                )
            }
        }
    }

    // MARK: - Keychain Helpers (Dashboard Password)

    private static let keychainService = "com.termmesh.dashboard"
    private static let keychainAccount = "dashboard-password"

    /// Load the dashboard password from Keychain.
    /// On first call, migrates any existing UserDefaults plaintext value to Keychain.
    private static func keychainLoadPassword() -> String {
        migratePasswordToKeychainIfNeeded()

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount,
            kSecReturnData: kCFBooleanTrue!,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let password = String(data: data, encoding: .utf8) else {
            return ""
        }
        return password
    }

    /// Save the dashboard password to Keychain.
    /// Passing an empty string removes the Keychain item.
    private static func keychainSavePassword(_ password: String) {
        if password.isEmpty {
            keychainDeletePassword()
            return
        }
        guard let data = password.data(using: .utf8) else { return }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount,
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData] = data
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    /// Delete the Keychain item for the dashboard password.
    private static func keychainDeletePassword() {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: keychainService,
            kSecAttrAccount: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// One-time migration: if a plaintext password exists in UserDefaults,
    /// move it to Keychain and remove it from UserDefaults.
    private static func migratePasswordToKeychainIfNeeded() {
        guard let existing = UserDefaults.standard.string(forKey: dashboardPasswordKey),
              !existing.isEmpty else { return }
        keychainSavePassword(existing)
        UserDefaults.standard.removeObject(forKey: dashboardPasswordKey)
    }

    // MARK: - Worktree Settings (UserDefaults)

    static let worktreeBaseDirKey = "termMeshWorktreeBaseDir"
    static let worktreeAutoCleanupKey = "termMeshWorktreeAutoCleanup"

    var worktreeBaseDir: String {
        get {
            let val = UserDefaults.standard.string(forKey: Self.worktreeBaseDirKey) ?? ""
            return val.isEmpty ? Self.defaultWorktreeBaseDir : val
        }
        set { UserDefaults.standard.set(newValue, forKey: Self.worktreeBaseDirKey) }
    }

    var worktreeAutoCleanup: Bool {
        get { UserDefaults.standard.bool(forKey: Self.worktreeAutoCleanupKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.worktreeAutoCleanupKey) }
    }

    static var defaultWorktreeBaseDir: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.term-mesh/worktrees"
    }

    // MARK: - Socket Path

    var socketPath: String {
        // Tagged/isolated builds use explicit daemon socket path
        if let override_ = ProcessInfo.processInfo.environment["TERMMESH_DAEMON_UNIX_PATH"],
           !override_.isEmpty {
            return override_
        }
        // Fallback: derive tag from bundle id (com.termmesh.app.debug.<tag>)
        // so the daemon socket isolates correctly even without LSEnvironment.
        if let bid = Bundle.main.bundleIdentifier,
           bid.hasPrefix("com.termmesh.app.debug.") {
            let rawTag = String(bid.dropFirst("com.termmesh.app.debug.".count))
            let tag = rawTag.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
            if !tag.isEmpty {
                return "/tmp/term-meshd-dev-\(tag).sock"
            }
        }
        let tmpDir = ProcessInfo.processInfo.environment["TMPDIR"] ?? "/tmp"
        return (tmpDir as NSString).appendingPathComponent("term-meshd.sock")
    }

    /// Where this machine's daemon serves the peer protocol.
    ///
    /// The daemon has always been able to: `main.rs` starts `peer::serve` when
    /// `TERMMESH_PEER_SOCKET` names a path. On Linux that is how a peer works
    /// at all. On a Mac the app took that role and never set the variable, so
    /// the one component that can own a session past a quit was the one not
    /// serving the protocol that reaches sessions.
    ///
    /// Derived from the JSON-RPC socket rather than configured separately, so a
    /// tagged build's isolation is inherited instead of re-earned — two apps on
    /// one machine must not hand each other's daemons the same path.
    static func daemonPeerSocketPath(forDaemonSocket socketPath: String) -> String {
        let base = socketPath.hasSuffix(".sock")
            ? String(socketPath.dropLast(".sock".count))
            : socketPath
        return base + "-peer.sock"
    }

    var daemonPeerSocketPath: String {
        Self.daemonPeerSocketPath(forDaemonSocket: socketPath)
    }

    /// The path to advertise as this machine's session owner, or empty when it
    /// has none right now.
    ///
    /// Deciding this from settings does not work. An adopted daemon was
    /// started by an earlier run whose preferences this app cannot inspect.
    /// Ask the socket instead because the answer describes runtime readiness.
    static func advertisedSessionHostSocket(
        peerSocketPath: String,
        isListening: (String) -> Bool
    ) -> String {
        isListening(peerSocketPath) ? peerSocketPath : ""
    }

    var advertisedSessionHostSocket: String {
        Self.advertisedSessionHostSocket(
            peerSocketPath: daemonPeerSocketPath,
            isListening: Self.isListening(atUnixSocketPath:)
        )
    }

    /// The daemon pid the app socket trusts once the event subscription has
    /// connected. A connection whose peer cannot be read (it closed before
    /// the lookup) trusts no pid: the previous daemon's pid may be reused by
    /// an unrelated process whose children would then pass `isDescendant`.
    static func trustedDaemonPid(afterConnectingTo peerPID: pid_t?) -> pid_t {
        guard let peerPID, peerPID > 0 else { return 0 }
        return peerPID
    }

    /// Whether something is listening on a unix socket right now.
    ///
    /// A file at the path is not a daemon behind it: one killed uncleanly
    /// leaves its socket file, and pointing a client at that is the same broken
    /// promise as pointing it at nothing. `connect` is the only answer that
    /// tells the two apart, and against a local socket it costs microseconds.
    static func isListening(atUnixSocketPath path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var addr = sockaddr_un()
        // `sun_path` is a fixed 104-byte buffer; `strcpy` past it would smash
        // the stack rather than fail, so refuse the path instead.
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                _ = strcpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self), cstr)
            }
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return connected == 0
    }

    // MARK: - Daemon Lifecycle

    /// The app always launches a session-capable daemon. Auto-start controls
    /// only the app-hosted GUI listener and never changes this environment.
    static func daemonEnvironment(
        processEnvironment: [String: String],
        ownerPID: Int32,
        peerSocketPath: String
    ) -> [String: String] {
        var environment = processEnvironment
        environment["TERMMESH_OWNER_PID"] = String(ownerPID)
        environment["TERMMESH_PEER_SOCKET"] = peerSocketPath
        return environment
    }

    /// A daemon from another app version must be replaced, even when it is
    /// holding peer sessions. Keeping it preserves processes at the cost of
    /// running the new app against an old protocol implementation forever.
    /// Unknown versions are not enough evidence to destroy live sessions.
    static func daemonRequiresUpgrade(
        runningVersion: String?,
        appVersion: String?
    ) -> Bool {
        guard let runningVersion, !runningVersion.isEmpty,
              let appVersion, !appVersion.isEmpty
        else { return false }
        return runningVersion != appVersion
    }

    enum AutomaticUpgradeDecision: Equatable {
        case replace
        /// `daemon.replace`: the running daemon becomes the bundled binary and
        /// keeps every shell it runs, however many it reports.
        case replaceInPlace
        case preserveLiveSurfaces(Int)
        case preserveUnknownInventory
        case preserveLiveOwner(Int32)
        case preserveUnreportedOwner
    }

    /// The runtime owner `daemon.status` reports. A daemon that omits the
    /// field, or sends a value that is not a usable pid, is `unreported`:
    /// only an explicit JSON null means nobody owns it.
    enum DaemonOwner: Equatable {
        case unreported
        case nobody
        case pid(Int32)
    }

    struct DaemonStatusSnapshot: Equatable {
        let version: String?
        let owner: DaemonOwner
        let liveProjectSurfaces: Int?
        var pid: Int? = nil
        /// When the running image started. Only a daemon that can replace
        /// itself in place (`daemon.replace`) reports it, and a replacement
        /// keeps the pid but changes this.
        var imageStartedAtMs: Int64? = nil
        /// Why `daemon.replace` would refuse now (`replace_blocker`), nil when
        /// nothing would. Only meaningful when `reportsReplaceBlocker`: a
        /// daemon older than the field says nothing either way.
        var replaceBlocker: String? = nil
        var reportsReplaceBlocker = false
        /// `live_surfaces`: every surface a stop ends. Nil from a daemon that
        /// predates it, whose `liveProjectSurfaces` leaves out splits and
        /// workspace seeds.
        var liveSurfaces: Int? = nil
    }

    /// One `daemon.status` answer, read once so the owner that authorizes a
    /// replacement is the owner of the same snapshot as its version.
    static func daemonStatusSnapshot(from response: [String: Any]?) -> DaemonStatusSnapshot {
        let version = (response?["version"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let surfaces = (response?["live_project_surfaces"] as? NSNumber)?.intValue
        return DaemonStatusSnapshot(
            version: version,
            owner: daemonOwner(from: response),
            liveProjectSurfaces: surfaces,
            pid: (response?["pid"] as? NSNumber)?.intValue,
            imageStartedAtMs: (response?["image_started_at_ms"] as? NSNumber)?.int64Value,
            replaceBlocker: response?["replace_blocker"] as? String,
            reportsReplaceBlocker: response?.keys.contains("replace_blocker") == true,
            liveSurfaces: (response?["live_surfaces"] as? NSNumber)?.intValue
        )
    }

    /// Whether the running daemon can take the bundled binary in place and
    /// keep its shells, instead of the upgrade waiting for them to end.
    static func supportsInPlaceReplacement(_ status: DaemonStatusSnapshot) -> Bool {
        DaemonCompatibility.isAvailable(DaemonCompatibility.inPlaceUpdate, status: status)
    }

    /// Names, once per adopted daemon, what the app leaves off because that
    /// daemon predates it.
    private func logUnavailableFeatures(of status: DaemonStatusSnapshot) {
        let lines = DaemonCompatibility.describe(DaemonCompatibility.unavailable(status: status))
        guard !lines.isEmpty else { return }
        let version = status.version ?? "unknown"
        Logger.daemon.notice(
            "daemon \(version, privacy: .public) lacks: \(lines.joined(separator: "; "), privacy: .public)"
        )
        RemoteWorkLog.infoOffMain(
            "This machine's daemon \(version) leaves these off: \(lines.joined(separator: "; "))"
        )
    }

    enum InPlaceReplacementOutcome: Equatable {
        case replaced
        /// The daemon answered, which it does only to refuse.
        case refused(String)
        case notReplaced
    }

    /// Read what became of `daemon.replace` from `daemon.status` before and
    /// after it. The daemon answers only to refuse; when it goes through,
    /// this process becomes the new image and the connection closes
    /// unanswered. The same pid with a new image start time is the proof,
    /// as `tm-agent daemon replace` reads it.
    static func inPlaceReplacementOutcome(
        before: DaemonStatusSnapshot,
        after: DaemonStatusSnapshot?,
        refusal: String?,
        appVersion: String?
    ) -> InPlaceReplacementOutcome {
        if let after, let started = after.imageStartedAtMs, started != before.imageStartedAtMs {
            // A new image whose pid changed is a restart, not this request.
            let replaced = after.pid != nil && after.pid == before.pid && after.version == appVersion
            return replaced ? .replaced : .notReplaced
        }
        // The connection also fails when a replacement closes it, so a
        // failure counts as a refusal only while the old image still runs.
        if let after, after.imageStartedAtMs == before.imageStartedAtMs, let refusal {
            return .refused(refusal)
        }
        return .notReplaced
    }

    static func daemonOwner(from response: [String: Any]?) -> DaemonOwner {
        guard let response, let value = response["owner_pid"] else { return .unreported }
        if value is NSNull { return .nobody }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              Double(number.int64Value) == number.doubleValue,
              (2...Int64(Int32.max)).contains(number.int64Value)
        else { return .unreported }
        return .pid(Int32(number.int64Value))
    }

    /// The daemon's own liveness rule: EPERM still means the pid exists.
    /// NSRunningApplication cannot decide this, because it returns nil for
    /// an owner that is not an app.
    static func processIsAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    enum ReplacementClaim: Equatable {
        case proceed
        case ownedBy(Int32)
    }

    /// Reads the answer to the claim made just before a replacement; nil is a
    /// granted claim. Only a live owner stops the replacement. Every other
    /// refusal (no peer listener, shutdown already committed, no answer) means
    /// no other app can hold the daemon either.
    static func replacementClaim(errorMessage: String?) -> ReplacementClaim {
        let marker = "owned by live pid "
        guard let errorMessage, let range = errorMessage.range(of: marker) else { return .proceed }
        let digits = errorMessage[range.upperBound...].prefix { $0.isNumber }
        return .ownedBy(Int32(digits) ?? 0)
    }

    /// A replacement stops the daemon for every app on its socket, so it needs
    /// the owner's consent before the version or inventory is considered:
    /// nobody owns it, this process owns it, or its owner is gone. A live
    /// foreign owner blocks it in either version direction — the production
    /// daemon was the older one when a unit-test host replaced it.
    ///
    /// A daemon that can become the bundled binary in place always does, so
    /// its inventory decides nothing: daemons up to 0.316.0-preview.21 count
    /// only Project shells and `local-pane-` ensures, and one that reported 0
    /// was stopped with 27 split and workspace-seed shells in it. Only a daemon
    /// too old for `daemon.replace` is stopped, and only when `countShells`,
    /// which is asked only then, finds none either; see `shellsAStopEnds`.
    static func automaticUpgradeDecision(
        requiresUpgrade: Bool,
        replacementReady: Bool,
        canReplaceInPlace: Bool = false,
        owner: DaemonOwner,
        selfPID: Int32,
        isProcessAlive: (Int32) -> Bool,
        liveProjectSurfaces: Int?,
        countShells: () -> Int?
    ) -> AutomaticUpgradeDecision {
        guard requiresUpgrade, replacementReady else { return .preserveUnknownInventory }
        switch owner {
        case .unreported:
            return .preserveUnreportedOwner
        case .pid(let pid) where pid != selfPID && isProcessAlive(pid):
            return .preserveLiveOwner(pid)
        case .nobody, .pid:
            break
        }
        // No inventory means no peer host, which `daemon.replace` refuses.
        guard let liveProjectSurfaces else { return .preserveUnknownInventory }
        if canReplaceInPlace { return .replaceInPlace }
        guard liveProjectSurfaces == 0 else { return .preserveLiveSurfaces(liveProjectSurfaces) }
        guard let shells = countShells() else { return .preserveUnknownInventory }
        return shells == 0 ? .replace : .preserveLiveSurfaces(shells)
    }

    /// The surface every daemon starts on its own.
    private static let defaultShellSurfaceID =
        LocalDaemonAgents.surfaceID(forKey: "shell").map { String(format: "%02x", $0) }.joined()

    /// The shells a stop ends, from a `peer.surface_memory` answer: one row for
    /// each PTY, whoever made it. The default shell is left out, because it is
    /// always there and would hold the update back forever; an answer that
    /// old says nothing about whether somebody used it. Nil when the answer
    /// cannot be read.
    static func shellsAStopEnds(from response: Any?) -> Int? {
        guard let surfaces = (response as? [String: Any])?["surfaces"] as? [[String: Any]] else { return nil }
        let ids = surfaces.compactMap { $0["surface_id"] as? String }
        guard ids.count == surfaces.count else { return nil }
        return ids.filter { $0.lowercased() != defaultShellSurfaceID }.count
    }

    /// Whether the subscribe loop's consecutive connect failures warrant
    /// re-running `startDaemon`. This loop is the one place that reliably
    /// observes "the daemon is gone": an adopted daemon has no Process
    /// handle and a spawned one has no termination handler, so without this
    /// the app watches its daemon die and does nothing (observed: 39
    /// daemon-less minutes after a brew upgrade adopted a daemon that was
    /// mid-shutdown). Three failures ≈ eight seconds of the 1s/2s/5s
    /// backoff — long enough not to mistake a daemon mid-restart for a dead
    /// one. The interval keeps a daemon that cannot come back (missing
    /// binary, crash loop) from being respawned every backoff tick.
    /// `startDaemon` itself is ping-gated, so a daemon that returned on its
    /// own is adopted, never doubled.
    static let watchdogFailureThreshold = 3
    static let watchdogRespawnIntervalNanos: UInt64 = 30 * 1_000_000_000

    /// Size past which the next spawn moves the daemon log to `<log>.1`. A
    /// running daemon rotates its own log at the same size every 15 seconds
    /// (`MAX_BYTES` in daemon/term-meshd/src/log_rotation.rs); keep the two
    /// equal so a log is capped the same way whichever side rotates it.
    static let daemonLogMaxBytes: Int64 = 50 * 1024 * 1024

    /// How a spawned daemon ended, in the unified log rather than the daemon's
    /// own file log: on 2026-12-18 the disk filled, the daemon's log and any
    /// crash report were lost with it, and nothing recorded whether it exited
    /// on its own, aborted, or was killed. The unified log kept recording.
    /// Exit codes follow term-meshd: 2 is `shutdown::FORCED_EXIT_CODE`, 101 is
    /// Rust's status for a panic that reached `main`.
    static func daemonExitSummary(status: Int32, reason: Process.TerminationReason) -> String {
        switch reason {
        case .uncaughtSignal:
            let name: String
            switch status {
            case SIGABRT: name = "SIGABRT, an abort such as a panic that could not unwind"
            case SIGKILL: name = "SIGKILL"
            case SIGTERM: name = "SIGTERM"
            case SIGSEGV: name = "SIGSEGV"
            case SIGBUS: name = "SIGBUS"
            case SIGHUP: name = "SIGHUP"
            case SIGINT: name = "SIGINT"
            default: name = "signal"
            }
            return "signal \(status) (\(name))"
        case .exit:
            let meaning: String
            switch status {
            case 0: meaning = "orderly shutdown"
            case 2: meaning = "shutdown budget spent, forced exit"
            case 101: meaning = "panic reached main"
            default: meaning = "error exit"
            }
            return "exit \(status) (\(meaning))"
        @unknown default:
            return "status \(status) (unknown termination reason)"
        }
    }

    enum DaemonLogOpen: Equatable {
        case appended(fd: Int32)
        case rotated(fd: Int32, bytes: Int64)
        case rotationFailed(fd: Int32, errno: Int32)
        case openFailed(errno: Int32)
    }

    /// Opens the daemon log for appending and keeps one previous generation.
    /// Emptying a log over the cap erased the record of why the previous
    /// daemon stopped, so it moves to `<log>.1` instead. The name is
    /// predictable in sticky /tmp: `O_NOFOLLOW` refuses a symlink at the log
    /// path, and `rename` replaces a symlink at `<log>.1` without following
    /// it. A failed rename keeps appending to the old file rather than
    /// truncating it.
    static func openDaemonLog(path: String, maxBytes: Int64) -> DaemonLogOpen {
        let fd = open(path, daemonLogFlags, 0o644)
        guard fd >= 0 else { return .openFailed(errno: errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > maxBytes else { return .appended(fd: fd) }
        return rotateDaemonLog(openFD: fd, size: Int64(info.st_size), path: path)
    }

    /// `O_CLOEXEC` keeps a locked log descriptor out of unrelated children; the
    /// daemon still gets its log, because spawning dups it onto stdout.
    private static let daemonLogFlags = O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC

    /// Rotates the oversized log that `fd` opened. Apps sharing a log path can
    /// spawn at once: the lock makes the second wait, and when the path no
    /// longer names the file it opened, the first already rotated, so it
    /// appends to the new log instead of moving it over the generation.
    static func rotateDaemonLog(openFD fd: Int32, size: Int64, path: String) -> DaemonLogOpen {
        guard flock(fd, LOCK_EX) == 0 else { return .rotationFailed(fd: fd, errno: errno) }
        var opened = stat()
        var current = stat()
        let stillCurrent = fstat(fd, &opened) == 0
            && lstat(path, &current) == 0
            && opened.st_dev == current.st_dev
            && opened.st_ino == current.st_ino
        if stillCurrent, rename(path, path + ".1") != 0 {
            let renameErrno = errno
            // The caller hands this descriptor to the daemon, and a lock on it
            // would outlive this call for as long as the daemon runs.
            flock(fd, LOCK_UN)
            return .rotationFailed(fd: fd, errno: renameErrno)
        }
        let freshFD = open(path, daemonLogFlags, 0o644)
        let freshErrno = errno
        close(fd)
        guard freshFD >= 0 else { return .openFailed(errno: freshErrno) }
        return stillCurrent ? .rotated(fd: freshFD, bytes: size) : .appended(fd: freshFD)
    }

    static func watchdogShouldRespawn(
        consecutiveFailures: Int,
        runIntended: Bool,
        nowNanos: UInt64,
        lastRespawnNanos: UInt64?
    ) -> Bool {
        guard runIntended, consecutiveFailures >= watchdogFailureThreshold else { return false }
        guard let lastRespawnNanos else { return true }
        return nowNanos &- lastRespawnNanos >= watchdogRespawnIntervalNanos
    }

    /// This build's marketing version, or nil when the bundle has none.
    static var appMarketingVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    /// Spawn the term-meshd daemon process if not already running.
    func startDaemon() {
        startDaemon(assertIntent: true)
    }

    /// `assertIntent: false` is the watchdog's entry. Its decision to start
    /// was made earlier, off the control queue — by the time this block runs,
    /// the user may have pressed Stop in Settings. Re-check the intent HERE,
    /// on the control queue, and never rewrite it: an unconditional
    /// `daemonRunIntended = true` in this position is exactly how a queued
    /// watchdog start would resurrect a daemon the user just stopped.
    private func startDaemon(assertIntent: Bool) {
        if assertIntent { replacingLock.withLock { startsDeciding += 1 } }
        queue.async { [weak self] in
            guard let self else { return }
            // Behind the replacement this start may ask for, on its queue.
            defer {
                if assertIntent {
                    self.replaceQueue.async { self.replacingLock.withLock { self.startsDeciding -= 1 } }
                }
            }
            if assertIntent {
                self.daemonRunIntended = true
            } else if !self.daemonRunIntended {
                Logger.daemon.info("watchdog start dropped — the daemon was deliberately stopped")
                return
            }

            // Already running (tracked process)?
            if let proc = self.daemonProcess, proc.isRunning { return }
            // A daemon becoming the bundled binary in place is running; a
            // missed ping in the moment it execs is nobody's reason to spawn.
            // A start after a stop still runs: that daemon is gone on purpose.
            if self.replacingLock.withLock({ self.replacement.blocksSpawn }) {
                Logger.daemon.info("start skipped — the daemon is being replaced in place")
                return
            }

            // Daemon from a previous app launch?
            if self.ping() {
                // `daemon.status` rather than `ping`, which answers only
                // `pong`. A daemon too old to carry a field, or one that does
                // not answer, reports it missing — never a mismatch.
                let status = Self.daemonStatusSnapshot(
                    from: self.rpcCall(method: "daemon.status", params: [:]) as? [String: Any]
                )
                let runningVersion = status.version
                let requiresUpgrade = Self.daemonRequiresUpgrade(
                    runningVersion: runningVersion,
                    appVersion: Self.appMarketingVersion
                )
                // The replacement must be proven launchable BEFORE the
                // working daemon is destroyed. A bare Xcode build or an
                // incomplete bundle carries no term-meshd; destroy-then-
                // verify traded a live daemon — and every peer session it
                // owned — for a "binary not found, skipping launch".
                let replacementReady = requiresUpgrade
                    && self.daemonBinaryPath().map {
                        FileManager.default.isExecutableFile(atPath: $0)
                    } == true
                if requiresUpgrade && !replacementReady {
                    Logger.daemon.error(
                        "daemon \(runningVersion ?? "unknown", privacy: .public) is older than this app, but no replacement binary is launchable — keeping the running daemon"
                    )
                    RemoteWorkLog.warningOffMain(
                        "This machine's daemon (\(runningVersion ?? "unknown")) is older than the app, but this build bundles no replacement — keeping the running daemon"
                    )
                }
                var upgradeDecision = Self.automaticUpgradeDecision(
                    requiresUpgrade: requiresUpgrade,
                    replacementReady: replacementReady,
                    canReplaceInPlace: Self.supportsInPlaceReplacement(status),
                    owner: status.owner,
                    selfPID: ProcessInfo.processInfo.processIdentifier,
                    isProcessAlive: Self.processIsAlive,
                    liveProjectSurfaces: status.liveProjectSurfaces,
                    countShells: {
                        Self.shellsAStopEnds(from: self.rpcCall(method: "peer.surface_memory", params: [:]))
                    }
                )
                // Another app can claim an ownerless daemon after the status read.
                // The daemon grants a claim under its owner lock, so claiming before
                // the stop leaves no window for that.
                if upgradeDecision == .replace,
                   case .ownedBy(let ownerPID) = Self.replacementClaim(
                       errorMessage: self.claimDaemonForReplacement()
                   ) {
                    upgradeDecision = .preserveLiveOwner(ownerPID)
                }
                // A daemon that can become the bundled binary in place keeps
                // its shells and still updates; claimed first for the same
                // reason as a stop. The replacement itself runs after the
                // adopt, off this queue.
                var replaceInPlaceAfterAdopt = false
                if upgradeDecision == .replaceInPlace {
                    switch Self.replacementClaim(errorMessage: self.claimDaemonForReplacement()) {
                    case .ownedBy(let ownerPID):
                        upgradeDecision = .preserveLiveOwner(ownerPID)
                    case .proceed:
                        replaceInPlaceAfterAdopt = true
                    }
                }
                if case .preserveLiveOwner(let ownerPID) = upgradeDecision {
                    let owner = NSRunningApplication(processIdentifier: ownerPID)?.bundleIdentifier
                        ?? "a process that is not an app"
                    Logger.daemon.warning(
                        "not replacing daemon \(runningVersion ?? "unknown", privacy: .public) with \(Self.appMarketingVersion ?? "unknown", privacy: .public): live pid \(ownerPID, privacy: .public) (\(owner, privacy: .public)) owns it"
                    )
                    RemoteWorkLog.warningOffMain(
                        "This machine's daemon \(runningVersion ?? "unknown") belongs to pid \(ownerPID) (\(owner)); keeping it instead of updating to \(Self.appMarketingVersion ?? "unknown") until that process exits"
                    )
                    return
                }
                if upgradeDecision == .replace {
                    Logger.daemon.warning(
                        "replacing daemon version \(runningVersion ?? "unknown", privacy: .public) with bundled version \(Self.appMarketingVersion ?? "unknown", privacy: .public); live peer sessions will end"
                    )
                    RemoteWorkLog.warningOffMain(
                        "Updating this machine's daemon from \(runningVersion ?? "unknown") to \(Self.appMarketingVersion ?? "unknown"); live project sessions will end"
                    )
                    self.stopDaemon(force: true)
                    // stopDaemon withdraws run intent. This is a replacement,
                    // not a user stop, so keep the watchdog and spawn path live.
                    self.daemonRunIntended = true
                    Thread.sleep(forTimeInterval: 0.3)
                } else {
                    let deferredShellCount: Int?
                    if replaceInPlaceAfterAdopt {
                        deferredShellCount = nil
                    } else if case .preserveLiveSurfaces(let count) = upgradeDecision {
                        deferredShellCount = count
                        Logger.daemon.warning(
                            "deferring daemon upgrade; \(count, privacy: .public) live peer surface(s) are still running"
                        )
                    } else if upgradeDecision == .preserveUnreportedOwner {
                        deferredShellCount = nil
                        Logger.daemon.warning(
                            "deferring daemon upgrade because the daemon does not report its owner"
                        )
                    } else {
                        deferredShellCount = nil
                        if requiresUpgrade && replacementReady {
                            Logger.daemon.warning(
                                "deferring daemon upgrade because the daemon did not say which shells it runs"
                            )
                        }
                    }
                    // Adopt rather than restart when versions match, when
                    // the version is unknown, or when a stale daemon has
                    // no launchable replacement — neither uncertainty nor
                    // an impossible upgrade is a reason to destroy live
                    // peer sessions.
                    Logger.daemon.info(
                        "adopting the running daemon; settings changed since it started are not applied"
                    )
                    if runningVersion == nil {
                        Logger.daemon.error(
                            "adopted a daemon that did not answer the version probe — it may be shutting down"
                        )
                        RemoteWorkLog.infoOffMain(
                            "Adopted this machine's daemon without a version answer; if its sessions vanish shortly, it was already shutting down"
                        )
                    }
                    guard self.claimDaemonOwner() else {
                        Logger.daemon.error(
                            "could not adopt daemon: durable peer readiness or runtime ownership claim failed"
                        )
                        let shellSuffix = deferredShellCount.map {
                            "; restarting will end its \($0) running shell(s)"
                        } ?? ""
                        RemoteWorkLog.warningOffMain(
                            "This machine's running daemon cannot own Projects because its durable peer listener is unavailable; restart the daemon\(shellSuffix)"
                        )
                        return
                    }
                    if let count = deferredShellCount {
                        RemoteWorkLog.warningOffMain(
                            "This machine's daemon \(runningVersion ?? "unknown") runs \(count) shell(s) an update would end; keeping it until the app starts with none running"
                        )
                        let state = InPlaceUpdateState.deferredUntilShellsEnd(
                            runningVersion: runningVersion, liveSurfaces: count
                        )
                        DispatchQueue.main.async { self.inPlaceUpdate = state }
                    }
                    if replaceInPlaceAfterAdopt {
                        self.inPlaceUpdater.start(before: status)
                    } else if deferredShellCount == nil {
                        self.settleInPlaceUpdate(daemonIsCurrent: !requiresUpgrade)
                    }
                    self.warnIfAdoptedMobileListenerDiffersFromSettings()
                    self.logUnavailableFeatures(of: status)
                    if let pid = self.getDaemonPeerPid() {
                        DispatchQueue.main.async {
                            TerminalController.shared.trustedDaemonPid = pid
                        }
                    }
                    return
                }
            }

            // The daemon probes and removes only a stale pathname whose inode
            // it observed. The app must not unlink here: a slow ping can be a
            // live daemon, and replacing its pathname creates split-brain.

            // Find the daemon binary next to the app bundle, or in the daemon build dir
            let binaryPath = self.daemonBinaryPath()
            guard let binaryPath, FileManager.default.fileExists(atPath: binaryPath) else {
                Logger.daemon.error("daemon binary not found, skipping launch — set TERMMESH_DAEMON_BINARY_PATH for a build without a bundled daemon")
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: binaryPath)
            var env = Self.daemonEnvironment(
                processEnvironment: ProcessInfo.processInfo.environment,
                ownerPID: ProcessInfo.processInfo.processIdentifier,
                peerSocketPath: self.daemonPeerSocketPath
            )

            // Ensure Resources/bin is in PATH for daemon and all its child processes.
            // When launched from Finder/Spotlight, macOS provides a minimal PATH that
            // doesn't include the app's Resources/bin (where tm-agent, term-meshd live).
            // Pane mode handles this in TeamOrchestrator.swift, but the daemon needs it
            // for headless agent spawning.
            if let resourcePath = Bundle.main.resourcePath {
                let resourceBin = "\(resourcePath)/bin"
                let currentPath = env["PATH"] ?? ""
                if !currentPath.contains(resourceBin) {
                    env["PATH"] = "\(resourceBin):\(currentPath)"
                }
            }

            // Where the sync layer keeps THIS daemon's own secrets: its QUIC
            // TLS keypair and the project DEK. Nothing to do with reaching a
            // peer — that is ssh's job — only with keeping a stable identity
            // across restarts.
            //
            // The macOS Keychain backend needs a code-signing entitlement this
            // app does not carry, so asking for it fails provisioning outright
            // (`SYNC_BOOTSTRAP_KEYCHAIN`). Pointing at a directory selects the
            // file backend instead. Revisit when the app is signed with a
            // keychain entitlement.
            if env["TERMMESH_SYNC_KEYCHAIN_DIR"] == nil,
               let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let dir = support.appendingPathComponent("term-mesh/sync-keychain", isDirectory: true)
                try? FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                env["TERMMESH_SYNC_KEYCHAIN_DIR"] = dir.path
            }

            // Dashboard settings
            // Tagged apps (parallel dev builds) disable HTTP to avoid port conflicts.
            let isTaggedBuild = termMeshEnv("TAG") != nil
            if !self.isDashboardEnabled || isTaggedBuild {
                env["TERM_MESH_HTTP_DISABLED"] = "1"
            } else {
                let host = self.isLocalhostOnly ? "127.0.0.1" : "0.0.0.0"
                env["TERM_MESH_HTTP_ADDR"] = "\(host):\(self.dashboardPort)"
            }

            // An unattended E2E launch must not open the login Keychain.
            // Keep any test password already supplied in the environment.
            let isE2ELaunch = env["TERMMESH_UI_TEST_MODE"] == "1"
                || env["TERMMESH_E2E_STATE_DIR"]?.isEmpty == false
            if !isE2ELaunch {
                let dashPwd = self.dashboardPassword
                if !dashPwd.isEmpty {
                    env["TERM_MESH_HTTP_PASSWORD"] = dashPwd
                }
            }

            // Mobile remote-control listener (opt-in, loopback only).
            if let mobileEnv = self.mobileListenerEnvironment(
                processEnv: ProcessInfo.processInfo.environment,
                isTaggedBuild: isTaggedBuild
            ) {
                env.merge(mobileEnv) { _, new in new }
            }

            process.environment = env

            // Log daemon stdout/stderr — isolated per tag
            let tag = termMeshEnv("TAG") ?? ""
            let logPath = tag.isEmpty ? "/tmp/term-meshd.log" : "/tmp/term-meshd-\(tag).log"
            // Append, never truncate: every launch used to REPLACE this file
            // (`createFile`), destroying exactly the evidence a "why was the
            // daemon down" investigation needs. Past the cap the log moves to
            // one previous generation; see `openDaemonLog` for the /tmp rules.
            let logHandle: FileHandle?
            switch Self.openDaemonLog(path: logPath, maxBytes: Self.daemonLogMaxBytes) {
            case .appended(let fd):
                logHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            case .rotated(let fd, let bytes):
                logHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                RemoteWorkLog.infoOffMain(
                    "Daemon log rotate: kept \(bytes) bytes of the previous daemon's log at \(logPath).1"
                )
            case .rotationFailed(let fd, let code):
                logHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                Logger.daemon.error(
                    "could not rotate daemon log \(logPath, privacy: .public) (errno \(code, privacy: .public)); appending to it without truncating"
                )
                RemoteWorkLog.warningOffMain(
                    "Daemon log rotate failed for \(logPath) (errno \(code)); appending to it without truncating"
                )
            case .openFailed(let code):
                Logger.daemon.error(
                    "could not open daemon log at \(logPath, privacy: .public) (errno \(code, privacy: .public)) — daemon output goes to /dev/null"
                )
                logHandle = nil
            }
            process.standardOutput = logHandle ?? FileHandle.nullDevice
            process.standardError = logHandle ?? FileHandle.nullDevice
            process.terminationHandler = { finished in
                let summary = Self.daemonExitSummary(
                    status: finished.terminationStatus,
                    reason: finished.terminationReason
                )
                Logger.daemon.error(
                    "daemon exited (pid: \(finished.processIdentifier, privacy: .public)): \(summary, privacy: .public)"
                )
            }

            do {
                try process.run()
                // Close our copy of the log fd — Process dup'd it internally
                try? logHandle?.close()
                self.daemonProcess = process
                self.ownsDaemonRuntime = true
                self.settleInPlaceUpdate(daemonIsCurrent: true)
                let daemonPid = process.processIdentifier
                Logger.daemon.info("daemon started (pid: \(daemonPid, privacy: .public), binary: \(binaryPath, privacy: .public))")
                DispatchQueue.main.async {
                    TerminalController.shared.trustedDaemonPid = daemonPid
                }
            } catch {
                // The fd was never handed to a child; close it here or a
                // failing spawn (repeated by the watchdog) leaks one per try.
                try? logHandle?.close()
                Logger.daemon.error("failed to start daemon: \(error, privacy: .public)")
            }
        }
    }

    /// Explicit Stop is destructive. Orderly app quit uses
    /// `releaseDaemonOwnerForQuit` instead.
    func stopDaemon() {
        stopDaemon(force: true)
    }

    /// Release this app's runtime claim. The daemon decides atomically whether
    /// live attachable surfaces require it to remain running.
    func releaseDaemonOwnerForQuit() {
        guard ownsDaemonRuntime else {
            daemonProcess = nil
            return
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        if rpcCall(method: "daemon.owner.release", params: ["pid": pid], timeout: 2) != nil {
            ownsDaemonRuntime = false
            daemonProcess = nil
            Logger.daemon.info("released daemon runtime ownership")
        } else {
            Logger.daemon.error("failed to release daemon runtime ownership")
        }
    }

    @discardableResult
    /// Claims the running daemon before replacing it; returns the daemon's
    /// refusal, or nil when the claim was granted.
    private func claimDaemonForReplacement() -> String? {
        let pid = ProcessInfo.processInfo.processIdentifier
        switch rpcCallResult(method: "daemon.owner.claim", params: ["pid": pid], timeout: 2) {
        case .success:
            return nil
        case .failure(let error):
            return error.description
        }
    }

    private static func logInPlaceReplacement(
        _ outcome: InPlaceReplacementOutcome, before: DaemonStatusSnapshot
    ) {
        let from = before.version ?? "unknown"
        let to = appMarketingVersion ?? "unknown"
        switch outcome {
        case .replaced:
            // An older daemon's own count leaves out splits and workspace seeds.
            let kept = before.liveSurfaces.map(String.init) ?? "its"
            Logger.daemon.info(
                "replaced daemon \(from, privacy: .public) with \(to, privacy: .public) in place; \(kept, privacy: .public) live surface(s) kept"
            )
            RemoteWorkLog.infoOffMain(
                "Updated this machine's daemon from \(from) to \(to) and kept \(kept) running shell(s)"
            )
        case .refused(let reason):
            Logger.daemon.warning("daemon refused an in-place replacement: \(reason, privacy: .public)")
            RemoteWorkLog.warningOffMain(
                "This machine's daemon \(from) could not be updated in place yet: \(reason)"
            )
        case .notReplaced:
            Logger.daemon.error("in-place daemon replacement did not happen; keeping the running daemon")
        }
    }

    /// Have the running daemon become `binaryPath` in place (`daemon.replace`)
    /// and read back whether it did. The daemon checks the new binary against
    /// its handoff first and may take up to two minutes to answer a refusal;
    /// a replacement closes the connection, and the new image answers
    /// `daemon.status` within seconds.
    private func replaceDaemonInPlace(
        before: DaemonStatusSnapshot,
        binaryPath: String
    ) -> InPlaceReplacementOutcome {
        replacingLock.withLock { replacement.begin() }
        defer { replacingLock.withLock { replacement.end() } }
        return Self.pollInPlaceReplacement(
            before: before, appVersion: Self.appMarketingVersion,
            replace: { rpcCallResult(method: "daemon.replace", params: ["binary": binaryPath], timeout: 125) },
            status: { rpcCallResult(method: "daemon.status", params: [:], timeout: 2) },
            now: Date.init,
            pause: { Thread.sleep(forTimeInterval: 0.1) }
        )
    }

    static func pollInPlaceReplacement(
        before: DaemonStatusSnapshot,
        appVersion: String?,
        replace: () -> Result<Any, WorktreeCreateError>,
        status: () -> Result<Any, WorktreeCreateError>,
        now: () -> Date,
        pause: () -> Void
    ) -> InPlaceReplacementOutcome {
        var refusal: String?
        if case .failure(let error) = replace() {
            refusal = error.description
        }
        var after: DaemonStatusSnapshot?
        let deadline = now().addingTimeInterval(30)
        while after == nil, now() < deadline {
            if case .success(let response) = status(),
               let response = response as? [String: Any] {
                after = Self.daemonStatusSnapshot(from: response)
            } else {
                pause()
            }
        }
        return Self.inPlaceReplacementOutcome(
            before: before, after: after, refusal: refusal, appVersion: appVersion
        )
    }

    private func claimDaemonOwner() -> Bool {
        let pid = ProcessInfo.processInfo.processIdentifier
        guard let response = rpcCall(
            method: "daemon.owner.claim", params: ["pid": pid], timeout: 2
        ) as? [String: Any], response["peer_ready"] as? Bool == true else {
            return false
        }
        let listening = Self.isListening(atUnixSocketPath: daemonPeerSocketPath)
        if listening { ownsDaemonRuntime = true }
        return listening
    }

    /// Start or adopt the daemon, then prove that its durable peer listener is
    /// reachable. An adopted daemon without that listener fails visibly and is
    /// never reported as ready.
    func ensureDurablePeerReadiness() async -> Bool {
        startDaemon()
        return await withCheckedContinuation { continuation in
            telemetryQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: false)
                    return
                }
                for _ in 0..<20 {
                    if self.ping(), self.claimDaemonOwner() {
                        continuation.resume(returning: true)
                        return
                    }
                    // A prior GUI can release an idle daemon just before this
                    // app claims it. Once that daemon commits shutdown, claim
                    // is correctly refused; re-run the normal start/adopt
                    // path so the next iteration can spawn its replacement.
                    self.startDaemon()
                    Thread.sleep(forTimeInterval: 0.25)
                }
                continuation.resume(returning: false)
            }
        }
    }

    /// Stop the daemon bound to this app variant's exact socket. `force` is
    /// reserved for explicit restart/upgrade paths where continuing to run an
    /// old daemon is worse than ending the sessions it owns.
    private func stopDaemon(force: Bool) {
        if !force {
            releaseDaemonOwnerForQuit()
            return
        }
        // Only a stop that actually proceeds withdraws the intent — the
        // subscribe watchdog must not resurrect a daemon the user stopped,
        // and must keep resurrecting one the outlive policy declined to stop.
        daemonRunIntended = false
        ownsDaemonRuntime = false
        replacingLock.withLock { replacement.daemonStopped() }

        // Case 1: We spawned the daemon — terminate directly
        if let proc = daemonProcess, proc.isRunning {
            let pid = proc.processIdentifier
            proc.terminate()
            daemonProcess = nil
            Logger.daemon.info("daemon stopped (tracked process)")
            Self.ensureTerminated(pid: pid)
        }

        // Case 2: Kill daemon listening on our socket (isolated — won't affect other instances).
        // Use lsof to find the PID bound to our specific socket path.
        let path = socketPath
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-t", path]
        let pipe = Pipe()
        lsof.standardOutput = pipe
        lsof.standardError = FileHandle.nullDevice
        let lsofDone = DispatchSemaphore(value: 0)
        lsof.terminationHandler = { _ in lsofDone.signal() }
        try? lsof.run()
        let lsofTimedOut = lsofDone.wait(timeout: .now() + 2.0) == .timedOut
        if lsofTimedOut { lsof.terminate() }
        // On timeout skip reading to avoid blocking on a stale pipe.
        let pidData = lsofTimedOut ? Data() : pipe.fileHandleForReading.readDataToEndOfFile()
        if let pidStr = String(data: pidData, encoding: .utf8) {
            for line in pidStr.split(separator: "\n") {
                if let pid = Int32(line.trimmingCharacters(in: .whitespaces)) {
                    kill(pid, SIGTERM)
                    Logger.daemon.info("daemon killed (pid: \(pid, privacy: .public), socket: \(path, privacy: .public))")
                    Self.ensureTerminated(pid: pid)
                }
            }
        }

        // The daemon removes only the pathname inode it bound. Never unlink
        // from the app after a timeout: ownership may already have changed.
    }

    /// Poll `pid` after a SIGTERM and escalate to SIGKILL if it hasn't exited
    /// within ~1.5s. Guards against a daemon that ignores/hangs on SIGTERM
    /// (e.g. a runtime shutdown stuck on a non-terminating background task).
    /// Called from applicationWillTerminate, so the normal case — the process
    /// already gone — must return immediately without sleeping.
    private static func ensureTerminated(pid: Int32) {
        let pollIntervalUsec: useconds_t = 100_000  // 100ms
        let maxPolls = 15  // 15 * 100ms = 1.5s
        for _ in 0..<maxPolls {
            if kill(pid, 0) != 0 && errno == ESRCH { return }  // already gone
            usleep(pollIntervalUsec)
        }
        if kill(pid, 0) == 0 || errno != ESRCH {
            kill(pid, SIGKILL)
            Logger.daemon.warning("daemon did not exit after SIGTERM, sent SIGKILL (pid: \(pid, privacy: .public))")
        }
    }

    // MARK: - Restart

    /// Stop and re-start the daemon process.
    func restartDaemon(completion: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            // Stop synchronously (fast — pkill + socket cleanup)
            // Use async + DispatchGroup to avoid deadlock when main is waiting on this queue
            let stopGroup = DispatchGroup()
            stopGroup.enter()
            DispatchQueue.main.async { [weak self] in
                self?.stopDaemon(force: true)
                stopGroup.leave()
            }
            stopGroup.wait()
            // The update this restart applies no longer waits.
            DispatchQueue.main.async { self.inPlaceUpdate = .idle }
            // Brief pause so the socket file is fully released
            Thread.sleep(forTimeInterval: 0.3)
            self.startDaemon()
            // startDaemon enqueues the spawn behind this block on the serial
            // `queue`, so waiting here only watched an empty socket and called
            // `completion` before the new daemon existed. Wait off the queue.
            self.telemetryQueue.async { [weak self] in
                for _ in 0..<20 {
                    if self?.ping() == true { break }
                    Thread.sleep(forTimeInterval: 0.25)
                }
                DispatchQueue.main.async { completion() }
            }
        }
    }

    // MARK: - Daemon Status

    struct DaemonStatus {
        let connected: Bool
        let pid: Int?
        let uptimeSecs: Int?
        let binaryPath: String?
        let binaryExists: Bool
        let socketPath: String
        let socketExists: Bool
        let logPath: String
        let logExists: Bool
        let appVariant: String       // "Release", "Debug", "Staging", "Nightly", "Debug (tag)"
        let bundleIdentifier: String
        let subsystems: [SubsystemStatus]
        /// `daemon.status`'s `version`; nil when the daemon did not answer.
        var version: String? = nil
        /// The daemon's own peer socket, set only when the daemon answered.
        var peerSocketPath: String? = nil
        /// A real `connect` to `peerSocketPath`. Only the Diagnostics window
        /// fills it, so other status readers never open a peer session.
        var peerSocketListening: Bool? = nil
        /// `daemon.status`'s `live_project_surfaces`: the shells and agents
        /// the daemon runs that a restart ends. Nil when it did not say.
        var liveSurfaces: Int? = nil
        /// What this daemon leaves off because it predates it; empty when
        /// it did not answer.
        var unavailableFeatures: [DaemonCompatibility.Feature] = []
    }

    /// Whether to ask before a restart, which ends every shell and agent
    /// the daemon runs. A daemon that answered without a count may still
    /// run some, so it is asked about too; one that is not running ends
    /// nothing.
    static func restartNeedsConfirmation(_ status: DaemonStatus) -> Bool {
        status.connected && (status.liveSurfaces ?? 1) > 0
    }

    struct SubsystemStatus: Identifiable {
        let id: String   // key name
        let name: String  // display name
        let status: String  // "running", "disabled", "starting", etc.
        let detail: String?
    }

    /// Query the daemon for its full status.
    func daemonStatus() -> DaemonStatus {
        let fm = FileManager.default
        let binPath = daemonBinaryPath()
        let sockPath = socketPath
        let logPath = "/tmp/term-meshd.log"
        let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
        let variant = Self.resolveAppVariant()

        let base = { (connected: Bool, pid: Int?, uptime: Int?, subs: [SubsystemStatus]) in
            DaemonStatus(
                connected: connected, pid: pid, uptimeSecs: uptime,
                binaryPath: binPath, binaryExists: binPath != nil && fm.fileExists(atPath: binPath!),
                socketPath: sockPath, socketExists: fm.fileExists(atPath: sockPath),
                logPath: logPath, logExists: fm.fileExists(atPath: logPath),
                appVariant: variant, bundleIdentifier: bundleId,
                subsystems: subs
            )
        }

        guard let response = rpcCall(method: "daemon.status", params: [:]) as? [String: Any] else {
            return base(false, nil, nil, [])
        }

        let pid = (response["pid"] as? NSNumber)?.intValue
        let uptime = (response["uptime_secs"] as? NSNumber)?.intValue
        var subs: [SubsystemStatus] = []

        if let subsystems = response["subsystems"] as? [String: Any] {
            let order = [
                ("socket", "Unix Socket"),
                ("http", "HTTP Dashboard"),
                ("monitor", "Resource Monitor"),
                ("watcher", "File Watcher"),
                ("agents", "Agent Manager"),
            ]
            for (key, displayName) in order {
                guard let info = subsystems[key] as? [String: Any] else { continue }
                let status = info["status"] as? String ?? "unknown"
                var detail: String?
                if let addr = info["addr"] as? String { detail = addr }
                if let count = info["tracked_pids"] as? Int { detail = "\(count) tracked PIDs" }
                if let count = info["watched_paths"] as? Int { detail = "\(count) watched paths" }
                if let count = info["active_sessions"] as? Int { detail = "\(count) active sessions" }
                subs.append(SubsystemStatus(id: key, name: displayName, status: status, detail: detail))
            }
        }

        var status = base(true, pid, uptime, subs)
        let snapshot = Self.daemonStatusSnapshot(from: response)
        status.version = snapshot.version
        // Nil from a daemon that predates the field: its own count misses
        // splits and workspace seeds, so a restart asks without a number.
        status.liveSurfaces = snapshot.liveSurfaces
        status.unavailableFeatures = DaemonCompatibility.unavailable(status: snapshot)
        status.peerSocketPath = daemonPeerSocketPath
        return status
    }

    /// Determine the current app variant from bundle identifier and build config.
    static func resolveAppVariant() -> String {
        let bundleId = Bundle.main.bundleIdentifier ?? ""
        if bundleId == "com.termmesh.app.nightly" { return "Nightly" }
        if SocketControlSettings.isStagingBundleIdentifier(bundleId) { return "Staging" }
        if SocketControlSettings.isDebugLikeBundleIdentifier(bundleId) {
            // Tagged debug builds have bundle IDs like com.termmesh.app.debug.doctor-test
            let suffix = bundleId.replacingOccurrences(of: "com.termmesh.app.debug", with: "")
            if suffix.hasPrefix("."), suffix.count > 1 {
                return "Debug (\(String(suffix.dropFirst())))"
            }
            return "Debug"
        }
        #if DEBUG
        return "Debug"
        #else
        return "Release"
        #endif
    }

    // MARK: - RPC Calls

    /// Create a worktree sandbox for the given repo path.
    /// Returns the worktree path on success, nil on failure.
    func createWorktree(repoPath: String, branch: String? = nil, baseBranch: String? = nil) -> WorktreeInfo? {
        var params: [String: Any] = ["repo_path": repoPath, "base_dir": worktreeBaseDir]
        if let branch { params["branch"] = branch }
        if let baseBranch { params["base_ref"] = baseBranch }
        guard let response = rpcCall(method: "worktree.create", params: params) else { return nil }
        return parseWorktreeInfo(response)
    }

    /// Create a worktree with detailed error reporting.
    func createWorktreeWithError(repoPath: String, branch: String? = nil, baseBranch: String? = nil) -> Result<WorktreeInfo, WorktreeCreateError> {
        // Check if CWD is inside a git repo (walk up to find .git)
        guard let gitRoot = findGitRoot(from: repoPath) else {
            return .failure(.notGitRepo)
        }

        // Check daemon connectivity
        guard ping() else {
            return .failure(.daemonNotConnected)
        }

        var params: [String: Any] = ["repo_path": gitRoot, "base_dir": worktreeBaseDir]
        if let branch { params["branch"] = branch }
        if let baseBranch { params["base_ref"] = baseBranch }
        switch rpcCallResult(method: "worktree.create", params: params) {
        case .success(let response):
            guard let info = parseWorktreeInfo(response) else {
                return .failure(.rpcError("Worktree creation returned an invalid response"))
            }
            return .success(info)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// List local branches for a repo.
    func listBranches(repoPath: String) -> [String] {
        let params: [String: Any] = ["repo_path": repoPath]
        guard let response = rpcCall(method: "worktree.list_branches", params: params),
              let array = response as? [String] else { return [] }
        return array
    }

    /// Walk up from `path` to find the nearest directory containing `.git`.
    func findGitRoot(from path: String) -> String? {
        var current = path
        guard !current.isEmpty, current.hasPrefix("/") else { return nil }
        let fm = FileManager.default
        while current != "/" && !current.isEmpty {
            let gitDir = (current as NSString).appendingPathComponent(".git")
            if fm.fileExists(atPath: gitDir) {
                return current
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { return nil }  // safety: no progress
            current = parent
        }
        return nil
    }

    /// Remove a worktree by name. Refuses if dirty unless `force` is true.
    func removeWorktree(repoPath: String, name: String, force: Bool = false) -> Bool {
        let params: [String: Any] = ["repo_path": repoPath, "name": name, "force": force]
        return rpcCall(method: "worktree.remove", params: params) != nil
    }

    /// Remove one untouched worktree created during a failed provisioning
    /// transaction and delete its just-created branch so the durable instance
    /// identity can be retried. The daemon still refuses dirty worktrees.
    func rollbackCreatedWorktree(repoPath: String, name: String) -> Bool {
        let params: [String: Any] = [
            "repo_path": repoPath,
            "name": name,
            "force": false,
            "delete_branch": true,
        ]
        return rpcCall(method: "worktree.remove", params: params) != nil
    }

    /// Remove a worktree only if it has no uncommitted changes.
    /// Returns a tuple: (success, errorMessage).
    func safeRemoveWorktree(repoPath: String, name: String) -> (Bool, String?) {
        let params: [String: Any] = ["repo_path": repoPath, "name": name]
        if rpcCall(method: "worktree.safe_remove", params: params) != nil {
            return (true, nil)
        }
        // On failure, check status to provide a meaningful message
        let st = worktreeStatus(repoPath: repoPath, name: name)
        if st.dirty {
            return (false, "Worktree has uncommitted changes.")
        }
        return (false, "Failed to remove worktree.")
    }

    /// Check worktree status (dirty / unpushed).
    struct WorktreeStatusResult {
        let dirty: Bool
        let unpushed: Bool
    }

    func worktreeStatus(repoPath: String, name: String) -> WorktreeStatusResult {
        let params: [String: Any] = ["repo_path": repoPath, "name": name]
        guard let response = rpcCall(method: "worktree.status", params: params),
              let dict = response as? [String: Any] else {
            return WorktreeStatusResult(dirty: false, unpushed: false)
        }
        return WorktreeStatusResult(
            dirty: dict["dirty"] as? Bool ?? false,
            unpushed: dict["unpushed"] as? Bool ?? false
        )
    }

    /// List all term-mesh worktrees for a repo.
    func listWorktrees(repoPath: String) -> [WorktreeInfo] {
        let params: [String: Any] = ["repo_path": repoPath]
        guard let response = rpcCall(method: "worktree.list", params: params),
              let array = response as? [[String: Any]] else { return [] }
        return array.compactMap { parseWorktreeInfo($0) }
    }

    // MARK: - Monitor (F-03/F-04)

    /// Track a process by PID for resource monitoring.
    /// Ask the daemon to watch `pid`. Returns whether it is watched.
    ///
    /// The daemon declines a pid it cannot read an identity for, so the
    /// caller must not record the request as satisfied on its own.
    func trackPID(_ pid: Int32) -> Bool {
        // `rpcCall` already hands back the `result` payload, the way
        // `stopProcess` below reads it. Unwrapping a second time returns nil
        // for every answer, which reads as "declined" for pids the daemon
        // actually tracked.
        guard let response = rpcCall(method: "monitor.track", params: ["pid": pid]) as? [String: Any] else {
            return false
        }
        // An older daemon answers without the field; it always tracked.
        return response["tracked"] as? Bool ?? true
    }

    /// Untrack a process.
    func untrackPID(_ pid: Int32) {
        let _ = rpcCall(method: "monitor.untrack", params: ["pid": pid])
    }

    // MARK: - Budget Guard (F-03/F-04)

    /// Send SIGSTOP to a process via the daemon.
    func stopProcess(pid: Int32) -> Bool {
        guard let response = rpcCall(method: "process.stop", params: ["pid": pid]) as? [String: Any] else { return false }
        return response["stopped"] as? Bool ?? false
    }

    /// Send SIGCONT to resume a stopped process via the daemon.
    func resumeProcess(pid: Int32) -> Bool {
        guard let response = rpcCall(method: "process.resume", params: ["pid": pid]) as? [String: Any] else { return false }
        return response["resumed"] as? Bool ?? false
    }

    /// Enable/disable auto-stop when budget thresholds are exceeded.
    func setAutoStop(enabled: Bool) {
        let _ = rpcCall(method: "budget.auto_stop", params: ["enabled": enabled])
    }

    // MARK: - Usage Tracking (JSONL-based API cost)

    /// Get API usage snapshot (parsed from Claude Code JSONL logs).
    func usageSnapshot() -> [String: Any]? {
        guard let response = rpcCall(method: "usage.snapshot", params: [:]) as? [String: Any] else { return nil }
        return response
    }

    /// Trigger an immediate usage scan.
    func usageScan() {
        let _ = rpcCall(method: "usage.scan", params: [:])
    }

    /// `TERMMESH_PANEL_ID` → `claude` / `codex` for each pane running one of
    /// those CLIs. Nil when the daemon did not answer; polled every few
    /// seconds, so a failure is not logged.
    func paneAgents() -> [String: String]? {
        guard case .success(let result) = rpcCallResult(method: "pane.agents", params: [:], timeout: 2),
              let panes = (result as? [String: Any])?["panes"] as? [String: String]
        else { return nil }
        return panes
    }

    /// The resource monitor's latest system-wide sample, or nil when the
    /// daemon has not taken one yet (it answers `{}` until its first tick).
    ///
    /// The socket call is blocking, so it runs off the caller's thread.
    /// Callers suspend without pinning their actor — notably `PeerServer`,
    /// whose list/attach control plane must stay responsive while a telemetry
    /// sample is late or the daemon socket is unavailable.
    ///
    /// On `telemetryQueue`, NOT `queue`: this is polled every couple of
    /// seconds by the peer host stats loop, and `queue` is the serial lane that
    /// spawn/adopt/restart/stop run in. A read that can block until the receive
    /// timeout has no business ahead of those, and nothing here needs to be
    /// ordered against them.
    ///
    /// The timeout is deliberately short. A sample is worth having only while
    /// it is current — the next tick is seconds away, and the client treats a
    /// reading older than `staleAfter` as no reading at all — so waiting the
    /// default five seconds for one would produce a figure with no remaining
    /// value.
    func monitorSnapshot() async -> [String: Any]? {
        await withCheckedContinuation { continuation in
            telemetryQueue.async { [weak self] in
                guard let self,
                      let response = self.rpcCall(
                          method: "monitor.snapshot", params: [:], timeout: 2
                      ) as? [String: Any],
                      !response.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: response)
            }
        }
    }

    func mobileSurfaceTranscript(surfaceID: String, limit: Int) async -> String? {
        await withCheckedContinuation { continuation in
            telemetryQueue.async { [weak self] in
                guard let self else { return continuation.resume(returning: nil) }
                continuation.resume(returning: self.rpcCallRaw(
                    method: "mobile.surface_transcript",
                    params: ["surface_id": surfaceID, "limit": min(max(limit, 1), 2_000)],
                    timeout: 10
                ))
            }
        }
    }

    // MARK: - Watcher (F-05)

    /// Normalize a file-watch target and reject paths whose recursive event
    /// volume would cover the whole machine or user account.
    static func safeWatchPath(
        _ path: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return nil }

        let normalized = URL(fileURLWithPath: trimmed)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        guard normalized.hasPrefix("/") else { return nil }

        let normalizedHome = URL(fileURLWithPath: homeDirectory)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        let dangerous = Set([
            "/", "/Users", "/tmp", "/private", "/private/tmp",
            "/var", "/private/var", normalizedHome,
        ])
        return dangerous.contains(normalized) ? nil : normalized
    }

    /// Start watching a directory for file events.
    func watchPath(_ path: String) {
        guard let safePath = Self.safeWatchPath(path) else {
            Logger.daemon.warning("refusing recursive watch of broad path: \(path, privacy: .public)")
            return
        }
        let _ = rpcCall(method: "watcher.watch", params: ["path": safePath])
    }

    /// Stop watching a directory.
    func unwatchPath(_ path: String) {
        let normalized = URL(fileURLWithPath: path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        let _ = rpcCall(method: "watcher.unwatch", params: ["path": normalized])
    }

    // MARK: - Sessions

    /// Sync terminal sessions with the daemon (for remote dashboard).
    func syncSessions(_ sessions: [[String: Any]]) {
        let _ = rpcCall(method: "session.sync", params: ["sessions": sessions])
    }

    /// Sync app-side team dashboard state with the daemon (for remote dashboard).
    func syncTeams(_ payload: [String: Any]) {
        let boundedPayload = TeamOrchestrator.budgetTeamSyncPayload(
            teams: payload["teams"] as? [[String: Any]] ?? [],
            tasks: payload["tasks"] as? [[String: Any]] ?? [],
            attention: payload["attention"] as? [[String: Any]] ?? [],
            instance: payload["instance"] as? [String: Any] ?? [:]
        )
        let _ = rpcCall(method: "team.sync", params: boundedPayload)
    }

    // MARK: - Agent Sessions (F-06)

    /// Spawn N agent sessions with worktree sandboxes.
    func spawnAgents(repoPath: String, count: Int = 1, name: String? = nil, command: String? = nil) -> [AgentSessionInfo] {
        var params: [String: Any] = ["repo_path": repoPath, "count": count, "worktree_base_dir": worktreeBaseDir]
        if let name { params["name"] = name }
        if let command { params["command"] = command }
        // Worktree creation takes ~2s per agent; allow generous timeout
        let timeoutSec = max(10, count * 5)
        guard let response = rpcCall(method: "agent.spawn", params: params, timeout: timeoutSec) as? [[String: Any]] else { return [] }
        return response.compactMap { parseAgentSessionInfo($0) }
    }

    /// List agent sessions (active only by default).
    func listAgents(includeTerminated: Bool = false) -> [AgentSessionInfo] {
        let params: [String: Any] = ["include_terminated": includeTerminated]
        guard let response = rpcCall(method: "agent.list", params: params) as? [[String: Any]] else { return [] }
        return response.compactMap { parseAgentSessionInfo($0) }
    }

    /// Get a single agent session by ID.
    func getAgent(id: String) -> AgentSessionInfo? {
        guard let response = rpcCall(method: "agent.get", params: ["id": id]) as? [String: Any] else { return nil }
        return parseAgentSessionInfo(response)
    }

    /// Terminate an agent session (cleanup worktree + processes).
    func terminateAgent(id: String, force: Bool = false) -> Bool {
        let params: [String: Any] = ["id": id, "force": force]
        return rpcCall(method: "agent.terminate", params: params) != nil
    }

    /// Bind a UI panel to an agent session.
    func bindAgentPanel(sessionId: String, panelId: String) -> Bool {
        let params: [String: Any] = ["session_id": sessionId, "panel_id": panelId]
        return rpcCall(method: "agent.bind_panel", params: params) != nil
    }

    /// Unbind a UI panel from an agent session (session stays alive).
    func unbindAgentPanel(sessionId: String) -> Bool {
        let params: [String: Any] = ["session_id": sessionId]
        return rpcCall(method: "agent.unbind_panel", params: params) != nil
    }

    /// Register a PID with an agent session.
    func addAgentPid(sessionId: String, pid: Int32) -> Bool {
        let params: [String: Any] = ["session_id": sessionId, "pid": pid]
        return rpcCall(method: "agent.add_pid", params: params) != nil
    }

    // MARK: - Tasks (F-06)

    /// Create a new task.
    func createTask(title: String, description: String? = nil, priority: Int? = nil, createdBy: String? = nil, deps: [String]? = nil) -> TaskInfo? {
        var params: [String: Any] = ["title": title]
        if let description { params["description"] = description }
        if let priority { params["priority"] = priority }
        if let createdBy { params["created_by"] = createdBy }
        if let deps { params["deps"] = deps }
        guard let response = rpcCall(method: "task.create", params: params) as? [String: Any] else { return nil }
        return parseTaskInfo(response)
    }

    /// Get a task by ID.
    func getTask(id: String) -> TaskInfo? {
        guard let response = rpcCall(method: "task.get", params: ["id": id]) as? [String: Any] else { return nil }
        return parseTaskInfo(response)
    }

    /// List tasks with optional status/assignee filters.
    func listTasks(status: String? = nil, assignee: String? = nil) -> [TaskInfo] {
        var params: [String: Any] = [:]
        if let status { params["status"] = status }
        if let assignee { params["assignee"] = assignee }
        guard let response = rpcCall(method: "task.list", params: params) as? [[String: Any]] else { return [] }
        return response.compactMap { parseTaskInfo($0) }
    }

    /// Update a task (title, description, status, priority, assignee).
    func updateTask(id: String, title: String? = nil, description: String? = nil, status: String? = nil, priority: Int? = nil, assignee: String? = nil) -> TaskInfo? {
        var params: [String: Any] = ["id": id]
        if let title { params["title"] = title }
        if let description { params["description"] = description }
        if let status { params["status"] = status }
        if let priority { params["priority"] = priority }
        if let assignee { params["assignee"] = assignee }
        guard let response = rpcCall(method: "task.update", params: params) as? [String: Any] else { return nil }
        return parseTaskInfo(response)
    }

    /// Assign a task to an agent.
    func assignTask(taskId: String, agentId: String) -> TaskInfo? {
        let params: [String: Any] = ["task_id": taskId, "agent_id": agentId]
        guard let response = rpcCall(method: "task.assign", params: params) as? [String: Any] else { return nil }
        return parseTaskInfo(response)
    }

    /// Get task log entries.
    func taskLog(taskId: String, limit: Int? = nil) -> [TaskLogEntry] {
        var params: [String: Any] = ["task_id": taskId]
        if let limit { params["limit"] = limit }
        guard let response = rpcCall(method: "task.log", params: params) as? [[String: Any]] else { return [] }
        return response.compactMap { parseTaskLogEntry($0) }
    }

    // MARK: - Messages (F-06)

    /// Send a message to an agent.
    func sendMessage(toAgent: String, content: String, fromAgent: String? = nil) -> AgentMessageInfo? {
        var params: [String: Any] = ["to_agent": toAgent, "content": content]
        if let fromAgent { params["from_agent"] = fromAgent }
        guard let response = rpcCall(method: "message.send", params: params) as? [String: Any] else { return nil }
        return parseAgentMessageInfo(response)
    }

    /// List messages for an agent.
    func listMessages(agentId: String, unreadOnly: Bool = false, limit: Int? = nil) -> [AgentMessageInfo] {
        var params: [String: Any] = ["agent_id": agentId]
        if unreadOnly { params["unread_only"] = true }
        if let limit { params["limit"] = limit }
        guard let response = rpcCall(method: "message.list", params: params) as? [[String: Any]] else { return [] }
        return response.compactMap { parseAgentMessageInfo($0) }
    }

    /// Acknowledge (mark as read) messages by IDs.
    func ackMessages(messageIds: [Int64]) -> Int {
        let params: [String: Any] = ["message_ids": messageIds]
        guard let response = rpcCall(method: "message.ack", params: params) as? [String: Any] else { return 0 }
        return (response["acknowledged"] as? NSNumber)?.intValue ?? 0
    }

    // MARK: - Input Queue (F-06)

    /// Enqueue text input for an agent's PTY.
    func enqueueInput(sessionId: String, text: String) -> Bool {
        let params: [String: Any] = ["session_id": sessionId, "text": text]
        return rpcCall(method: "input.enqueue", params: params) != nil
    }

    /// Poll all pending inputs (for Swift-side PTY injection).
    func pollInputs() -> [PendingInputInfo] {
        guard let response = rpcCall(method: "input.poll", params: [:]) as? [[String: Any]] else { return [] }
        return response.compactMap { parsePendingInputInfo($0) }
    }

    // MARK: - Private Parsers

    private func parseAgentSessionInfo(_ dict: [String: Any]) -> AgentSessionInfo? {
        guard let id = dict["id"] as? String,
              let name = dict["name"] as? String,
              let repoPath = dict["repo_path"] as? String,
              let worktreeName = dict["worktree_name"] as? String,
              let worktreePath = dict["worktree_path"] as? String,
              let worktreeBranch = dict["worktree_branch"] as? String,
              let status = dict["status"] as? String else { return nil }
        return AgentSessionInfo(
            id: id,
            name: name,
            repoPath: repoPath,
            worktreeName: worktreeName,
            worktreePath: worktreePath,
            worktreeBranch: worktreeBranch,
            command: dict["command"] as? String,
            status: status,
            pid: (dict["pid"] as? NSNumber)?.int32Value,
            panelId: dict["panel_id"] as? String,
            createdAtMs: (dict["created_at_ms"] as? NSNumber)?.uint64Value ?? 0
        )
    }

    private func parseTaskInfo(_ dict: [String: Any]) -> TaskInfo? {
        guard let id = dict["id"] as? String,
              let title = dict["title"] as? String,
              let status = dict["status"] as? String,
              let createdAtMs = (dict["created_at_ms"] as? NSNumber)?.uint64Value,
              let updatedAtMs = (dict["updated_at_ms"] as? NSNumber)?.uint64Value else { return nil }
        return TaskInfo(
            id: id,
            title: title,
            description: dict["description"] as? String,
            status: status,
            priority: (dict["priority"] as? NSNumber)?.intValue ?? 0,
            assignee: dict["assignee"] as? String,
            createdBy: dict["created_by"] as? String,
            deps: dict["deps"] as? [String] ?? [],
            createdAtMs: createdAtMs,
            updatedAtMs: updatedAtMs
        )
    }

    private func parseTaskLogEntry(_ dict: [String: Any]) -> TaskLogEntry? {
        guard let id = (dict["id"] as? NSNumber)?.int64Value,
              let taskId = dict["task_id"] as? String,
              let message = dict["message"] as? String,
              let createdAtMs = (dict["created_at_ms"] as? NSNumber)?.uint64Value else { return nil }
        return TaskLogEntry(
            id: id,
            taskId: taskId,
            agentId: dict["agent_id"] as? String,
            message: message,
            createdAtMs: createdAtMs
        )
    }

    private func parseAgentMessageInfo(_ dict: [String: Any]) -> AgentMessageInfo? {
        guard let id = (dict["id"] as? NSNumber)?.int64Value,
              let toAgent = dict["to_agent"] as? String,
              let content = dict["content"] as? String,
              let createdAtMs = (dict["created_at_ms"] as? NSNumber)?.uint64Value else { return nil }
        return AgentMessageInfo(
            id: id,
            fromAgent: dict["from_agent"] as? String,
            toAgent: toAgent,
            content: content,
            read: (dict["read"] as? NSNumber)?.boolValue ?? false,
            createdAtMs: createdAtMs
        )
    }

    private func parsePendingInputInfo(_ dict: [String: Any]) -> PendingInputInfo? {
        guard let sessionId = dict["session_id"] as? String,
              let text = dict["text"] as? String,
              let createdAtMs = (dict["created_at_ms"] as? NSNumber)?.uint64Value else { return nil }
        return PendingInputInfo(
            sessionId: sessionId,
            text: text,
            createdAtMs: createdAtMs
        )
    }

    // MARK: - General

    /// Ping the daemon to check connectivity.
    func ping() -> Bool {
        guard let response = rpcCall(method: "ping", params: [:]) as? [String: Any],
              let status = response["status"] as? String,
              status == "pong" else { return false }
        return true
    }

    /// Connect to the daemon socket and retrieve its PID via LOCAL_PEERPID.
    /// Used to register an orphaned (reused) daemon as a trusted ancestor.
    private func getDaemonPeerPid() -> pid_t? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = socketPath
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                _ = strcpy(UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self), cstr)
            }
        }
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { return nil }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size)
        return pid > 0 ? pid : nil
    }

    // MARK: - Phase 2.5 — agent.usage_tick push handler

    /// Entry point for socket-notify `agent.usage_tick` events. The daemon is
    /// expected to coalesce per-agent usage at ~1Hz before emitting; the
    /// payload mirrors `AgentUsageSnapshot` shape:
    ///
    ///   { "team_name": "...", "agents": [
    ///     { "name": "explorer",
    ///       "input_tokens": 8200,
    ///       "output_tokens": 1300,
    ///       "cache_read_input_tokens": 22000,
    ///       "cache_creation_input_tokens": 13000,
    ///       "model": "claude-sonnet-4-6",
    ///       "context_tokens": 30200 }
    ///   ] }
    ///
    /// `context_tokens` is absent (not decoded) when the source cannot report
    /// a non-cumulative context occupancy (e.g. Codex) — see
    /// `UsageTickAgent.context_tokens` in daemon/term-meshd/src/headless/mod.rs.
    ///
    /// Marshals onto the main thread and forwards to `TeamDataStore.updateUsage`.
    /// Safe to call from any thread. Backend wiring (socket-notify subscription)
    /// is intentionally left as a future addition — until then this method is
    /// callable from tests / debug bridges without breakage.
    /// Decode one tick's `agents` array. Split out of `handleAgentUsageTick`
    /// so the wire contract is testable without the shared store: the keys are
    /// `UsageTickAgent`'s serde names in `term-meshd/src/headless/mod.rs`, and
    /// a name that only matches the Swift property spelling reads as 0 with no
    /// error — which is how the two cache counters silently stayed empty.
    static func parseUsageTickAgents(
        _ agentsRaw: [[String: Any]], now: Date
    ) -> [(name: String, snapshot: AgentUsageSnapshot)] {
        var parsed: [(name: String, snapshot: AgentUsageSnapshot)] = []
        for entry in agentsRaw {
            guard let name = entry["name"] as? String else { continue }
            parsed.append((
                name: name,
                snapshot: AgentUsageSnapshot(
                    inputTokens: (entry["input_tokens"] as? NSNumber)?.uint64Value ?? 0,
                    outputTokens: (entry["output_tokens"] as? NSNumber)?.uint64Value ?? 0,
                    cacheReadTokens: (entry["cache_read_input_tokens"] as? NSNumber)?.uint64Value ?? 0,
                    cacheCreationTokens: (entry["cache_creation_input_tokens"] as? NSNumber)?.uint64Value ?? 0,
                    updatedAt: now,
                    model: entry["model"] as? String ?? "",
                    // Absent rather than null when the daemon cannot report a
                    // non-cumulative occupancy for this CLI (e.g. Codex). Left
                    // nil, never 0: a 0 renders as "0%", which reads as real
                    // data instead of an absent measurement.
                    contextTokens: (entry["context_tokens"] as? NSNumber)?.uint64Value
                )
            ))
        }
        return parsed
    }

    func handleAgentUsageTick(payload: [String: Any]) {
        guard let teamName = payload["team_name"] as? String,
              let agentsRaw = payload["agents"] as? [[String: Any]] else {
            return
        }
        let parsed = Self.parseUsageTickAgents(agentsRaw, now: Date())
        DispatchQueue.main.async {
            TeamDataStore.shared.updateUsage(teamName: teamName, agents: parsed)
        }
    }

    // MARK: - Event Subscription (Phase 2.5)

    /// Open a long-lived streaming `events.subscribe` connection to the daemon and
    /// dispatch incoming events to their handlers.  Reconnects automatically with
    /// exponential backoff (1 s → 2 s → 5 s) on disconnect or daemon restart.
    /// Call once from AppDelegate after `startDaemon()`.  Safe to call multiple
    /// times — a running subscription is cancelled before the new one starts.
    func startEventSubscription() {
        eventSubscription?.stop()
        let lastWatchdogRespawn = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        let subscription = DaemonEventSubscription(
            socketPath: { [weak self] in self?.socketPath },
            nextRequestID: { [weak self] in self?.nextRpcId() ?? 0 },
            onConnectFailure: { [weak self] attempt in
                guard let self else { return }
                // This reconnect loop is the one place that reliably
                // observes a dead daemon (adopted daemons have no Process
                // handle; spawned ones have no termination handler), so
                // it is also where recovery must start — see
                // `watchdogShouldRespawn` for the thresholds.
                let now = DispatchTime.now().uptimeNanoseconds
                let respawn = lastWatchdogRespawn.withLock { last -> Bool in
                    guard Self.watchdogShouldRespawn(
                        consecutiveFailures: attempt,
                        runIntended: self.daemonRunIntended,
                        nowNanos: now,
                        lastRespawnNanos: last
                    ) else { return false }
                    last = now
                    return true
                }
                if respawn {
                    Logger.daemon.error(
                        "daemon socket unanswered after \(attempt, privacy: .public) subscribe attempts — re-running startDaemon"
                    )
                    RemoteWorkLog.warningOffMain(
                        "This machine's daemon stopped answering — restarting it"
                    )
                    self.startDaemon(assertIntent: false)
                }
            },
            onConnected: { peerPID in
                // The app socket admits processes descended from the trusted
                // daemon pid, and every daemon pane's shell is one. That pid
                // was set only where this app spawned or adopted the daemon,
                // and an adopt that kept another owner's daemon returned
                // before setting it: Claude's Stop hook in every daemon pane
                // was then refused. Trust follows the daemon this
                // subscription is connected to, so it is right after any
                // adopt path and after a daemon replacement.
                let trusted = TermMeshDaemon.trustedDaemonPid(afterConnectingTo: peerPID)
                DispatchQueue.main.async {
                    TerminalController.shared.trustedDaemonPid = trusted
                }
                // Finished before the read loop starts, so the restarted
                // daemon holds this app's route as soon as it is reconnected.
                let appSocket = await MainActor.run { TerminalController.shared.socketPath }
                MeshAppRoute.register(socketPath: appSocket)
            },
            onEvent: { [weak self] kind, msg in
                switch kind {
                case "agent_usage_tick":
                    self?.handleAgentUsageTick(payload: msg)
                case "xk_run":
                    // XK-EVENTS-v1 panel-run telemetry → dashboard store.
                    // Thread-safe ingest; no main-thread hop needed here.
                    TeamDataStore.shared.ingestXkPanelRun(payload: msg)
                case "keepalive":
                    break  // heartbeat — no action needed
                default:
                    Logger.daemon.debug("events.subscribe unhandled kind: \(kind, privacy: .public)")
                }
            }
        )
        eventSubscription = subscription
        subscription.start()
    }

    /// Thread-safe RPC ID increment (called from multiple threads).
    private func nextRpcId() -> Int {
        idLock.lock()
        defer { idLock.unlock() }
        let id = nextId
        nextId += 1
        return id
    }

    /// A shell a user opened on this daemon (`user_shells.list`).
    struct UserShell: Equatable, Sendable {
        let key: String
        /// 32 hex digits.
        let surfaceID: String
        let cwd: String
        let foregroundBusy: Bool
        /// The executable running in the foreground (`claude`, `zsh`); nil
        /// from a daemon older than the field.
        var foreground: String? = nil
    }

    /// The live shells users opened on this daemon; nil when it did not answer
    /// (not running, or older than the method).
    /// The screens of the user shells `keys`, by key; nil when the daemon
    /// did not answer. A daemon that predates the `keys` filter sends every
    /// shell's screen instead, or fails when they pass the response cap.
    func userShellScreens(keys: [String]) -> [String: String]? {
        let params: [String: Any] = ["with_screen": true, "keys": keys]
        guard let result = rpcCall(method: "user_shells.list", params: params) as? [String: Any],
              let shells = result["shells"] as? [[String: Any]] else { return nil }
        var screens: [String: String] = [:]
        for shell in shells {
            if let key = shell["key"] as? String, let screen = shell["screen"] as? String {
                screens[key] = screen
            }
        }
        return screens
    }

    func userShells() -> [UserShell]? {
        guard let result = rpcCall(method: "user_shells.list", params: [:]) as? [String: Any],
              let shells = result["shells"] as? [[String: Any]] else { return nil }
        return shells.compactMap { shell in
            guard let key = shell["key"] as? String,
                  let surfaceID = shell["surface_id"] as? String else { return nil }
            return UserShell(
                key: key,
                surfaceID: surfaceID,
                cwd: shell["cwd"] as? String ?? "",
                foregroundBusy: shell["foreground_busy"] as? Bool ?? false,
                foreground: shell["foreground"] as? String
            )
        }
    }

    /// Raw RPC call that returns the result as a JSON string (for injecting into WKWebView).
    func rpcCallRaw(method: String, params: [String: Any]) -> String? {
        rpcCallRaw(method: method, params: params, timeout: 5)
    }

    func rpcCallRaw(method: String, params: [String: Any], timeout: Int) -> String? {
        guard let response = rpcCall(method: method, params: params, timeout: timeout) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: response, options: [.fragmentsAllowed]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Private

    private func rpcCall(method: String, params: [String: Any], timeout timeoutSec: Int = 5) -> Any? {
        switch rpcCallResult(method: method, params: params, timeout: timeoutSec) {
        case .success(let result):
            return result
        case .failure(let error):
            Logger.daemon.error("RPC error: \(error.description, privacy: .public)")
            return nil
        }
    }

    private func rpcCallResult(
        method: String,
        params: [String: Any],
        timeout timeoutSec: Int = 5
    ) -> Result<Any, WorktreeCreateError> {
        // Serialised by `idLock`, not by `queue`: this method is called from
        // `queue` and from arbitrary threads (telemetry, WebView, callers of
        // `monitorSnapshot()`), so the bare read-modify-write it used to do
        // here was a data race the moment any of those overlapped.
        let id = nextRpcId()

        let request: [String: Any] = ["id": id, "method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              var jsonString = String(data: data, encoding: .utf8) else {
            return .failure(.rpcError("could not encode RPC request"))
        }
        guard Self.requestBodyFitsDaemonEnvelope(data) else {
            Logger.daemon.error(
                "RPC request rejected before send (method: \(method, privacy: .public), bytes: \(data.count, privacy: .public), limit: \(TermMeshDaemonProtocol.maxOperationEnvelopeBytes, privacy: .public))"
            )
            return .failure(.rpcError("RPC request exceeds daemon envelope limit"))
        }
        jsonString += "\n"

        // Connect to Unix socket
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.daemonNotConnected) }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            return .failure(.rpcError("daemon socket path is too long"))
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dest in
                for (i, byte) in pathBytes.enumerated() {
                    dest[i] = byte
                }
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            return .failure(.daemonNotConnected)
        }

        // Set timeout
        var timeout = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        // Send request
        let sent = jsonString.withCString { ptr in
            write(fd, ptr, strlen(ptr))
        }
        guard sent > 0 else { return .failure(.rpcError("could not send daemon request")) }

        // Read response (line-delimited)
        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            responseData.append(contentsOf: buf[0..<n])
            if buf[0..<n].contains(UInt8(ascii: "\n")) { break }
        }

        guard !responseData.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            return .failure(.rpcError("daemon returned no valid JSON response"))
        }

        if let error = json["error"] as? [String: Any] {
            let msg = (error["message"] as? String) ?? "unknown"
            return .failure(.rpcError(msg))
        }

        guard let result = json["result"], !(result is NSNull) else {
            return .failure(.rpcError("daemon returned an empty result"))
        }
        return .success(result)
    }

    static func requestBodyFitsDaemonEnvelope(_ data: Data) -> Bool {
        data.count <= TermMeshDaemonProtocol.maxOperationEnvelopeBytes
    }

    private func daemonBinaryPath() -> String? {
        let fm = FileManager.default
        let projectDir = termMeshEnv("PROJECT_DIR") ?? ""
        let isTagged = termMeshEnv("TAG") != nil

        // Option 0: Explicit binary path override
        if let explicit = termMeshEnv("DAEMON_BINARY_PATH"),
           fm.fileExists(atPath: explicit) { return explicit }

        // Option 1: App bundle Resources/bin/ (tagged builds use their snapshot copy)
        if let resourcePath = Bundle.main.resourcePath {
            let resourceBinPath = (resourcePath as NSString).appendingPathComponent("bin/term-meshd")
            if fm.fileExists(atPath: resourceBinPath) {
                // Tagged builds always prefer bundle binary for isolation
                if isTagged { return resourceBinPath }
            }
        }

        // Option 2: Built in the daemon/ directory (untagged development — debug then release)
        for config in ["debug", "release"] {
            let path = projectDir + "/daemon/target/\(config)/term-meshd"
            if !path.hasPrefix("/daemon") && fm.fileExists(atPath: path) { return path }
        }

        // Option 3: App bundle fallback (release DMG layout, untagged)
        if let resourcePath = Bundle.main.resourcePath {
            let resourceBinPath = (resourcePath as NSString).appendingPathComponent("bin/term-meshd")
            if fm.fileExists(atPath: resourceBinPath) { return resourceBinPath }
        }

        // Option 4: Next to the app executable (legacy layout)
        if let bundlePath = Bundle.main.executablePath {
            let dir = (bundlePath as NSString).deletingLastPathComponent
            let bundledPath = (dir as NSString).appendingPathComponent("term-meshd")
            if fm.fileExists(atPath: bundledPath) { return bundledPath }
        }

        // Option 5: ~/bin/term-meshd (user install via make deploy)
        let homeBin = (NSHomeDirectory() as NSString).appendingPathComponent("bin/term-meshd")
        if fm.fileExists(atPath: homeBin) { return homeBin }

        return nil
    }

    private func parseWorktreeInfo(_ obj: Any?) -> WorktreeInfo? {
        guard let dict = obj as? [String: Any],
              let name = dict["name"] as? String,
              let path = dict["path"] as? String,
              let branch = dict["branch"] as? String else { return nil }
        return WorktreeInfo(
            name: name, path: path, branch: branch,
            startCommit: TeamOrchestrator.normalizedStartCommit(dict["start_commit"] as? String)
        )
    }

    // MARK: - Worktree Cleanup

    /// Remove all stale worktrees (those not bound to any active agent session).
    /// Skips dirty worktrees (uncommitted changes). Returns (removed, skippedDirty).
    func cleanupStaleWorktrees(repoPath: String) -> (removed: Int, skippedDirty: Int) {
        let worktrees = listWorktrees(repoPath: repoPath)
        let activeAgents = listAgents(includeTerminated: false)
        let activePaths = Set(activeAgents.map { $0.worktreePath })

        var removed = 0
        var skippedDirty = 0
        for wt in worktrees {
            if !activePaths.contains(wt.path) {
                let st = worktreeStatus(repoPath: repoPath, name: wt.name)
                if st.dirty {
                    skippedDirty += 1
                    continue
                }
                if removeWorktree(repoPath: repoPath, name: wt.name) {
                    removed += 1
                }
            }
        }
        return (removed, skippedDirty)
    }

    /// Sweep every repository that owns a worktree under the managed base
    /// directory.
    ///
    /// `cleanupStaleWorktrees(repoPath:)` needs the primary repo, but at quit
    /// all we have is the base directory. Each worktree's `.git` file names
    /// its owner, so resolve owners first and sweep each one once.
    func cleanupAllStaleWorktrees() -> (removed: Int, skippedDirty: Int) {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: worktreeBaseDir)
        guard let repoDirs = try? fm.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }

        var owners = Set<String>()
        for repoDir in repoDirs {
            let worktrees = (try? fm.contentsOfDirectory(
                at: repoDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )) ?? []
            for worktree in worktrees {
                guard let owner = Self.primaryRepoPath(ofWorktreeAt: worktree) else { continue }
                owners.insert(owner)
            }
        }

        var removed = 0
        var skippedDirty = 0
        for owner in owners.sorted() {
            let result = cleanupStaleWorktrees(repoPath: owner)
            removed += result.removed
            skippedDirty += result.skippedDirty
        }
        return (removed, skippedDirty)
    }

    /// Resolve the repository a linked worktree belongs to.
    ///
    /// A linked worktree's `.git` is a file reading
    /// `gitdir: <main>/.git/worktrees/<name>`, so the primary working
    /// directory is three levels above that path.
    static func primaryRepoPath(ofWorktreeAt path: URL) -> String? {
        guard let contents = try? String(contentsOf: path.appendingPathComponent(".git"), encoding: .utf8)
        else { return nil }
        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("gitdir:") else { return nil }
        let gitdir = String(trimmed.dropFirst("gitdir:".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !gitdir.isEmpty else { return nil }
        let root = URL(fileURLWithPath: gitdir)
            .deletingLastPathComponent()   // worktrees/<name> -> worktrees
            .deletingLastPathComponent()   // worktrees -> .git
            .deletingLastPathComponent()   // .git -> repo root
        guard FileManager.default.fileExists(atPath: root.path) else { return nil }
        return root.path
    }
}

// MARK: - Data Models

struct WorktreeInfo {
    let name: String
    let path: String
    let branch: String
    /// Full SHA the daemon created the branch at. nil from a daemon that
    /// predates the field.
    var startCommit: String? = nil
}

enum WorktreeCreateError: Error, CustomStringConvertible {
    case daemonNotConnected
    case notGitRepo
    case rpcError(String)

    var description: String {
        switch self {
        case .daemonNotConnected: return "daemon is not connected"
        case .notGitRepo: return "working directory is not a Git repository"
        case .rpcError(let message): return message
        }
    }
}

struct AgentSessionInfo {
    let id: String
    let name: String
    let repoPath: String
    let worktreeName: String
    let worktreePath: String
    let worktreeBranch: String
    let command: String?
    let status: String  // "spawning", "running", "suspended", "terminated"
    let pid: Int32?
    let panelId: String?
    let createdAtMs: UInt64
}

struct TaskInfo {
    let id: String
    let title: String
    let description: String?
    let status: String  // "pending", "assigned", "in_progress", "completed", "failed", "cancelled"
    let priority: Int
    let assignee: String?
    let createdBy: String?
    let deps: [String]
    let createdAtMs: UInt64
    let updatedAtMs: UInt64
}

struct TaskLogEntry {
    let id: Int64
    let taskId: String
    let agentId: String?
    let message: String
    let createdAtMs: UInt64
}

struct AgentMessageInfo {
    let id: Int64
    let fromAgent: String?
    let toAgent: String
    let content: String
    let read: Bool
    let createdAtMs: UInt64
}

struct PendingInputInfo {
    let sessionId: String
    let text: String
    let createdAtMs: UInt64
}

// MARK: - In-place update

extension TermMeshDaemon {
    /// An update that has to keep the running daemon's shells, as Settings
    /// shows it.
    enum InPlaceUpdateState: Equatable {
        case idle
        case replacing
        /// The daemon refused for now; the update runs once `reason` clears.
        case waiting(reason: String)
        /// The daemon refused for a reason that does not clear by waiting,
        /// or did not say what happened. Only a restart updates it.
        case failed(reason: String?)
        /// The daemon is too old to update in place and runs shells.
        case deferredUntilShellsEnd(runningVersion: String?, liveSurfaces: Int)
    }

    /// `daemon.replace`, and its retries while the daemon refuses, on a queue
    /// of their own. A refusal that `daemon.status` still reports as
    /// `replace_blocker` is waited out: the status is read every
    /// `retryInterval`, and the replacement is asked for again once the
    /// blocker is gone. Any other refusal ends the attempt, including one
    /// from a daemon that does not report the field.
    final class InPlaceUpdater: @unchecked Sendable {
        /// Whether a refusal from this daemon can be waited out: only one that
        /// reports `replace_blocker` says when its cause clears.
        static func waitsOutRefusals(_ status: DaemonStatusSnapshot) -> Bool {
            DaemonCompatibility.isAvailable(DaemonCompatibility.refusalCause, status: status)
        }

        struct Hooks {
            /// A fresh `daemon.status`, nil when the daemon did not answer.
            let status: () -> DaemonStatusSnapshot?
            /// Whether this daemon still needs the update: false once it is
            /// current, stopped, or replaced some other way.
            let stillNeeded: (DaemonStatusSnapshot) -> Bool
            let replace: (DaemonStatusSnapshot) -> InPlaceReplacementOutcome
            let publish: (InPlaceUpdateState) -> Void
        }

        private let queue: DispatchQueue
        private let retryInterval: DispatchTimeInterval
        private let hooks: Hooks
        private let lock = NSLock()
        private var active = false

        init(queue: DispatchQueue, retryInterval: DispatchTimeInterval, hooks: Hooks) {
            self.queue = queue
            self.retryInterval = retryInterval
            self.hooks = hooks
        }

        /// Returns at once. A second start while one is running or waiting
        /// is dropped: that one already ends in an update or a reported
        /// failure.
        func start(before: DaemonStatusSnapshot) {
            let claimed: Bool = lock.withLock {
                guard !active else { return false }
                active = true
                return true
            }
            guard claimed else { return }
            queue.async { [self] in attempt(before) }
        }

        private func finish(_ state: InPlaceUpdateState) {
            lock.withLock { active = false }
            hooks.publish(state)
        }

        private func attempt(_ before: DaemonStatusSnapshot) {
            guard hooks.stillNeeded(before) else { return finish(.idle) }
            hooks.publish(.replacing)
            let outcome = hooks.replace(before)
            if outcome == .replaced { return finish(.idle) }
            // No answer after the replacement's own wait: the daemon was
            // stopped or restarted meanwhile. A start that finds it stale
            // again begins a new attempt.
            guard let now = hooks.status() else { return finish(.idle) }
            guard hooks.stillNeeded(now) else { return finish(.idle) }
            if case .refused = outcome, Self.waitsOutRefusals(now), let blocker = now.replaceBlocker {
                hooks.publish(.waiting(reason: blocker))
                return schedule()
            }
            // Nothing blocks, or a daemon without the field cannot say
            // whether its cause clears: retrying every interval could go on
            // for good, so the attempt ends and a restart remains.
            switch outcome {
            case .refused(let reason):
                finish(.failed(reason: reason))
            default:
                finish(.failed(reason: nil))
            }
        }

        private func schedule() {
            queue.asyncAfter(deadline: .now() + retryInterval) { [self] in poll() }
        }

        private func poll() {
            guard let now = hooks.status(), hooks.stillNeeded(now) else { return finish(.idle) }
            if Self.waitsOutRefusals(now), let blocker = now.replaceBlocker {
                hooks.publish(.waiting(reason: blocker))
                return schedule()
            }
            attempt(now)
        }
    }
}

/// The daemon's `events.subscribe` stream: connects, subscribes, hands each
/// event line on, and reconnects when the connection drops or the daemon is
/// down. Split from `TermMeshDaemon` so the reconnect loop can be stopped and
/// driven against a test socket; the daemon supplies every side effect.
final class DaemonEventSubscription: @unchecked Sendable {
    typealias EventHandler = @Sendable (_ kind: String, _ message: [String: Any]) -> Void

    private let socketPath: @Sendable () -> String?
    private let nextRequestID: @Sendable () -> Int
    private let onConnectFailure: @Sendable (_ consecutiveFailures: Int) -> Void
    private let onConnected: @Sendable (_ peerPID: pid_t?) async -> Void
    private let onEvent: EventHandler
    private let backoffSeconds: [Double]
    private let reconnectPauseSeconds: Double
    private let connectSocket: @Sendable (_ fd: Int32, _ path: String) -> Bool
    private let state = OSAllocatedUnfairLock<(task: Task<Void, Never>?, fd: Int32?, stopped: Bool)>(
        initialState: (nil, nil, false)
    )

    init(
        socketPath: @escaping @Sendable () -> String?,
        nextRequestID: @escaping @Sendable () -> Int,
        onConnectFailure: @escaping @Sendable (_ consecutiveFailures: Int) -> Void,
        onConnected: @escaping @Sendable (_ peerPID: pid_t?) async -> Void,
        onEvent: @escaping EventHandler,
        backoffSeconds: [Double] = [1.0, 2.0, 5.0],
        reconnectPauseSeconds: Double = 1.0,
        connectSocket: @escaping @Sendable (_ fd: Int32, _ path: String) -> Bool
            = DaemonEventSubscription.connectUnixSocket
    ) {
        self.socketPath = socketPath
        self.nextRequestID = nextRequestID
        self.onConnectFailure = onConnectFailure
        self.onConnected = onConnected
        self.onEvent = onEvent
        self.backoffSeconds = backoffSeconds
        self.reconnectPauseSeconds = reconnectPauseSeconds
        self.connectSocket = connectSocket
    }

    /// The process on the other end of a connected Unix socket.
    static func peerPID(of fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }

    /// A blocking `connect` to the Unix socket at `path`.
    static func connectUnixSocket(_ fd: Int32, _ path: String) -> Bool {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dest in
                for (i, b) in pathBytes.enumerated() { dest[i] = b }
            }
        }
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                Darwin.connect(fd, sp, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    func start() {
        let task = Task.detached(priority: .utility) { [self] in await run() }
        state.withLock { $0.task = task }
    }

    /// Ends the stream and its reconnects. The loop can be blocked in `read`,
    /// which cancellation does not interrupt, so the open connection is shut
    /// down as well.
    ///
    /// The descriptor is shut down while the lock is held, and the loop only
    /// closes it under the same lock after clearing `state.fd`: a number the
    /// loop already closed, and the system may have handed to another socket,
    /// is never shut down here.
    func stop() {
        let task = state.withLock { current -> Task<Void, Never>? in
            current.stopped = true
            if let fd = current.fd { Darwin.shutdown(fd, SHUT_RDWR) }
            return current.task
        }
        task?.cancel()
    }

    /// Records `fd` as the open connection, or closes it when the stream has
    /// stopped. False means the caller must end without side effects.
    private func adopt(_ fd: Int32) -> Bool {
        state.withLock { current in
            guard !current.stopped else {
                close(fd)
                return false
            }
            current.fd = fd
            return true
        }
    }

    /// Closes the open connection under the lock `stop()` shuts it down with.
    private func release(_ fd: Int32) {
        state.withLock { current in
            if current.fd == fd { current.fd = nil }
            close(fd)
        }
    }

    /// True while the stream runs. Checked under the lock right before each
    /// side effect of a new connection.
    private var running: Bool { !state.withLock { $0.stopped } && !Task.isCancelled }

    private var stopped: Bool { state.withLock { $0.stopped } || Task.isCancelled }

    private func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private func run() async {
        var attempt = 0
        while !stopped {
            guard let path = socketPath() else { return }
            let request: [String: Any] = [
                "id": nextRequestID(),
                "method": "events.subscribe",
                // xk_run is strictly opt-in on the daemon side — it is only
                // delivered because we name it here (docs/xk-panel-phase2.md).
                "params": ["kinds": ["agent_usage_tick", "xk_run"]],
            ]
            guard var jsonLine = try? JSONSerialization.data(withJSONObject: request),
                  !stopped else { break }
            jsonLine.append(UInt8(ascii: "\n"))

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                let delay = backoffSeconds[min(attempt, backoffSeconds.count - 1)]
                await sleep(delay)
                attempt += 1
                continue
            }
            // stop() can shut the socket down right before the subscribe
            // write; without this the write would raise SIGPIPE and end the app.
            var noSigPipe: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            // Recorded before connect, so a stop during connect reaches it.
            guard adopt(fd) else { break }

            guard connectSocket(fd, path) else {
                release(fd)
                if !running { break }
                let delay = backoffSeconds[min(attempt, backoffSeconds.count - 1)]
                attempt += 1
                onConnectFailure(attempt)
                await sleep(delay)
                continue
            }
            // A stop that came while connecting ends here, before the
            // subscribe request and before the app's route is registered.
            guard running else {
                release(fd)
                break
            }

            // Connected — send the subscribe request.
            _ = jsonLine.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            attempt = 0  // reset backoff on successful connect
            guard running else {
                release(fd)
                break
            }
            await onConnected(Self.peerPID(of: fd))

            // Read NDJSON lines until the connection drops or the stream stops.
            var buf = Data(capacity: 65536)
            var readBuf = [UInt8](repeating: 0, count: 4096)
            var firstLine = true  // skip the ack line
            while !stopped {
                let n = Darwin.read(fd, &readBuf, readBuf.count)
                if n <= 0 { break }
                buf.append(contentsOf: readBuf[0..<n])
                // Process all complete lines (\n-terminated) from buf.
                while let nlIdx = buf.firstIndex(of: UInt8(ascii: "\n")) {
                    let lineData = buf[buf.startIndex..<nlIdx]
                    buf = buf[(nlIdx + 1)...]
                    if firstLine { firstLine = false; continue }  // skip ack
                    guard !lineData.isEmpty,
                          let msg = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                          let kind = msg["kind"] as? String else { continue }
                    onEvent(kind, msg)
                }
            }
            release(fd)
            if stopped { break }
            // Brief pause before reconnect attempt.
            await sleep(reconnectPauseSeconds)
        }
    }
}

/// Picks the `TMPDIR` this app runs with, and so the `term-meshd` it uses.
///
/// The app and its daemon both derive the daemon's socket from `TMPDIR`.
/// Homebrew sets that to `/private/tmp` and passes it on when it reopens the
/// app after `brew upgrade`, so the app missed the daemon in the per-user
/// directory, started a second one, and left every running shell behind.
///
/// Decided once, before anything reads the variable, so the app, its daemon
/// and its panes agree. It never stops a daemon: one that is passed over keeps
/// its shells.
enum DaemonSocketDirectory {
    static let lastUsedKey = "daemonSocketDirectory"
    static let homebrewDirectory = "/private/tmp"

    struct LiveDaemon: Equatable {
        let directory: String
        /// Microseconds since 1970; nil when the process could not be read.
        let startedAt: UInt64?
    }

    /// Tagged builds, e2e runs and unit-test hosts choose their own daemon.
    static func isResolved(environment: [String: String], bundleIdentifier: String?) -> Bool {
        if environment["TERMMESH_DAEMON_UNIX_PATH"]?.isEmpty == false { return false }
        if bundleIdentifier?.hasPrefix("com.termmesh.app.debug.") == true { return false }
        return !AppLaunchEnvironment.isRunningUnderXCTest(environment)
    }

    /// Where a daemon may be, the preferred directory first.
    static func candidates(userDirectory: String, inherited: String?, lastUsed: String?) -> [String] {
        var seen: Set<String> = []
        return [lastUsed, userDirectory, inherited, homebrewDirectory]
            .compactMap { $0 }
            .filter { !$0.isEmpty && seen.insert(normalized($0)).inserted }
    }

    /// The daemon used last wins while it runs, because the saved session names
    /// its shells. Without that record the daemon started last is the one the
    /// app used last: a second one starts only when the app misses the first.
    static func choose(userDirectory: String, lastUsed: String?, live: [LiveDaemon]) -> String {
        if let lastUsed, live.contains(where: { normalized($0.directory) == normalized(lastUsed) }) {
            return lastUsed
        }
        return live.max { ($0.startedAt ?? 0) < ($1.startedAt ?? 0) }?.directory ?? userDirectory
    }

    static func normalized(_ directory: String) -> String {
        var path = directory
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        for alias in ["/tmp", "/var"] where path == alias || path.hasPrefix(alias + "/") {
            return "/private" + path
        }
        return path
    }

    static func resolveAtLaunch(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        userDirectory: String? = userTemporaryDirectory(),
        defaults: UserDefaults = .standard,
        findDaemon: (String) -> LiveDaemon? = { liveDaemon(in: $0) },
        setTemporaryDirectory: (String) -> Void = { GhosttyEnvironment.setValue($0, forName: "TMPDIR") }
    ) {
        guard isResolved(environment: environment, bundleIdentifier: bundleIdentifier),
              let userDirectory else { return }
        let inherited = environment["TMPDIR"]
        let lastUsed = defaults.string(forKey: lastUsedKey)
        let live = candidates(userDirectory: userDirectory, inherited: inherited, lastUsed: lastUsed)
            .compactMap(findDaemon)
        let chosen = choose(userDirectory: userDirectory, lastUsed: lastUsed, live: live)
        defaults.set(chosen, forKey: lastUsedKey)

        if inherited.map(normalized) != normalized(chosen) {
            setTemporaryDirectory(chosen)
            RemoteWorkLog.infoOffMain("Started with TMPDIR \(inherited ?? "unset"); using \(chosen) to reach this machine's daemon")
        }
        for other in live where normalized(other.directory) != normalized(chosen) {
            RemoteWorkLog.warningOffMain(
                "Another term-meshd runs in \(other.directory); its shells keep running but are not shown here"
            )
        }
    }

    static func userTemporaryDirectory() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard length > 1, length <= buffer.count else { return nil }
        return String(cString: buffer)
    }

    /// `/private/tmp` is writable by every user of this Mac, so a listener only
    /// counts as the daemon when `user` runs it.
    static func liveDaemon(in directory: String, ownedBy user: uid_t = geteuid()) -> LiveDaemon? {
        let path = (directory as NSString).appendingPathComponent("term-meshd.sock")
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        guard DaemonEventSubscription.connectUnixSocket(fd, path) else { return nil }
        var peerUser = uid_t.max
        var peerGroup = gid_t.max
        guard getpeereid(fd, &peerUser, &peerGroup) == 0, peerUser == user else { return nil }
        return LiveDaemon(
            directory: directory,
            startedAt: DaemonEventSubscription.peerPID(of: fd).flatMap(TerminalController.processStartTime(of:))
        )
    }
}
