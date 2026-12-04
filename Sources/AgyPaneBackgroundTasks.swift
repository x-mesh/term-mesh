import Darwin
import Foundation

/// What a line of agy's conversation transcript says about background tasks.
///
/// agy logs each step of a conversation to
/// `brain/<conversation>/.system_generated/logs/transcript.jsonl`. A command
/// that outlives its `WaitMsBeforeAsync` becomes a task: its step is logged
/// `RUNNING` with the task id, and when the task ends agy itself appends a
/// `SYSTEM_MESSAGE` saying so, whether or not a turn is in progress. A
/// `manage_task` status check is a second, model-driven record of the end.
enum AgyTranscriptEvent: Equatable {
    case started(taskID: String, description: String?, logPath: String?, at: Date)
    case finished(taskID: String, status: AgentBackgroundTask.Status, exitCode: Int?, at: Date)

    static func parse(line: Data, fallback: Date) -> [AgyTranscriptEvent] {
        guard line.range(of: Data("task".utf8)) != nil || line.range(of: Data("Task".utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let content = object["content"] as? String else { return [] }
        let at = (object["created_at"] as? String).flatMap(CursorTerminalRecord.parseDate) ?? fallback
        switch (object["type"] as? String, object["source"] as? String, object["status"] as? String) {
        case ("GENERIC", "MODEL", "RUNNING"):
            guard let taskID = capture(#"running as a background task with task id: (\S+)"#, in: content) else { return [] }
            return [.started(
                taskID: taskID,
                description: capture(#"Task Description: ([^\n]+)"#, in: content),
                logPath: capture(#"Task logs are available at: file://(\S+)"#, in: content),
                at: at
            )]
        case ("SYSTEM_MESSAGE", "SYSTEM", _):
            return finishedMessages(in: content, at: at)
        case ("GENERIC", "MODEL", "DONE"):
            guard let taskID = capture(#"\nTask: (\S+)\nStatus: "#, in: content),
                  let status = capture(#"\nStatus: ([A-Z_]+)"#, in: content).flatMap(taskStatus) else { return [] }
            return [.finished(taskID: taskID, status: status, exitCode: nil, at: at)]
        default:
            return []
        }
    }

    /// One system message can carry several notices; each names its task.
    private static func finishedMessages(in content: String, at: Date) -> [AgyTranscriptEvent] {
        content.components(separatedBy: "[Message]").dropFirst().compactMap { notice in
            guard let taskID = capture(#"Task id "([^"]+)" finished with result:"#, in: notice) else { return nil }
            let exitCode = capture(#"Command exited with code (-?\d+)"#, in: notice).flatMap { Int($0) }
            let status: AgentBackgroundTask.Status = exitCode.map { $0 == 0 ? .completed : .failed } ?? .completed
            return .finished(taskID: taskID, status: status, exitCode: exitCode, at: at)
        }
    }

    private static func taskStatus(_ raw: String) -> AgentBackgroundTask.Status? {
        switch raw {
        case "DONE", "COMPLETED", "SUCCEEDED": return .completed
        case "FAILED", "ERROR": return .failed
        case "CANCELLED", "CANCELED", "KILLED", "STOPPED": return .stopped
        default: return nil
        }
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

/// A live interactive agy and the pane it runs in.
struct AgyPaneSession: Equatable {
    let surfaceID: UUID
    let pid: pid_t
    let startedAt: Date
    /// The transcripts of the conversations the process has open.
    let transcriptPaths: [String]
}

/// The background tasks of one agy session in a pane.
struct AgyBackgroundTracker {
    /// A resumed conversation replays its whole transcript; a task started
    /// before this agy did ended with the process that ran it.
    static let startTolerance: TimeInterval = 2
    static let maxRetainedEnded = 20

    private(set) var tasks: [AgentBackgroundTask] = []

    mutating func ingest(line: Data, sessionStartedAt: Date, now: Date) {
        for event in AgyTranscriptEvent.parse(line: line, fallback: now) {
            apply(event, sessionStartedAt: sessionStartedAt)
        }
    }

    mutating func apply(_ event: AgyTranscriptEvent, sessionStartedAt: Date) {
        switch event {
        case let .started(taskID, description, logPath, at):
            let id = Self.taskID(taskID)
            guard at >= sessionStartedAt.addingTimeInterval(-Self.startTolerance),
                  !tasks.contains(where: { $0.id == id }) else { return }
            tasks.append(AgentBackgroundTask(
                id: id, runID: nil, taskType: "agy_task", subagentType: nil,
                description: description ?? taskID, status: .running, startedAt: at,
                endedAt: nil, outputPath: logPath, summary: nil
            ))
        case let .finished(taskID, status, exitCode, at):
            guard let index = tasks.firstIndex(where: { $0.id == Self.taskID(taskID) && $0.isRunning }) else { return }
            tasks[index].status = status
            tasks[index].endedAt = at
            tasks[index].summary = exitCode.map { "exit \($0)" }
        }
        settle()
    }

    /// agy's tasks are its own children and end with it.
    mutating func sessionEnded(now: Date) {
        for index in tasks.indices where tasks[index].isRunning {
            tasks[index].status = .stopped
            tasks[index].endedAt = now
        }
        settle()
    }

    private static func taskID(_ raw: String) -> String { "agy-\(raw)" }

    private mutating func settle() {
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

/// Which conversations an agy process has run, from the log it keeps open
/// for its whole life. The conversation database is open only while a turn
/// writes to it, so it alone loses a session between turns.
final class AgyConversationLogScanner {
    /// The log lives as long as the process, so only the conversations named
    /// most recently are followed; an older one ends up read by nobody.
    static let maxConversations = 8
    private struct Scan { var offset: UInt64 = 0; var ids: [String] = []; var pending = "" }
    private var scans: [String: Scan] = [:]
    private var seenThisRound = Set<String>()

    var trackedLogs: Set<String> { Set(scans.keys) }

    /// One look at every agy process: each keeps its own log, so a log is
    /// forgotten only when no process in the round has it open.
    func round<T>(_ body: () -> T) -> T {
        seenThisRound = []
        let result = body()
        scans = scans.filter { seenThisRound.contains($0.key) }
        return result
    }

    /// Transcript paths of the conversations the open logs named last.
    func transcriptPaths(inOpenPaths paths: [String]) -> [String] {
        let logs = paths.filter { $0.contains("/antigravity-cli/log/cli-") && $0.hasSuffix(".log") }
        seenThisRound.formUnion(logs)
        return logs.flatMap { log -> [String] in
            var scan = scans[log] ?? Scan()
            if let handle = FileHandle(forReadingAtPath: log) {
                defer { try? handle.close() }
                if let size = try? handle.seekToEnd(), size < scan.offset { scan = Scan() }
                if (try? handle.seek(toOffset: scan.offset)) != nil, let data = try? handle.readToEnd(), !data.isEmpty {
                    scan.offset += UInt64(data.count)
                    let text = scan.pending + String(decoding: data, as: UTF8.self)
                    let complete = text.lastIndex(of: "\n").map { text[...$0] } ?? ""
                    scan.pending = String(text[complete.endIndex...])
                    for id in Self.conversationIDs(inLog: String(complete)) {
                        scan.ids.removeAll { $0 == id }
                        scan.ids.append(id)
                    }
                    scan.ids.removeFirst(max(0, scan.ids.count - Self.maxConversations))
                }
            }
            scans[log] = scan
            let home = URL(fileURLWithPath: log).deletingLastPathComponent().deletingLastPathComponent()
            return scan.ids.map { AgyPaneSessionDiscovery.transcriptPath(home: home, conversationID: $0) }
        }
    }

    /// In the order each was last named.
    static func conversationIDs(inLog text: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"\b(?:Created|Streaming) conversation ([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b"#
        ) else { return [] }
        var ids: [String] = []
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range(at: 1), in: text) else { continue }
            let id = String(text[range])
            ids.removeAll { $0 == id }
            ids.append(id)
        }
        return ids
    }
}

/// Finds interactive agy sessions started in a pane. A `--print` run is a
/// one-shot some other agent started and is left to it.
enum AgyPaneSessionDiscovery {
    /// Called only from `AgyPaneBackgroundWatcher`'s serial queue.
    private static let logScanner = AgyConversationLogScanner()

    static func liveSessions() -> [AgyPaneSession] {
        logScanner.round { CodexLeaderThreadLocator.pids(named: ["agy"]).compactMap(session(pid:)) }
    }

    static func session(pid: pid_t) -> AgyPaneSession? {
        guard let image = CodexLeaderThreadLocator.processImage(pid: pid),
              isInteractive(arguments: image.arguments),
              let surface = (image.environment["TERMMESH_SURFACE_ID"] ?? image.environment["CMUX_SURFACE_ID"])
                .flatMap(UUID.init(uuidString:)),
              let started = TerminalController.processStartTime(of: pid) else { return nil }
        let open = CodexLeaderThreadLocator.openVnodePaths(pid: pid)
        var transcripts = transcriptPaths(inOpenPaths: open)
        for path in logScanner.transcriptPaths(inOpenPaths: open) where !transcripts.contains(path) {
            transcripts.append(path)
        }
        return AgyPaneSession(
            surfaceID: surface, pid: pid,
            startedAt: Date(timeIntervalSince1970: Double(started) / 1_000_000),
            transcriptPaths: transcripts
        )
    }

    static let subcommands: Set<String> = [
        "acp", "agent", "agents", "changelog", "conversations", "help", "install", "mcp", "mic-serve",
    ]

    static func isInteractive(arguments: [String]) -> Bool {
        let rest = arguments.dropFirst()
        if let first = rest.first, subcommands.contains(first) { return false }
        return !rest.contains { argument in
            ["-p", "--print", "--prompt"].contains { argument == $0 || argument.hasPrefix($0 + "=") }
        }
    }

    /// `<home>/conversations/<id>.db` names the conversation whose transcript
    /// is `<home>/brain/<id>/.system_generated/logs/transcript.jsonl`.
    static func transcriptPaths(inOpenPaths paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.compactMap { path -> String? in
            let url = URL(fileURLWithPath: path)
            guard url.pathExtension == "db", url.deletingLastPathComponent().lastPathComponent == "conversations",
                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil else { return nil }
            let home = url.deletingLastPathComponent().deletingLastPathComponent()
            let transcript = transcriptPath(home: home, conversationID: url.deletingPathExtension().lastPathComponent)
            return seen.insert(transcript).inserted ? transcript : nil
        }
    }

    static func transcriptPath(home: URL, conversationID: String) -> String {
        home.appendingPathComponent("brain").appendingPathComponent(conversationID)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl").path
    }
}

/// Folds every pane's agy session into `PaneBackgroundTaskStore`.
final class AgyPaneBackgroundWatcher {
    static let shared = AgyPaneBackgroundWatcher(sessions: AgyPaneSessionDiscovery.liveSessions)

    static let initialReadLimit: UInt64 = 8 << 20
    static let maxReadPerTick = 4 << 20
    static let pollInterval: DispatchTimeInterval = .seconds(2)
    static let missesBeforeExit = 2

    private struct Pane {
        var session: AgyPaneSession
        var files: [String: JSONLineTail] = [:]
        var tracker = AgyBackgroundTracker()
        var misses = 0
        var ended = false
        var published: [AgentBackgroundTask]?
    }

    private let sessions: () -> [AgyPaneSession]
    private let queue = DispatchQueue(label: "term-mesh.agy-pane-background", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var panes: [UUID: Pane] = [:]
    private let publish: @Sendable (UUID, [AgentBackgroundTask]) -> Void

    init(sessions: @escaping () -> [AgyPaneSession],
         publish: @escaping @Sendable (UUID, [AgentBackgroundTask]) -> Void = { panelID, tasks in
             DispatchQueue.main.async {
                 MainActor.assumeIsolated {
                     PaneBackgroundTaskStore.shared.update(panelID: panelID, source: .agy, tasks: tasks)
                 }
             }
         }) {
        self.sessions = sessions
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
                pane.tracker.sessionEnded(now: now)
                pane = Pane(session: session, tracker: pane.tracker)
            }
            pane.session = session
            pane.misses = 0
            read(&pane, now: now)
            panes[session.surfaceID] = pane
        }
        for (surface, var pane) in panes where !seen.contains(surface) && !pane.ended {
            pane.misses += 1
            if pane.misses >= Self.missesBeforeExit {
                read(&pane, now: now)
                pane.tracker.sessionEnded(now: now)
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

    /// A conversation the process has since left keeps being read while the
    /// log scanner still names it or one of its tasks is still running.
    private func read(_ pane: inout Pane, now: Date) {
        let running = Set(pane.tracker.tasks.filter(\.isRunning).compactMap { Self.conversationID(ofTaskID: $0.id) })
        let current = Set(pane.session.transcriptPaths)
        pane.files = pane.files.filter { path, _ in
            current.contains(path) || Self.conversationID(ofTranscript: path).map(running.contains) == true
        }
        let paths = current.union(pane.files.keys)
        for path in paths.sorted() {
            var file = pane.files[path] ?? JSONLineTail(path: path, initialReadLimit: Self.initialReadLimit)
            for line in file.readLines(maxBytes: Self.maxReadPerTick) {
                pane.tracker.ingest(line: line, sessionStartedAt: pane.session.startedAt, now: now)
            }
            pane.files[path] = file
        }
    }

    /// `agy-<conversation>/task-<n>`.
    static func conversationID(ofTaskID id: String) -> String? {
        guard id.hasPrefix("agy-"), let slash = id.firstIndex(of: "/") else { return nil }
        return String(id[id.index(id.startIndex, offsetBy: 4)..<slash])
    }

    /// `<home>/brain/<conversation>/.system_generated/logs/transcript.jsonl`.
    static func conversationID(ofTranscript path: String) -> String? {
        let parts = URL(fileURLWithPath: path).pathComponents
        guard let brain = parts.lastIndex(of: "brain"), brain + 1 < parts.count else { return nil }
        return parts[brain + 1]
    }
}
