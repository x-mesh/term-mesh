import Darwin
import Foundation

/// What a codex rollout line says about background terminals.
///
/// `exec_command` hands a command back to the model once its yield runs out.
/// Its result then carries the exec session's `session_id` instead of an
/// `exit_code`, and that session ends with an `item_completed`
/// `CommandExecution` whose `process_id` is the same id. A command that
/// finishes inside its yield gets an `exit_code` and is foreground work. In
/// code mode the model's script decides how results are printed, so one
/// output can hold several, nested anywhere.
enum CodexRolloutEvent: Equatable {
    case backgrounded(sessionID: String, callID: String?, reportedAt: Date, wallTime: TimeInterval)
    case completed(sessionID: String, command: String, endedAt: Date, succeeded: Bool, exitCode: Int?)
    case execCall(callID: String, command: String?, at: Date)

    static func parse(line: Data, fallback: Date) -> [CodexRolloutEvent] {
        guard line.range(of: Data("exec_command".utf8)) != nil
                || line.range(of: Data("session_id".utf8)) != nil
                || line.range(of: Data("CommandExecution".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = object["payload"] as? [String: Any] else { return [] }
        let timestamp = (object["timestamp"] as? String).flatMap(parseTimestamp) ?? fallback
        switch (object["type"] as? String, payload["type"] as? String) {
        case ("event_msg", "item_completed"):
            return completion(payload).map { [$0] } ?? []
        case ("response_item", "custom_tool_call_output"), ("response_item", "function_call_output"):
            return backgrounded(payload, at: timestamp)
        case ("response_item", "custom_tool_call"):
            guard let callID = payload["call_id"] as? String,
                  let script = payload["input"] as? String, script.contains("exec_command") else { return [] }
            return [.execCall(callID: callID, command: codeModeCommand(script), at: timestamp)]
        case ("response_item", "function_call"):
            guard payload["name"] as? String == "exec_command",
                  let callID = payload["call_id"] as? String else { return [] }
            let arguments = (payload["arguments"] as? String)?.data(using: .utf8)
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            return [.execCall(callID: callID, command: arguments?["cmd"] as? String, at: timestamp)]
        default:
            return []
        }
    }

    private static func completion(_ payload: [String: Any]) -> CodexRolloutEvent? {
        guard let item = payload["item"] as? [String: Any],
              item["type"] as? String == "CommandExecution",
              let sessionID = item["process_id"] as? String,
              let argv = item["command"] as? [String],
              let completed = payload["completed_at_ms"] as? Double else { return nil }
        let exitCode = item["exit_code"] as? Int
        return .completed(
            sessionID: sessionID,
            command: CodexExecCommand.normalized(argv),
            endedAt: Date(timeIntervalSince1970: completed / 1000),
            succeeded: exitCode.map { $0 == 0 } ?? (item["status"] as? String == "completed"),
            exitCode: exitCode
        )
    }

    private static func backgrounded(_ payload: [String: Any], at timestamp: Date) -> [CodexRolloutEvent] {
        let texts: [String]
        if let output = payload["output"] as? String {
            texts = [output]
        } else if let parts = payload["output"] as? [[String: Any]] {
            texts = parts.compactMap { $0["text"] as? String }
        } else {
            return []
        }
        let callID = payload["call_id"] as? String
        return texts.flatMap { text -> [CodexRolloutEvent] in
            guard text.contains("\"session_id\""), let data = text.data(using: .utf8),
                  let decoded = try? JSONSerialization.jsonObject(with: data) else { return [] }
            return execResults(in: decoded).map { sessionID, wallTime in
                .backgrounded(sessionID: sessionID, callID: callID, reportedAt: timestamp, wallTime: wallTime)
            }
        }
    }

    /// Every `exec_command` result still running, at any depth.
    private static func execResults(in value: Any) -> [(String, TimeInterval)] {
        if let object = value as? [String: Any] {
            if object["exit_code"] == nil,
               let wallTime = object["wall_time_seconds"] as? Double,
               let sessionID = object["session_id"] as? Int {
                return [(String(sessionID), wallTime)]
            }
            return object.values.flatMap(execResults(in:))
        }
        if let array = value as? [Any] { return array.flatMap(execResults(in:)) }
        return []
    }

    /// A code-mode script names its command in a JS object literal. Only a
    /// script with a single `exec_command` names it unambiguously.
    static func codeModeCommand(_ script: String) -> String? {
        guard script.components(separatedBy: "exec_command").count == 2,
              let regex = try? NSRegularExpression(pattern: #"\bcmd\s*:\s*"((?:[^"\\]|\\.)*)""#),
              let match = regex.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)),
              let range = Range(match.range(at: 1), in: script) else { return nil }
        let literal = "\"" + script[range] + "\""
        return (try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: .fragmentsAllowed)) as? String
    }

