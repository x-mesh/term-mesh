import Darwin
import Foundation

/// What a cursor-agent terminal file says about one background shell.
///
/// cursor-agent keeps `~/.cursor/projects/<project>/terminals/<shell>.txt`
/// per backgrounded shell: a front matter it rewrites in place while the
/// shell runs, the output, and a footer with `exit_code` once it ends.
/// Older versions write no `status` or `title`, so the footer is what says
/// a shell ended.
struct CursorTerminalRecord: Equatable {
    let shellID: String
    var pid: pid_t?
    var command: String?
    var title: String?
    var status: String?
    var startedAt: Date?
    var exitCode: Int?
    var endedAt: Date?

    /// Enough of the front matter for a long command line.
    static let headBytes = 8 * 1024
    static let tailBytes = 1024

    static func read(path: String) -> CursorTerminalRecord? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(),
              (try? handle.seek(toOffset: 0)) != nil,
              let head = try? handle.read(upToCount: headBytes) else { return nil }
        var tail = Data()
        if size > UInt64(headBytes) {
            let start = max(UInt64(headBytes), size - UInt64(tailBytes))
            if (try? handle.seek(toOffset: start)) != nil { tail = (try? handle.read(upToCount: tailBytes)) ?? Data() }
        }
        let shellID = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return parse(head: String(decoding: head, as: UTF8.self),
                     tail: String(decoding: tail, as: UTF8.self), shellID: shellID)
    }

    static func parse(head: String, tail: String, shellID: String) -> CursorTerminalRecord? {
        guard head.hasPrefix("---\n") else { return nil }
        let body = head.dropFirst(4)
        guard let close = body.range(of: "\n---\n") else { return nil }
        let header = fields(String(body[..<close.lowerBound]))
        var record = CursorTerminalRecord(
            shellID: shellID,
            pid: header["pid"].flatMap { pid_t($0) },
            command: header["command"],
            title: header["title"],
            status: header["status"],
            startedAt: header["started_at"].flatMap(parseDate)
        )
        let whole = tail.isEmpty ? head : head + tail
        if let footerStart = whole.range(of: "\n---\nexit_code:", options: .backwards) {
            let footer = fields(String(whole[whole.index(after: footerStart.lowerBound)...])
                .replacingOccurrences(of: "---", with: ""))
            record.exitCode = footer["exit_code"].flatMap { Int($0) }
            record.endedAt = footer["ended_at"].flatMap(parseDate)
        }
        return record
    }

    var taskStatus: AgentBackgroundTask.Status {
        if let exitCode { return exitCode == 0 ? .completed : .failed }
        switch status {
        case "killed", "stopped", "cancelled", "canceled", "aborted": return .stopped
        case "failed": return .failed
        case "completed", "done", "success", "succeeded": return .completed
        default: return .running
        }
    }

    private static func fields(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, result[key] == nil else { continue }
            if raw.hasPrefix("\""),
               let decoded = try? JSONSerialization.jsonObject(with: Data(raw.utf8), options: .fragmentsAllowed) as? String {
                result[key] = decoded
            } else {
                result[key] = raw
            }
        }
        return result
    }

    static func parseDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}

/// A live interactive cursor-agent and the pane it runs in.
struct CursorPaneSession: Equatable {
    let surfaceID: UUID
    let pid: pid_t
    let startedAt: Date
    /// Terminal files the agent holds open: the shells it is running now.
    let terminalFiles: [String]
}

/// The background shells of one cursor-agent session in a pane.
struct CursorBackgroundTracker {
    /// A file whose shell started before the agent did belongs to an earlier
    /// session in the same project.
    static let startTolerance: TimeInterval = 2
    static let maxRetainedEnded = 20

    private(set) var tasks: [AgentBackgroundTask] = []
    private var paths: [String: String] = [:]
    private var pids: [String: pid_t] = [:]

    /// Admits the shells the session has open and refreshes the running ones.
    mutating func observe(_ session: CursorPaneSession, read: (String) -> CursorTerminalRecord?) {
        for path in session.terminalFiles where !paths.values.contains(path) {
            guard let record = read(path),
                  (record.startedAt ?? .distantFuture) >= session.startedAt.addingTimeInterval(-Self.startTolerance)
            else { continue }
            let id = Self.taskID(record.shellID)
            paths[id] = path
            tasks.append(AgentBackgroundTask(
                id: id, runID: nil, taskType: "cursor_shell", subagentType: nil,
                description: "", status: .running, startedAt: record.startedAt ?? Date(),
                endedAt: nil, outputPath: path, summary: nil
            ))
            apply(record, to: tasks.count - 1)
        }
        refresh(read: read)
    }

    /// The agent is gone. A shell whose file never got its footer either died
    /// with it or was left running on its own.
    mutating func sessionEnded(now: Date, read: (String) -> CursorTerminalRecord?, isAlive: (pid_t) -> Bool) {
        refresh(read: read)
        for index in tasks.indices where tasks[index].isRunning {
            let alive = pids[tasks[index].id].map(isAlive) ?? false
            tasks[index].status = alive ? .lost : .stopped
            tasks[index].endedAt = now
        }
        settle()
    }

    private mutating func refresh(read: (String) -> CursorTerminalRecord?) {
        for index in tasks.indices where tasks[index].isRunning {
            guard let path = paths[tasks[index].id], let record = read(path) else { continue }
            apply(record, to: index)
        }
        settle()
    }

