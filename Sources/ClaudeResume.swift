import Foundation

/// Reopens the Claude session a daemon shell ran when that shell is gone
/// after a reboot or a daemon exit. The bundled plugin's SessionStart hook
/// reports each session; a restore that has to start a new shell starts
/// `claude --resume <id>` in it instead of a bare shell.
///
/// The command line is never taken from the report. The app reads the flags
/// from the reporting process itself and rebuilds the command, because the
/// restore runs it without asking.
enum ClaudeResume {
    static let enabledKey = "claudeResumeAfterRestart"
    static let defaultEnabled = true

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? defaultEnabled
    }

    /// One Claude session a daemon shell ran, saved with the session under
    /// the shell's key.
    struct Record: Codable, Equatable {
        let sessionId: String
        let cwd: String
        let transcriptPath: String?
        /// `claude`, or the absolute path the session was started with.
        let command: String
        let flags: [String]
        /// False when the argv held an option this build cannot classify, so
        /// `flags` is empty and the resume runs without them.
        let flagsComplete: Bool
    }

    // MARK: - Flags

    private enum Arity {
        case none
        case required
        case optional
        case variadic
    }

    /// The options of `claude --help` (2.1.353): how many values each takes,
    /// and whether a resume repeats it. Dropped options pick a session or a
    /// mode that a resumed interactive session must not repeat.
    private static let options: [String: (arity: Arity, keep: Bool)] = {
        var table: [String: (arity: Arity, keep: Bool)] = [:]
        func add(_ names: [String], _ arity: Arity, keep: Bool) {
            for name in names { table[name] = (arity, keep) }
        }
        add([
            "--allow-account-switch", "--allow-dangerously-skip-permissions", "--ax-screen-reader",
            "--bare", "--brief", "--chrome", "--dangerously-skip-permissions",
            "--disable-slash-commands", "--exclude-dynamic-system-prompt-sections",
            "--forward-subagent-text", "--ide", "--include-hook-events", "--include-partial-messages",
            "--no-chrome", "--replay-user-messages", "--restricted", "--safe-mode",
            "--strict-mcp-config", "--verbose",
        ], .none, keep: true)
        add([
            "-c", "--continue", "--fork-session", "-p", "--print", "--bg", "--background",
            "--desktop", "--tmux", "-h", "--help", "-v", "--version", "--no-session-persistence",
        ], .none, keep: false)
        add([
            "--agent", "--agents", "--append-system-prompt", "--append-system-prompt-file",
            "--autocompact", "--debug-file", "--effort", "--fallback-model", "--input-format",
            "--json-schema", "--max-budget-usd", "--model", "-n", "--name", "--output-format",
            "--permission-mode", "--permission-prompts", "--permission-prompt-tool", "--plugin-dir",
            "--plugin-url", "--remote-control-session-name-prefix", "--setting-sources",
            "--settings", "--system-prompt", "--system-prompt-file", "--system-prompt-snapshot",
        ], .required, keep: true)
        add(["--session-id", "--environment"], .required, keep: false)
        add(["-d", "--debug", "--prompt-suggestions", "--remote-control"], .optional, keep: true)
        add(["-r", "--resume", "--cloud", "--from-pr", "--teleport", "-w", "--worktree"], .optional, keep: false)
        add([
            "--add-dir", "--allowedTools", "--allowed-tools", "--betas", "--disallowedTools",
            "--disallowed-tools", "--file", "--mcp-config", "--tools",
        ], .variadic, keep: true)
        return table
    }()

    struct ResumeCommand: Equatable {
        let command: String
        let flags: [String]
        let complete: Bool
    }

    /// The command and flags a resume of the session `argv` started repeats,
    /// or nil when `argv` is not Claude's. Positional words — a first prompt
    /// — are dropped: repeated with `--resume` they would be sent as a new
    /// message. An option the table does not know makes the value of the
    /// next word unknowable, so then no flags are kept at all.
    static func resumeCommand(argv: [String], fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> ResumeCommand? {
        guard let first = argv.first else { return nil }
        var rest = Array(argv.dropFirst())
        let command: String
        let name = (first as NSString).lastPathComponent
        if name == "claude" {
            // A path into Claude's own version store changes with every
            // update; the login shell finds the current one.
            if first.hasPrefix("/"), !first.contains("/claude/versions/"), fileExists(first) {
                command = first
            } else {
                command = "claude"
            }
        } else if name == "node" || name == "bun",
                  let script = rest.first, script.contains("claude") {
            rest.removeFirst()
            command = "claude"
        } else {
            return nil
        }

        var kept: [String] = []
        var index = 0
        while index < rest.count {
            let word = rest[index]
            index += 1
            if word == "--" { break }
            guard word.hasPrefix("-"), word.count > 1 else { continue }
            let optionName = word.split(separator: "=", maxSplits: 1).first.map(String.init) ?? word
            guard let option = options[optionName] else {
                return ResumeCommand(command: command, flags: [], complete: false)
            }
            var words = [word]
            if !word.contains("=") {
                switch option.arity {
                case .none:
                    break
                case .required:
                    if index < rest.count {
                        words.append(rest[index])
                        index += 1
                    }
                case .optional:
                    if index < rest.count, !rest[index].hasPrefix("-") {
                        words.append(rest[index])
                        index += 1
                    }
                case .variadic:
                    while index < rest.count, !rest[index].hasPrefix("-") {
                        words.append(rest[index])
                        index += 1
                    }
                }
            }
            if option.keep { kept.append(contentsOf: words) }
        }
        return ResumeCommand(command: command, flags: kept, complete: true)
    }

    // MARK: - Reports

    enum ReportError: Error, Equatable, CustomStringConvertible {
        case missing(String)
        case invalidSessionId
        case relativeDirectory
        case processUnreadable
        case wrongPane
        case notClaude

        var description: String {
            switch self {
            case .missing(let field): return "missing \(field)"
            case .invalidSessionId: return "session_id is not a UUID"
            case .relativeDirectory: return "cwd is not an absolute path"
            case .processUnreadable: return "claude_pid cannot be read"
            case .wrongPane: return "claude_pid does not run in surface_id"
            case .notClaude: return "claude_pid is not Claude Code"
            }
        }
    }

    /// The record a SessionStart report makes, or why there is none. The
    /// reporting process has to run in the pane the report names: its own
    /// environment says so, which a report alone cannot fake.
    static func record(
        from params: [String: Any],
        image: (pid_t) -> CodexLeaderThreadLocator.ProcessImage? = CodexLeaderThreadLocator.processImage(pid:)
    ) -> Result<(handle: String, record: Record), ReportError> {
        guard let handle = (params["surface_id"] as? String)?.lowercased(), !handle.isEmpty else {
            return .failure(.missing("surface_id"))
        }
        guard let sessionId = params["session_id"] as? String else { return .failure(.missing("session_id")) }
        guard UUID(uuidString: sessionId) != nil else { return .failure(.invalidSessionId) }
        guard let cwd = params["cwd"] as? String else { return .failure(.missing("cwd")) }
        guard cwd.hasPrefix("/") else { return .failure(.relativeDirectory) }
        let pidValue = (params["claude_pid"] as? Int) ?? (params["claude_pid"] as? String).flatMap { Int($0) }
        // A value pid_t cannot hold would trap in the conversion.
        guard let pidValue, pidValue > 0, let pid = pid_t(exactly: pidValue) else {
            return .failure(.missing("claude_pid"))
        }
        guard let process = image(pid) else { return .failure(.processUnreadable) }
        guard process.environment["TERMMESH_SURFACE_ID"]?.lowercased() == handle else {
            return .failure(.wrongPane)
        }
        guard let resume = resumeCommand(argv: process.arguments) else { return .failure(.notClaude) }
        let transcript = (params["transcript_path"] as? String).flatMap { $0.hasPrefix("/") ? $0 : nil }
        return .success((handle, Record(
            sessionId: sessionId.lowercased(),
            cwd: cwd,
            transcriptPath: transcript,
            command: resume.command,
            flags: resume.flags,
            flagsComplete: resume.complete
        )))
    }

    /// SessionEnd reasons that mean the user left Claude. Measured with
    /// Claude Code 2.1.353: `/exit` and Ctrl+C twice send
    /// `prompt_input_exit`; SIGHUP, SIGTERM and a closed terminal — what an
    /// app quit, a daemon exit and a reboot do — send `other`, and that
    /// session is the one to reopen.
    static func endsRecord(reason: String) -> Bool {
        reason == "prompt_input_exit" || reason == "logout"
    }

    // MARK: - Restore

    enum Plan: Equatable {
        case none
        case resume(Record)
        case shellOnly(reason: String)
    }

    /// What a restore does with `record` when it has to start a new shell.
    static func plan(
        record: Record?,
        enabled: Bool,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        isDirectory: (String) -> Bool = { path in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
        }
    ) -> Plan {
        guard let record else { return .none }
        guard enabled else { return .shellOnly(reason: "disabled") }
        // A session that never got a prompt has no transcript: nothing to
        // reopen, and nothing went wrong.
        guard let transcript = record.transcriptPath, fileExists(transcript) else {
            return .shellOnly(reason: "no_transcript")
        }
        guard isDirectory(record.cwd) else { return .shellOnly(reason: "missing_directory") }
        return .resume(record)
    }

    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The arguments of the login shell that runs the resume and then stays
    /// as the pane's shell. `-i` reads the rc files that put `claude` on the
    /// PATH. Every word is quoted, so the shell parses none of the session's
    /// values.
    static func shellArguments(for record: Record, shell: String) -> [String] {
        let words = [record.command, "--resume", record.sessionId] + record.flags
        let line = words.map(quoted).joined(separator: " ")
        // Without the session's directory Claude would reopen it elsewhere;
        // then the pane keeps only the shell.
        return ["-l", "-i", "-c", "cd \(quoted(record.cwd)) 2>/dev/null && \(line); exec \(quoted(shell)) -l"]
    }

    /// `spec` as the daemon gets it: the resume replaces the bare shell. The
    /// pane keeps the bare spec; this one only starts the shell.
    static func prepared(_ spec: PeerRunnerSurfaceSpec, plan: Plan, shell: String = DaemonOwnedPanes.loginShell()) -> PeerRunnerSurfaceSpec {
        guard case .resume(let record) = plan else { return spec }
        var prepared = spec
        prepared.executable = shell
        prepared.args = shellArguments(for: record, shell: shell)
        return prepared
    }

    // MARK: - What a restore did

    /// What happened to a pane's shell on its last restore, for the banner
    /// and for `claude.resume.status`.
    struct Outcome: Equatable {
        enum State: String {
            /// The daemon still ran the shell; Claude in it never stopped.
            case reattached
            /// A new shell started and no Claude session was recorded.
            case newShell = "new_shell"
            /// A new shell started with `claude --resume`.
            case resumed
            /// A new shell started bare though a session was recorded.
            case shellOnly = "shell_only"
        }
        let state: State
        let reason: String?
        let sessionId: String?
        let cwd: String?
    }

    static func outcome(plan: Plan, fresh: Bool) -> Outcome {
        guard fresh else { return Outcome(state: .reattached, reason: nil, sessionId: nil, cwd: nil) }
        switch plan {
        case .none:
            return Outcome(state: .newShell, reason: nil, sessionId: nil, cwd: nil)
        case .resume(let record):
            return Outcome(state: .resumed, reason: nil, sessionId: record.sessionId, cwd: record.cwd)
        case .shellOnly(let reason):
            return Outcome(state: .shellOnly, reason: reason, sessionId: nil, cwd: nil)
        }
    }

    /// The banner a restore shows, or nil. A session without a transcript
    /// had nothing to reopen, so it gets none.
    static func bannerText(for outcome: Outcome) -> String? {
        switch outcome.state {
        case .resumed:
            let directory = (outcome.cwd as NSString?)?.abbreviatingWithTildeInPath ?? ""
            return LanguageSettings.localized("Reopened the previous Claude session") + " · " + directory
        case .shellOnly:
            switch outcome.reason {
            case "missing_directory":
                return LanguageSettings.localized("Could not reopen the previous Claude session: its directory is gone")
            default:
                return nil
            }
        case .reattached, .newShell:
            return nil
        }
    }
}

