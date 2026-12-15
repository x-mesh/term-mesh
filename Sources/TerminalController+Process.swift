import AppKit
import Darwin
import Foundation
import os

extension TerminalController {
    // MARK: - Auth Rate Limiting

    /// Rate limiting for password auth attempts
    static let authFailureLock = NSLock()
    static var authFailureCount: Int = 0
    static var authLockoutUntil: Date?
    static let maxAuthAttempts = 5
    static let lockoutDuration: TimeInterval = 30  // 30초 잠금

    /// Check and update rate limit state. Returns error string if locked out, nil if allowed.
    static func checkAndUpdateAuthRateLimit(success: Bool) -> String? {
        authFailureLock.lock()
        defer { authFailureLock.unlock() }

        if success {
            authFailureCount = 0
            authLockoutUntil = nil
            return nil
        }

        // Check existing lockout
        if let lockout = authLockoutUntil, Date() < lockout {
            let remaining = Int(lockout.timeIntervalSinceNow) + 1
            return "Too many failed attempts. Try again in \(remaining)s"
        }

        authFailureCount += 1
        if authFailureCount >= maxAuthAttempts {
            authLockoutUntil = Date().addingTimeInterval(lockoutDuration)
            authFailureCount = 0
        }
        return nil
    }

    // MARK: - Process Ancestry Check

