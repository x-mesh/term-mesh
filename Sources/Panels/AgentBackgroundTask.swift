import Foundation

/// One job a Claude agent started in the background: a shell, a subagent or a
/// monitor. Built from the stream's own task events, never from the terminal.
struct AgentBackgroundTask: Identifiable, Equatable, Sendable {
    enum Status: Sendable {
        case running, completed, failed, stopped
        /// Left the CLI's task list without a final notification.
        case lost
    }

    let id: String
    var runID: String?
    /// The CLI's raw value, such as `local_bash` or `local_agent`.
    var taskType: String
    var subagentType: String?
    var description: String
    var status: Status
    var startedAt: Date
    var endedAt: Date?
    var outputPath: String?
    var summary: String?

    var isRunning: Bool { status == .running }

    var displayTag: String {
        switch taskType {
        case "local_bash": return "BASH"
        case "local_agent": return "AGENT"
        case "codex_exec": return "CODEX"
        default: return taskType.uppercased()
        }
    }

    /// An agent's output file holds its transcript, not a log to tail.
    var hasReadableLog: Bool { ["local_bash", "cursor_shell", "agy_task"].contains(taskType) }
}

/// The background jobs of one agent session, folded from its stream.
///
/// Foreground work emits the same `task_started` and `task_notification`
/// events, so an entry is only admitted by something that says the job is in
/// the background.
struct AgentBackgroundTaskLedger: Equatable, Sendable {
    static let maxRetainedEnded = 20

    /// Running first, then the most recently started.
    private(set) var tasks: [AgentBackgroundTask] = []

    mutating func apply(system event: [String: Any], now: Date) {
        switch event["subtype"] as? String {
        case "background_tasks_changed":
            applyListing(event["tasks"] as? [Any] ?? [], now: now)
        case "task_started":
            guard event["is_backgrounded"] as? Bool == true else { return }
            _ = touch(event, admit: true, restartOnNewRun: true, now: now)
        case "task_updated":
            let backgrounded = event["is_backgrounded"] as? Bool == true
            guard let index = touch(event, admit: backgrounded, restartOnNewRun: false, now: now),
                  tasks[index].isRunning,
                  let patch = event["patch"] as? [String: Any],
                  let status = Self.updatedStatus(patch["status"] as? String) else { break }
            tasks[index].status = status
            tasks[index].endedAt = (patch["end_time"] as? Double)
                .map { Date(timeIntervalSince1970: $0 / 1000) } ?? now
        case "task_notification":
            guard let index = touch(event, admit: false, restartOnNewRun: false, now: now) else { break }
            if let status = Self.notifiedStatus(event["status"] as? String) {
                tasks[index].status = status
                tasks[index].endedAt = tasks[index].endedAt ?? now
            }
            if let path = Self.nonEmpty(event["output_file"]) { tasks[index].outputPath = path }
            if let summary = Self.nonEmpty(event["summary"]) { tasks[index].summary = summary }
        default:
            return
        }
        settle()
    }

    /// The structured result of a tool call, as a `user` frame carries it.
    mutating func apply(toolUseResult: [String: Any]) {
        guard let id = Self.nonEmpty(toolUseResult["backgroundTaskId"]) else { return }
        let index: Int
        if let known = tasks.firstIndex(where: { $0.id == id }) {
            index = known
        } else {
            tasks.insert(Self.newTask(id: id, taskType: "local_bash", now: Date()), at: 0)
            index = 0
        }
        if let path = Self.nonEmpty(toolUseResult["backgroundOutputPath"]) { tasks[index].outputPath = path }
        settle()
    }

    mutating func agentExited(now: Date) {
        for index in tasks.indices where tasks[index].isRunning {
            tasks[index].status = .stopped
            tasks[index].endedAt = now
        }
        settle()
    }

    mutating func abandonRunning(startedBefore cutoff: Date = .distantFuture, now: Date) {
        for index in tasks.indices where tasks[index].isRunning && tasks[index].startedAt < cutoff {
            tasks[index].status = .lost
            tasks[index].endedAt = now
        }
        settle()
    }

    private mutating func applyListing(_ listed: [Any], now: Date) {
        var listedIDs = Set<String>()
        for case let entry as [String: Any] in listed {
            guard touch(entry, admit: true, restartOnNewRun: true, now: now) != nil,
                  let id = Self.nonEmpty(entry["task_id"]) else { continue }
            listedIDs.insert(id)
        }
        for index in tasks.indices where tasks[index].isRunning && !listedIDs.contains(tasks[index].id) {
            tasks[index].status = .lost
            tasks[index].endedAt = now
        }
        settle()
    }

    /// Finds or admits the task an event names and fills what the event says.
    /// Returns nil when the event names no task, names an unadmitted one, or
    /// belongs to an earlier run of a task that has since restarted.
    private mutating func touch(_ event: [String: Any], admit: Bool,
                                restartOnNewRun: Bool, now: Date) -> Int? {
        guard let id = Self.nonEmpty(event["task_id"]) else { return nil }
        let runID = Self.nonEmpty(event["run_id"])
        let taskType = Self.nonEmpty(event["task_type"])
        var index: Int
        if let known = tasks.firstIndex(where: { $0.id == id }) {
            index = known
            if let runID, let current = tasks[index].runID, runID != current {
                guard restartOnNewRun else { return nil }
                tasks[index] = Self.newTask(id: id, taskType: taskType ?? tasks[index].taskType, now: now)
            }
        } else {
            guard admit else { return nil }
            tasks.insert(Self.newTask(id: id, taskType: taskType ?? "unknown", now: now), at: 0)
            index = 0
        }
        if tasks[index].runID == nil { tasks[index].runID = runID }
        if let taskType { tasks[index].taskType = taskType }
        if let subagent = Self.nonEmpty(event["subagent_type"]) { tasks[index].subagentType = subagent }
        if let description = Self.nonEmpty(event["description"]) { tasks[index].description = description }
        return index
    }

    private static func newTask(id: String, taskType: String, now: Date) -> AgentBackgroundTask {
        AgentBackgroundTask(id: id, runID: nil, taskType: taskType, subagentType: nil,
                            description: "", status: .running, startedAt: now,
                            endedAt: nil, outputPath: nil, summary: nil)
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        return text
    }

    private static func updatedStatus(_ raw: String?) -> AgentBackgroundTask.Status? {
        switch raw {
        case "completed": return .completed
        case "failed": return .failed
        case "killed": return .stopped
        default: return nil
        }
    }

    private static func notifiedStatus(_ raw: String?) -> AgentBackgroundTask.Status? {
        switch raw {
        case "completed": return .completed
        case "failed": return .failed
        case "stopped": return .stopped
        default: return nil
        }
    }

    private mutating func settle() {
        let overflow = tasks.filter { !$0.isRunning }.count - Self.maxRetainedEnded
        if overflow > 0 {
            let oldest = tasks.filter { !$0.isRunning }
                .sorted { ($0.endedAt ?? $0.startedAt) < ($1.endedAt ?? $1.startedAt) }
                .prefix(overflow).map(\.id)
            tasks.removeAll { oldest.contains($0.id) }
        }
        tasks = tasks.enumerated().sorted { a, b in
            if a.element.isRunning != b.element.isRunning { return a.element.isRunning }
            if a.element.startedAt != b.element.startedAt { return a.element.startedAt > b.element.startedAt }
            return a.offset < b.offset
        }.map(\.element)
    }
}
