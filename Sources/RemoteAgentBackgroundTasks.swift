import Foundation
import PeerProto
#if DEBUG
import Bonsplit
#endif

/// `surface.agent_background`: the background jobs of the codex, cursor or
/// agy session in a remote pane. A Mac host has already folded them in its
/// own watchers and sends the rows (`{"tasks"}`); a daemon host sends the
/// codex rollout lines that report them (`{"codex"}`) and the viewer folds
/// them as it folds a local rollout. Claude has its own call.
enum RemoteAgentBackgroundWire {
    static let sources: [PaneBackgroundTaskStore.Source] = [.codex, .cursor, .agy]

    struct CodexSession: Equatable {
        let sessionID: String
        let startedAt: Date
        let offset: UInt64
        let lines: [String]
        let more: Bool
        let execs: [CodexExecProcess]
    }

    enum Answer: Equatable {
        case tasks([PaneBackgroundTaskStore.Source: [AgentBackgroundTask]])
        /// nil: no codex session is running in the pane.
        case codex(CodexSession?)
    }

    static func encode(_ bySource: [PaneBackgroundTaskStore.Source: [AgentBackgroundTask]]) -> String? {
        let rows: [[String: Any]] = sources.flatMap { source in
            (bySource[source] ?? []).map { row(of: $0, source: source) }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["tasks": rows]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ json: String) -> Answer? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
            return nil
        }
        if let rows = object["tasks"] as? [[String: Any]] {
            var bySource: [PaneBackgroundTaskStore.Source: [AgentBackgroundTask]] = [:]
            for row in rows {
                guard let (source, task) = task(from: row) else { continue }
                bySource[source, default: []].append(task)
            }
            return .tasks(bySource)
        }
        guard object.keys.contains("codex") else { return nil }
        guard let session = object["codex"] as? [String: Any] else { return .codex(nil) }
        guard let sessionID = session["session_id"] as? String,
              let startedAt = (session["started_at"] as? NSNumber)?.doubleValue,
              let offset = (session["offset"] as? NSNumber)?.uint64Value,
              let lines = session["lines"] as? [String] else { return nil }
        let execs = (session["execs"] as? [[String: Any]] ?? []).compactMap { exec -> CodexExecProcess? in
            guard let pid = (exec["pid"] as? NSNumber)?.int32Value,
                  let started = (exec["started_at"] as? NSNumber)?.doubleValue,
                  let argv = exec["argv"] as? [String] else { return nil }
            return CodexExecProcess(pid: pid, startedAt: Date(timeIntervalSince1970: started),
                                    command: CodexExecCommand.normalized(argv))
        }
        return .codex(CodexSession(
            sessionID: sessionID, startedAt: Date(timeIntervalSince1970: startedAt), offset: offset,
            lines: lines, more: session["more"] as? Bool ?? false, execs: execs
        ))
    }

    private static func row(of task: AgentBackgroundTask, source: PaneBackgroundTaskStore.Source) -> [String: Any] {
        var row: [String: Any] = [
            "source": source.cli.rawValue,
            "id": task.id,
            "task_type": task.taskType,
            "description": task.description,
            "status": statusName(task.status),
            "started_at": task.startedAt.timeIntervalSince1970,
        ]
        row["run_id"] = task.runID
        row["subagent_type"] = task.subagentType
        row["ended_at"] = task.endedAt?.timeIntervalSince1970
        row["output_path"] = task.outputPath
        row["summary"] = task.summary
        return row
    }

    private static func task(from row: [String: Any]) -> (PaneBackgroundTaskStore.Source, AgentBackgroundTask)? {
        guard let source = (row["source"] as? String).flatMap(TerminalAgentCLI.init(rawValue:))
                .flatMap({ cli in sources.first { $0.cli == cli } }),
              let id = row["id"] as? String,
              let taskType = row["task_type"] as? String,
              let status = (row["status"] as? String).flatMap(status(named:)),
              let started = (row["started_at"] as? NSNumber)?.doubleValue else { return nil }
        return (source, AgentBackgroundTask(
            id: id, runID: row["run_id"] as? String, taskType: taskType,
            subagentType: row["subagent_type"] as? String,
            description: row["description"] as? String ?? "", status: status,
            startedAt: Date(timeIntervalSince1970: started),
            endedAt: (row["ended_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) },
            outputPath: row["output_path"] as? String, summary: row["summary"] as? String
        ))
    }

    private static func statusName(_ status: AgentBackgroundTask.Status) -> String {
        switch status {
        case .running: "running"
        case .completed: "completed"
        case .failed: "failed"
        case .stopped: "stopped"
        case .lost: "lost"
        }
    }

    private static func status(named name: String) -> AgentBackgroundTask.Status? {
        switch name {
        case "running": .running
        case "completed": .completed
        case "failed": .failed
        case "stopped": .stopped
        case "lost": .lost
        default: nil
        }
    }
}

/// One remote pane's codex rollout, folded as `CodexPaneBackgroundWatcher`
/// folds a local one. The host reads the file and lists the commands; this
/// keeps the place.
struct RemoteCodexRolloutFollower {
    private(set) var sessionID: String?
    private(set) var offset: UInt64?
    private(set) var tracker = CodexBackgroundTracker()
    private(set) var hasSession = false
    private var execs: [CodexExecProcess] = []
    private var misses = 0
    private var ended = false

    var tasks: [AgentBackgroundTask] { tracker.tasks }

    mutating func apply(_ session: RemoteAgentBackgroundWire.CodexSession?, now: Date) {
        guard let session else {
            guard hasSession, !ended else { return }
            misses += 1
            if misses >= CodexPaneBackgroundWatcher.missesBeforeExit {
                // The host lists commands only of a live codex, and one on a
                // shared app-server keeps running after its TUI quits, so
                // each is lost to sight rather than known to have stopped.
                tracker.sessionEnded(now: now, isRunning: { _ in true })
                ended = true
            }
            return
        }
        misses = 0
        if session.sessionID != sessionID || ended {
            if hasSession {
                let live = session.execs
                tracker.sessionEnded(now: now, isRunning: { exec in live.contains { $0.pid == exec.pid } })
            }
            sessionID = session.sessionID
            offset = nil
            ended = false
        }
        hasSession = true
        offset = session.offset
        for line in session.lines {
            tracker.ingest(line: Data(line.utf8), sessionStartedAt: session.startedAt, now: now)
        }
        execs = session.execs
        tracker.observe(execs: execs)
    }
}

/// Folds the codex, cursor and agy sessions in remote terminal panes into
/// `PaneBackgroundTaskStore`, through each pane's own relay, as
/// `RemoteClaudePaneBackgroundWatcher` does for Claude.
@MainActor
final class RemoteAgentPaneBackgroundWatcher {
    static let shared = RemoteAgentPaneBackgroundWatcher()

    static let maxReadsPerTick = 8

    private let panes: @MainActor () -> [(panelID: UUID, relay: PeerRelaySession)]
    private let publish: @MainActor (UUID, PaneBackgroundTaskStore.Source, [AgentBackgroundTask]) -> Void
    private var followers: [UUID: RemoteCodexRolloutFollower] = [:]
    private var published: [UUID: [PaneBackgroundTaskStore.Source: [AgentBackgroundTask]]] = [:]
    private var inFlight = Set<UUID>()
    /// Panes whose host did not offer the capability at the last ask. The
    /// check is local to the session, so it is asked again every tick: a pane
    /// that reconnects to an upgraded host picks the jobs up.
    private var unsupported = Set<UUID>()
    /// Failed asks in a row; one timeout keeps the rows, a host that keeps
    /// failing loses them.
    private var failures: [UUID: Int] = [:]
    static let failuresBeforeClearing = 3
    private var timer: Timer?
    #if DEBUG
    private var lastLoggedOutcome: [UUID: String] = [:]
    private func note(_ panelID: UUID, _ outcome: String) {
        guard lastLoggedOutcome[panelID] != outcome else { return }
        lastLoggedOutcome[panelID] = outcome
        dlog("bg.remoteAgent pane=\(panelID.uuidString.prefix(8)) \(outcome)")
    }
    #endif

    init(
        panes: @escaping @MainActor () -> [(panelID: UUID, relay: PeerRelaySession)] = RemoteClaudePaneBackgroundWatcher.remoteTerminalPanes,
        publish: @escaping @MainActor (UUID, PaneBackgroundTaskStore.Source, [AgentBackgroundTask]) -> Void = { panelID, source, tasks in
            PaneBackgroundTaskStore.shared.update(panelID: panelID, source: source, tasks: tasks)
        }
    ) {
        self.panes = panes
        self.publish = publish
    }

    func startIfNeeded() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func isUnsupported(_ panelID: UUID) -> Bool { unsupported.contains(panelID) }

    func tick() {
        let live = panes()
        let liveIDs = Set(live.map(\.panelID))
        for gone in Set(followers.keys).union(published.keys).union(unsupported).union(failures.keys)
            .subtracting(liveIDs) {
            followers[gone] = nil
            published[gone] = nil
            unsupported.remove(gone)
            failures[gone] = nil
        }
        for pane in live where !inFlight.contains(pane.panelID) {
            inFlight.insert(pane.panelID)
            let relay = pane.relay
            Task { @MainActor in
                await self.read(panelID: pane.panelID) { sessionID, offset in
                    try await relay.requestAgentBackground(sessionID: sessionID, offset: offset)
                }
                self.inFlight.remove(pane.panelID)
            }
        }
    }

    func read(panelID: UUID, ask: (String?, UInt64?) async throws -> String?) async {
        for _ in 0..<Self.maxReadsPerTick {
            let follower = followers[panelID]
            let json: String?
            do {
                json = try await ask(follower?.sessionID, follower?.offset)
            } catch PeerSessionError.capabilityNotNegotiated {
                #if DEBUG
                note(panelID, "unsupported")
                #endif
                unsupported.insert(panelID)
                clear(panelID)
                return
            } catch {
                #if DEBUG
                note(panelID, "error \(error)")
                #endif
                failed(panelID)
                return
            }
            #if DEBUG
            note(panelID, json == nil ? "transport down" : "answering")
            #endif
            unsupported.remove(panelID)
            // No session yet while the relay reconnects: not the host's failure.
            guard let json else { return }
            guard let answer = RemoteAgentBackgroundWire.decode(json) else {
                failed(panelID)
                return
            }
            failures[panelID] = nil
            switch answer {
            case .tasks(let bySource):
                followers[panelID] = nil
                deliver(panelID, bySource)
                return
            case .codex(let session):
                var next = followers[panelID] ?? RemoteCodexRolloutFollower()
                next.apply(session, now: Date())
                followers[panelID] = next
                if next.hasSession { deliver(panelID, [.codex: next.tasks]) }
                guard session?.more == true else { return }
            }
        }
    }

    private func failed(_ panelID: UUID) {
        let count = (failures[panelID] ?? 0) + 1
        failures[panelID] = count
        if count >= Self.failuresBeforeClearing { clear(panelID) }
    }

    /// Rows the host can no longer vouch for are not left showing as running.
    private func clear(_ panelID: UUID) {
        followers[panelID] = nil
        deliver(panelID, [:])
    }

    /// A source the host stopped reporting is cleared, not left showing its
    /// last rows; one it never reported is left alone.
    private func deliver(_ panelID: UUID, _ bySource: [PaneBackgroundTaskStore.Source: [AgentBackgroundTask]]) {
        var last = published[panelID] ?? [:]
        for source in RemoteAgentBackgroundWire.sources {
            guard let tasks = bySource[source] ?? (last[source] == nil ? nil : []) else { continue }
            guard last[source] != tasks else { continue }
            last[source] = tasks
            publish(panelID, source, tasks)
        }
        published[panelID] = last
    }
}

/// What a Mac host answers to `surface.agent_background`: the rows its own
/// watchers keep for the pane.
enum AgentBackgroundHostAnswer {
    @MainActor
    static func answer(panelID: UUID, store: PaneBackgroundTaskStore? = nil) -> String? {
        let store = store ?? .shared
        let bySource = store.tasksByPanel[panelID] ?? [:]
        return RemoteAgentBackgroundWire.encode(bySource)
    }
}