/// Recorded Claude sessions, keyed by the daemon shell's key, and what the
/// last restore did per pane. Reports arrive on the socket thread and change
/// the record there, before the hook gets its answer, so a save or a quit
/// right after it cannot miss the change; the maps sit behind a lock.
final class ClaudeResumeStore: @unchecked Sendable {
    static let shared = ClaudeResumeStore()

    private let lock = NSLock()
    private var records: [String: ClaudeResume.Record] = [:]
    /// Reports from a shell whose pane is not mapped yet: the resumed Claude
    /// can report before the restore adopts its pane.
    private var pendingByHandle: [String: ClaudeResume.Record] = [:]
    /// The shell key each adopted pane's handle stands for.
    private var keyByHandle: [String: String] = [:]
    private var outcomes: [UUID: ClaudeResume.Outcome] = [:]

    func record(forKey key: String) -> ClaudeResume.Record? {
        lock.lock(); defer { lock.unlock() }
        return records[key]
    }

    func set(_ record: ClaudeResume.Record?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        records[key] = record
    }

    /// The key of a record for a shell the app runs itself, by its pane. That
    /// shell ends with the app; the next launch starts a daemon shell in its
    /// tab, and the record moves to that shell's key (`moveAppShellRecord`).
    static func appShellKey(panel handle: String) -> String { "app-panel:" + handle.lowercased() }

