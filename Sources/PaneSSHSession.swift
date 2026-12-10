import Darwin
import Foundation
import os

/// The SSH login a local pane is running in its foreground, so a file pasted
/// or dropped into it can follow to that host.
///
/// A pane opened on this Mac stays a local pane after the user types
/// `ssh host` in it: the app has no tunnel of its own to that host, and the
/// remote shell's OSC 7 is refused as untrusted. The pane's foreground process
/// is the one piece of ground truth left, and its argv says where it went.
///
/// The copy runs as a second, separate `/usr/bin/ssh` built from that argv,
/// never through the user's terminal stream. It reads the same ssh config, so
/// a running ControlMaster is reused (with `ControlMaster=no` the client
/// attaches to an existing master and never becomes one, so a password or 2FA
/// login is not asked for again). Without a master, `BatchMode=yes` connects
/// only when keys or the agent can authenticate, and fails instead of
/// prompting where nobody can answer.
///
/// The agent is the pane's: macOS hides the environment of platform binaries
/// such as `/usr/bin/ssh` from other processes, so the pane's shell
/// integration reports its `SSH_AUTH_SOCK` (`report_ssh_auth_sock`). A
/// non-platform ssh (Homebrew OpenSSH) exposes its own, which wins. With
/// neither, the copy uses the app's own `SSH_AUTH_SOCK` or an `IdentityAgent`
/// from the ssh config.
///
/// A second hop typed inside the remote shell is out of reach: this Mac only
/// sees the first ssh process.
enum PaneSSHSession {
    /// Options with a value, per ssh(1). `-o` and friends take the next
    /// argument or the rest of the same one (`-p22`).
    private static let optionsWithValue: Set<Character> = Set("BbcDEeFIiJLlmOoPpQRSWw")
    /// Connection options worth keeping: they decide which host, account,
    /// key, config and jump route the user's login used.
    private static let keptOptionsWithValue: Set<Character> = Set("BbcFIiJlmoPpS")
    private static let keptFlags: Set<Character> = Set("46CKk")
    /// Paths ssh resolves against its own working directory.
    private static let pathOptions: Set<Character> = Set("FIiS")
    /// Invocations that are not a login session: a stdio proxy, a control
    /// command, a config or version query, a forwarding-only connection, or
    /// one that went to the background.
    private static let notASession: Set<Character> = Set("NWOGVQf")

    /// Set first because ssh keeps the first value it gets for an option, so
    /// these win over the user's own `-o` and config. They make the copy a
    /// quiet, non-interactive side channel: no prompt, no new master, no
    /// forwards that would collide with the login's, no TTY and no
    /// RemoteCommand that would replace the transfer command.
    static let sideChannelOptions: [String] = [
        "-o", "BatchMode=yes",
        "-o", "ControlMaster=no",
        "-o", "ConnectTimeout=15",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=4",
        "-o", "ClearAllForwardings=yes",
        "-o", "RequestTTY=no",
        "-o", "RemoteCommand=none",
        "-o", "PermitLocalCommand=no",
        "-o", "ForwardX11=no",
        "-o", "ForwardAgent=no",
    ]

    struct Invocation: Equatable {
        let target: String
        /// The user's connection options, relative paths made absolute.
        let options: [String]
        /// Arguments follow the destination: ssh runs them as a command and
        /// exits instead of opening a shell.
        var hasRemoteCommand = false
    }

