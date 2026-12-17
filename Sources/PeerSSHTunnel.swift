// Phase D-4 + E-1: SSH transport for peer federation, with auto-restart.
//
// Manages an `ssh -N -T -L local.sock:remote.sock <target>` subprocess
// so the existing UnixSocketTransport / PeerRelaySession path keeps
// working unchanged — they connect to the local end of the tunnel
// and the SSH client forwards bytes to the remote peer server.
//
// Lifecycle:
//   - start(): spawn ssh, wait for the local socket to appear.
//   - stop():  terminate ssh, remove the local socket file.
//   - The process is held strongly until the relay window closes;
//     dropping the tunnel before its sessions are torn down would
//     yank the rug out from under PeerRelaySession.
//
// Auto-restart (E-1):
//   - When ssh exits unexpectedly (sleep/wake, server reboot, network
//     blip), the tunnel keeps trying to bring itself back up with
//     exponential backoff capped at 30 s. Observers register
//     `onStateChange` to react: tear down per-pane sessions on
//     `down`, re-attach on `up`.

import Foundation

enum PeerSSHTunnelError: Error {
    case spawnFailed(String)
    case socketNeverAppeared(String)
    case alreadyRunning
    /// Caller-supplied SSH target / remote socket failed validation.
    /// Surfaced before spawning ssh so option-injection inputs never
    /// reach `Process`.
    case invalidArgument(String)
}

enum PeerSSHTunnelState: Sendable, Equatable {
    case stopped
    case starting
    case up
    case down(reason: String)
    case reconnecting(attempt: Int)
    /// Auto-reconnect gave up after the configured cap. The tunnel
    /// is no longer trying. Caller must explicitly invoke
    /// `retry()` (e.g. via the in-window banner's "Retry" button)
    /// to resume attempts.
    case failed(reason: String)
}

/// Rolling tail of a child process pipe.
///
/// Two jobs, both learned from tunnels that "just exited":
///
/// 1. **Drain.** Nothing read ssh's stderr/stdout between spawn and exit,
///    so a chatty tunnel could fill the 64 KB pipe buffer and block ssh
///    itself inside `write()`. A continuous reader cannot fill.
/// 2. **Remember.** `terminationHandler` needs ssh's last words
///    ("Timeout, server not responding.") to say *why* the tunnel died,
///    and by then a one-shot `availableData` read is racing EOF.
private final class SSHPipeTail: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var buffer = Data()
    private var sawEOF = false

    init(limit: Int = 4096) {
        self.limit = limit
    }

    func attach(_ pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            guard !chunk.isEmpty else {
                // Empty read == EOF. Clearing the handler is mandatory: an
                // fd at EOF stays readable forever and would spin a core.
                handle.readabilityHandler = nil
                self.markEOF()
                return
            }
            self.append(chunk)
        }
    }

    /// Last bytes as text, condensed to the final `lines` non-empty lines
    /// so one tunnel-down entry stays one log line.
    ///
    /// `waitForEOFUpTo` covers the exit race: ssh writes its parting
    /// diagnostic and exits, so `terminationHandler` can easily run before
    /// the reader queue has picked those bytes up. The child is already
    /// gone by then, so EOF lands in milliseconds — the cap only bounds
    /// the pathological case.
    func snapshot(waitForEOFUpTo timeout: TimeInterval = 0, lines: Int = 2) -> String {
        if timeout > 0 {
            let deadline = Date().addingTimeInterval(timeout)
            while !isEOF, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        lock.lock()
        let data = buffer
        lock.unlock()
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .suffix(lines)
            .joined(separator: " | ")
    }

    private var isEOF: Bool {
        lock.lock(); defer { lock.unlock() }
        return sawEOF
    }

    private func markEOF() {
        lock.lock()
        sawEOF = true
        lock.unlock()
    }

    private func append(_ chunk: Data) {
        lock.lock()
        buffer.append(chunk)
        if buffer.count > limit {
            buffer.removeFirst(buffer.count - limit)
        }
        lock.unlock()
    }
}

/// Holds a terminal tunnel shutdown independently from the tunnel object.
/// The detached task captures only the process, socket path and completion
/// callback, so deinit can return while ssh is still being reaped.
/// The `ssh -G` resolution of one reconnect loop, kept so a long outage asks
/// ssh once instead of on every probe.
private final class BackoffProbeResolution: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: PeerHostReachabilityProbe.Resolution?

    var value: PeerHostReachabilityProbe.Resolution? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

final class PeerSSHTunnelShutdownCoordinator: @unchecked Sendable {
    typealias Reaper = @Sendable (Process?) -> Bool
    typealias Unlink = @Sendable (String) -> Void
    typealias TerminalEmitter = @Sendable (PeerSSHTunnelState) -> Void

    private let lock = NSLock()
    private let reap: Reaper
    private let unlink: Unlink
    private var task: Task<Void, Never>?
    private var terminal = false

    init(
        reap: @escaping Reaper = { PeerSSHTunnel.reap($0) },
        unlink: @escaping Unlink = { try? FileManager.default.removeItem(atPath: $0) }
    ) {
        self.reap = reap
        self.unlink = unlink
    }

    var isTerminal: Bool {
        lock.lock(); defer { lock.unlock() }
        return terminal
    }

    @discardableResult
    func begin(
        process: Process?,
        localSockPath: String,
        emit: @escaping TerminalEmitter
    ) -> Task<Void, Never> {
        lock.lock()
        if let task {
            lock.unlock()
            return task
        }
        terminal = true
        let reap = self.reap
        let unlink = self.unlink
        let task = Task.detached(priority: .userInitiated) {
            if reap(process) {
                unlink(localSockPath)
                emit(.stopped)
            } else {
                emit(.failed(reason: "ssh did not exit after SIGTERM+SIGKILL; tunnel state leaked"))
            }
        }
        self.task = task
        lock.unlock()
        return task
    }
}

/// The bounded signal/reap sequence is separate from tunnel ownership so its
/// ordering can be tested without launching ssh or waiting in real time.
struct PeerSSHTunnelReaperPolicy: @unchecked Sendable {
    let isRunning: (Process) -> Bool
    let terminate: (Process) -> Void
    let waitForExit: (Process, TimeInterval) -> Bool
    let kill: (Process) -> Void

    static let live = PeerSSHTunnelReaperPolicy(
        isRunning: { $0.isRunning },
        terminate: { $0.terminate() },
        waitForExit: { PeerSSHTunnel.waitForExit($0, timeout: $1) },
        kill: { Darwin.kill($0.processIdentifier, SIGKILL) }
    )
}