    /// The same record as a session saves it: panes get new ids on a
    /// restore, tabs keep theirs.
    static func appShellKey(tab tabID: String) -> String { "app-tab:" + tabID.lowercased() }

    static func isAppShellHandle(_ handle: String) -> Bool { UUID(uuidString: handle) != nil }

    /// File a SessionStart report under the shell `handle` shows. True when
    /// that shell is known; otherwise the report waits for `bind`.
    @discardableResult
    func accept(_ record: ClaudeResume.Record, handle: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if Self.isAppShellHandle(handle) {
            records[Self.appShellKey(panel: handle)] = record
            return true
        }
        guard let key = keyByHandle[handle] else {
            pendingByHandle[handle] = record
            return false
        }
        records[key] = record
        return true
    }

    /// Note that `handle` shows the shell `key`, and move a report held for
    /// it there. True when a report was held.
    @discardableResult
    func bind(handle: String, key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        keyByHandle[handle] = key
        guard let record = pendingByHandle.removeValue(forKey: handle) else { return false }
        records[key] = record
        return true
    }

    /// Forget `sessionId` wherever it is recorded for `handle`.
    @discardableResult
    func end(sessionId: String, handle: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var removed = false
        if pendingByHandle[handle]?.sessionId == sessionId {
            pendingByHandle[handle] = nil
            removed = true
        }
        if let key = keyByHandle[handle], records[key]?.sessionId == sessionId {
            records[key] = nil
            removed = true
        }
        let appKey = Self.appShellKey(panel: handle)
        if records[appKey]?.sessionId == sessionId {
            records[appKey] = nil
            removed = true
        }
        return removed
    }

