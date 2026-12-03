import Foundation
import Observation
import PeerProto
#if DEBUG
import Bonsplit
#endif

/// The background jobs of a Claude session running in a terminal pane, read
/// from its transcript. A native agent reports the same jobs through its
/// stream; a pane's TUI draws them only to the screen, so the transcript is
/// the one structured record left.
struct ClaudeTranscriptBackgroundTracker {
    static let maxRememberedLaunches = 64

    private(set) var ledger = AgentBackgroundTaskLedger()
    /// Bash calls seen but not yet answered, by tool_use id, so the row can
    /// carry the description Claude gave the call. A call that was not asked
    /// to run in the background can still end up there when it outlasts its
    /// timeout, so every Bash call is remembered.
    private var launches: [(id: String, description: String)] = []
    /// Notifications for tasks whose launch result has not been written yet.
    /// Code Mode records a REPL script's shell calls only when the script
    /// settles, so a job that ends while the script still runs is announced
    /// before it is launched.
    private var earlyNotifications: [(taskID: String, event: [String: Any])] = []

    var tasks: [AgentBackgroundTask] { ledger.tasks }

    /// Quoted text — an assistant reply, a queued prompt, a request blob —
    /// repeats task ids and notification markup, so a line counts only when
    /// its top-level shape says it is the event itself.
    mutating func ingest(line: Data, now fallback: Date) {
        guard Self.mayCarryEvent(line),
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              object["isSidechain"] as? Bool != true else { return }
        let now = (object["timestamp"] as? String).flatMap(Self.parseTimestamp) ?? fallback
        switch object["type"] as? String {
        case "assistant":
            rememberLaunches(in: object)
        case "user":
            if let result = object["toolUseResult"] as? [String: Any] {
                applyLaunchResult(result, message: object["message"] as? [String: Any], now: now)
            } else if (object["origin"] as? [String: Any])?["kind"] as? String == "task-notification",
                      let event = Self.notificationEvent(from: object["message"] as? [String: Any]) {
                applyNotification(event, now: now)
            }
        case "attachment":
            // A notification that lands while claude is mid-turn is recorded
            // only as a queued command, never as a user turn.
            guard let attachment = object["attachment"] as? [String: Any],
                  attachment["type"] as? String == "queued_command",
                  (attachment["origin"] as? [String: Any])?["kind"] as? String == "task-notification",
                  let prompt = attachment["prompt"] as? String,
                  let event = Self.notificationEvent(from: ["content": prompt]) else { return }
            applyNotification(event, now: now)
        default:
            return
        }
    }

    mutating func agentExited(now: Date) {
        ledger.agentExited(now: now)
    }

    /// A new session in the same pane: what the old one left running is no
    /// longer reported by anyone.
    mutating func sessionReplaced(now: Date) {
        ledger.abandonRunning(now: now)
        launches.removeAll()
        earlyNotifications.removeAll()
    }

    /// A resumed transcript carries the jobs of the process that wrote it
    /// before; any it left without a notification is not running now.
    mutating func abandonRunning(startedBefore cutoff: Date, now: Date) {
        ledger.abandonRunning(startedBefore: cutoff, now: now)
    }