final class PeerSSHTunnel: @unchecked Sendable {
    let sshTarget: String
    let remoteSockPath: String
    let localSockPath: String

    /// Explicit SSH port (`-p`). nil = ssh default / ssh-config value.
    let port: Int?
    /// Identity file (`-i`). nil = default key chain / ssh-config value.
    let identityFile: String?

    /// Remote HTTP dashboard port to forward alongside the peer socket.
    /// `nil` disables the forward entirely.
    let dashboardRemotePort: Int?

    private var process: Process?
    private let lock = NSLock()
    /// Local port the remote dashboard is reachable on while the tunnel
    /// is up. `nil` whenever the forward is disabled or was skipped.
    private var dashboardPort: Int?
    /// Caller wants the tunnel running. Cleared by `stop()` so the
    /// auto-restart loop knows when to give up.
    private var wantsRunning = false
    private var state: PeerSSHTunnelState = .stopped
    private var restartTask: Task<Void, Never>?
    /// Set by `wakeBackoff()`; the reconnect loop's sleep reads and clears it.
    private var backoffWakeRequested = false
    /// Terminal stop state and its reaper outlive this object when needed.
    private let shutdown = PeerSSHTunnelShutdownCoordinator()

    /// Fired on every state transition. Always invoked on the main
    /// actor; observers can safely touch UI state directly.
    var onStateChange: (@MainActor (PeerSSHTunnelState) -> Void)?

    /// Posted on the main actor after `onStateChange`, with the tunnel as
    /// `object` and the new state under `stateUserInfoKey`. `onStateChange`
    /// has one owner; a pooled tunnel is shared by panes, mirrors and the
    /// sidebar, which each need to hear that it came back.
    static let stateDidChangeNotification = Notification.Name("PeerSSHTunnelStateDidChange")
    static let stateUserInfoKey = "state"

    init(
        sshTarget: String,
        remoteSockPath: String,
        dashboardRemotePort: Int? = nil,
        port: Int? = nil,
        identityFile: String? = nil
    ) {
        self.sshTarget = sshTarget
        self.remoteSockPath = remoteSockPath
        self.dashboardRemotePort = dashboardRemotePort
        self.port = port
        self.identityFile = identityFile
        let uuid = UUID().uuidString.lowercased().prefix(8)
        // Embed the owning app's PID in the filename so the startup
        // sweep can distinguish "left over from a dead app instance"
        // from "currently held by a sibling app instance" (DEV vs
        // STAGING vs Release running side-by-side, or a tagged debug
        // build alongside the main app — see CLAUDE.md). Without the
        // PID, sweep would PPID-only-classify a sibling's healthy
        // tunnel as an orphan and SIGTERM it.
        let owner = ProcessInfo.processInfo.processIdentifier
        self.localSockPath = "/tmp/tm-peer-ssh-\(owner)-\(uuid).sock"
    }

    var currentState: PeerSSHTunnelState {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    private var upTransitions = 0

    /// How many times this tunnel has come up. A reconnect loop compares it
    /// before and after waiting, so a tunnel that came back mid-attempt or
    /// mid-backoff ends the wait instead of being noticed up to 30s late.
    var upTransitionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return upTransitions
    }

    /// Local port serving the remote dashboard, or `nil` when the
    /// forward is off or could not be established.
    var dashboardLocalPort: Int? {
        lock.lock(); defer { lock.unlock() }
        return dashboardPort
    }

    /// Loopback URL for the remote host's dashboard while the tunnel is
    /// up. `nil` when the forward is off or was skipped.
    var dashboardURL: URL? {
        dashboardLocalPort.flatMap { URL(string: "http://127.0.0.1:\($0)/") }
    }

    /// First loopback port at or above `Self.dashboardPortBase` that
    /// nothing is bound to, preferring `preferred` so the dashboard URL
    /// survives a reconnect. Falls back to a `target`-derived slot before
    /// scanning sequentially, so a given host consistently prefers "its
    /// own" port across reconnects and across separate `PeerSSHTunnel`
    /// instances — a stale browser tab left open on a freed port is far
    /// less likely to silently start driving a *different* host's
    /// dashboard the next time that port comes free. This narrows the
    /// window rather than closing it (the scan range is finite and hash
    /// collisions are possible), which is why `dashboardURL` is still
    /// best-effort, not a durable per-host identity.
    ///
    /// Returns `nil` when the whole scan range is taken — the caller then
    /// drops the forward rather than risk `ExitOnForwardFailure` taking
    /// the peer tunnel down with it.
    ///
    /// This is a bind probe, so it races anything that grabs the port in
    /// the window between the probe and ssh's own bind. That race is why
    /// `spawnOnce` retries without the forward instead of trusting it.
    private static func claimLocalPort(preferring preferred: Int?, target: String) -> Int? {
        var candidates: [Int] = []
        if let preferred { candidates.append(preferred) }
        let hashed = preferredPort(for: target)
        if hashed != preferred { candidates.append(hashed) }
        candidates += (dashboardPortBase..<(dashboardPortBase + dashboardPortScanRange))
            .filter { $0 != preferred && $0 != hashed }
        return candidates.first(where: isLoopbackPortFree)
    }

    /// Stable-within-this-process-launch starting slot for `target`.
    /// `Hasher` reseeds every launch (hash-flooding protection), so this
    /// intentionally does not persist across app restarts — a restart
    /// already invalidates any tab left open on an old dashboard URL.
    private static func preferredPort(for target: String) -> Int {
        var hasher = Hasher()
        hasher.combine(target)
        let offset = abs(hasher.finalize()) % dashboardPortScanRange
        return dashboardPortBase + offset
    }