    /// The host and connection options of an ssh argv, or nil when it is not
    /// an interactive login this Mac can reach again. `arguments[0]` is the
    /// program name.
    static func parse(arguments: [String], workingDirectory: String?) -> Invocation? {
        var options: [String] = []
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" {
                index += 1
                break
            }
            guard argument.hasPrefix("-"), argument.count > 1 else { break }
            let letters = Array(argument.dropFirst())
            var position = 0
            while position < letters.count {
                let letter = letters[position]
                if notASession.contains(letter) { return nil }
                guard optionsWithValue.contains(letter) else {
                    if keptFlags.contains(letter) { options.append("-\(letter)") }
                    position += 1
                    continue
                }
                var value: String
                if position + 1 < letters.count {
                    value = String(letters[(position + 1)...])
                } else {
                    index += 1
                    guard index < arguments.count else { return nil }
                    value = arguments[index]
                }
                if keptOptionsWithValue.contains(letter) {
                    if pathOptions.contains(letter) {
                        value = absolutePath(value, in: workingDirectory)
                    }
                    options += ["-\(letter)", value]
                }
                break
            }
            index += 1
        }
        guard index < arguments.count else { return nil }
        let target = arguments[index]
        guard RemotePasteTransfer.validTarget(target) else { return nil }
        return Invocation(
            target: target,
            options: options,
            hasRemoteCommand: index + 1 < arguments.count
        )
    }

    private static func absolutePath(_ value: String, in directory: String?) -> String {
        guard !value.hasPrefix("/"), !value.hasPrefix("~"), value != "none",
              let directory, directory.hasPrefix("/") else { return value }
        return directory.hasSuffix("/") ? directory + value : directory + "/" + value
    }

    /// Where a file for this pane should go, from the pane's foreground
    /// process group, or nil when that is not an ssh login.
    ///
    /// The agent socket comes from the ssh process when macOS shows its
    /// environment, else from `reportedAgentSocket`, the value the pane's
    /// shell integration last reported. Neither means the app's own agent.
    static func destination(
        foregroundProcessGroup: UInt64,
        reportedAgentSocket: String? = nil
    ) -> RemotePasteTransfer.Destination? {
        guard let pid = PeerAttachRedraw.signalTarget(foregroundProcessGroup: foregroundProcessGroup),
              let executable = CodexLeaderThreadLocator.executablePath(pid: pid),
              (executable as NSString).lastPathComponent == "ssh",
              let image = CodexLeaderThreadLocator.processImage(pid: pid),
              let invocation = parse(arguments: image.arguments, workingDirectory: workingDirectory(pid: pid))
        else { return nil }
        return RemotePasteTransfer.Destination(
            sshTarget: invocation.target,
            port: nil,
            identityFile: nil,
            options: sideChannelOptions + invocation.options,
            authSocket: agentSocket(processEnvironment: image.environment, reported: reportedAgentSocket),
            usesServiceAccount: false
        )
    }

    /// The agent socket for the side channel: the ssh process's own when it
    /// is readable, else the shell's report. An empty value in the process
    /// environment means the user unset the agent for that ssh on purpose.
    static func agentSocket(processEnvironment: [String: String], reported: String?) -> String? {
        if let own = processEnvironment["SSH_AUTH_SOCK"] { return own.isEmpty ? nil : own }
        return reported
    }

    /// The destination for a pane's live surface, or nil.
    @MainActor
    static func destination(for surface: TerminalSurface?) -> RemotePasteTransfer.Destination? {
        guard let surface, let runtime = surface.surface else { return nil }
        return destination(
            foregroundProcessGroup: ghostty_surface_foreground_pid(runtime),
            reportedAgentSocket: reportedAgentSocket(panelId: surface.id)
        )
    }

    // MARK: - Agent sockets reported by shell integration

    /// The last `SSH_AUTH_SOCK` each pane's shell reported. macOS hides the
    /// environment of `/usr/bin/ssh`, so for an agent started or exported in
    /// the pane's shell this report is the only way the app learns it. Written
    /// from socket threads and read on the main actor, so it is locked rather
    /// than main-actor state: recording a report never waits for the UI.
    private static let reportedAgents = OSAllocatedUnfairLock<[UUID: ReportedAgent]>(initialState: [:])

    /// One pane's last accepted report. A cleared agent stays as an entry
    /// with no path, so a stale report that arrives later cannot bring the
    /// old socket back.
    struct ReportedAgent: Equatable {
        var path: String?
        /// Which shell sent it (its pid) and that shell's report counter.
        /// Shell integration sends reports in the background, so two of
        /// them can arrive out of order; the counter says which is newer.
        var shell: String?
        var sequence: UInt64?
    }

    enum RecordOutcome: Equatable {
        case recorded
        /// Older than the report already accepted from the same shell.
        case stale
        case invalidPath
    }

    /// A bound on the table, so a shell that reports for made-up panel ids
    /// cannot grow it without limit. Far above any real pane count.
    static let reportedAgentLimit = 512

    /// Record `path` as the agent socket of `panelId`'s shell; nil or empty
    /// clears it.
    ///
    /// A report carrying the same `shell` as the accepted one must also carry
    /// a higher `sequence`, or it is stale and ignored. A different shell (a
    /// new shell in the pane, or one nested in it) is accepted as is: its
    /// counter starts over and cannot be compared with the old one's.
    @discardableResult
    static func recordAgentSocket(
        _ path: String?,
        panelId: UUID,
        shell: String? = nil,
        sequence: UInt64? = nil
    ) -> RecordOutcome {
        let value = (path?.isEmpty ?? true) ? nil : path
        if let value, !validAgentSocketPath(value) { return .invalidPath }
        let report = ReportedAgent(path: value, shell: shell, sequence: sequence)
        return reportedAgents.withLock { table in
            if let current = table[panelId], isStale(report, comparedWith: current) { return .stale }
            if table[panelId] == nil, table.count >= reportedAgentLimit {
                table.removeAll()
            }
            table[panelId] = report
            return .recorded
        }
    }

    static func isStale(_ report: ReportedAgent, comparedWith current: ReportedAgent) -> Bool {
        guard let shell = report.shell, shell == current.shell,
              let sequence = report.sequence, let currentSequence = current.sequence
        else { return false }
        return sequence <= currentSequence
    }

    static func reportedAgentSocket(panelId: UUID) -> String? {
        reportedAgents.withLock { $0[panelId]?.path }
    }

    /// An absolute path without control characters, within the Unix socket
    /// path limit's neighbourhood. The socket itself is checked by ssh.
    static func validAgentSocketPath(_ path: String) -> Bool {
        path.hasPrefix("/")
            && path.utf8.count <= 1024
            && !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    private static func workingDirectory(pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }
}