    /// Records of the app's own shells as a session saves them, by tab id.
    /// `panelByTab` maps each such tab to its pane.
    func savedAppShells(panelByTab: [String: String]) -> [String: ClaudeResume.Record] {
        lock.lock(); defer { lock.unlock() }
        var saved: [String: ClaudeResume.Record] = [:]
        for (tabID, panelID) in panelByTab {
            if let record = records[Self.appShellKey(panel: panelID)] {
                saved[Self.appShellKey(tab: tabID)] = record
            }
        }
        return saved
    }

    /// Hand the record saved for the app shell in `tabID` to the daemon
    /// shell `key` a restore starts in that tab.
    func moveAppShellRecord(tab tabID: String, toKey key: String) {
        lock.lock(); defer { lock.unlock() }
        guard let record = records.removeValue(forKey: Self.appShellKey(tab: tabID)) else { return }
        records[key] = record
    }

    /// Undo `moveAppShellRecord` when the daemon shell `key` never came and
    /// the app runs a shell in `panel` instead: the session was not reopened,
    /// so the next save keeps it for the next launch.
    func returnRecordToAppShell(fromKey key: String, panel panelID: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard let record = records.removeValue(forKey: key) else { return }
        records[Self.appShellKey(panel: panelID.uuidString)] = record
    }

    /// Records for the shells in `keys`, as a session saves them.
    func saved(forKeys keys: some Sequence<String>) -> [String: ClaudeResume.Record] {
        lock.lock(); defer { lock.unlock() }
        var saved: [String: ClaudeResume.Record] = [:]
        for key in keys { saved[key] = records[key] }
        return saved
    }

    func load(_ saved: [String: ClaudeResume.Record]) {
        lock.lock(); defer { lock.unlock() }
        records.merge(saved) { current, _ in current }
    }

    func setOutcome(_ outcome: ClaudeResume.Outcome?, forPanel panelID: UUID) {
        lock.lock(); defer { lock.unlock() }
        outcomes[panelID] = outcome
    }

    func outcome(forPanel panelID: UUID) -> ClaudeResume.Outcome? {
        lock.lock(); defer { lock.unlock() }
        return outcomes[panelID]
    }

    func snapshot() -> (records: [String: ClaudeResume.Record], pending: Int, outcomes: [UUID: ClaudeResume.Outcome]) {
        lock.lock(); defer { lock.unlock() }
        return (records, pendingByHandle.count, outcomes)
    }
}

extension ClaudeResumeStore {
    /// Save the session soon after a record of the shell `handle` shows
    /// changed: the record matters exactly when the app does not get to save
    /// again — a reboot or a crash.
    @MainActor
    static func saveSoon(forHandle handle: String) {
        guard let panelID = UUID(uuidString: handle) ?? DaemonOwnedPanes.panelID(forSurfaceHandle: handle),
              let located = AppDelegate.shared?.locateSurface(surfaceId: panelID),
              let workspace = located.tabManager.tabs.first(where: { $0.id == located.workspaceId })
        else { return }
        workspace.onCurrentDirectoryChange?()
    }
}