    /// Get the peer PID of a connected Unix domain socket using LOCAL_PEERPID.
    nonisolated func getPeerPid(_ socket: Int32) -> pid_t? {
        var pid: pid_t = 0
        var pidSize = socklen_t(MemoryLayout<pid_t>.size)
        let result = getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidSize)
        if result != 0 || pid <= 0 {
            return nil
        }
        return pid
    }

    /// Check if the peer has the same UID as this process using LOCAL_PEERCRED.
    /// This works even after the peer has disconnected (unlike LOCAL_PEERPID).
    func peerHasSameUID(_ socket: Int32) -> Bool {
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        let result = getsockopt(socket, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen)
        guard result == 0 else { return false }
        return cred.cr_uid == getuid()
    }

    /// Check if `pid` is a descendant of this process by walking the process tree.
    /// Also trusts daemon-spawned processes (headless agents) via trustedDaemonPid.
    func isDescendant(_ pid: pid_t) -> Bool {
        var current = pid
        // Walk up to 128 levels to avoid infinite loops from kernel bugs
        for _ in 0..<128 {
            if current == myPid { return true }
            // Trust daemon-spawned processes (headless agents)
            if trustedDaemonPid > 0 && current == trustedDaemonPid { return true }
            if current <= 1 { return false }
            let parent = parentPid(of: current)
            if parent == current || parent < 0 { return false }
            current = parent
        }
        return false
    }

    /// Get the parent PID of a process using sysctl.
    func parentPid(of pid: pid_t) -> pid_t {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else {
            return -1
        }
        return info.kp_eproc.e_ppid
    }

    /// Controlling terminals of `pid` and of every ancestor up to launchd.
    ///
    /// A caller's own terminal is not enough to find the pane it runs in:
    /// Claude Code runs its Bash tool with no controlling terminal, and shell
    /// wrappers such as kiro-cli-term put the interactive shell on a PTY nested
    /// inside the pane's, while Ghostty reports the pane's outer PTY. Ancestry
    /// is kernel-maintained and every pane's process tree starts at this app,
    /// so no process in another pane has this pane's PTY in its ancestry.
    nonisolated static func ancestorTTYDevices(
        of pid: pid_t,
        parent: (pid_t) -> pid_t?,
        tty: (pid_t) -> UInt32?,
        maxDepth: Int = 32
    ) -> Set<UInt32> {
        var devices: Set<UInt32> = []
        var visited: Set<pid_t> = []
        var current: pid_t? = pid
        while let process = current, process > 1, visited.count < maxDepth,
              visited.insert(process).inserted {
            if let device = tty(process) { devices.insert(device) }
            current = parent(process)
        }
        return devices
    }

    /// A socket peer pinned to one process lifetime. A connection outlives its
    /// connector, so by the time a later command on it is authorized, the bare
    /// pid can name an unrelated process.
    struct SocketCaller: Equatable, Sendable {
        let pid: pid_t
        let startTime: UInt64
    }

    nonisolated static func processStartTime(of pid: pid_t) -> UInt64? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    /// Ancestor terminals of a socket caller, or none once its pid names
    /// another process.
    nonisolated static func callerTTYDevices(
        of caller: SocketCaller,
        startTime: (pid_t) -> UInt64?,
        parent: (pid_t) -> pid_t?,
        tty: (pid_t) -> UInt32?
    ) -> Set<UInt32> {
        guard startTime(caller.pid) == caller.startTime else { return [] }
        return ancestorTTYDevices(of: caller.pid, parent: parent, tty: tty)
    }

    /// Kernel-assigned controlling TTY device for a socket client process.
    /// Unlike an environment variable or RPC parameter, callers cannot forge
    /// this without actually running inside that terminal session.
    nonisolated static func controllingTTYDevice(of pid: pid_t) -> UInt32? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard result == size, info.e_tdev != UInt32.max else { return nil }
        return info.e_tdev
    }

    func start(tabManager: TabManager, socketPath: String, accessMode: SocketControlMode) {
        self.tabManager = tabManager
        self.accessMode = accessMode

        if isRunning {
            if self.socketPath == socketPath && acceptLoopAlive {
                self.accessMode = accessMode
                applySocketPermissions()
                return
            }
            stop()
        }

        self.socketPath = socketPath
        MeshAppRoute.setControlSocket(socketPath)

        // Remove existing socket file
        unlink(socketPath)

        // Create socket
        serverSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverSocket >= 0 else {
            Logger.socket.error("Failed to create socket")
            SocketStatusModel.shared.update(.stopped)
            return
        }

        // Bind to path
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        socketPath.withCString { ptr in
            withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
                let pathBuf = UnsafeMutableRawPointer(pathPtr).assumingMemoryBound(to: CChar.self)
                strcpy(pathBuf, ptr)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(serverSocket, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard bindResult >= 0 else {
            Logger.socket.error("Failed to bind socket")
            close(serverSocket)
            serverSocket = -1
            SocketStatusModel.shared.update(.stopped)
            return
        }

        applySocketPermissions()

        // Listen
        guard listen(serverSocket, 128) >= 0 else {
            Logger.socket.error("Failed to listen on socket")
            close(serverSocket)
            serverSocket = -1
            SocketStatusModel.shared.update(.stopped)
            return
        }

        isRunning = true
        Logger.socket.info("Listening on \(socketPath, privacy: .public)")

        installSocketPathWatcher()

        // Wire batched port scanner results back to workspace state.
        PortScanner.shared.onPortsUpdated = { [weak self] workspaceId, panelId, ports in
            MainActor.assumeIsolated {
                guard let self, let tabManager = self.tabManager else { return }
                guard let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else { return }
                let validSurfaceIds = Set(workspace.panels.keys)
                guard validSurfaceIds.contains(panelId) else { return }
                let nextPorts = Array(Set(ports)).sorted()
                let currentPorts = workspace.surfaceListeningPorts[panelId] ?? []
                guard currentPorts != nextPorts else { return }
                if nextPorts.isEmpty {
                    workspace.surfaceListeningPorts.removeValue(forKey: panelId)
                } else {
                    workspace.surfaceListeningPorts[panelId] = nextPorts
                }
                workspace.recomputeListeningPorts()
            }
        }

        // Accept connections in background thread
        Thread.detachNewThread { [weak self] in
            self?.acceptLoop()
        }

        SocketStatusModel.shared.update(.healthy)
    }

    nonisolated func stop() {
        cancelSocketPathWatcher()
        isRunning = false
        if serverSocket >= 0 {
            close(serverSocket)
            serverSocket = -1
        }
        unlink(socketPath)
        DispatchQueue.main.async {
            SocketStatusModel.shared.update(.stopped)
        }
    }

    /// Re-establish the control socket — used by both the auto-recovery path
    /// (abnormal `acceptLoop` exit) and the manual titlebar restart button.
    ///
    /// Reuses the last-known `tabManager` / `socketPath` / `accessMode` captured
    /// by the previous `start()` call. Always forces a clean restart: the inline
    /// teardown guarantees `start()` does not short-circuit on an already-healthy
    /// socket (so the manual button always does something), and it is done inline
    /// rather than via `stop()` because `stop()`'s async `.stopped` status push
    /// would otherwise land after `start()`'s synchronous `.healthy` push and
    /// clobber the final state. No app restart required.
    func recoverSocket() {
        guard let tabManager else {
            Logger.socket.error("recoverSocket: no tabManager — cannot restart socket")
            return
        }
        Logger.socket.info("recoverSocket: restarting control socket listener")
        cancelSocketPathWatcher()
        isRunning = false
        acceptLoopAlive = false
        if serverSocket >= 0 {
            close(serverSocket)
            serverSocket = -1
        }
        unlink(socketPath)
        start(tabManager: tabManager, socketPath: socketPath, accessMode: accessMode)
    }

    /// Arm a periodic `stat()` poll on `socketPath`. Fires every 2 seconds;
    /// when the path disappears we trigger `recoverSocket()` to re-bind.
    /// Replaces any previously installed watcher. See the property doc on
    /// `socketPathWatcher` for why we poll instead of using a vnode source.
    nonisolated func installSocketPathWatcher() {
        cancelSocketPathWatcher()
        let path = socketPath
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(
            deadline: .now() + .seconds(2),
            repeating: .seconds(2),
            leeway: .milliseconds(500)
        )
        let installedAt = DispatchTime.now().uptimeNanoseconds
        socketPathWatcherInstalledNs = installedAt
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if !self.isRunning { return }
            // Cheapest existence check; avoids a full stat() parse.
            if access(path, F_OK) == 0 { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if now &- self.socketPathWatcherInstalledNs < 2_000_000_000 {
                // Fresh install grace — we shouldn't trip on a transient
                // window between unlink() and bind() in our own start().
                return
            }
            Logger.socket.error(
                "socket watcher: \(path, privacy: .public) missing — recovering"
            )
            Task { @MainActor in
                self.recoverSocket()
            }
        }
        socketPathWatcher = timer
        timer.resume()
    }

    nonisolated func cancelSocketPathWatcher() {
        if let watcher = socketPathWatcher {
            watcher.cancel()
            socketPathWatcher = nil
        }
    }

    func applySocketPermissions() {
        let permissions = mode_t(accessMode.socketFilePermissions)
        if chmod(socketPath, permissions) != 0 {
            Logger.socket.error("Failed to set socket permissions to \(String(permissions, radix: 8), privacy: .public) for \(self.socketPath, privacy: .public)")
        }
    }

    func writeSocketResponse(_ response: String, to socket: Int32) {
        let payload = Data((response + "\n").utf8)
        _ = Self.writeAllSocketBytes(payload) { pointer, count in
            Darwin.write(socket, pointer, count)
        }
    }

    @discardableResult
    nonisolated static func suppressSocketSIGPIPE(_ socket: Int32) -> Bool {
        var enabled: Int32 = 1
        return withUnsafePointer(to: &enabled) {
            setsockopt(
                socket,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                $0,
                socklen_t(MemoryLayout<Int32>.size)
            ) == 0
        }
    }

    @discardableResult
    nonisolated static func writeAllSocketBytes(
        _ bytes: Data,
        using writeBytes: (_ pointer: UnsafeRawPointer, _ count: Int) -> Int
    ) -> Bool {
        bytes.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return true }
            var offset = 0
            while offset < buffer.count {
                let written = writeBytes(
                    baseAddress.advanced(by: offset),
                    buffer.count - offset
                )
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    func passwordAuthRequiredResponse(for command: String) -> String {
        let message = "Authentication required. Send auth <password> first."
        guard command.hasPrefix("{"),
              let data = command.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
            return "ERROR: Authentication required — send auth <password> first"
        }
        let id = dict["id"]
        return v2Error(id: id, code: "auth_required", message: message)
    }

    func passwordLoginV1ResponseIfNeeded(for command: String, authenticated: inout Bool) -> String? {
        let lowered = command.lowercased()
        guard lowered == "auth" || lowered.hasPrefix("auth ") else {
            return nil
        }
        guard SocketControlPasswordStore.hasConfiguredPassword() else {
            return "ERROR: Password mode is enabled but no socket password is configured in Settings."
        }

        let provided: String
        if lowered == "auth" {
            provided = ""
        } else {
            provided = String(command.dropFirst(5))
        }
        guard !provided.isEmpty else {
            return "ERROR: Missing password. Usage: auth <password>"
        }

        // Rate limit check
        Self.authFailureLock.lock()
        if let lockout = Self.authLockoutUntil, Date() < lockout {
            let remaining = Int(lockout.timeIntervalSinceNow) + 1
            Self.authFailureLock.unlock()
            return "ERROR: Too many failed attempts. Try again in \(remaining)s"
        }
        Self.authFailureLock.unlock()

        guard SocketControlPasswordStore.verify(password: provided) else {
            Self.authFailureLock.lock()
            Self.authFailureCount += 1
            if Self.authFailureCount >= Self.maxAuthAttempts {
                Self.authLockoutUntil = Date().addingTimeInterval(Self.lockoutDuration)
                Self.authFailureCount = 0
            }
            Self.authFailureLock.unlock()
            return "ERROR: Invalid password"
        }
        // Success — reset counter
        Self.authFailureLock.lock()
        Self.authFailureCount = 0
        Self.authLockoutUntil = nil
        Self.authFailureLock.unlock()
        authenticated = true
        return "OK: Authenticated"
    }

    func passwordLoginV2ResponseIfNeeded(for command: String, authenticated: inout Bool) -> String? {
        guard command.hasPrefix("{"),
              let data = command.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
            return nil
        }
        let id = dict["id"]
        let method = (dict["method"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard method == "auth.login" else {
            return nil
        }

        guard let params = dict["params"] as? [String: Any],
              let provided = params["password"] as? String else {
            return v2Error(id: id, code: "invalid_params", message: "auth.login requires params.password")
        }

        guard SocketControlPasswordStore.hasConfiguredPassword() else {
            return v2Error(
                id: id,
                code: "auth_unconfigured",
                message: "Password mode is enabled but no socket password is configured in Settings."
            )
        }

        // Rate limit check
        Self.authFailureLock.lock()
        if let lockout = Self.authLockoutUntil, Date() < lockout {
            let remaining = Int(lockout.timeIntervalSinceNow) + 1
            Self.authFailureLock.unlock()
            return v2Error(id: id, code: "rate_limited", message: "Too many failed attempts. Try again in \(remaining)s")
        }
        Self.authFailureLock.unlock()

        guard SocketControlPasswordStore.verify(password: provided) else {
            Self.authFailureLock.lock()
            Self.authFailureCount += 1
            if Self.authFailureCount >= Self.maxAuthAttempts {
                Self.authLockoutUntil = Date().addingTimeInterval(Self.lockoutDuration)
                Self.authFailureCount = 0
            }
            Self.authFailureLock.unlock()
            return v2Error(id: id, code: "auth_failed", message: "Invalid password")
        }
        // Success — reset counter
        Self.authFailureLock.lock()
        Self.authFailureCount = 0
        Self.authLockoutUntil = nil
        Self.authFailureLock.unlock()
        authenticated = true
        return v2Ok(id: id, result: ["authenticated": true])
    }

    func authResponseIfNeeded(for command: String, authenticated: inout Bool) -> String? {
        guard accessMode.requiresPasswordAuth else {
            return nil
        }
        if let v2Response = passwordLoginV2ResponseIfNeeded(for: command, authenticated: &authenticated) {
            return v2Response
        }
        if let v1Response = passwordLoginV1ResponseIfNeeded(for: command, authenticated: &authenticated) {
            return v1Response
        }
        if !authenticated {
            return passwordAuthRequiredResponse(for: command)
        }
        return nil
    }

    nonisolated func acceptLoop() {
        acceptLoopAlive = true
        // Distinguishes a normal exit (stop() set isRunning = false, fd already
        // closed) from an abnormal exit (accept() failed repeatedly and we broke
        // out while the fd is still bound — the "half-dead listener" state).
        var abnormalExit = false
        defer {
            acceptLoopAlive = false
            isRunning = false
            if abnormalExit {
                // The fd is still bound but no thread is calling accept(), so
                // new connections get ECONNREFUSED. Close the leaked fd and
                // restart the listener in place — no app restart needed.
                if serverSocket >= 0 {
                    close(serverSocket)
                    serverSocket = -1
                }
                DispatchQueue.main.async {
                    SocketStatusModel.shared.update(.halfDead)
                    TerminalController.shared.recoverSocket()
                }
            }
        }

        var consecutiveFailures = 0
        while isRunning {
            var clientAddr = sockaddr_un()
            var clientAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)

            let clientSocket = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    accept(serverSocket, sockaddrPtr, &clientAddrLen)
                }
            }

            guard clientSocket >= 0 else {
                if isRunning {
                    consecutiveFailures += 1
                    Logger.socket.error("Accept failed (\(consecutiveFailures, privacy: .public) consecutive)")
                    if consecutiveFailures >= 50 {
                        Logger.socket.error("Too many consecutive accept failures, exiting accept loop")
                        abnormalExit = true
                        break
                    }
                    usleep(10_000) // 10ms backoff
                }
                continue
            }

            consecutiveFailures = 0
            guard Self.suppressSocketSIGPIPE(clientSocket) else {
                Logger.socket.error("Failed to set SO_NOSIGPIPE on accepted client")
                close(clientSocket)
                continue
            }

            // Capture peer PID immediately — before the client can disconnect.
            // ncat --send-only closes the connection right after writing, so by
            // the time a new thread starts the peer may already be gone.
            let peerPid = getPeerPid(clientSocket)

            // Handle client in new thread
            Thread.detachNewThread { [weak self] in
                self?.handleClient(clientSocket, peerPid: peerPid)
            }
        }
    }

}