    private static func parseTimestamp(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}

enum CodexExecCommand {
    /// codex runs every command as `<shell> -lc <command>`; a shell that has
    /// a single command to run replaces itself with it, so the live process
    /// can show either form.
    static func normalized(_ argv: [String]) -> String {
        if argv.count >= 3, ["-lc", "-c"].contains(argv[1]),
           ["sh", "bash", "zsh", "dash", "fish"].contains((argv[0] as NSString).lastPathComponent) {
            return argv[2]
        }
        return argv.joined(separator: " ")
    }
}

/// A command codex is running: a child it started in a session of its own.
struct CodexExecProcess: Equatable {
    let pid: pid_t
    let startedAt: Date
    let command: String
}

/// A live interactive codex TUI that owns its thread, and the pane it runs in.
struct CodexPaneSession: Equatable {
    let surfaceID: UUID
    let pid: pid_t
    let startedAt: Date
    let rolloutPaths: [String]
    let execs: [CodexExecProcess]
}

/// The background terminals of one codex session in a pane.
struct CodexBackgroundTracker {
    /// Slack around the span in which the rollout says a command started.
    static let processMatchTolerance: TimeInterval = 2
    static let maxRetainedEnded = 20
    static let maxRememberedCalls = 64

    private struct Call { let id: String; let command: String?; let at: Date }

    private(set) var tasks: [AgentBackgroundTask] = []
    private var processes: [String: CodexExecProcess] = [:]
    /// When each running terminal's process can have started.
    private var startWindows: [String: ClosedRange<Date>] = [:]
    private var unnamed: Set<String> = []
    private var calls: [Call] = []

    /// Rollout lines from before this codex started belong to a run that is
    /// over, whatever they left open.
    mutating func ingest(line: Data, sessionStartedAt: Date, now: Date) {
        for event in CodexRolloutEvent.parse(line: line, fallback: now) {
            apply(event, sessionStartedAt: sessionStartedAt)
        }
    }

    mutating func apply(_ event: CodexRolloutEvent, sessionStartedAt: Date) {
        switch event {
        case let .execCall(callID, command, at):
            calls.append(Call(id: callID, command: command, at: at))
            if calls.count > Self.maxRememberedCalls { calls.removeFirst() }
        case let .backgrounded(sessionID, callID, reportedAt, wallTime):
            let id = Self.taskID(sessionID)
            let call = callID.flatMap { callID in calls.last { $0.id == callID } }
            let startedAt = call?.at ?? reportedAt.addingTimeInterval(-wallTime)
            guard startedAt >= sessionStartedAt.addingTimeInterval(-Self.processMatchTolerance),
                  !tasks.contains(where: { $0.id == id }) else { return }
            let command = call?.command
            if command == nil { unnamed.insert(id) }
            startWindows[id] = startedAt.addingTimeInterval(-Self.processMatchTolerance)...reportedAt
                .addingTimeInterval(Self.processMatchTolerance)
            tasks.append(AgentBackgroundTask(
                id: id, runID: nil, taskType: "codex_exec", subagentType: nil,
                description: command ?? "background terminal \(sessionID)", status: .running,
                startedAt: startedAt, endedAt: nil, outputPath: nil, summary: nil
            ))
        case let .completed(sessionID, command, endedAt, succeeded, exitCode):
            guard let index = tasks.firstIndex(where: { $0.id == Self.taskID(sessionID) && $0.isRunning }) else { return }
            unnamed.remove(tasks[index].id)
            tasks[index].description = command
            tasks[index].status = succeeded ? .completed : .failed
            tasks[index].endedAt = endedAt
            tasks[index].summary = exitCode.map { "exit \($0)" }
        }
        settle()
    }

