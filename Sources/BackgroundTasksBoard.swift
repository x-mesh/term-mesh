import Foundation

/// What the Review Board's Background tab shows: every agent of a project and
/// the background jobs it reported, laid out so the agents with something to
/// look at come first.
struct BackgroundTasksBoard: Equatable {
    struct AgentInput: Equatable {
        var agentName: String
        /// Agent names repeat within a team; the instance id is the identity.
        var agentInstanceId: String
        var teamName: String
        var isRemote: Bool
        /// nil when the agent has no native session to report from.
        var tasks: [AgentBackgroundTask]?
    }

    struct Group: Equatable, Identifiable {
        var agent: AgentInput
        /// Rows are hidden and `summaryLine` stands in for them.
        var isSummarized = false

        var id: String { agent.agentInstanceId }
        var isReported: Bool { agent.tasks != nil }
        var tasks: [AgentBackgroundTask] { agent.tasks ?? [] }
        var counts: (running: Int, failed: Int) { BackgroundTasksBoard.counts(of: tasks) }

        var summaryLine: String {
            guard isReported else { return "not reported" }
            if tasks.isEmpty { return "no background tasks" }
            let counts = counts
            return "\(counts.running) running, \(counts.failed) failed"
        }
    }

    let groups: [Group]

    init(agents: [AgentInput]) {
        func rank(_ agent: AgentInput) -> Int {
            guard let tasks = agent.tasks else { return 2 }
            return tasks.isEmpty ? 1 : 0
        }
        groups = agents.enumerated()
            .sorted { a, b in
                let (ra, rb) = (rank(a.element), rank(b.element))
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map { Group(agent: $0.element) }
    }

    private init(groups: [Group]) { self.groups = groups }

    var isEmpty: Bool { groups.isEmpty }
    var totalRunning: Int { groups.reduce(0) { $0 + $1.counts.running } }
    var totalFailed: Int { groups.reduce(0) { $0 + $1.counts.failed } }

    /// nil when the agent is unknown or has not reported.
    func counts(forAgentInstanceId id: String) -> (running: Int, failed: Int)? {
        guard let group = groups.first(where: { $0.id == id }), group.isReported else { return nil }
        return group.counts
    }

    /// Keeps the chosen agent's rows and folds every other agent into a one-line
    /// summary. nil, or an id no agent has, leaves the board as it is.
    func filtered(toAgentInstanceId id: String?) -> BackgroundTasksBoard {
        guard let id, groups.contains(where: { $0.id == id }) else { return self }
        return BackgroundTasksBoard(groups: groups.map {
            var group = $0
            group.isSummarized = group.id != id
            return group
        })
    }

    static func counts(of tasks: [AgentBackgroundTask]) -> (running: Int, failed: Int) {
        (tasks.filter { $0.status == .running }.count, tasks.filter { $0.status == .failed }.count)
    }
}

enum BackgroundTaskLogTail {
    enum Result: Equatable {
        case text(String, truncated: Bool)
        case unavailable(reason: String)
    }

    enum LogSource: Equatable {
        case file(String)
        /// The job has no log of its own; its summary is all there is.
        case summaryOnly
        case unavailable(String)
    }

    static func source(for task: AgentBackgroundTask, isRemote: Bool) -> LogSource {
        if isRemote { return .unavailable("runs on the remote host") }
        guard task.hasReadableLog else { return .summaryOnly }
        guard let path = task.outputPath, !path.isEmpty else {
            return .unavailable("no output path reported yet")
        }
        return .file(path)
    }

    /// Blocking file I/O: call it off the main thread.
    static func read(path: String, maxBytes: Int = 65_536) -> Result {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path)) } catch {
            return .unavailable(reason: "cannot open the output file")
        }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            let truncated = size > UInt64(maxBytes)
            // One byte of look-behind tells whether the cut landed on a line start.
            try handle.seek(toOffset: truncated ? size - UInt64(maxBytes) - 1 : 0)
            var data = try handle.readToEnd() ?? Data()
            if truncated {
                let newline = UInt8(ascii: "\n")
                if data.first == newline {
                    data.removeFirst()
                } else if let cut = data.firstIndex(of: newline) {
                    data = data[data.index(after: cut)...]
                } else {
                    data = Data()
                }
            }
            return .text(String(decoding: data, as: UTF8.self), truncated: truncated)
        } catch {
            return .unavailable(reason: "cannot read the output file")
        }
    }
}