/// Which registered host an ssh login typed into a local pane went to, so the
/// pane can offer to open that host as a relay pane instead.
///
/// A plain ssh session ends with its connection; a relay pane's shell runs on
/// the host and survives one. The pane's shell integration reports each ssh it
/// starts and finishes (`report_ssh_session`); this decides whether the login
/// is a host the user registered. Only a saved profile counts, and only an
/// interactive login: a remote command or a forwarding-only connection is not
/// a shell to keep.
enum SSHRelaySuggestion {
    struct Login: Equatable {
        /// The destination as typed: `user@host` or an ssh-config alias.
        let target: String
        /// `-l user` or `-o User=user`, whichever comes first, as ssh keeps
        /// the first value. It overrides `user@` in the target.
        let loginUser: String?
        /// `-p port` or `-o Port=port`, whichever comes first.
        let port: Int?
        /// Where ssh-config sends this login (`ssh -G`), as the shell
        /// resolved it with the user's own options. nil when not reported.
        var resolved: Resolved? = nil
    }

    /// The account an ssh destination resolves to after ssh-config: what
    /// `ssh -G` prints as `hostname`, `user` and `port`. Two aliases for the
    /// same machine resolve alike.
    struct Resolved: Equatable, Sendable {
        let host: String
        let user: String
        let port: Int
    }