    /// Pairs each running terminal with the child process that runs it, so a
    /// codex that dies can be told apart from the commands it leaves behind.
    /// A terminal reported without its command takes the process's, when
    /// only one process can be it.
    mutating func observe(execs: [CodexExecProcess]) {
        var unclaimed = execs.filter { exec in !processes.values.contains { $0.pid == exec.pid } }
        for index in tasks.indices where tasks[index].isRunning && processes[tasks[index].id] == nil {
            let id = tasks[index].id
            guard let window = startWindows[id] else { continue }
            let near = unclaimed.filter { window.contains($0.startedAt) }.sorted { $0.startedAt < $1.startedAt }
            let named = near.first { $0.command == tasks[index].description }
            guard let exec = named ?? near.first else { continue }
            processes[id] = exec
            unclaimed.removeAll { $0.pid == exec.pid }
            let rivals = tasks.filter { $0.isRunning && startWindows[$0.id]?.contains(exec.startedAt) == true }
            if named == nil, execs.filter({ window.contains($0.startedAt) }).count == 1, rivals.count == 1,
               unnamed.remove(id) != nil {
                tasks[index].description = exec.command
            }
        }
    }

    /// A codex that exits cleanly ends its commands with it. One that is
    /// killed leaves them running under launchd, out of sight: those are
    /// lost, as is any terminal whose process was never seen.
    mutating func sessionEnded(now: Date, isRunning: (CodexExecProcess) -> Bool) {
        for index in tasks.indices where tasks[index].isRunning {
            let gone = processes[tasks[index].id].map { !isRunning($0) } ?? false
            tasks[index].status = gone ? .stopped : .lost
            tasks[index].endedAt = now
        }
        settle()
    }

    private static func taskID(_ sessionID: String) -> String { "codex-exec-\(sessionID)" }

    private mutating func settle() {
        let running = Set(tasks.filter(\.isRunning).map(\.id))
        processes = processes.filter { running.contains($0.key) }
        startWindows = startWindows.filter { running.contains($0.key) }
        unnamed = unnamed.intersection(running)
        let overflow = tasks.filter { !$0.isRunning }.count - Self.maxRetainedEnded
        if overflow > 0 {
            let oldest = Set(tasks.filter { !$0.isRunning }
                .sorted { ($0.endedAt ?? $0.startedAt) < ($1.endedAt ?? $1.startedAt) }
                .prefix(overflow).map(\.id))
            tasks.removeAll { oldest.contains($0.id) }
        }
        tasks.sort { a, b in
            if a.isRunning != b.isRunning { return a.isRunning }
            return a.startedAt > b.startedAt
        }
    }
}

/// Finds codex TUIs started in a pane that run their thread themselves, which
/// is what term-mesh's codex wrapper asks for with `--no-daemon`. A TUI on the
/// shared app-server daemon runs its commands as the daemon's children, where
/// nothing ties them to a pane, so it is not reported.
enum CodexPaneSessionDiscovery {
    static func liveSessions() -> [CodexPaneSession] {
        CodexLeaderThreadLocator.codexPids().compactMap(session(pid:))
    }

    static func session(pid: pid_t) -> CodexPaneSession? {
        guard let image = CodexLeaderThreadLocator.processImage(pid: pid),
              let surface = (image.environment["TERMMESH_SURFACE_ID"] ?? image.environment["CMUX_SURFACE_ID"])
                .flatMap(UUID.init(uuidString:)),
              !CodexLeaderThreadLocator.isCodexService(arguments: image.arguments),
              let started = TerminalController.processStartTime(of: pid) else { return nil }
        let rollouts = rolloutPaths(inOpenPaths: CodexLeaderThreadLocator.openVnodePaths(pid: pid))
        guard !rollouts.isEmpty else { return nil }
        return CodexPaneSession(
            surfaceID: surface, pid: pid, startedAt: date(fromMicroseconds: started),
            rolloutPaths: rollouts, execs: execs(of: pid)
        )
    }

    /// The same process, not a later one given its pid.
    static func isRunning(_ exec: CodexExecProcess) -> Bool {
        guard let started = TerminalController.processStartTime(of: exec.pid) else { return false }
        return abs(date(fromMicroseconds: started).timeIntervalSince(exec.startedAt)) < 1
    }

    static func rolloutPaths(inOpenPaths paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { path in
            let name = (path as NSString).lastPathComponent
            return name.hasPrefix("rollout-") && name.hasSuffix(".jsonl")
                && path.contains("/sessions/") && seen.insert(path).inserted
        }
    }

    private static func date(fromMicroseconds value: UInt64) -> Date {
        Date(timeIntervalSince1970: Double(value) / 1_000_000)
    }

