import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// Line shapes follow a claude 2.x interactive transcript of a background
/// `sleep 60`: the assistant tool_use, the tool_result carrying
/// `toolUseResult.backgroundTaskId`, and the task-notification user turn, or
/// the queued_command attachment that replaces it when the job ends mid-turn.
@MainActor
final class ClaudeTranscriptBackgroundTasksTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private let taskID = "bngjlgp64"
    private let toolUseID = "toolu_01YZ"
    private let output = "/private/tmp/claude-501/proj/session/tasks/bngjlgp64.output"

    private func line(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private var launch: Data {
        line(["type": "assistant", "isSidechain": false, "message": ["role": "assistant", "content": [
            ["type": "tool_use", "id": toolUseID, "name": "Bash",
             "input": ["command": "sleep 60", "description": "Sleep 60 seconds in background",
                       "run_in_background": true]],
        ]]])
    }

    private var launchResult: Data {
        line(["type": "user", "isSidechain": false,
              "message": ["role": "user", "content": [
                  ["tool_use_id": toolUseID, "type": "tool_result",
                   "content": "Command running in background with ID: \(taskID)."],
              ]],
              "toolUseResult": ["stdout": "", "stderr": "", "interrupted": false,
                                "backgroundTaskId": taskID, "backgroundOutputPath": output]])
    }

    private func notification(status: String = "completed") -> Data {
        line(["type": "user", "isSidechain": false,
              "origin": ["kind": "task-notification", "producer": "session-task"],
              "message": ["role": "user", "content": """
                <task-notification>
                <task-id>\(taskID)</task-id>
                <tool-use-id>\(toolUseID)</tool-use-id>
                <output-file>\(output)</output-file>
                <status>\(status)</status>
                <summary>Background command "Sleep 60 seconds in background" completed (exit code 0)</summary>
                </task-notification>
                """]])
    }

    func testTimestampsParseWithAndWithoutFractionalSeconds() {
        let whole = Date(timeIntervalSince1970: 1_790_000_000)
        for _ in 0..<2 {
            XCTAssertEqual(ClaudeTranscriptBackgroundTracker.parseTimestamp("2026-09-21T14:13:20Z"), whole)
            XCTAssertEqual(
                ClaudeTranscriptBackgroundTracker.parseTimestamp("2026-09-21T14:13:20.250Z"),
                whole.addingTimeInterval(0.25)
            )
            XCTAssertNil(ClaudeTranscriptBackgroundTracker.parseTimestamp("not a date"))
        }
    }

    func testLaunchThenNotificationCompletesTheTask() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: launch, now: t0)
        tracker.ingest(line: launchResult, now: t0)

        XCTAssertEqual(tracker.tasks.count, 1)
        let started = tracker.tasks[0]
        XCTAssertEqual(started.id, taskID)
        XCTAssertEqual(started.status, .running)
        XCTAssertEqual(started.taskType, "local_bash")
        XCTAssertEqual(started.description, "Sleep 60 seconds in background")
        XCTAssertEqual(started.outputPath, output)

        tracker.ingest(line: notification(), now: t0.addingTimeInterval(60))
        XCTAssertEqual(tracker.tasks[0].status, .completed)
        XCTAssertEqual(tracker.tasks[0].endedAt, t0.addingTimeInterval(60))
        XCTAssertEqual(tracker.tasks[0].summary,
                       "Background command \"Sleep 60 seconds in background\" completed (exit code 0)")
    }

    private func midTurnNotification(type: String = "queued_command", originKind: String? = "task-notification") -> Data {
        var attachment: [String: Any] = [
            "type": type, "commandMode": "task-notification",
            "prompt": """
                <task-notification>
                <task-id>\(taskID)</task-id>
                <tool-use-id>\(toolUseID)</tool-use-id>
                <output-file>\(output)</output-file>
                <status>completed</status>
                <summary>Background command "Sleep 60 seconds in background" completed (exit code 0)</summary>
                </task-notification>
                """,
        ]
        if let originKind { attachment["origin"] = ["kind": originKind, "producer": "session-task"] }
        return line(["type": "attachment", "isSidechain": false, "attachment": attachment,
                     "timestamp": "1970-01-01T00:17:40.000Z"])
    }

    func testMidTurnAttachmentNotificationCompletesTheTask() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: launch, now: t0)
        tracker.ingest(line: launchResult, now: t0)
        tracker.ingest(line: midTurnNotification(), now: t0.addingTimeInterval(1))

        XCTAssertEqual(tracker.tasks.first?.status, .completed)
        XCTAssertEqual(tracker.tasks.first?.endedAt, t0.addingTimeInterval(60))
        XCTAssertEqual(tracker.tasks.first?.summary,
                       "Background command \"Sleep 60 seconds in background\" completed (exit code 0)")
    }

    func testAttachmentsThatAreNotTaskNotificationsChangeNothing() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: launchResult, now: t0)
        for other in [midTurnNotification(type: "prompt_snapshot"), midTurnNotification(originKind: nil),
                      midTurnNotification(originKind: "user")] {
            tracker.ingest(line: other, now: t0)
        }
        XCTAssertEqual(tracker.tasks.map(\.status), [.running])
    }

    func testNotificationWrittenBeforeItsLaunchCompletesTheTaskOnceLaunched() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: midTurnNotification(), now: t0)
        XCTAssertTrue(tracker.tasks.isEmpty)

        tracker.ingest(line: launch, now: t0)
        tracker.ingest(line: launchResult, now: t0.addingTimeInterval(20))
        XCTAssertEqual(tracker.tasks.map(\.status), [.completed])
        XCTAssertEqual(tracker.tasks.first?.endedAt, t0.addingTimeInterval(20))
        XCTAssertEqual(tracker.tasks.first?.description, "Sleep 60 seconds in background")
    }

    func testEarlyNotificationDoesNotOutliveItsSession() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: notification(), now: t0)
        tracker.sessionReplaced(now: t0)
        tracker.ingest(line: launchResult, now: t0)
        XCTAssertEqual(tracker.tasks.map(\.status), [.running])
    }

    func testAttachmentNotificationAdmitsNoUnknownTask() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: midTurnNotification(), now: t0)
        XCTAssertTrue(tracker.tasks.isEmpty)
    }

    func testKilledNotificationEndsAsStopped() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: launchResult, now: t0)
        tracker.ingest(line: notification(status: "killed"), now: t0)
        XCTAssertEqual(tracker.tasks.first?.status, .stopped)
    }

    func testLinesThatOnlyQuoteTheTaskAdmitNothing() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        let quotingReply = line(["type": "assistant", "message": ["role": "assistant", "content": [
            ["type": "text", "text": "backgroundTaskId \(taskID) <task-notification><task-id>\(taskID)</task-id>"],
        ]]])
        let queuedPromptQuotingIt = line(["type": "queue-operation", "operation": "enqueue",
                           "content": "why did <task-notification><task-id>\(taskID)</task-id><status>completed</status></task-notification> end?"])
        // A prompt typed while claude is busy is enqueued the same way; one
        // that opens with a pasted notification must not end the task either.
        let queuedPromptOpeningWithIt = line(["type": "queue-operation", "operation": "enqueue",
                           "content": "<task-notification><task-id>\(taskID)</task-id><status>completed</status></task-notification>\nwhy did this end?"])
        let dequeued = line(["type": "queue-operation", "operation": "dequeue",
                             "content": "<task-notification><task-id>\(taskID)</task-id><status>completed</status></task-notification>"])
        let blob = line(["type": "api-request-blob", "message": ["role": "user", "content": [
            ["type": "text", "text": "<task-notification><task-id>\(taskID)</task-id><status>completed</status>"],
        ]]])
        let notificationWithoutOrigin = line(["type": "user", "message": ["role": "user",
            "content": "<task-notification><task-id>\(taskID)</task-id><status>completed</status></task-notification>"]])

        let quotes = [quotingReply, queuedPromptQuotingIt, queuedPromptOpeningWithIt, dequeued, blob, notificationWithoutOrigin]
        for quoted in quotes {
            tracker.ingest(line: quoted, now: t0)
        }
        XCTAssertTrue(tracker.tasks.isEmpty)

        tracker.ingest(line: launchResult, now: t0)
        for quoted in quotes {
            tracker.ingest(line: quoted, now: t0)
        }
        XCTAssertEqual(tracker.tasks.map(\.status), [.running], "a quoted notification must not end a running task")
    }

    private func enqueuedNotification(status: String) -> Data {
        line(["type": "queue-operation", "operation": "enqueue", "timestamp": "1970-01-01T00:20:00.000Z",
              "sessionId": "session",
              "content": """
                <task-notification>
                <task-id>\(taskID)</task-id>
                <tool-use-id>\(toolUseID)</tool-use-id>
                <output-file>\(output)</output-file>
                <status>\(status)</status>
                <summary>Background command "Sleep 60 seconds in background" was stopped</summary>
                </task-notification>
                """])
    }

    /// Seen in real transcripts: a job killed, or a session that exits, before
    /// the notification is delivered leaves only the enqueue line.
    func testNotificationOnlyEnqueuedStillEndsTheTask() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: launch, now: t0)
        tracker.ingest(line: launchResult, now: t0)
        tracker.ingest(line: enqueuedNotification(status: "killed"), now: t0.addingTimeInterval(60))

        XCTAssertEqual(tracker.tasks.count, 1)
        XCTAssertEqual(tracker.tasks.first?.status, .stopped)
        XCTAssertEqual(tracker.tasks.first?.description, "Sleep 60 seconds in background")
    }

    func testEnqueuedThenDeliveredNotificationEndsTheTaskOnce() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: launchResult, now: t0)
        tracker.ingest(line: enqueuedNotification(status: "completed"), now: t0.addingTimeInterval(60))
        tracker.ingest(line: notification(), now: t0.addingTimeInterval(61))

        XCTAssertEqual(tracker.tasks.map(\.status), [.completed])
    }

    /// Code Mode writes a script's launches when the script settles, so the
    /// enqueue can come first.
    func testEnqueuedNotificationBeforeItsLaunchEndsTheTaskOnceLaunched() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: enqueuedNotification(status: "completed"), now: t0)
        XCTAssertTrue(tracker.tasks.isEmpty)

        tracker.ingest(line: launchResult, now: t0)
        XCTAssertEqual(tracker.tasks.map(\.status), [.completed])
    }

    func testNotificationForAnUnknownTaskAdmitsNothing() {
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: notification(), now: t0)
        XCTAssertTrue(tracker.tasks.isEmpty)
    }

    func testSidechainLaunchIsIgnored() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: launchResult) as? [String: Any])
        object["isSidechain"] = true
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: line(object), now: t0)
        XCTAssertTrue(tracker.tasks.isEmpty)
    }

    func testBashBackgroundedAfterItsTimeoutKeepsItsDescription() {
        let foreground = line(["type": "assistant", "message": ["role": "assistant", "content": [
            ["type": "tool_use", "id": toolUseID, "name": "Bash",
             "input": ["command": "make test", "description": "Run the test suite", "timeout": 120_000]],
        ]]])
        let timedOut = line(["type": "user",
                             "message": ["role": "user", "content": [["tool_use_id": toolUseID, "type": "tool_result"]]],
                             "toolUseResult": ["stdout": "", "backgroundTaskId": taskID, "timedOutAfterMs": 120_000,
                                               "backgroundOutputPath": output]])
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: foreground, now: t0)
        tracker.ingest(line: timedOut, now: t0)
        XCTAssertEqual(tracker.tasks.first?.description, "Run the test suite")
        XCTAssertEqual(tracker.tasks.first?.status, .running)
    }

    func testAsyncAgentRunsUntilItsNotification() {
        let agentID = "ae703331ca64737e2"
        let launched = line(["type": "user",
                             "message": ["role": "user", "content": [["tool_use_id": "toolu_agent", "type": "tool_result"]]],
                             "toolUseResult": ["isAsync": true, "status": "async_launched", "agentId": agentID,
                                               "description": "Audit loops", "outputFile": "/tmp/claude-501/x/tasks/\(agentID).output"]])
        let syncAgent = line(["type": "user",
                              "message": ["role": "user", "content": [["tool_use_id": "toolu_sync", "type": "tool_result"]]],
                              "toolUseResult": ["isAsync": false, "status": "completed", "agentId": "a-sync"]])
        let done = line(["type": "user", "origin": ["kind": "task-notification"],
                         "message": ["role": "user", "content":
                            "<task-notification><task-id>\(agentID)</task-id><status>completed</status><summary>Agent done</summary></task-notification>"]])
        var tracker = ClaudeTranscriptBackgroundTracker()
        tracker.ingest(line: syncAgent, now: t0)
        tracker.ingest(line: launched, now: t0)
        XCTAssertEqual(tracker.tasks.map(\.id), [agentID])
        XCTAssertEqual(tracker.tasks.first?.taskType, "local_agent")
        XCTAssertEqual(tracker.tasks.first?.description, "Audit loops")
        XCTAssertEqual(tracker.tasks.first?.status, .running)
        tracker.ingest(line: done, now: t0)
        XCTAssertEqual(tracker.tasks.first?.status, .completed)
        XCTAssertEqual(tracker.tasks.first?.summary, "Agent done")
    }

    func testExitStopsRunningAndReplacementMarksItLost() {
        var exited = ClaudeTranscriptBackgroundTracker()
        exited.ingest(line: launchResult, now: t0)
        exited.agentExited(now: t0)
        XCTAssertEqual(exited.tasks.first?.status, .stopped)

        var replaced = ClaudeTranscriptBackgroundTracker()
        replaced.ingest(line: launchResult, now: t0)
        replaced.sessionReplaced(now: t0)
        XCTAssertEqual(replaced.tasks.first?.status, .lost)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-bg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func session(_ surface: UUID, _ id: String, _ path: URL,
                         pid: pid_t = 42, startedAt: Date? = nil) -> ClaudePaneSession {
        ClaudePaneSession(surfaceID: surface, pid: pid, sessionID: id,
                          startedAt: startedAt ?? t0.addingTimeInterval(-3600), transcriptPath: path.path)
    }

    private func timestamped(_ data: Data, _ date: Date) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        object["timestamp"] = formatter.string(from: date)
        return line(object)
    }

    func testWatcherReadsAppendedLinesAndHoldsAPartialOne() throws {
        let transcript = try makeTemporaryDirectory().appendingPathComponent("session.jsonl")
        FileManager.default.createFile(atPath: transcript.path, contents: launch + Data("\n".utf8))

        let surface = UUID()
        let live = session(surface, "s1", transcript)
        let published = PublishedTasks()
        let watcher = ClaudeTranscriptBackgroundWatcher(sessions: { [live] }) { published.record($0, $1) }

        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface], [])

        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        let result = launchResult
        handle.write(result.prefix(40))
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface], [])

        handle.write(result.dropFirst(40) + Data("\n".utf8))
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface]?.first?.status, .running)
        XCTAssertEqual(published.latest[surface]?.first?.description, "Sleep 60 seconds in background")

        handle.write(notification() + Data("\n".utf8))
        try handle.close()
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface]?.first?.status, .completed)
        let count = published.count
        watcher.tick(now: t0)
        XCTAssertEqual(published.count, count, "an unchanged transcript publishes nothing")
    }

    func testLineTimestampsDateTheTask() throws {
        let transcript = try makeTemporaryDirectory().appendingPathComponent("session.jsonl")
        let started = t0.addingTimeInterval(-120), ended = t0.addingTimeInterval(-60)
        let lines = try timestamped(launchResult, started) + Data("\n".utf8)
            + timestamped(notification(), ended) + Data("\n".utf8)
        FileManager.default.createFile(atPath: transcript.path, contents: lines)
        let surface = UUID()
        let live = session(surface, "s1", transcript)
        let published = PublishedTasks()
        let watcher = ClaudeTranscriptBackgroundWatcher(sessions: { [live] }) { published.record($0, $1) }
        watcher.tick(now: t0)
        let task = try XCTUnwrap(published.latest[surface]?.first)
        XCTAssertEqual(task.startedAt.timeIntervalSince1970, started.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(task.endedAt).timeIntervalSince1970, ended.timeIntervalSince1970, accuracy: 0.001)
    }

    func testResumedTranscriptsUnfinishedJobFromAnEarlierProcessIsLost() throws {
        let transcript = try makeTemporaryDirectory().appendingPathComponent("session.jsonl")
        FileManager.default.createFile(
            atPath: transcript.path,
            contents: try timestamped(launchResult, t0.addingTimeInterval(-600)) + Data("\n".utf8)
        )
        let surface = UUID()
        let resumed = session(surface, "s1", transcript, startedAt: t0.addingTimeInterval(-10))
        let published = PublishedTasks()
        let watcher = ClaudeTranscriptBackgroundWatcher(sessions: { [resumed] }) { published.record($0, $1) }
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface]?.map(\.status), [.lost])
    }

    func testSessionEndsOnlyAfterRepeatedMisses() throws {
        let transcript = try makeTemporaryDirectory().appendingPathComponent("session.jsonl")
        FileManager.default.createFile(atPath: transcript.path, contents: launchResult + Data("\n".utf8))
        let surface = UUID()
        let live = session(surface, "s1", transcript)
        var listed = [live]
        let published = PublishedTasks()
        let watcher = ClaudeTranscriptBackgroundWatcher(sessions: { listed }) { published.record($0, $1) }
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface]?.first?.status, .running)

        listed = []
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface]?.first?.status, .running, "one missed poll is a rewrite, not an exit")
        listed = [live]
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface]?.first?.status, .running)

        listed = []
        watcher.tick(now: t0)
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface]?.first?.status, .stopped)
    }

    func testNewSessionInThePaneMarksItsPredecessorLost() throws {
        let dir = try makeTemporaryDirectory()
        let first = dir.appendingPathComponent("a.jsonl"), second = dir.appendingPathComponent("b.jsonl")
        FileManager.default.createFile(atPath: first.path, contents: launchResult + Data("\n".utf8))
        FileManager.default.createFile(atPath: second.path, contents: Data())
        let surface = UUID()
        var listed = [session(surface, "s1", first)]
        let published = PublishedTasks()
        let watcher = ClaudeTranscriptBackgroundWatcher(sessions: { listed }) { published.record($0, $1) }
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface]?.first?.status, .running)

        listed = [session(surface, "s2", second)]
        watcher.tick(now: t0)
        XCTAssertEqual(published.latest[surface]?.first?.status, .lost)
    }

    func testDiscoveryMapsLiveInteractiveSessionsToPanes() throws {
        let home = try makeTemporaryDirectory()
        let sessions = home.appendingPathComponent("sessions"), project = home.appendingPathComponent("projects/-p")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let started: Double = 1_000_000
        func sessionFile(pid: Int32, id: String, startedAt: Double = started, kind: String = "interactive") throws {
            let body: [String: Any] = ["pid": pid, "sessionId": id, "startedAt": startedAt, "kind": kind,
                                       "messagingSocketPath": "/tmp/secret.sock"]
            try JSONSerialization.data(withJSONObject: body).write(to: sessions.appendingPathComponent("\(pid).json"))
            FileManager.default.createFile(atPath: project.appendingPathComponent("\(id).jsonl").path, contents: Data())
        }
        let paneA = UUID(), paneB = UUID()
        try sessionFile(pid: 10, id: "old-a")
        try sessionFile(pid: 11, id: "new-a", startedAt: started + 5_000)
        try sessionFile(pid: 12, id: "dead")
        try sessionFile(pid: 13, id: "reused")
        try sessionFile(pid: 14, id: "print", kind: "print")
        try sessionFile(pid: 15, id: "b")
        try sessionFile(pid: 16, id: "no-pane")
        try "{".write(to: sessions.appendingPathComponent("17.json"), atomically: true, encoding: .utf8)

        let surfaces: [pid_t: UUID] = [10: paneA, 11: paneA, 12: paneB, 13: paneB, 14: paneB, 15: paneB]
        let found = ClaudePaneSessionDiscovery(claudeHome: home).liveSessions(
            isAlive: { $0 != 12 },
            startTime: { pid in
                Date(timeIntervalSince1970: started / 1000 + (pid == 13 ? 60 : 0))
            },
            surface: { surfaces[$0] }
        )
        let bySurface = Dictionary(uniqueKeysWithValues: found.map { ($0.surfaceID, $0) })
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(bySurface[paneA]?.sessionID, "new-a", "the newer session in a pane wins")
        XCTAssertEqual(bySurface[paneB]?.sessionID, "b")
        XCTAssertEqual(bySurface[paneB]?.transcriptPath, project.appendingPathComponent("b.jsonl").path)
    }

    func testTerminalPanesSkipTeamAgentsAndUnreportedPanes() {
        let reported = UUID(), agentPane = UUID(), silent = UUID()
        let panes = [
            BoardTerminalPane(panelID: reported, title: "claude", workspaceTitle: "term-mesh"),
            BoardTerminalPane(panelID: agentPane, title: "worker", workspaceTitle: "term-mesh"),
            BoardTerminalPane(panelID: silent, title: "zsh", workspaceTitle: "term-mesh"),
        ]
        let stored: [UUID: [AgentBackgroundTask]] = [reported: [], agentPane: []]
        let agents = ReviewBoardViewModel.terminalPaneAgents(
            panes, excluding: [agentPane], tasks: { stored[$0] }
        )
        XCTAssertEqual(agents.map(\.agentInstanceId), ["pane:\(reported.uuidString)"])
        XCTAssertEqual(agents.first?.agentName, "claude")
        XCTAssertEqual(agents.first?.teamName, "term-mesh")
        XCTAssertEqual(agents.first?.tasks, [])
        XCTAssertEqual(agents.first?.isRemote, false)
    }

    func testTerminalPaneRowCarriesItsCLI() {
        let pane = UUID()
        let agents = ReviewBoardViewModel.terminalPaneAgents(
            [BoardTerminalPane(panelID: pane, title: "codex", workspaceTitle: "term-mesh")],
            excluding: [], tasks: { _ in [] }, cli: { $0 == pane ? .codex : nil }
        )
        XCTAssertEqual(agents.first?.cli, .codex)
    }

    func testPaneCLIIsTheSourceThatStartedAJobLast() {
        func job(_ id: String, at start: TimeInterval) -> AgentBackgroundTask {
            AgentBackgroundTask(id: id, runID: nil, taskType: "local_bash", subagentType: nil,
                                description: "", status: .running,
                                startedAt: Date(timeIntervalSince1970: start), endedAt: nil,
                                outputPath: nil, summary: nil)
        }
        XCTAssertNil(PaneBackgroundTaskStore.cli(of: [:]))
        XCTAssertEqual(PaneBackgroundTaskStore.cli(of: [.claude: []]), .claude)
        XCTAssertEqual(PaneBackgroundTaskStore.cli(of: [.codex: [job("c", at: 1)]]), .codex)
        XCTAssertEqual(PaneBackgroundTaskStore.cli(of: [.claude: [job("a", at: 5)], .codex: [job("c", at: 9)]]), .codex)
        XCTAssertEqual(PaneBackgroundTaskStore.cli(of: [.claude: [job("a", at: 9)], .codex: [job("c", at: 5)]]), .claude)
    }

    /// A remote pane's jobs are read through that pane, so its row carries it.
    func testRemoteTerminalPaneRowCarriesThePane() {
        let pane = UUID()
        let agents = ReviewBoardViewModel.terminalPaneAgents(
            [BoardTerminalPane(panelID: pane, title: "claude", workspaceTitle: "jwserver69", isRemote: true)],
            excluding: [], tasks: { _ in [] }
        )
        XCTAssertEqual(agents.first?.isRemote, true)
        XCTAssertEqual(agents.first?.panelID, pane)
    }

    private func remoteAnswer(_ session: String, offset: UInt64, _ lines: [Data], more: Bool = false)
        -> RemoteClaudeBackgroundAnswer {
        .init(session: .init(sessionID: session, startedAt: t0.addingTimeInterval(-10), offset: offset,
                             lines: lines.map { String(decoding: $0, as: UTF8.self) }, more: more))
    }

    func testRemoteAnswerDecoding() {
        XCTAssertEqual(RemoteClaudeBackgroundAnswer.decode(#"{"session_id":null}"#), .init(session: nil))
        XCTAssertEqual(
            RemoteClaudeBackgroundAnswer.decode(
                #"{"session_id":"s1","started_at":990,"offset":42,"lines":["{}"],"more":true}"#
            ),
            .init(session: .init(sessionID: "s1", startedAt: Date(timeIntervalSince1970: 990),
                                 offset: 42, lines: ["{}"], more: true))
        )
        XCTAssertNil(RemoteClaudeBackgroundAnswer.decode(#"{"session_id":"s1","lines":[]}"#))
        XCTAssertNil(RemoteClaudeBackgroundAnswer.decode(#"{"lines":[]}"#))
        XCTAssertNil(RemoteClaudeBackgroundAnswer.decode("not json"))
    }

    private func transcriptFile(_ data: Data) throws -> String {
        let path = NSTemporaryDirectory() + "host-transcript-\(UUID().uuidString).jsonl"
        try data.write(to: URL(fileURLWithPath: path))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return path
    }

    private func joined(_ lines: [Data]) -> Data {
        lines.reduce(into: Data()) { $0.append($1); $0.append(0x0A) }
    }

    func testHostChunkSendsOnlyEventLinesAndLeavesAPartialLineForTheNextRead() throws {
        let (launch, launchResult) = (self.launch, self.launchResult)
        let reply = line(["type": "assistant", "message": ["content": [["type": "text", "text": "hi"]]]])
        let whole = joined([launch, reply, launchResult])
        let path = try transcriptFile(whole + Data(#"{"type":"user","backgroundTask"#.utf8))
        let chunk = try XCTUnwrap(ClaudeTranscriptEventChunk.read(path: path, from: nil))
        XCTAssertEqual(chunk.lines, [launch, launchResult].map { String(decoding: $0, as: UTF8.self) })
        XCTAssertEqual(chunk.offset, UInt64(whole.count))
        XCTAssertTrue(chunk.more, "the partial line is still past the offset")

        let again = try XCTUnwrap(ClaudeTranscriptEventChunk.read(path: path, from: chunk.offset))
        XCTAssertEqual(again.lines, [])
        XCTAssertEqual(again.offset, chunk.offset)
    }

    func testHostChunkStartsAtALineInsideTheTailOfALongTranscript() throws {
        let notification = self.notification()
        let path = try transcriptFile(joined([launch, launchResult, notification]))
        let tailBytes = UInt64(notification.count + 1 + 10)
        let chunk = try XCTUnwrap(ClaudeTranscriptEventChunk.read(path: path, from: nil, initialBytes: tailBytes))
        XCTAssertEqual(chunk.lines, [String(decoding: notification, as: UTF8.self)])
        XCTAssertFalse(chunk.more)
    }

    func testHostChunkRestartsWhenTheOffsetIsPastTheEnd() throws {
        let path = try transcriptFile(joined([launch]))
        let chunk = try XCTUnwrap(ClaudeTranscriptEventChunk.read(path: path, from: 1_000_000))
        XCTAssertEqual(chunk.lines.count, 1)
    }

    func testHostChunkStopsAtTheAnswerBudgetAndContinuesFromThere() throws {
        let (launch, launchResult) = (self.launch, self.launchResult)
        let path = try transcriptFile(joined([launch, launchResult]))
        let first = try XCTUnwrap(ClaudeTranscriptEventChunk.read(path: path, from: nil, answerBytes: launch.count))
        XCTAssertEqual(first.lines.count, 1)
        XCTAssertEqual(first.offset, UInt64(launch.count + 1))
        XCTAssertTrue(first.more)
        let second = try XCTUnwrap(ClaudeTranscriptEventChunk.read(path: path, from: first.offset, answerBytes: launch.count))
        XCTAssertEqual(second.lines, [String(decoding: launchResult, as: UTF8.self)])
        XCTAssertFalse(second.more)
    }

    func testHostChunkSkipsALineLongerThanOneReadAndReachesTheEventsAfterIt() throws {
        let launch = self.launch
        let readBytes = launch.count + 16
        let long = Data(repeating: UInt8(ascii: "x"), count: readBytes * 3 + 5)
        let path = try transcriptFile(joined([long, launch]))

        let first = try XCTUnwrap(ClaudeTranscriptEventChunk.read(path: path, from: 0, readBytes: readBytes))
        XCTAssertEqual(first.lines, [])
        XCTAssertEqual(first.offset, UInt64(readBytes), "a read with no newline still moves past the long line")
        XCTAssertTrue(first.more)

        var offset = first.offset
        var lines: [String] = []
        for _ in 0..<16 {
            let chunk = try XCTUnwrap(ClaudeTranscriptEventChunk.read(path: path, from: offset, readBytes: readBytes))
            XCTAssertGreaterThan(chunk.offset, offset, "every read moves forward")
            lines += chunk.lines
            offset = chunk.offset
            if !chunk.more { break }
        }
        XCTAssertEqual(lines, [String(decoding: launch, as: UTF8.self)])
        XCTAssertEqual(offset, UInt64(long.count + 1 + launch.count + 1))
    }

    func testHostReaderSharesOneSessionScanInsideTheWindow() async throws {
        let path = try transcriptFile(joined([launch, launchResult]))
        let surfaceID = UUID()
        let session = ClaudePaneSession(surfaceID: surfaceID, pid: 1, sessionID: "s1",
                                        startedAt: t0, transcriptPath: path)
        let scans = LockedCounter()
        let clock = LockedClock(1_000)
        let reader = ClaudeBackgroundHostReader(sessions: { scans.increment(); return [session] }, now: clock.read)

        for _ in 0..<3 {
            let json = try await reader.answer(surfaceID: surfaceID, sessionID: nil, offset: nil).get()
            XCTAssertEqual(RemoteClaudeBackgroundAnswer.decode(json)?.session?.sessionID, "s1")
        }
        XCTAssertEqual(scans.value, 1)

        clock.advance(ClaudeBackgroundHostReader.sessionsTTL / 2)
        _ = try await reader.answer(surfaceID: UUID(), sessionID: nil, offset: nil).get()
        XCTAssertEqual(scans.value, 1, "another pane inside the window shares the scan")

        clock.advance(ClaudeBackgroundHostReader.sessionsTTL / 2)
        _ = try await reader.answer(surfaceID: surfaceID, sessionID: nil, offset: nil).get()
        XCTAssertEqual(scans.value, 2, "the window has passed")

        clock.advance(-5)
        _ = try await reader.answer(surfaceID: surfaceID, sessionID: nil, offset: nil).get()
        XCTAssertEqual(scans.value, 3, "a clock that went back does not keep an old scan")
    }

    func testHostAnswerIsWhatTheViewersFollowerFolds() throws {
        let path = try transcriptFile(joined([launch, launchResult]))
        let session = ClaudePaneSession(surfaceID: UUID(), pid: 1, sessionID: "s1",
                                        startedAt: t0.addingTimeInterval(-10), transcriptPath: path)
        let json = try ClaudeBackgroundHostReader.answer(session: session, sessionID: nil, offset: nil).get()
        let answer = try XCTUnwrap(RemoteClaudeBackgroundAnswer.decode(json))
        XCTAssertEqual(answer.session?.sessionID, "s1")
        XCTAssertEqual(answer.session?.startedAt, session.startedAt)
        var follower = RemoteClaudeTranscriptFollower()
        follower.apply(answer, now: t0)
        XCTAssertEqual(follower.tasks.map(\.id), [taskID])
        XCTAssertEqual(follower.tasks.first?.status, .running)

        let stale = try ClaudeBackgroundHostReader.answer(session: session, sessionID: "s0", offset: 999).get()
        XCTAssertEqual(RemoteClaudeBackgroundAnswer.decode(stale)?.session?.lines.count, 2,
                       "another session's offset is not applied to this one")

        let none = try ClaudeBackgroundHostReader.answer(session: nil, sessionID: "s1", offset: 5).get()
        XCTAssertEqual(RemoteClaudeBackgroundAnswer.decode(none), .init(session: nil))
    }

    func testRemoteFollowerFoldsTheHostsLinesAndKeepsItsPlace() {
        var follower = RemoteClaudeTranscriptFollower()
        follower.apply(.init(session: nil), now: t0)
        XCTAssertFalse(follower.hasSession, "a pane with no claude is not listed")

        follower.apply(remoteAnswer("s1", offset: 100, [launch, launchResult]), now: t0)
        XCTAssertEqual(follower.sessionID, "s1")
        XCTAssertEqual(follower.offset, 100)
        XCTAssertEqual(follower.tasks.map(\.id), [taskID])
        XCTAssertEqual(follower.tasks.first?.status, .running)
        XCTAssertEqual(follower.tasks.first?.description, "Sleep 60 seconds in background")

        follower.apply(remoteAnswer("s1", offset: 160, [notification()]), now: t0.addingTimeInterval(60))
        XCTAssertEqual(follower.offset, 160)
        XCTAssertEqual(follower.tasks.first?.status, .completed)
    }

    func testRemoteFollowerCompletesAJobWhoseNotificationCameInAnEarlierAnswer() {
        var follower = RemoteClaudeTranscriptFollower()
        follower.apply(remoteAnswer("s1", offset: 40, [midTurnNotification()]), now: t0)
        XCTAssertTrue(follower.tasks.isEmpty)

        follower.apply(remoteAnswer("s1", offset: 100, [launch, launchResult]), now: t0.addingTimeInterval(20))
        XCTAssertEqual(follower.tasks.map(\.status), [.completed])
    }

    func testRemoteFollowerEndsAfterRepeatedMissesAndReplacesAnotherSession() {
        var exited = RemoteClaudeTranscriptFollower()
        exited.apply(remoteAnswer("s1", offset: 1, [launchResult]), now: t0)
        exited.apply(.init(session: nil), now: t0)
        XCTAssertEqual(exited.tasks.first?.status, .running, "one miss is not an exit")
        exited.apply(.init(session: nil), now: t0)
        XCTAssertEqual(exited.tasks.first?.status, .stopped)

        var replaced = RemoteClaudeTranscriptFollower()
        replaced.apply(remoteAnswer("s1", offset: 1, [launchResult]), now: t0)
        replaced.apply(remoteAnswer("s2", offset: 5, []), now: t0)
        XCTAssertEqual(replaced.sessionID, "s2")
        XCTAssertEqual(replaced.offset, 5)
        XCTAssertEqual(replaced.tasks.first?.status, .lost)
    }
}

private final class PublishedTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: [AgentBackgroundTask]] = [:]
    private var publishes = 0

    func record(_ panel: UUID, _ tasks: [AgentBackgroundTask]) {
        lock.lock(); defer { lock.unlock() }
        values[panel] = tasks
        publishes += 1
    }

    var latest: [UUID: [AgentBackgroundTask]] { lock.lock(); defer { lock.unlock() }; return values }
    var count: Int { lock.lock(); defer { lock.unlock() }; return publishes }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval
    init(_ time: TimeInterval) { self.time = time }
    func read() -> TimeInterval { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}