    /// `hostname`, `user` and `port` from `ssh -G` output, or nil when one is
    /// missing.
    static func resolved(fromSSHConfigDump dump: String) -> Resolved? {
        var host: String?
        var user: String?
        var port: Int?
        for line in dump.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = String(parts[1])
            switch parts[0] {
            case "hostname": host = value
            case "user": user = value
            case "port": port = Int(value)
            default: break
            }
        }
        guard let host, !host.isEmpty, let user, !user.isEmpty, let port else { return nil }
        return Resolved(host: host, user: user, port: port)
    }

    /// Resolve a saved profile's target the way ssh would, or nil when ssh
    /// cannot (a target ssh rejects, or no answer within `timeout`).
    /// `configFile` replaces the user's ssh config, for tests.
    /// Blocking: call off the main thread.
    static func resolve(
        sshTarget: String,
        port: Int?,
        configFile: String? = nil,
        timeout: DispatchTimeInterval = .seconds(2)
    ) -> Resolved? {
        guard RemotePasteTransfer.validTarget(sshTarget) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G"]
            + (configFile.map { ["-F", $0] } ?? [])
            + (port.map { ["-p", String($0)] } ?? [])
            + ["--", sshTarget]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        // The dump is a few KB, well inside the pipe buffer, so waiting
        // before reading cannot block ssh. A `Match exec` that hangs can.
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else { return nil }
        return resolved(fromSSHConfigDump: String(decoding: data, as: UTF8.self))
    }

    /// The one profile whose resolved account equals the login's, or nil.
    /// Used when the typed name matched nothing: an alias and the saved
    /// target can name the same machine.
    static func matchingProfile(
        resolved: Resolved,
        in profiles: [(profile: PeerHostProfile, resolved: Resolved?)]
    ) -> PeerHostProfile? {
        let matches = profiles.filter { $0.resolved == resolved }
        return matches.count == 1 ? matches[0].profile : nil
    }

    /// The interactive login an ssh argv opens, or nil when it opens none.
    /// `arguments[0]` is the program name.
    static func login(fromSSHArguments arguments: [String]) -> Login? {
        guard let invocation = PaneSSHSession.parse(arguments: arguments, workingDirectory: nil),
              !invocation.hasRemoteCommand
        else { return nil }
        var loginUser: String?
        var port: Int?
        var index = 0
        while index + 1 < invocation.options.count {
            let value = invocation.options[index + 1]
            switch invocation.options[index] {
            case "-l": loginUser = loginUser ?? value
            case "-p": port = port ?? Int(value)
            case "-o":
                guard let (key, setting) = configOption(value) else { break }
                switch key {
                case "user": loginUser = loginUser ?? setting
                case "port": port = port ?? Int(setting)
                default: break
                }
            default: break
            }
            index += 1
        }
        return Login(target: invocation.target, loginUser: loginUser, port: port)
    }

    /// An `-o` value split into its lowercased keyword and its setting:
    /// `User=deploy`, `user deploy` and `Port = 22` all parse.
    static func configOption(_ value: String) -> (key: String, setting: String)? {
        guard let separator = value.firstIndex(where: { $0 == "=" || $0 == " " || $0 == "\t" }) else {
            return nil
        }
        let key = value[..<separator].lowercased()
        var setting = value[value.index(after: separator)...].drop(while: { $0 == " " || $0 == "\t" })
        if value[separator] != "=", setting.first == "=" {
            setting = setting.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
        }
        return key.isEmpty || setting.isEmpty ? nil : (key, String(setting))
    }

    /// `user@host` split at the last `@`, as ssh does.
    static func split(_ target: String) -> (user: String?, host: String) {
        guard let at = target.lastIndex(of: "@") else { return (nil, target) }
        let user = String(target[..<at])
        return (user.isEmpty ? nil : user, String(target[target.index(after: at)...]))
    }

    /// The saved profile this login reached, or nil when none matches or the
    /// match is ambiguous.
    ///
    /// The host names must be equal, and a user or port that both sides
    /// state must agree: one side leaving a user or port out is ssh-config's
    /// default, which this cannot see. Among those, a profile with the exact
    /// target wins. Two candidates that still disagree (root@h and deploy@h
    /// for a bare `h`, or one target saved twice with different ports) pick
    /// nothing rather than the wrong account.
    static func matchingProfile(for login: Login, in profiles: [PeerHostProfile]) -> PeerHostProfile? {
        let typed = split(login.target)
        let typedUser = login.loginUser ?? typed.user
        let candidates = profiles.filter { profile in
            if let savedPort = profile.sshPort, let port = login.port, savedPort != port { return false }
            let saved = split(profile.sshTarget)
            guard saved.host.caseInsensitiveCompare(typed.host) == .orderedSame else { return false }
            if let savedUser = saved.user, let typedUser, savedUser != typedUser { return false }
            return true
        }
        let exact = candidates.filter { $0.sshTarget == login.target }
        if !exact.isEmpty { return exact.count == 1 ? exact[0] : nil }
        if candidates.count == 1 { return candidates[0] }
        guard let typedUser else { return nil }
        let sameUser = candidates.filter { split($0.sshTarget).user == typedUser }
        return sameUser.count == 1 ? sameUser[0] : nil
    }

    /// One pane's last accepted report, ordered like `report_ssh_auth_sock`:
    /// the shell sends in the background, so an end report can overtake the
    /// start of a login that failed at once.
    private static let lastReports = OSAllocatedUnfairLock<[UUID: PaneSSHSession.ReportedAgent]>(initialState: [:])

    /// Whether this report is still the pane's newest accepted one. The
    /// banner change is applied on main after the report was accepted, so an
    /// end report accepted in between must win over a start report applied
    /// after it.
    static func isNewestReport(panelId: UUID, shell: String?, sequence: UInt64?) -> Bool {
        lastReports.withLock { table in
            table[panelId] == PaneSSHSession.ReportedAgent(path: nil, shell: shell, sequence: sequence)
        }
    }

    /// False when a newer report from the same shell was already accepted.
    static func acceptReport(panelId: UUID, shell: String?, sequence: UInt64?) -> Bool {
        let report = PaneSSHSession.ReportedAgent(path: nil, shell: shell, sequence: sequence)
        return lastReports.withLock { table in
            if let current = table[panelId], PaneSSHSession.isStale(report, comparedWith: current) {
                return false
            }
            if table[panelId] == nil, table.count >= PaneSSHSession.reportedAgentLimit {
                table.removeAll()
            }
            table[panelId] = report
            return true
        }
    }
}