    /// codex starts each command as the leader of a new session; its own
    /// helpers and MCP servers stay in the TUI's.
    private static func execs(of parent: pid_t) -> [CodexExecProcess] {
        childPids(of: parent).compactMap { child in
            guard getsid(child) == child,
                  let started = TerminalController.processStartTime(of: child),
                  let image = CodexLeaderThreadLocator.processImage(pid: child) else { return nil }
            return CodexExecProcess(
                pid: child,
                startedAt: date(fromMicroseconds: started),
                command: CodexExecCommand.normalized(image.arguments)
            )
        }
    }

    private static func childPids(of parent: pid_t) -> [pid_t] {
        let bytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(parent), nil, 0)
        guard bytes > 0 else { return [] }
        // Headroom for children started between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 16)
        let used = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(parent), $0.baseAddress, Int32($0.count))
        }
        guard used > 0 else { return [] }
        return pids.prefix(Int(used) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }
}

/// Folds every pane's codex session into `PaneBackgroundTaskStore`.
final class CodexPaneBackgroundWatcher {
    static let shared = CodexPaneBackgroundWatcher(sessions: CodexPaneSessionDiscovery.liveSessions)

    /// A terminal still running when the app starts was reported somewhere in
    /// the session's history; the newest part of the rollout holds most.
    static let initialReadLimit: UInt64 = 8 << 20
    static let maxReadPerTick = 4 << 20
    static let pollInterval: DispatchTimeInterval = .seconds(2)
    static let missesBeforeExit = 2

    private struct Pane {
        var session: CodexPaneSession
        var files: [String: JSONLineTail] = [:]
        var tracker = CodexBackgroundTracker()
        var misses = 0
        var ended = false
        var published: [AgentBackgroundTask]?
    }

    private let sessions: () -> [CodexPaneSession]
    private let isRunning: (CodexExecProcess) -> Bool
    private let queue = DispatchQueue(label: "term-mesh.codex-pane-background", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var panes: [UUID: Pane] = [:]
    private let publish: @Sendable (UUID, [AgentBackgroundTask]) -> Void

    init(sessions: @escaping () -> [CodexPaneSession],
         isRunning: @escaping (CodexExecProcess) -> Bool = CodexPaneSessionDiscovery.isRunning,
         publish: @escaping @Sendable (UUID, [AgentBackgroundTask]) -> Void = { panelID, tasks in
             DispatchQueue.main.async {
                 MainActor.assumeIsolated {
                     PaneBackgroundTaskStore.shared.update(panelID: panelID, source: .codex, tasks: tasks)
                 }
             }
         }) {
        self.sessions = sessions
        self.isRunning = isRunning
        self.publish = publish
    }

    func startIfNeeded() {
        queue.async { [self] in
            guard timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: Self.pollInterval, leeway: .milliseconds(500))
            source.setEventHandler { [weak self] in self?.tick(now: Date()) }
            timer = source
            source.resume()
        }
    }

    /// Runs on `queue`, or directly from a test.
    func tick(now: Date) {
        var seen = Set<UUID>()
        for session in sessions() {
            seen.insert(session.surfaceID)
            var pane = panes[session.surfaceID] ?? Pane(session: session)
            if pane.session.pid != session.pid || pane.ended {
                pane.tracker.sessionEnded(now: now, isRunning: isRunning)
                pane = Pane(session: session, tracker: pane.tracker)
            }
            pane.session = session
            pane.misses = 0
            read(&pane, now: now)
            pane.tracker.observe(execs: session.execs)
            panes[session.surfaceID] = pane
        }
        for (surface, var pane) in panes where !seen.contains(surface) && !pane.ended {
            pane.misses += 1
            if pane.misses >= Self.missesBeforeExit {
                read(&pane, now: now)
                pane.tracker.sessionEnded(now: now, isRunning: isRunning)
                pane.ended = true
            }
            panes[surface] = pane
        }
        for (surface, var pane) in panes where pane.published != pane.tracker.tasks {
            pane.published = pane.tracker.tasks
            panes[surface] = pane
            publish(surface, pane.tracker.tasks)
        }
    }

    private func read(_ pane: inout Pane, now: Date) {
        for path in pane.session.rolloutPaths {
            var file = pane.files[path] ?? JSONLineTail(path: path, initialReadLimit: Self.initialReadLimit)
            for line in file.readLines(maxBytes: Self.maxReadPerTick) {
                pane.tracker.ingest(line: line, sessionStartedAt: pane.session.startedAt, now: now)
            }
            pane.files[path] = file
        }
    }
}