    static func parseTimestamp(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    private static let markers = ["\"Bash\"", "run_in_background", "backgroundTaskId", "isAsync", "task-notification"]
        .map { Data($0.utf8) }

    private static func mayCarryEvent(_ line: Data) -> Bool {
        markers.contains { line.range(of: $0) != nil }
    }

    private mutating func rememberLaunches(in object: [String: Any]) {
        let content = (object["message"] as? [String: Any])?["content"] as? [Any] ?? []
        for case let block as [String: Any] in content where block["type"] as? String == "tool_use" {
            guard let id = block["id"] as? String,
                  let input = block["input"] as? [String: Any],
                  block["name"] as? String == "Bash" || input["run_in_background"] as? Bool == true else { continue }
            let description = (input["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? input["command"] as? String ?? ""
            launches.removeAll { $0.id == id }
            launches.append((id, description))
        }
        if launches.count > Self.maxRememberedLaunches {
            launches.removeFirst(launches.count - Self.maxRememberedLaunches)
        }
    }

    private mutating func applyNotification(_ event: [String: Any], now: Date) {
        guard let taskID = event["task_id"] as? String else { return }
        if ledger.tasks.contains(where: { $0.id == taskID }) {
            ledger.apply(system: event, now: now)
            return
        }
        earlyNotifications.removeAll { $0.taskID == taskID }
        earlyNotifications.append((taskID, event))
        if earlyNotifications.count > Self.maxRememberedLaunches {
            earlyNotifications.removeFirst(earlyNotifications.count - Self.maxRememberedLaunches)
        }
    }

    private mutating func applyEarlyNotification(for taskID: String, now: Date) {
        guard let index = earlyNotifications.firstIndex(where: { $0.taskID == taskID }) else { return }
        ledger.apply(system: earlyNotifications.remove(at: index).event, now: now)
    }

    private mutating func applyLaunchResult(_ result: [String: Any], message: [String: Any]?, now: Date) {
        if result["isAsync"] as? Bool == true, let agentID = result["agentId"] as? String, !agentID.isEmpty {
            var started: [String: Any] = [
                "subtype": "task_started", "task_id": agentID, "task_type": "local_agent", "is_backgrounded": true,
            ]
            started["description"] = result["description"] as? String
            ledger.apply(system: started, now: now)
            applyEarlyNotification(for: agentID, now: now)
            return
        }
        guard let taskID = result["backgroundTaskId"] as? String, !taskID.isEmpty else { return }
        let toolUseID = ((message?["content"] as? [Any])?.first as? [String: Any])?["tool_use_id"] as? String
        var started: [String: Any] = [
            "subtype": "task_started", "task_id": taskID, "task_type": "local_bash", "is_backgrounded": true,
        ]
        if let toolUseID, let index = launches.firstIndex(where: { $0.id == toolUseID }) {
            started["description"] = launches[index].description
            launches.remove(at: index)
        }
        ledger.apply(system: started, now: now)
        ledger.apply(toolUseResult: result)
        applyEarlyNotification(for: taskID, now: now)
    }

    /// Claude delivers a finished job to the model as a user turn of tagged
    /// text; the ledger reads the stream's `task_notification` instead.
    static func notificationEvent(from message: [String: Any]?) -> [String: Any]? {
        let text: String
        if let string = message?["content"] as? String {
            text = string
        } else if let blocks = message?["content"] as? [Any] {
            text = blocks.compactMap { ($0 as? [String: Any])?["text"] as? String }.joined(separator: "\n")
        } else {
            return nil
        }
        guard let taskID = tag("task-id", in: text) else { return nil }
        var event: [String: Any] = ["subtype": "task_notification", "task_id": taskID]
        event["status"] = tag("status", in: text).map { $0 == "killed" ? "stopped" : $0 }
        event["summary"] = tag("summary", in: text)
        event["output_file"] = tag("output-file", in: text)
        return event
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
              let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
        let value = text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

/// What the Review Board shows for panes outside any team, keyed by pane.
@Observable @MainActor
final class PaneBackgroundTaskStore {
    enum Source: Hashable, Sendable { case claude, codex }

    static let shared = PaneBackgroundTaskStore()

    /// A key exists once an agent session in that pane has been read, so an
    /// empty list means "reported, nothing in the background". A pane can run
    /// claude and codex one after the other; each keeps its own rows.
    private(set) var tasksByPanel: [UUID: [Source: [AgentBackgroundTask]]] = [:]

    func update(panelID: UUID, source: Source, tasks: [AgentBackgroundTask]) {
        guard tasksByPanel[panelID]?[source] != tasks else { return }
        tasksByPanel[panelID, default: [:]][source] = tasks
    }

    func tasks(forPanel panelID: UUID) -> [AgentBackgroundTask]? {
        guard let bySource = tasksByPanel[panelID] else { return nil }
        return [Source.claude, .codex].flatMap { bySource[$0] ?? [] }
            .enumerated()
            .sorted { a, b in
                if a.element.isRunning != b.element.isRunning { return a.element.isRunning }
                if a.element.startedAt != b.element.startedAt { return a.element.startedAt > b.element.startedAt }
                return a.offset < b.offset
            }
            .map(\.element)
    }
}

/// Reads a JSON Lines file a little at a time, handing back whole lines only.
struct JSONLineTail {
    let path: String
    /// How much of an existing file the first read takes from its end.
    let initialReadLimit: UInt64
    private var offset: UInt64?
    private var pending = Data()

    init(path: String, initialReadLimit: UInt64) {
        self.path = path
        self.initialReadLimit = initialReadLimit
    }

    var hasRead: Bool { offset != nil }

    mutating func readLines(maxBytes: Int) -> [Data] {
        guard let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        var dropFirstLine = false
        if offset == nil {
            dropFirstLine = size > initialReadLimit
            offset = dropFirstLine ? size - initialReadLimit : 0
        }
        guard var start = offset else { return [] }
        if size < start {
            start = 0
            pending.removeAll()
        }
        guard size > start,
              (try? handle.seek(toOffset: start)) != nil,
              let chunk = try? handle.read(upToCount: maxBytes), !chunk.isEmpty else {
            offset = start
            return []
        }
        offset = start + UInt64(chunk.count)
        var buffer = pending + chunk
        if dropFirstLine, let newline = buffer.firstIndex(of: 0x0A) {
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        var lines: [Data] = []
        var lineStart = buffer.startIndex
        while let newline = buffer[lineStart...].firstIndex(of: 0x0A) {
            lines.append(Data(buffer[lineStart..<newline]))
            lineStart = buffer.index(after: newline)
        }
        pending = Data(buffer[lineStart...])
        return lines
    }
}

/// A live interactive Claude session and the pane it runs in.
struct ClaudePaneSession: Equatable {
    let surfaceID: UUID
    let pid: pid_t
    let sessionID: String
    let startedAt: Date
    let transcriptPath: String
}

/// Finds Claude sessions from the files Claude keeps for each live process,
/// so a `claude` typed by hand counts even though it skips term-mesh's
/// wrapper and its hooks: `~/.claude/sessions/<pid>.json` names the session,
/// and the process's own environment names the pane it was started in.
final class ClaudePaneSessionDiscovery {
    /// A pid file whose process started this long after the file's own start
    /// belongs to a recycled pid.
    static let pidReuseSlack: TimeInterval = 5

    private struct SessionFile: Decodable {
        let pid: Int32
        let sessionId: String
        let startedAt: Double
        let kind: String?
    }

    private let claudeHome: URL
    private var surfaceByProcess: [String: UUID?] = [:]
    private var transcriptBySession: [String: String] = [:]

    init(claudeHome: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")) {
        self.claudeHome = claudeHome
    }

    /// One session per pane: the newest, should two claim the same one.
    func liveSessions(
        isAlive: (pid_t) -> Bool = ClaudePaneSessionDiscovery.isAlive,
        startTime: (pid_t) -> Date? = ClaudePaneSessionDiscovery.startTime,
        surface: (pid_t) -> UUID? = ClaudePaneSessionDiscovery.surface
    ) -> [ClaudePaneSession] {
        let directory = claudeHome.appendingPathComponent("sessions", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var newest: [UUID: ClaudePaneSession] = [:]
        var seenProcesses = Set<String>()
        for name in names where name.hasSuffix(".json") {
            guard let data = FileManager.default.contents(atPath: directory.appendingPathComponent(name).path),
                  let file = try? JSONDecoder().decode(SessionFile.self, from: data),
                  file.kind == nil || file.kind == "interactive",
                  file.pid > 0, isAlive(file.pid) else { continue }
            let startedAt = Date(timeIntervalSince1970: file.startedAt / 1000)
            if let started = startTime(file.pid),
               started.timeIntervalSince(startedAt) > Self.pidReuseSlack { continue }
            let processKey = "\(file.pid)@\(file.startedAt)"
            seenProcesses.insert(processKey)
            let surfaceID: UUID?
            if let cached = surfaceByProcess[processKey] {
                surfaceID = cached
            } else {
                surfaceID = surface(file.pid)
                surfaceByProcess[processKey] = surfaceID
            }
            guard let surfaceID, let transcript = transcriptPath(for: file.sessionId) else { continue }
            let session = ClaudePaneSession(
                surfaceID: surfaceID, pid: file.pid, sessionID: file.sessionId,
                startedAt: startedAt, transcriptPath: transcript
            )
            if let current = newest[surfaceID], current.startedAt >= startedAt { continue }
            newest[surfaceID] = session
        }
        surfaceByProcess = surfaceByProcess.filter { seenProcesses.contains($0.key) }
        return Array(newest.values)
    }

    /// The transcript lives under a directory named after the project, which
    /// is not always the session's cwd, so it is found by session id.
    private func transcriptPath(for sessionID: String) -> String? {
        if let cached = transcriptBySession[sessionID] { return cached }
        let projects = claudeHome.appendingPathComponent("projects", isDirectory: true)
        let fileName = "\(sessionID).jsonl"
        for project in (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? [] {
            let candidate = projects.appendingPathComponent(project).appendingPathComponent(fileName).path
            if FileManager.default.fileExists(atPath: candidate) {
                transcriptBySession[sessionID] = candidate
                return candidate
            }
        }
        return nil
    }

    static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    static func startTime(_ pid: pid_t) -> Date? {
        TerminalController.processStartTime(of: pid).map { Date(timeIntervalSince1970: Double($0) / 1_000_000) }
    }

    static func surface(_ pid: pid_t) -> UUID? {
        guard let environment = CodexLeaderThreadLocator.processImage(pid: pid)?.environment else { return nil }
        let raw = environment["TERMMESH_SURFACE_ID"] ?? environment["CMUX_SURFACE_ID"]
        return raw.flatMap(UUID.init(uuidString:))
    }
}

/// Tails the transcript of every Claude session found in a terminal pane and
/// folds it into `PaneBackgroundTaskStore`.
final class ClaudeTranscriptBackgroundWatcher {
    static let shared = ClaudeTranscriptBackgroundWatcher(sessions: {
        let discovery = ClaudePaneSessionDiscovery()
        return { discovery.liveSessions() }
    }())

    /// A resumed session can bring a long transcript; its newest part holds
    /// any job still running.
    static let initialReadLimit: UInt64 = 16 << 20
    static let maxReadPerTick = 4 << 20
    static let pollInterval: DispatchTimeInterval = .seconds(2)
    /// Claude rewrites its session file in place, so one unreadable poll is
    /// not an exit.
    static let missesBeforeExit = 2

    private struct Tail {
        var session: ClaudePaneSession
        var file: JSONLineTail
        var tracker: ClaudeTranscriptBackgroundTracker
        var misses = 0
        var ended = false
        var published: [AgentBackgroundTask]?
    }

    private let sessions: () -> [ClaudePaneSession]
    private let queue = DispatchQueue(label: "term-mesh.claude-transcript-background", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var tails: [UUID: Tail] = [:]
    private let publish: @Sendable (UUID, [AgentBackgroundTask]) -> Void

    init(sessions: @escaping () -> [ClaudePaneSession],
         publish: @escaping @Sendable (UUID, [AgentBackgroundTask]) -> Void = { panelID, tasks in
             DispatchQueue.main.async {
                 MainActor.assumeIsolated {
                     PaneBackgroundTaskStore.shared.update(panelID: panelID, source: .claude, tasks: tasks)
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
            var tail: Tail
            if let existing = tails[session.surfaceID] {
                tail = existing
                if existing.session.sessionID != session.sessionID || existing.session.pid != session.pid
                    || existing.ended {
                    tail.tracker.sessionReplaced(now: now)
                    tail = Tail(session: session, file: Self.file(for: session), tracker: tail.tracker)
                }
            } else {
                tail = Tail(session: session, file: Self.file(for: session), tracker: ClaudeTranscriptBackgroundTracker())
            }
            tail.misses = 0
            for line in tail.file.readLines(maxBytes: Self.maxReadPerTick) {
                tail.tracker.ingest(line: line, now: now)
            }
            tail.tracker.abandonRunning(startedBefore: session.startedAt, now: now)
            tails[session.surfaceID] = tail
        }
        for (surface, var tail) in tails where !seen.contains(surface) && !tail.ended {
            tail.misses += 1
            if tail.misses >= Self.missesBeforeExit {
                tail.tracker.agentExited(now: now)
                tail.ended = true
            }
            tails[surface] = tail
        }
        for (surface, var tail) in tails where tail.published != tail.tracker.tasks {
            tail.published = tail.tracker.tasks
            tails[surface] = tail
            publish(surface, tail.tracker.tasks)
        }
    }

    private static func file(for session: ClaudePaneSession) -> JSONLineTail {
        JSONLineTail(path: session.transcriptPath, initialReadLimit: initialReadLimit)
    }
}

/// The host's answer to `surface.claude_background`.
struct RemoteClaudeBackgroundAnswer: Equatable {
    struct Session: Equatable {
        let sessionID: String
        let startedAt: Date
        let offset: UInt64
        let lines: [String]
        let more: Bool
    }

    /// nil: no Claude session is running in the pane.
    let session: Session?

    static func decode(_ json: String) -> RemoteClaudeBackgroundAnswer? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              object.keys.contains("session_id") else { return nil }
        guard let sessionID = object["session_id"] as? String else { return .init(session: nil) }
        guard let startedAt = (object["started_at"] as? NSNumber)?.doubleValue,
              let offset = (object["offset"] as? NSNumber)?.uint64Value,
              let lines = object["lines"] as? [String] else { return nil }
        return .init(session: Session(
            sessionID: sessionID, startedAt: Date(timeIntervalSince1970: startedAt),
            offset: offset, lines: lines, more: object["more"] as? Bool ?? false
        ))
    }
}

/// One remote pane's Claude transcript, folded as `ClaudeTranscriptBackgroundWatcher`
/// folds a local one. The host reads the file; this keeps the place.
struct RemoteClaudeTranscriptFollower {
    private(set) var sessionID: String?
    private(set) var offset: UInt64?
    private(set) var tracker = ClaudeTranscriptBackgroundTracker()
    private(set) var hasSession = false
    private var misses = 0
    private var ended = false

    var tasks: [AgentBackgroundTask] { tracker.tasks }

    mutating func apply(_ answer: RemoteClaudeBackgroundAnswer, now: Date) {
        guard let session = answer.session else {
            guard hasSession, !ended else { return }
            misses += 1
            if misses >= ClaudeTranscriptBackgroundWatcher.missesBeforeExit {
                tracker.agentExited(now: now)
                ended = true
            }
            return
        }
        misses = 0
        if session.sessionID != sessionID || ended {
            if hasSession { tracker.sessionReplaced(now: now) }
            sessionID = session.sessionID
            ended = false
        }
        hasSession = true
        offset = session.offset
        for line in session.lines {
            tracker.ingest(line: Data(line.utf8), now: now)
        }
        tracker.abandonRunning(startedBefore: session.startedAt, now: now)
    }
}

/// Folds the Claude sessions in remote terminal panes into
/// `PaneBackgroundTaskStore`. The session and its transcript are on the host,
/// so each pane asks through its own relay, which the host answers only for a
/// surface that relay attached.
@MainActor
final class RemoteClaudePaneBackgroundWatcher {
    static let shared = RemoteClaudePaneBackgroundWatcher()

    /// Reads of a long transcript in one turn before waiting for the next.
    static let maxReadsPerTick = 8

    private let panes: @MainActor () -> [(panelID: UUID, relay: PeerRelaySession)]
    private let publish: @MainActor (UUID, [AgentBackgroundTask]) -> Void
    private var followers: [UUID: RemoteClaudeTranscriptFollower] = [:]
    private var published: [UUID: [AgentBackgroundTask]] = [:]
    private var inFlight = Set<UUID>()
    /// Panes whose host cannot answer; asked again only after the pane goes.
    private var unsupported = Set<UUID>()
    private var timer: Timer?
    #if DEBUG
    private var lastLoggedPaneCount = -1
    private var lastLoggedOutcome: [UUID: String] = [:]
    private func note(_ panelID: UUID, _ outcome: String) {
        guard lastLoggedOutcome[panelID] != outcome else { return }
        lastLoggedOutcome[panelID] = outcome
        dlog("bg.remoteClaude pane=\(panelID.uuidString.prefix(8)) \(outcome)")
    }
    #endif

    init(
        panes: @escaping @MainActor () -> [(panelID: UUID, relay: PeerRelaySession)] = RemoteClaudePaneBackgroundWatcher.remoteTerminalPanes,
        publish: @escaping @MainActor (UUID, [AgentBackgroundTask]) -> Void = { panelID, tasks in
            PaneBackgroundTaskStore.shared.update(panelID: panelID, source: .claude, tasks: tasks)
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

    func tick() {
        let live = panes()
        #if DEBUG
        if live.count != lastLoggedPaneCount {
            lastLoggedPaneCount = live.count
            dlog("bg.remoteClaude panes=\(live.count)")
        }
        #endif
        let liveIDs = Set(live.map(\.panelID))
        for gone in Set(followers.keys).union(unsupported).subtracting(liveIDs) {
            followers[gone] = nil
            published[gone] = nil
            unsupported.remove(gone)
        }
        for pane in live where !inFlight.contains(pane.panelID) && !unsupported.contains(pane.panelID) {
            inFlight.insert(pane.panelID)
            Task { @MainActor in
                await self.read(panelID: pane.panelID, relay: pane.relay)
                self.inFlight.remove(pane.panelID)
            }
        }
    }

    private func read(panelID: UUID, relay: PeerRelaySession) async {
        for _ in 0..<Self.maxReadsPerTick {
            let follower = followers[panelID] ?? RemoteClaudeTranscriptFollower()
            let json: String?
            do {
                json = try await relay.requestClaudeBackground(
                    sessionID: follower.sessionID, offset: follower.offset
                )
            } catch PeerSessionError.capabilityNotNegotiated {
                #if DEBUG
                note(panelID, "unsupported")
                #endif
                unsupported.insert(panelID)
                return
            } catch {
                #if DEBUG
                note(panelID, "error \(error)")
                #endif
                // A timeout, or the host could not read the transcript: the
                // next tick asks again.
                return
            }
            #if DEBUG
            note(panelID, json == nil ? "transport down" : "answering")
            #endif
            guard let json, let answer = RemoteClaudeBackgroundAnswer.decode(json) else { return }
            var next = followers[panelID] ?? follower
            next.apply(answer, now: Date())
            followers[panelID] = next
            if next.hasSession, published[panelID] != next.tasks {
                published[panelID] = next.tasks
                publish(panelID, next.tasks)
            }
            guard answer.session?.more == true else { return }
        }
    }

    static func remoteTerminalPanes() -> [(panelID: UUID, relay: PeerRelaySession)] {
        guard let app = AppDelegate.shared else { return [] }
        return app.mainWindowContexts.values.flatMap { $0.tabManager.tabs }.flatMap { workspace in
            workspace.panels.values.compactMap { panel in
                guard let session = (panel as? TerminalPanel)?.peerPaneSession else { return nil }
                return (panel.id, session.relaySession)
            }
        }
    }
}