    private mutating func apply(_ record: CursorTerminalRecord, to index: Int) {
        tasks[index].description = record.title ?? record.command ?? "shell \(record.shellID)"
        if let pid = record.pid { pids[tasks[index].id] = pid }
        let status = record.taskStatus
        guard status != .running else { return }
        tasks[index].status = status
        tasks[index].endedAt = record.endedAt ?? Date()
        tasks[index].summary = record.exitCode.map { "exit \($0)" }
    }

    private static func taskID(_ shellID: String) -> String { "cursor-shell-\(shellID)" }

    private mutating func settle() {
        let overflow = tasks.filter { !$0.isRunning }.count - Self.maxRetainedEnded
        if overflow > 0 {
            let oldest = Set(tasks.filter { !$0.isRunning }
                .sorted { ($0.endedAt ?? $0.startedAt) < ($1.endedAt ?? $1.startedAt) }
                .prefix(overflow).map(\.id))
            tasks.removeAll { oldest.contains($0.id) }
            paths = paths.filter { id, _ in tasks.contains { $0.id == id } }
            pids = pids.filter { id, _ in tasks.contains { $0.id == id } }
        }
        tasks.sort { a, b in
            if a.isRunning != b.isRunning { return a.isRunning }
            return a.startedAt > b.startedAt
        }
    }
}

/// Finds interactive cursor-agent sessions started in a pane. A `--print`
/// run is a one-shot some other agent started, and its shells run under
/// cursor's shared worker, not under the pane.
enum CursorPaneSessionDiscovery {
    /// Every `node` on the system is a candidate by name, and reading a
    /// process's arguments takes a buffer of `kern.argmax` (1 MiB), so the
    /// kernel's executable path picks cursor's own first.
    static func liveSessions() -> [CursorPaneSession] {
        CodexLeaderThreadLocator.pids(named: ["cursor-agent", "node"])
            .filter { CodexLeaderThreadLocator.executablePath(pid: $0).map(isCursorAgentExecutable) == true }
            .compactMap(session(pid:))
    }

    /// cursor-agent runs the `node` it ships under `cursor-agent/versions/`.
    static func isCursorAgentExecutable(_ path: String) -> Bool {
        path.contains("/cursor-agent/")
    }

    static func session(pid: pid_t) -> CursorPaneSession? {
        guard let image = CodexLeaderThreadLocator.processImage(pid: pid),
              isInteractiveAgent(arguments: image.arguments),
              let surface = (image.environment["TERMMESH_SURFACE_ID"] ?? image.environment["CMUX_SURFACE_ID"])
                .flatMap(UUID.init(uuidString:)),
              let started = TerminalController.processStartTime(of: pid) else { return nil }
        return CursorPaneSession(
            surfaceID: surface, pid: pid,
            startedAt: Date(timeIntervalSince1970: Double(started) / 1_000_000),
            terminalFiles: terminalFiles(inOpenPaths: CodexLeaderThreadLocator.openVnodePaths(pid: pid))
        )
    }

    static func isInteractiveAgent(arguments: [String]) -> Bool {
        guard let script = arguments.firstIndex(where: { $0.hasSuffix("/index.js") && $0.contains("/cursor-agent/") })
        else { return false }
        let rest = arguments[arguments.index(after: script)...]
        let oneShot: Set<String> = ["-p", "--print", "worker-server"]
        return !rest.contains { oneShot.contains($0) || $0.hasPrefix("--print=") }
    }

    static func terminalFiles(inOpenPaths paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { path in
            path.contains("/.cursor/projects/") && path.contains("/terminals/")
                && path.hasSuffix(".txt") && seen.insert(path).inserted
        }
    }

    static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}

/// Folds every pane's cursor-agent session into `PaneBackgroundTaskStore`.
final class CursorPaneBackgroundWatcher {
    static let shared = CursorPaneBackgroundWatcher(sessions: CursorPaneSessionDiscovery.liveSessions)

    static let pollInterval: DispatchTimeInterval = .seconds(2)
    static let missesBeforeExit = 2

    private struct Pane {
        var session: CursorPaneSession
        var tracker = CursorBackgroundTracker()
        var misses = 0
        var ended = false
        var published: [AgentBackgroundTask]?
    }

    private let sessions: () -> [CursorPaneSession]
    private let read: (String) -> CursorTerminalRecord?
    private let isAlive: (pid_t) -> Bool
    private let queue = DispatchQueue(label: "term-mesh.cursor-pane-background", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var panes: [UUID: Pane] = [:]
    private let publish: @Sendable (UUID, [AgentBackgroundTask]) -> Void

    init(sessions: @escaping () -> [CursorPaneSession],
         read: @escaping (String) -> CursorTerminalRecord? = CursorTerminalRecord.read(path:),
         isAlive: @escaping (pid_t) -> Bool = CursorPaneSessionDiscovery.isAlive,
         publish: @escaping @Sendable (UUID, [AgentBackgroundTask]) -> Void = { panelID, tasks in
             DispatchQueue.main.async {
                 MainActor.assumeIsolated {
                     PaneBackgroundTaskStore.shared.update(panelID: panelID, source: .cursor, tasks: tasks)
                 }
             }
         }) {
        self.sessions = sessions
        self.read = read
        self.isAlive = isAlive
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
                pane.tracker.sessionEnded(now: now, read: read, isAlive: isAlive)
                pane = Pane(session: session, tracker: pane.tracker)
            }
            pane.session = session
            pane.misses = 0
            pane.tracker.observe(session, read: read)
            panes[session.surfaceID] = pane
        }
        for (surface, var pane) in panes where !seen.contains(surface) && !pane.ended {
            pane.misses += 1
            if pane.misses >= Self.missesBeforeExit {
                pane.tracker.sessionEnded(now: now, read: read, isAlive: isAlive)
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
}