    private static func isLoopbackPortFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bound == 0
    }

    /// Local dashboard ports start here rather than at the remote's 9876:
    /// the app's own term-meshd already holds 9876 on this machine, and
    /// several peer hosts can be connected at once.
    private static let dashboardPortBase = 19876
    private static let dashboardPortScanRange = 100

    /// Spawns `ssh -N -T -L local:remote target` and waits
    /// `forwardSocketDeadlineSeconds` for the local socket to materialise —
    /// deliberately longer than ssh's own `sshConnectTimeoutSeconds`, so a
    /// dead link is reported by ssh rather than killed by us. Throws on spawn
    /// failure or timeout (and tears the ssh process down on timeout). On a
    /// successful return, the auto-restart loop is armed.
    func start() async throws {
        let alreadyRunning = lock.withLock { () -> Bool in
            if process != nil || shutdown.isTerminal { return true }
            wantsRunning = true
            return false
        }
        if alreadyRunning { throw PeerSSHTunnelError.alreadyRunning }
        emit(.starting)
        try await spawnOnce()
        emit(.up)
    }

    /// Re-arm the auto-restart loop after a `.failed` transition. The
    /// controller's banner "Retry" action wires through here so the
    /// user can ask for another round of attempts after the cap was
    /// hit (e.g. once they've fixed the SSH config / brought the
    /// remote server back up). No-op if the tunnel is currently
    /// stopped or already running.
    func retry() {
        lock.lock()
        if process != nil || restartTask != nil || shutdown.isTerminal {
            lock.unlock()
            return
        }
        wantsRunning = true
        lock.unlock()
        scheduleReconnect(reason: "user retry")
    }

    /// Force the current ssh subprocess through the normal reconnect
    /// loop. Used when the Unix-socket peer session closes while ssh
    /// itself is still alive, which can happen across sleep/wake or
    /// remote peer-server restarts. In that state `Process`
    /// termination will not fire, but every pane session is already
    /// dead from the relay's perspective.
    @discardableResult
    func forceReconnect(reason: String) -> Bool {
        lock.lock()
        // `stop()` is an ownership boundary, not a transient failure. A late
        // pane/mirror heartbeat must never re-arm a tunnel its lease retired.
        guard wantsRunning else {
            lock.unlock()
            return false
        }
        if restartTask != nil {
            lock.unlock()
            return true
        }
        let p = process
        process = nil
        lock.unlock()

        var sshActuallyExited = (p == nil)
        if let p, p.isRunning {
            p.terminate()
            sshActuallyExited = Self.waitForExit(p, timeout: 2.0)
            if !sshActuallyExited {
                kill(p.processIdentifier, SIGKILL)
                sshActuallyExited = Self.waitForExit(p, timeout: 1.0)
            }
        }
        if sshActuallyExited {
            try? FileManager.default.removeItem(atPath: localSockPath)
        }
        scheduleReconnect(reason: reason)
        return true
    }

    /// Tears ssh down without making a lease release poll Process or sleep on
    /// MainActor. Repeated callers receive the same completion task.
    @discardableResult
    func stop() -> Task<Void, Never> {
        lock.lock()
        wantsRunning = false
        let p = process
        process = nil
        let task = restartTask
        restartTask = nil
        dashboardPort = nil
        // Mark terminal before releasing the ownership lock. Otherwise a
        // concurrent start could install a replacement process in the small
        // interval before `begin` records this terminal shutdown.
        let reapTask = shutdown.begin(process: p, localSockPath: localSockPath) { [weak self] state in
            self?.emit(state)
        }
        lock.unlock()
        task?.cancel()
        return reapTask
    }

    /// Runs only from the detached stop task. Keep the socket pathname until
    /// Process has really exited: unlinking a live forward creates a ghost
    /// socket which cannot be recovered by the next owner.
    static func reap(_ p: Process?) -> Bool {
        reap(p, policy: .live)
    }

    static func reap(_ p: Process?, policy: PeerSSHTunnelReaperPolicy) -> Bool {
        var sshActuallyExited = (p == nil)
        if let p, policy.isRunning(p) {
            policy.terminate(p)
            sshActuallyExited = policy.waitForExit(p, 2.0)
            if !sshActuallyExited {
                policy.kill(p)
                sshActuallyExited = policy.waitForExit(p, 1.0)
            }
        } else {
            sshActuallyExited = true
        }
        return sshActuallyExited
    }

    /// Polls `Process.isRunning` up to `timeout` seconds. Returns
    /// `true` if the process exited within the budget, `false`
    /// otherwise. Avoids `waitUntilExit()` which blocks indefinitely
    /// when ssh ignores SIGTERM (rare but observed during sleep/wake
    /// or with mis-configured ProxyCommand chains).
    static func waitForExit(_ proc: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning {
            if Date() > deadline { return false }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return true
    }

    deinit {
        _ = stop()
    }

    /// Installs a freshly-`run()` ssh process as the one `stop()` will reap —
    /// unless a `stop()` already went terminal while the spawn was in flight.
    /// `stop()` records `shutdown.isTerminal` under the same `lock` before
    /// releasing it, so exactly one side ends up owning the process: whoever
    /// observes/sets it first under this lock. A tunnel that lost the race is
    /// retired — deinit's `stop()` only returns the existing shutdown task,
    /// so nothing later would ever reap a process installed after that point.
    ///
    /// Returns `true` if `proc` is now owned by this tunnel. Returns `false`
    /// if the tunnel is already terminal, in which case `proc` was reaped
    /// here instead.
    @discardableResult
    func adoptLaunchedProcess(_ proc: Process) -> Bool {
        lock.lock()
        if !shutdown.isTerminal {
            process = proc
            lock.unlock()
            return true
        }
        lock.unlock()

        // Never reap while holding `lock` — reaping can block up to ~3s
        // (SIGTERM wait + SIGKILL wait) and every other method blocks on
        // this same lock.
        if Self.reap(proc) {
            // Same rule `stop()` follows: keep the socket path until the
            // process is confirmed gone, so an unlink never races a still-live
            // forward into a ghost socket.
            try? FileManager.default.removeItem(atPath: localSockPath)
        }
        return false
    }

    // MARK: - Internals

    /// Brings the tunnel up, forwarding the remote dashboard when one is
    /// configured. The dashboard forward is strictly best-effort: the peer
    /// socket is the reason this tunnel exists, and `ExitOnForwardFailure=yes`
    /// means a dashboard bind that loses a race would take the peer forward
    /// down with it. So a spawn carrying the dashboard that fails is retried
    /// once without it.
    private func spawnOnce() async throws {
        guard dashboardRemotePort != nil else {
            try await spawnAttempt(dashboardLocalPort: nil)
            return
        }

        let previous = lock.withLock { dashboardPort }

        if let port = Self.claimLocalPort(preferring: previous, target: sshTarget) {
            do {
                try await spawnAttempt(dashboardLocalPort: port)
                return
            } catch {
                // A caller-initiated stop/cancel racing this attempt must
                // propagate immediately rather than spawn a second,
                // unowned ssh: `stop()` already reaped the first process
                // and nothing is left to kill the retry. Check
                // Task.isCancelled (covers cancellation from any source,
                // not just our own restartTask) and wantsRunning (covers
                // stop() clearing intent without the cancellation token
                // reaching this frame, e.g. during the first start()).
                if Task.isCancelled { throw error }
                let stillWants = lock.withLock { wantsRunning }
                guard stillWants else { throw error }

                // Only retry without the dashboard when the failure looks
                // like the dashboard forward itself losing its bind race
                // (ExitOnForwardFailure kills ssh, which stderr reports as
                // a listen/bind/forwarding failure). Anything else — bad
                // target, auth failure, ssh missing, the generic 10s
                // socket-wait timeout — is not a dashboard problem, and
                // retrying it would just pay the same timeout twice.
                guard Self.looksLikeForwardBindFailure(error) else { throw error }
                RemoteWorkLog.debugOffMain(
                    "Dashboard port forward lost its bind race on \(sshTarget) — respawning the tunnel without it"
                )
            }
        }
        try await spawnAttempt(dashboardLocalPort: nil)
    }

    /// Best-effort classifier for "ssh exited because a `-L` forward
    /// couldn't bind" vs. every other `spawnAttempt` failure (missing
    /// binary, bad target, auth failure, generic timeout). Matches the
    /// stderr substrings OpenSSH actually emits for `ExitOnForwardFailure`
    /// rejections. False negatives just skip the retry (safe: the caller
    /// still gets a connection attempt, minus the redundant one); this is
    /// deliberately not exhaustive across OpenSSH versions/locales.
    private static func looksLikeForwardBindFailure(_ error: Error) -> Bool {
        let message: String
        switch error {
        case PeerSSHTunnelError.spawnFailed(let detail): message = detail
        default: return false
        }
        let signals = ["cannot listen", "address already in use", "could not request local forwarding", "bind:"]
        let lowered = message.lowercased()
        return signals.contains { lowered.contains($0) }
    }

    /// ssh's own TCP connect budget, and this side's budget for the forward
    /// socket to appear. Their ORDER is the contract, not their values:
    /// whichever expires first decides what a slow link looks like in the log.
    ///
    /// This pair used to be (unset, 10s), and unset means OpenSSH waits out
    /// the system TCP timeout — tens of seconds. So on a slow link our 10s
    /// always won, and winning meant killing ssh while it was still mid
    /// handshake with nothing written to stderr yet. Every such failure
    /// therefore read `socketNeverAppeared(… ssh stderr: )` with an empty
    /// tail: the one class of tunnel failure that happens most here was also
    /// the only one that never said why.
    ///
    /// Letting ssh time out FIRST makes it report its own reason ("connect to
    /// host …: Operation timed out") and exit, which the `!proc.isRunning`
    /// branch below turns into a `spawnFailed(exitReason)` — a diagnosis
    /// instead of a shrug. `socketNeverAppeared` then means what its name
    /// says: ssh lived, connected, and still produced no socket.
    ///
    /// Cost of the ordering: a dead link is now called dead a few seconds
    /// later. That is the trade — slower to fail, but able to say why.
    /// `test_forwardSocketDeadlineOutlivesSSHConnectTimeout` pins it.
    static let sshConnectTimeoutSeconds = 10
    static let forwardSocketDeadlineSeconds: TimeInterval = 15

    private func spawnAttempt(dashboardLocalPort: Int?) async throws {
        lock.withLock { dashboardPort = dashboardLocalPort }

        try? FileManager.default.removeItem(atPath: localSockPath)

        // Reject inputs that could be reinterpreted as ssh options.
        // `sshTarget` is appended unquoted at the end of argv, so a
        // value starting with `-` (e.g. `-oProxyCommand=…`) would let
        // a malicious dialog entry execute arbitrary local commands.
        // `remoteSockPath` lives inside the `-L` value where colons
        // are field separators; an embedded colon silently rewrites
        // the forward target.
        try Self.validateSshTarget(sshTarget)
        try Self.validateRemoteSockPath(remoteSockPath)
        if let port { try Self.validatePort(port) }
        if let identityFile { try Self.validateIdentityFile(identityFile) }

        // Optional auth parameters from a saved host profile. Values are
        // validated above and formatted here (Int → String, tilde
        // expansion), so nothing user-controlled can reach option
        // position unchecked.
        var authArgs: [String] = []
        if let port { authArgs += ["-p", String(port)] }
        if let identityFile {
            authArgs += ["-i", (identityFile as NSString).expandingTildeInPath]
        }

        // Forward the remote dashboard onto a loopback port here. Both
        // ends stay on 127.0.0.1: term-meshd binds its dashboard to
        // loopback, and so does this end of the forward, so nothing is
        // exposed off-box that was not already. The local bind address is
        // explicit (`127.0.0.1:<port>:...`) rather than left to ssh's
        // default for two reasons: (1) an unqualified `-L port:...` lets
        // ssh bind `::1` as well as `127.0.0.1`, so `isLoopbackPortFree`'s
        // v4-only probe could pass on a port that's actually taken on v6
        // and kill the whole tunnel via ExitOnForwardFailure; (2) per
        // ssh_config(5), `GatewayPorts` governs the bind address of local
        // (`-L`) forwards, not only remote ones — a user whose own
        // ~/.ssh/config sets `GatewayPorts yes` for unrelated reasons
        // would otherwise have this specific forward bind 0.0.0.0.
        var dashboardArgs: [String] = []
        if let dashboardLocalPort, let remotePort = dashboardRemotePort {
            dashboardArgs = ["-L", "127.0.0.1:\(dashboardLocalPort):127.0.0.1:\(remotePort)"]
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = [
            "-T",
            "-N",
            // Managed relay tunnels must be owned by this subprocess.
            // If the user's ssh_config has ControlMaster/ControlPath
            // enabled, ssh can hand the forward to an existing master
            // connection and exit immediately; the forward may work,
            // but our Process lifetime then looks "down" and the UI
            // shows a false reconnect banner. `-S none` disables
            // multiplexing for this invocation.
            "-S", "none",
            "-o", "ControlMaster=no",
            "-o", "ControlPersist=no",
            // INFO, not ERROR: the one message that explains a tunnel
            // dying mid-session — "Timeout, server not responding." after
            // ServerAliveCountMax — is logged by OpenSSH at INFO, so
            // ERROR threw away the exit reason we most needed. Nothing
            // here reaches the user directly; stderr is drained into a
            // 4 KB tail and only surfaces on the `Tunnel down` line.
            "-o", "LogLevel=INFO",
            "-o", "ExitOnForwardFailure=yes",
            // Bounded on purpose, and bounded BELOW this side's own deadline
            // — see `sshConnectTimeoutSeconds`. Unset, ssh waits out the
            // system TCP timeout, which is long enough that our deadline
            // always fired first and killed the one witness to the failure.
            // The probe paths (`PeerHostDoctor`, `PeerHostReadiness`,
            // `PeerSocketProber`) have always set this; the real tunnel was
            // the only ssh in the app that did not.
            "-o", "ConnectTimeout=\(Self.sshConnectTimeoutSeconds)",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "StreamLocalBindMask=0177",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "BatchMode=no",
        ] + authArgs + [
            "-L", "\(localSockPath):\(remoteSockPath)",
        ] + dashboardArgs + [
            // `--` ends ssh option parsing so the trailing target is
            // always treated positionally, even if it sneaks past the
            // validator above.
            "--",
            sshTarget,
            // `-N` owns the forwarding session and does not need a remote
            // command.
        ]
        let errPipe = Pipe()
        let outPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = outPipe
        proc.standardInput = nil
        // Both pipes are drained for the life of the process. stderr's tail
        // is the diagnostic; stdout is drained defensively for SSH configs
        // that enable a command or banner despite the no-command tunnel.
        let errTail = SSHPipeTail()
        let outTail = SSHPipeTail(limit: 512)
        errTail.attach(errPipe)
        outTail.attach(outPipe)

        // ssh exited — schedule reconnect if the caller still wants
        // the tunnel up. Runs on a background thread; we hop to main
        // for state changes.
        proc.terminationHandler = { [weak self] terminated in
            guard let self else { return }
            self.lock.lock()
            // If `process` no longer points at this proc, somebody
            // else (stop / new spawn) already handled the transition.
            if self.process !== terminated {
                self.lock.unlock()
                return
            }
            self.process = nil
            let stillWants = self.wantsRunning
            self.lock.unlock()
            if stillWants {
                // Carry ssh's own account of its death into `.down`.
                // A bare "ssh exited" cannot distinguish a keepalive
                // timeout under output backpressure from a network drop
                // or a remote reboot, and those want opposite fixes.
                self.scheduleReconnect(
                    reason: Self.exitReason(for: terminated, stderrTail: errTail)
                )
            }
        }

        do {
            try proc.run()
        } catch {
            throw PeerSSHTunnelError.spawnFailed(String(describing: error))
        }

        // A `stop()` on another thread can go terminal between the caller's
        // `wantsRunning` check (`start()` or the reconnect loop) and here. If
        // it did, this ssh has no owner left and must be reaped, not installed.
        guard adoptLaunchedProcess(proc) else { throw CancellationError() }

        let fm = FileManager.default
        let deadline = Date().addingTimeInterval(Self.forwardSocketDeadlineSeconds)
        while !fm.fileExists(atPath: localSockPath) {
            if Date() > deadline {
                // Sampling stderr for only 200 ms produced an EMPTY tail on
                // every timeout in the field, which is how a whole class of
                // tunnel failure stayed undiagnosable. Wait for the pipe's
                // EOF instead, so ssh's last word on the way out is included.
                //
                // `stillRunning` must be read BEFORE the kill (after it, it is
                // always false) and is half the diagnosis on its own: "still
                // running, no stderr" is a slow link, and without that word it
                // reads exactly like a crash.
                let stillRunning = proc.isRunning
                terminateCurrentProcess()
                let detail = errTail.snapshot(waitForEOFUpTo: 1.0, lines: 4)
                throw PeerSSHTunnelError.socketNeverAppeared(
                    "ssh forward never created \(localSockPath) within "
                        + "\(Int(Self.forwardSocketDeadlineSeconds))s (ssh was "
                        + "\(stillRunning ? "still running" : "already gone")); "
                        + "ssh stderr: \(detail.isEmpty ? "<none>" : detail)"
                )
            }
            if !proc.isRunning {
                throw PeerSSHTunnelError.spawnFailed(
                    Self.exitReason(for: proc, stderrTail: errTail)
                )
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }

        if !proc.isRunning {
            throw PeerSSHTunnelError.spawnFailed(
                "ssh exited after creating \(localSockPath); "
                    + Self.exitReason(for: proc, stderrTail: errTail)
            )
        }
    }

    /// One line naming how ssh died and what it said on the way out.
    ///
    /// The exit code alone is nearly useless here — OpenSSH reports almost
    /// every failure as 255 — so the stderr tail is the part that carries
    /// information. `(no stderr)` is itself a signal: it means ssh was
    /// killed rather than having reached its own error path.
    private static func exitReason(for proc: Process, stderrTail: SSHPipeTail) -> String {
        let how = proc.terminationReason == .uncaughtSignal
            ? "ssh killed by signal \(proc.terminationStatus)"
            : "ssh exited with code \(proc.terminationStatus)"
        // 4 lines, not 2: an `ExitOnForwardFailure` bind rejection spans
        // three ("bind: …", "cannot listen to port", "Could not request
        // local forwarding.") and INFO may append a closing line after
        // them. `looksLikeForwardBindFailure` reads this string, so a
        // window too small to hold all three would silently disable the
        // dashboard-forward retry.
        let detail = stderrTail.snapshot(waitForEOFUpTo: 0.2, lines: 4)
        return detail.isEmpty ? "\(how) (no stderr)" : "\(how): \(detail)"
    }

    private func terminateCurrentProcess() {
        lock.lock()
        let p = process
        process = nil
        lock.unlock()
        if !Self.reap(p) {
            RemoteWorkLog.warningOffMain("SSH process did not exit within the termination budget for \(sshTarget)")
        }
    }

    /// Maximum number of consecutive reconnect attempts before the
    /// tunnel transitions to `.failed` and stops trying. The user
    /// surfaces a "Retry" banner action from the controller to
    /// re-arm reconnection — important for permanent-failure cases
    /// (server uninstalled, target user deleted, DNS gone) where the
    /// previous unbounded loop kept spawning ssh forever.
    private static let maxReconnectAttempts = 12

    /// Backoff loop: 1s, 2s, 4s, 8s, 16s, 30s, 30s … capped. Stops
    /// when `wantsRunning` flips false (caller stopped explicitly),
    /// when a respawn succeeds, or when the cap is reached.
    ///
    /// Emits `.down` exactly once when the loop arms, then only
    /// `.reconnecting(attempt:)` per iteration. The previous version
    /// re-emitted `.down` on every retry, which made the controller
    /// re-run `tearDownPeerSessions` for an already-torn-down state
    /// and raced with any work that had started in response to a
    /// transient `.up`. Initial reason carries through to the listener
    /// for richer diagnostics; per-attempt errors are folded into the
    /// `.reconnecting` count rather than re-flapped through `.down`.
    private func scheduleReconnect(reason initialReason: String = "ssh exited") {
        lock.lock()
        if !wantsRunning || restartTask != nil {
            lock.unlock()
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            // One-shot down emission so the controller tears down its
            // per-pane sessions exactly once before we start retrying.
            self.emit(.down(reason: initialReason))
            var attempt = 1
            var lastError: String = initialReason
            let probe = self.backoffReachabilityProbe()
            // A wake left over from the previous loop is not about this one.
            _ = self.takeBackoffWake()
            // Carried across sleeps: a link that returns while an ssh attempt
            // is failing is first seen by the next sleep, and only the earlier
            // refusal says it came back.
            var lastReachable: Bool?
            while !Task.isCancelled, attempt <= Self.maxReconnectAttempts {
                self.emit(.reconnecting(attempt: attempt))
                let delaySec = min(30, 1 << min(attempt - 1, 5))
                let slept = await Self.sleepOutBackoff(
                    seconds: TimeInterval(delaySec),
                    previouslyReachable: lastReachable,
                    probe: probe,
                    takeWake: { [weak self] in self?.takeBackoffWake() ?? true }
                )
                lastReachable = slept.reachable
                if Task.isCancelled { break }
                let stillWants = self.lock.withLock { self.wantsRunning }
                if !stillWants { break }
                do {
                    try await self.spawnOnce()
                    self.emit(.up)
                    self.lock.withLock { self.restartTask = nil }
                    return
                } catch {
                    lastError = String(describing: error)
                    attempt += 1
                }
            }
            // Retries exhausted (or cancelled). Move to a terminal
            // state so the UI can offer an explicit Retry rather than
            // showing "Reconnecting (try N)…" forever.
            let stillWants = self.lock.withLock { () -> Bool in
                self.restartTask = nil
                return self.wantsRunning
            }
            if stillWants && !Task.isCancelled {
                self.emit(.failed(
                    reason: "gave up after \(Self.maxReconnectAttempts) attempts: \(lastError)"
                ))
            }
        }
        restartTask = task
        lock.unlock()
    }

    /// Ends the reconnect loop's current sleep so its next ssh starts now.
    /// For outside evidence that the link is back (the network path changed,
    /// the Mac woke): a pane heartbeat must not call it, or a flapping host
    /// loses its backoff. Returns false when no reconnect loop is running.
    @discardableResult
    func wakeBackoff() -> Bool {
        lock.withLock {
            guard restartTask != nil else { return false }
            backoffWakeRequested = true
            return true
        }
    }

    private func takeBackoffWake() -> Bool {
        lock.withLock {
            let woken = backoffWakeRequested
            backoffWakeRequested = false
            return woken
        }
    }

    /// A TCP connect to the host's first ssh hop, resolved once per outage
    /// with `ssh -G`. nil for a ProxyCommand host, which has no hop to ask.
    private func backoffReachabilityProbe() -> (@Sendable () async -> Bool?) {
        let target = sshTarget
        let port = port
        let resolved = BackoffProbeResolution()
        return {
            let resolution: PeerHostReachabilityProbe.Resolution
            if let cached = resolved.value {
                resolution = cached
            } else {
                resolution = await PeerHostReachabilityProbe.resolve(sshTarget: target, port: port)
                if resolution != .unresolved { resolved.value = resolution }
            }
            guard let hop = resolution.target else { return nil }
            return await PeerHostReachabilityProbe.isReachable(hop, timeout: Self.backoffProbeTimeoutSeconds)
        }
    }

    enum BackoffWake: Equatable {
        case elapsed
        case woken
        case linkReturned
        case cancelled
    }

    struct BackoffSleep: Equatable {
        let wake: BackoffWake
        /// The last probe answer, or the one passed in when none came.
        let reachable: Bool?
    }

    static let backoffPollSeconds: TimeInterval = 0.25
    static let backoffProbeIntervalSeconds: TimeInterval = 2
    static let backoffProbeTimeoutSeconds: TimeInterval = 1.5

    /// A host that stops refusing connects has come back; one that answered
    /// all along is failing for another reason (auth, a dead daemon) and keeps
    /// its backoff, or its ssh would respawn every probe interval.
    nonisolated static func linkReturned(previous: Bool?, current: Bool?) -> Bool {
        previous == false && current == true
    }

    /// Sleeps `seconds` unless woken first. A link that returns while the
    /// loop sleeps used to wait out the rest of a 30-second sleep before ssh
    /// even started; past the router, no network-path change reports it.
    ///
    /// Probing stops once the host answers: the connect question is settled,
    /// and probing on would knock on its ssh port every interval for the
    /// whole retry budget while ssh fails for some other reason.
    nonisolated static func sleepOutBackoff(
        seconds: TimeInterval,
        previouslyReachable: Bool? = nil,
        pollSeconds: TimeInterval = backoffPollSeconds,
        probeIntervalSeconds: TimeInterval = backoffProbeIntervalSeconds,
        probe: (@Sendable () async -> Bool?)?,
        takeWake: () -> Bool
    ) async -> BackoffSleep {
        // Uptime, not the wall clock: a clock set back during the sleep (NTP
        // after a wake, a restored VM) would otherwise stretch it by as much.
        let uptime = { ProcessInfo.processInfo.systemUptime }
        let deadline = uptime() + seconds
        var reachable = previouslyReachable
        var probing = probe != nil && seconds > probeIntervalSeconds && reachable != true
        var nextProbe = uptime()
        while uptime() < deadline {
            if Task.isCancelled { return BackoffSleep(wake: .cancelled, reachable: reachable) }
            if takeWake() { return BackoffSleep(wake: .woken, reachable: reachable) }
            if probing, uptime() >= nextProbe {
                let now = await probe?() ?? nil
                if linkReturned(previous: reachable, current: now) {
                    return BackoffSleep(wake: .linkReturned, reachable: now)
                }
                if let now {
                    reachable = now
                    if now { probing = false }
                }
                nextProbe = uptime() + probeIntervalSeconds
                continue
            }
            let slice = min(pollSeconds, max(0, deadline - uptime()))
            do {
                try await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
            } catch {
                return BackoffSleep(wake: .cancelled, reachable: reachable)
            }
        }
        return BackoffSleep(wake: .elapsed, reachable: reachable)
    }

    private func emit(_ newState: PeerSSHTunnelState) {
        lock.lock()
        state = newState
        if newState == .up { upTransitions += 1 }
        let cb = onStateChange
        lock.unlock()
        report(newState)
        Task { @MainActor [weak self] in
            cb?(newState)
            guard let self else { return }
            NotificationCenter.default.post(
                name: Self.stateDidChangeNotification,
                object: self,
                userInfo: [Self.stateUserInfoKey: newState]
            )
        }
    }

    /// Put every tunnel transition in the Remote Work log.
    ///
    /// This is the one place all of them pass through, and until now the only
    /// trace of a tunnel dying was a banner that a workspace window had to be
    /// open to show and that erased itself three seconds later. A relay that
    /// dropped at 2am and came back left nothing to read in the morning.
    private func report(_ newState: PeerSSHTunnelState) {
        switch newState {
        case .starting:
            RemoteWorkLog.debugOffMain("Tunnel starting → \(sshTarget) (\(remoteSockPath))")
        case .up:
            RemoteWorkLog.infoOffMain("Tunnel up → \(sshTarget)")
        case .down(let reason):
            RemoteWorkLog.infoOffMain("Tunnel down → \(sshTarget): \(reason)")
            PeerFederationSettings.logInputLatencyLifecycle(
                "event=tunnel_down target=\(sshTarget) reason=\(reason)"
            )
        case .reconnecting(let attempt):
            RemoteWorkLog.infoOffMain(
                "Reconnecting to \(sshTarget) — attempt \(attempt) of \(Self.maxReconnectAttempts)"
            )
            PeerFederationSettings.logInputLatencyLifecycle(
                "event=tunnel_reconnecting target=\(sshTarget) attempt=\(attempt)"
            )
        case .failed(let reason):
            RemoteWorkLog.infoOffMain("Tunnel failed → \(sshTarget): \(reason)")
            PeerFederationSettings.logInputLatencyLifecycle(
                "event=tunnel_failed target=\(sshTarget) reason=\(reason)"
            )
        case .stopped:
            RemoteWorkLog.debugOffMain("Tunnel stopped → \(sshTarget)")
        }
    }

    // MARK: - Stale-tunnel sweep

    /// Reap leftover SSH tunnels from a previous crashed app run.
    /// Two failure modes show up after an abnormal exit:
    ///
    /// 1. The local listen socket file is left at `/tmp/tm-peer-ssh-<pid>-<uuid>.sock`
    ///    but its owning ssh subprocess is gone — connect() would fail
    ///    with ECONNREFUSED forever.
    /// 2. The ssh subprocess survives (reparented to launchd) but its
    ///    bind path was already unlinked by a partial `stop()`. lsof
    ///    sees the unix socket, but `connect(path)` returns ENOENT
    ///    because the directory entry is gone — the "ghost socket"
    ///    failure that motivated this sweep.
    ///
    /// Mode 1 we fix by unlinking the orphaned file. Mode 2 we fix by
    /// killing the orphaned ssh PID; the kernel then drops the socket
    /// inode automatically.
    ///
    /// Multi-instance safety: the sweep must NOT touch a sibling
    /// term-mesh app's live tunnels (DEV/STAGING/Release running
    /// side-by-side, tagged debug builds, etc.). The classifier is
    /// "owner PID embedded in the socket filename / argv is no longer
    /// alive" — not just PPID. A sibling's ssh has PPID = sibling's
    /// app PID (alive), so it's preserved. A leftover ssh has PPID =
    /// 1 (launchd) AND its embedded owner PID is dead, so it's
    /// reaped. The owner-PID gate also covers the case where a
    /// sibling's app PID happens to match `getppid()` for our ssh
    /// (impossible in practice — Process.run is a direct fork — but
    /// the owner-PID check is independent of ancestry).
    static func sweepStaleTunnels() {
        // The sweep itself reported nothing, which is why a leak of dozens of
        // orphaned tunnels could run for weeks without a trace. Counting what
        // it saw and what it acted on is the only way to tell "found nothing"
        // apart from "never got here".
        let started = Date()
        var unlinked = 0
        var inspected = 0

        // (a) Orphaned ssh subprocesses: any ssh whose -L argv references
        //     /tmp/tm-peer-ssh-<owner>-<uuid>.sock where <owner> is a
        //     dead PID. PPID is intentionally NOT in the predicate — it
        //     would false-positive a sibling app's child after that
        //     sibling exits (PPID becomes 1) AND mis-classify our own
        //     children if they're enumerated mid-fork.
        let pids = orphanedTunnelPids()
        RemoteWorkLog.infoOffMain(
            pids.isEmpty
                ? "Stale-tunnel sweep: no orphaned ssh tunnels"
                : "Stale-tunnel sweep: reaping \(pids.count) orphaned ssh tunnel(s) — \(pids.map(String.init).joined(separator: ", "))"
        )
        for pid in pids {
            kill(pid, SIGTERM)
        }
        // SIGKILL escalation: ssh that ignores SIGTERM (sleep/wake,
        // mis-configured ProxyCommand, etc.) would otherwise persist
        // across launches because the next-launch sweep just sends
        // another ineffectual SIGTERM. We mirror `stop()`'s 2s grace
        // budget here. Sweep runs on a background queue (see
        // AppDelegate), so Thread.sleep is safe.
        if !pids.isEmpty {
            Thread.sleep(forTimeInterval: 1.5)
            for pid in pids where isPidAlive(pid) {
                kill(pid, SIGKILL)
            }
        }

        // (b) Files on disk, and only after the reaping above. A running
        //     orphan holds its own socket path, so a file pass that went
        //     first skipped every file it was about to free and left them
        //     for some later launch to notice. Unlink only when the
        //     embedded owner PID is gone AND nothing holds the path;
        //     files whose owner is alive (our run, or a sibling
        //     instance's) are preserved even if the lsof state is
        //     unreadable.
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: "/tmp") {
            for name in entries
                where name.hasPrefix("tm-peer-ssh-") && name.hasSuffix(".sock")
            {
                let path = "/tmp/\(name)"
                inspected += 1
                if let owner = ownerPidFromSockName(name), isPidAlive(owner) {
                    continue
                }
                if pidsHoldingPath(path).isEmpty {
                    try? FileManager.default.removeItem(atPath: path)
                    unlinked += 1
                }
            }
        }

        RemoteWorkLog.infoOffMain(
            "Stale-tunnel sweep: inspected \(inspected) socket file(s), unlinked \(unlinked), in \(String(format: "%.1f", Date().timeIntervalSince(started)))s"
        )
    }

    /// Extracts `<owner>` from a basename like
    /// `tm-peer-ssh-<owner>-<uuid>.sock`. Returns nil for legacy
    /// names (`tm-peer-ssh-<uuid>.sock` from older builds) — those
    /// have no owner gate and fall through to the lsof check.
    private static func ownerPidFromSockName(_ name: String) -> pid_t? {
        // "tm-peer-ssh-".count == 12
        let body = name.dropFirst("tm-peer-ssh-".count).dropLast(".sock".count)
        guard let dash = body.firstIndex(of: "-") else { return nil }
        return pid_t(body[body.startIndex..<dash])
    }

    /// Extracts `<owner>` from a `-L` argv field of the form
    /// `/tmp/tm-peer-ssh-<owner>-<uuid>.sock:<remote>`. Returns nil
    /// if the path doesn't match the expected layout.
    private static func ownerPidFromArgv(_ cmd: String) -> pid_t? {
        guard let range = cmd.range(of: "/tmp/tm-peer-ssh-") else { return nil }
        let after = cmd[range.upperBound...]
        guard let dash = after.firstIndex(of: "-") else { return nil }
        return pid_t(after[after.startIndex..<dash])
    }

    /// True iff a process with `pid` exists. Uses signal 0 which
    /// performs the permission/existence check without delivering a
    /// signal. EPERM means the process exists but belongs to another
    /// uid (we still treat it as alive — leave it alone).
    private static func isPidAlive(_ pid: pid_t) -> Bool {
        if pid <= 1 { return false }   // 0/1 are sentinel; never an owner
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Returns PIDs that have the given path open (any fd type),
    /// using `lsof -t -- <path>`. Empty array on lookup failure or
    /// when nothing holds the path.
    private static func pidsHoldingPath(_ path: String) -> [pid_t] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-t", "--", path]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return [] }
        // Same ordering as above. This one's output is a few PIDs today, but
        // the deadlock is a property of the shape, not of the size.
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let s = String(data: data, encoding: .utf8) else { return [] }
        return s.split(whereSeparator: { $0.isNewline })
            .compactMap { pid_t($0) }
    }

    /// Scan all running ssh processes; return PIDs whose -L argv
    /// references a `/tmp/tm-peer-ssh-<owner>-<uuid>.sock` path where
    /// `<owner>` is a dead PID. Live owners (our run or a sibling
    /// term-mesh app instance) are preserved. ssh procs whose argv
    /// uses the legacy unowned filename (no embedded PID) are also
    /// preserved — there's no safe way to attribute them, and they
    /// will eventually be cleaned by `pidsHoldingPath` once they die
    /// on their own.
    private static func orphanedTunnelPids() -> [pid_t] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-Ao", "pid=,command="]
        let out = Pipe()
        proc.standardOutput = out
        // Never an unread Pipe: anything the child writes there would sit in a
        // buffer nobody drains and wedge it exactly like the stdout case below.
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return [] }
        // Drain BEFORE waiting. `ps -Ao` prints ~300KB on an ordinary machine
        // and a pipe holds 64KB, so waiting first blocks ps on a full pipe
        // while we block on ps — the sweep never returned, never reaped
        // anything, and orphaned tunnels accumulated indefinitely. Worse, each
        // leftover tunnel added a line to this very output, so the failure got
        // more certain the more it had already leaked.
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let s = String(data: data, encoding: .utf8) else { return [] }

        var result: [pid_t] = []
        for line in s.split(whereSeparator: { $0.isNewline }) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(separator: " ", maxSplits: 1,
                                      omittingEmptySubsequences: true)
            guard parts.count == 2,
                  let pid = pid_t(parts[0])
            else { continue }
            let cmd = String(parts[1])
            // Require both the ssh executable path AND a tm-peer-ssh-
            // socket path that we know is ours (owner-prefixed). The
            // owner-prefixed match keeps us from ever SIGTERMing a
            // benign ssh whose argv merely contains the substring.
            guard cmd.contains("/usr/bin/ssh"),
                  let owner = ownerPidFromArgv(cmd)
            else { continue }
            if isPidAlive(owner) { continue }   // sibling or self
            result.append(pid)
        }
        return result
    }

    // MARK: - Argument validation

    /// Reject SSH targets that would slip past the `--` separator into
    /// option position. Keeps the input in the union of {ssh-config
    /// alias, `user@host`, `host`, `host:port`-style hostnames}.
    static func validateSshTarget(_ value: String) throws {
        guard !value.isEmpty else {
            throw PeerSSHTunnelError.invalidArgument("SSH target is empty")
        }
        if value.hasPrefix("-") {
            throw PeerSSHTunnelError.invalidArgument(
                "SSH target may not start with '-' (would be parsed as an ssh option)"
            )
        }
        // Newlines / NUL would let a future logging or argv path
        // misinterpret the value. Whitespace inside is suspicious in
        // any standard ssh target.
        let banned: Set<Character> = ["\n", "\r", "\0", " ", "\t"]
        if value.contains(where: { banned.contains($0) }) {
            throw PeerSSHTunnelError.invalidArgument(
                "SSH target contains whitespace or control characters"
            )
        }
    }

    /// Reject ports outside the TCP range. The value is always
    /// formatted via `String(_: Int)` so it can never carry an
    /// option-injection payload; the range check fails fast on
    /// nonsense saved-profile values.
    static func validatePort(_ value: Int) throws {
        guard (1...65535).contains(value) else {
            throw PeerSSHTunnelError.invalidArgument(
                "SSH port must be 1-65535 (got \(value))"
            )
        }
    }

    /// Reject identity-file paths that could be reinterpreted as ssh
    /// options or that don't point at an existing file. `-i`'s value
    /// position makes injection unlikely, but the same posture as the
    /// other argv inputs is kept: no leading '-', no control
    /// characters, absolute after tilde expansion, must exist.
    static func validateIdentityFile(_ value: String) throws {
        guard !value.isEmpty else {
            throw PeerSSHTunnelError.invalidArgument("Identity file path is empty")
        }
        if value.hasPrefix("-") {
            throw PeerSSHTunnelError.invalidArgument(
                "Identity file path may not start with '-'"
            )
        }
        if value.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) {
            throw PeerSSHTunnelError.invalidArgument(
                "Identity file path contains control characters"
            )
        }
        let expanded = (value as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            throw PeerSSHTunnelError.invalidArgument(
                "Identity file path must be absolute (or ~-relative)"
            )
        }
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw PeerSSHTunnelError.invalidArgument(
                "Identity file not found: \(expanded)"
            )
        }
    }

    /// Reject remote socket paths that contain the colon delimiter
    /// used inside `-L local:remote` (or that try to escape via a
    /// leading `-`). A path with a colon would silently rewrite the
    /// forward semantics and route bytes to a different destination.
    static func validateRemoteSockPath(_ value: String) throws {
        guard !value.isEmpty else {
            throw PeerSSHTunnelError.invalidArgument("Remote socket path is empty")
        }
        if value.contains(":") {
            throw PeerSSHTunnelError.invalidArgument(
                "Remote socket path may not contain ':' (collides with -L delimiter)"
            )
        }
        if value.hasPrefix("-") {
            throw PeerSSHTunnelError.invalidArgument(
                "Remote socket path may not start with '-'"
            )
        }
        if value.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) {
            throw PeerSSHTunnelError.invalidArgument(
                "Remote socket path contains control characters"
            )
        }
    }
}
