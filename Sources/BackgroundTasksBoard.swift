import Foundation
import PeerProto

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
        /// The agent's pane. A remote agent's logs are read through it.
        var panelID: UUID? = nil
        /// Which agent CLI the session runs, for its logo. nil when unknown.
        var cli: TerminalAgentCLI? = nil
    }

    struct Group: Equatable, Identifiable {
        var agent: AgentInput
        /// Rows are hidden and `summaryLine` stands in for them.
        var isSummarized = false

        var id: String { agent.agentInstanceId }
        var isReported: Bool { agent.tasks != nil }
        var tasks: [AgentBackgroundTask] { agent.tasks ?? [] }
        var counts: (running: Int, failed: Int) { BackgroundTasksBoard.counts(of: tasks) }
        var runningTasks: [AgentBackgroundTask] { tasks.filter(\.isRunning) }
        var endedCount: Int { tasks.count - runningTasks.count }

        /// Failures first, since they are what someone opens the fold for;
        /// then the most recently ended.
        var endedTasks: [AgentBackgroundTask] {
            tasks.filter { !$0.isRunning }.enumerated().sorted { a, b in
                let (failedA, failedB) = (a.element.status == .failed, b.element.status == .failed)
                if failedA != failedB { return failedA }
                let endA = a.element.endedAt ?? a.element.startedAt
                let endB = b.element.endedAt ?? b.element.startedAt
                if endA != endB { return endA > endB }
                return a.offset < b.offset
            }.map(\.element)
        }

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
    var totalEnded: Int { groups.reduce(0) { $0 + $1.endedCount } }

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
        /// The file is on the host the agent runs on, read through its pane.
        case remote(path: String, panelID: UUID)
        /// The job has no log of its own; its summary is all there is.
        case summaryOnly
        case unavailable(String)

        var isReadable: Bool {
            switch self {
            case .file, .remote: true
            case .summaryOnly, .unavailable: false
            }
        }
    }

    static func source(for task: AgentBackgroundTask, isRemote: Bool, panelID: UUID? = nil) -> LogSource {
        guard task.hasReadableLog else { return .summaryOnly }
        guard let path = task.outputPath, !path.isEmpty else {
            return .unavailable("no output path reported yet")
        }
        guard isRemote else { return .file(path) }
        guard let panelID else { return .unavailable("no pane connects to the remote host") }
        return .remote(path: path, panelID: panelID)
    }

    /// Read the log on the host the agent runs on, through the pane's own
    /// relay session: the host serves it only to a connection attached to
    /// the agent's surface.
    @MainActor
    static func readRemote(path: String, panelID: UUID) async -> Result {
        guard let relay = remoteRelay(panelID: panelID) else {
            return .unavailable(reason: "the pane is no longer connected to the host")
        }
        do {
            guard let json = try await relay.requestBackgroundLog(outputPath: path) else {
                return .unavailable(reason: "the connection to the host is down")
            }
            return decodeRemote(json) ?? .unavailable(reason: "the host answered with something unreadable")
        } catch let failure as PeerSurfaceTranscriptFailure {
            return .unavailable(reason: failure.message.isEmpty ? failure.code : failure.message)
        } catch PeerSessionError.capabilityNotNegotiated {
            return .unavailable(reason: "the host's term-mesh cannot share this log")
        } catch {
            return .unavailable(reason: error.localizedDescription)
        }
    }

    /// The host's `{"text", "truncated"}` answer.
    static func decodeRemote(_ json: String) -> Result? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let text = object["text"] as? String,
              let truncated = object["truncated"] as? Bool else { return nil }
        return .text(text, truncated: truncated)
    }

    /// An agent pane keeps its relay in the workspace; a terminal pane in
    /// the panel.
    @MainActor
    private static func remoteRelay(panelID: UUID) -> PeerRelaySession? {
        guard let located = AppDelegate.shared?.locateSurface(surfaceId: panelID),
              let workspace = located.tabManager.tabs.first(where: { $0.id == located.workspaceId })
        else { return nil }
        return workspace.remoteAgentPaneSessions[panelID]?.relaySession
            ?? (workspace.panels[panelID] as? TerminalPanel)?.peerPaneSession?.relaySession
    }

    /// claude writes a backgrounded shell's output to
    /// `/tmp/claude-<uid>/<project>/<session>/tasks/<id>.output`. The path
    /// arrives in the agent's stream, so nothing outside this root is opened.
    static let claudeTaskOutputRoot = "/tmp/claude-\(getuid())"
    /// cursor-agent writes each background shell to
    /// `~/.cursor/projects/<project>/terminals/<shell>.txt`.
    static let cursorTerminalRoot = NSHomeDirectory() + "/.cursor/projects"
    /// agy writes each background task to
    /// `~/.gemini/antigravity-cli/brain/<conversation>/.system_generated/tasks/task-<n>.log`.
    static let agyTaskLogRoot = NSHomeDirectory() + "/.gemini/antigravity-cli/brain"

    /// The root a local log path is checked against: the agent directory it
    /// names, else claude's, which `read` then refuses it from.
    static func localRoot(forPath path: String) -> String {
        [cursorTerminalRoot, agyTaskLogRoot].first { path.hasPrefix($0 + "/") } ?? claudeTaskOutputRoot
    }

    /// Blocking file I/O: call it off the main thread.
    static func read(path: String, maxBytes: Int = 65_536,
                     allowedRoot: String = claudeTaskOutputRoot) -> Result {
        guard let root = canonicalPath(allowedRoot) else {
            return .unavailable(reason: "the agent's job log directory does not exist")
        }
        guard let resolved = canonicalPath(path) else {
            return .unavailable(reason: "cannot open the output file")
        }
        guard isInside(resolved, root: root) else {
            return .unavailable(reason: "the output path is outside the agent's job log directory")
        }
        // O_NONBLOCK: opening a FIFO for reading would otherwise wait for a
        // writer, and this runs on every poll.
        let fd = open(resolved, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return .unavailable(reason: "cannot open the output file") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return .unavailable(reason: "the output path is not a regular file")
        }
        // The file opened may not be the one checked if a path component was
        // swapped in between; ask the descriptor where it points.
        guard let opened = openedPath(fd), isInside(opened, root: root) else {
            return .unavailable(reason: "the output path is outside the agent's job log directory")
        }
        return tail(of: handle, measuredSize: UInt64(info.st_size), maxBytes: maxBytes)
    }

    /// `read` for a path a viewer on another machine names. Each root also
    /// holds transcripts and scratch files, so only a job's own log is
    /// served: a file directly in a `tasks` directory under claude's root, as
    /// the daemon's `background_log::read` does, a `terminals/*.txt` under
    /// cursor's, and a `.system_generated/tasks/*.log` under agy's.
    static func readForPeer(path: String, maxBytes: Int = 65_536,
                            allowedRoot: String = claudeTaskOutputRoot,
                            shape: JobLogShape? = nil) -> Result {
        guard path.hasPrefix("/") else {
            return .unavailable(reason: "the output path is not absolute")
        }
        let shape = shape ?? JobLogShape(root: allowedRoot)
        if let root = canonicalPath(allowedRoot), let resolved = canonicalPath(path),
           isInside(resolved, root: root),
           !shape.matches(URL(fileURLWithPath: resolved)) {
            return .unavailable(reason: "the output path is not a task output file")
        }
        return read(path: path, maxBytes: maxBytes, allowedRoot: allowedRoot)
    }

    /// Where each agent keeps a job's log inside its root.
    enum JobLogShape: Equatable {
        case claude, cursor, agy

        init(root: String) {
            switch root {
            case BackgroundTaskLogTail.cursorTerminalRoot: self = .cursor
            case BackgroundTaskLogTail.agyTaskLogRoot: self = .agy
            default: self = .claude
            }
        }

        func matches(_ url: URL) -> Bool {
            let parent = url.deletingLastPathComponent()
            switch self {
            case .claude:
                return parent.lastPathComponent == "tasks"
            case .cursor:
                return parent.lastPathComponent == "terminals" && url.pathExtension == "txt"
            case .agy:
                return parent.lastPathComponent == "tasks" && url.pathExtension == "log"
                    && parent.deletingLastPathComponent().lastPathComponent == ".system_generated"
            }
        }
    }

    /// Reads at most `maxBytes` (plus one byte of look-behind) whatever the
    /// file has grown to since `measuredSize` was taken.
    static func tail(of handle: FileHandle, measuredSize size: UInt64, maxBytes: Int) -> Result {
        do {
            guard size > UInt64(maxBytes) else {
                try handle.seek(toOffset: 0)
                let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
                if data.count <= maxBytes {
                    return .text(String(decoding: data, as: UTF8.self), truncated: false)
                }
                // It grew past the cap after it was measured: the head of the
                // file is not what a tail view shows, so cut at its new size.
                let grown = try handle.seekToEnd()
                return try truncatedTail(of: handle, size: max(grown, UInt64(maxBytes) + 1), maxBytes: maxBytes)
            }
            return try truncatedTail(of: handle, size: size, maxBytes: maxBytes)
        } catch {
            return .unavailable(reason: "cannot read the output file")
        }
    }

    private static func truncatedTail(of handle: FileHandle, size: UInt64, maxBytes: Int) throws -> Result {
        // One byte of look-behind tells whether the cut landed on a line start.
        try handle.seek(toOffset: size - UInt64(maxBytes) - 1)
        var data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        let newline = UInt8(ascii: "\n")
        if data.first == newline {
            data.removeFirst()
        } else if let cut = data.firstIndex(of: newline) {
            data = data[data.index(after: cut)...]
        } else {
            data = Data()
        }
        return .text(String(decoding: data, as: UTF8.self), truncated: true)
    }

    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func openedPath(_ fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func isInside(_ path: String, root: String) -> Bool {
        path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}
