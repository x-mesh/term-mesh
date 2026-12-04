import XCTest
import PeerProto

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class CursorAgyPaneBackgroundTasksTests: XCTestCase {
    // MARK: cursor

    private let runningFile = """
    ---
    pid: 51964
    cwd: "/private/tmp/sample-cursor"
    command: "sh -c 'echo s; sleep 60; echo e; exit 5'"
    title: "Background sleep command exiting 5"
    status: running  
    started_at: 2026-12-04T02:46:37.852Z
    running_for_ms: 20006    
    ---
    s

    """

    private let failedFile = """
    ---
    pid: 85876
    cwd: "/private/tmp/sample-cursor"
    command: "sh -c 'echo start; sleep 6; echo end; exit 3'"
    title: "Background shell script with exit 3"
    status: failed   
    started_at: 2026-12-04T02:35:26.186Z
    running_for_ms: 6148     
    ---
    start
    end

    ---
    exit_code: 3
    elapsed_ms: 6148
    ended_at: 2026-12-04T02:35:32.334Z
    ---
    """

    /// An older cursor-agent writes no status or title.
    private let oldFormatFile = """
    ---
    pid: 13182
    cwd: "/Users/me/repo"
    command: "xcodebuild build"
    started_at: 2026-07-16T13:46:56.410Z
    running_for_ms: 175004   
    ---
    output

    ---
    exit_code: 0
    elapsed_ms: 179088
    ended_at: 2026-07-16T13:49:55.498Z
    ---
    """

    private func date(_ raw: String) -> Date { CursorTerminalRecord.parseDate(raw)! }

    func testCursorRecordOfARunningShell() throws {
        let record = try XCTUnwrap(CursorTerminalRecord.parse(head: runningFile, tail: "", shellID: "842227"))
        XCTAssertEqual(record.pid, 51964)
        XCTAssertEqual(record.title, "Background sleep command exiting 5")
        XCTAssertEqual(record.command, "sh -c 'echo s; sleep 60; echo e; exit 5'")
        XCTAssertEqual(record.status, "running")
        XCTAssertEqual(record.startedAt, date("2026-12-04T02:46:37.852Z"))
        XCTAssertNil(record.exitCode)
        XCTAssertEqual(record.taskStatus, .running)
    }

    func testCursorRecordFooterEndsTheShell() throws {
        let failed = try XCTUnwrap(CursorTerminalRecord.parse(head: failedFile, tail: "", shellID: "872483"))
        XCTAssertEqual(failed.exitCode, 3)
        XCTAssertEqual(failed.endedAt, date("2026-12-04T02:35:32.334Z"))
        XCTAssertEqual(failed.taskStatus, .failed)

        let old = try XCTUnwrap(CursorTerminalRecord.parse(head: oldFormatFile, tail: "", shellID: "1"))
        XCTAssertNil(old.status)
        XCTAssertNil(old.title)
        XCTAssertEqual(old.taskStatus, .completed, "the footer decides, not the status line")
    }

    func testCursorFooterIsFoundInTheTailOfALongFile() throws {
        let head = String(failedFile.prefix(while: { $0 != "e" })) + "echo start; sleep 6\"\ntitle: \"t\"\nstarted_at: 2026-12-04T02:35:26.186Z\n---\nlots of output"
        let tail = "more output\n\n---\nexit_code: 0\nended_at: 2026-12-04T02:40:00.000Z\n---"
        let record = try XCTUnwrap(CursorTerminalRecord.parse(head: head, tail: tail, shellID: "9"))
        XCTAssertEqual(record.exitCode, 0)
        XCTAssertEqual(record.taskStatus, .completed)
    }

    func testCursorRejectsAFileWithoutFrontMatter() {
        XCTAssertNil(CursorTerminalRecord.parse(head: "hello", tail: "", shellID: "1"))
    }

    func testCursorTrackerFollowsAShellFromOpenToFooter() {
        let path = "/Users/me/.cursor/projects/p/terminals/842227.txt"
        var content = runningFile
        let read: (String) -> CursorTerminalRecord? = { _ in
            CursorTerminalRecord.parse(head: content, tail: "", shellID: "842227")
        }
        let session = CursorPaneSession(surfaceID: UUID(), pid: 49709,
                                        startedAt: date("2026-12-04T02:46:00.000Z"), terminalFiles: [path])
        var tracker = CursorBackgroundTracker()
        tracker.observe(session, read: read)
        XCTAssertEqual(tracker.tasks.map(\.id), ["cursor-shell-842227"])
        XCTAssertEqual(tracker.tasks.first?.status, .running)
        XCTAssertEqual(tracker.tasks.first?.description, "Background sleep command exiting 5")
        XCTAssertEqual(tracker.tasks.first?.outputPath, path)
        XCTAssertEqual(tracker.tasks.first?.taskType, "cursor_shell")

        content = runningFile + "e\n\n---\nexit_code: 5\nended_at: 2026-12-04T02:47:37.900Z\n---"
        let closed = CursorPaneSession(surfaceID: session.surfaceID, pid: 49709,
                                       startedAt: session.startedAt, terminalFiles: [])
        tracker.observe(closed, read: read)
        XCTAssertEqual(tracker.tasks.first?.status, .failed, "a closed file is still re-read until it ends")
        XCTAssertEqual(tracker.tasks.first?.summary, "exit 5")
    }

    func testCursorTrackerSkipsShellsFromBeforeTheSessionStarted() {
        let session = CursorPaneSession(surfaceID: UUID(), pid: 1, startedAt: date("2026-12-04T03:00:00.000Z"),
                                        terminalFiles: ["/x/terminals/842227.txt"])
        var tracker = CursorBackgroundTracker()
        tracker.observe(session, read: { _ in CursorTerminalRecord.parse(head: self.runningFile, tail: "", shellID: "842227") })
        XCTAssertTrue(tracker.tasks.isEmpty)
    }

    func testCursorSessionEndStopsADeadShellAndLosesAnOrphan() {
        let session = CursorPaneSession(surfaceID: UUID(), pid: 1, startedAt: date("2026-12-04T02:46:00.000Z"),
                                        terminalFiles: ["/x/terminals/842227.txt"])
        let read: (String) -> CursorTerminalRecord? = { _ in
            CursorTerminalRecord.parse(head: self.runningFile, tail: "", shellID: "842227")
        }
        var dead = CursorBackgroundTracker()
        dead.observe(session, read: read)
        dead.sessionEnded(now: Date(), read: read, isAlive: { _ in false })
        XCTAssertEqual(dead.tasks.first?.status, .stopped)

        var orphan = CursorBackgroundTracker()
        orphan.observe(session, read: read)
        orphan.sessionEnded(now: Date(), read: read, isAlive: { $0 == 51964 })
        XCTAssertEqual(orphan.tasks.first?.status, .lost)
    }

    func testCursorDiscoveryReadsArgumentsOnlyOfCursorsOwnNode() {
        XCTAssertTrue(CursorPaneSessionDiscovery.isCursorAgentExecutable(
            "/Users/me/.local/share/cursor-agent/versions/2026.12.02-8b70b6c/node"))
        XCTAssertFalse(CursorPaneSessionDiscovery.isCursorAgentExecutable("/opt/homebrew/Cellar/node/24.1.0/bin/node"))
        XCTAssertFalse(CursorPaneSessionDiscovery.isCursorAgentExecutable("/Users/me/.nvm/versions/node/v22.0.0/bin/node"))
    }

    func testCursorDiscoveryKeepsOnlyInteractiveAgentsAndTerminalFiles() {
        let script = "/Users/me/.local/share/cursor-agent/versions/2026.12.02-8b70b6c/index.js"
        XCTAssertTrue(CursorPaneSessionDiscovery.isInteractiveAgent(
            arguments: ["/Users/me/.local/bin/cursor-agent", "--use-system-ca", script, "-f", "do it"]))
        XCTAssertFalse(CursorPaneSessionDiscovery.isInteractiveAgent(
            arguments: ["/Users/me/.local/bin/cursor-agent", script, "-p", "do it"]))
        XCTAssertFalse(CursorPaneSessionDiscovery.isInteractiveAgent(arguments: ["node", script, "worker-server"]))
        XCTAssertFalse(CursorPaneSessionDiscovery.isInteractiveAgent(arguments: ["node", "/srv/app/index.js"]))
        XCTAssertEqual(CursorPaneSessionDiscovery.terminalFiles(inOpenPaths: [
            "/Users/me/.cursor/chats/a/b/store.db",
            "/Users/me/.cursor/projects/p/terminals/1.txt",
            "/Users/me/.cursor/projects/p/terminals/1.txt",
        ]), ["/Users/me/.cursor/projects/p/terminals/1.txt"])
    }

    // MARK: agy

    private let conversation = "3a1c0ebb-843c-488a-a192-15c599f5b630"

    private func agyLine(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private var agyStarted: Data {
        agyLine([
            "step_index": 2, "source": "MODEL", "type": "GENERIC", "status": "RUNNING",
            "created_at": "2026-12-04T02:42:37Z",
            "content": "Created At: 2026-12-04T11:42:37+09:00\nTool is running as a background task with task id: \(conversation)/task-2\nTask Description: sh -c 'echo s; sleep 40; echo e; exit 4'\nTask logs are available at: file:///Users/me/.gemini/antigravity-cli/brain/\(conversation)/.system_generated/tasks/task-2.log\nLog output:\ns\r\n",
        ])
    }

    private var agyFinished: Data {
        agyLine([
            "step_index": 4, "source": "SYSTEM", "type": "SYSTEM_MESSAGE", "status": "DONE",
            "created_at": "2026-12-04T02:43:19Z",
            "content": "The following is a <SYSTEM_MESSAGE>\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-04T02:43:19Z sender=\(conversation)/task-2 priority=MESSAGE_PRIORITY_HIGH content=Task id \"\(conversation)/task-2\" finished with result:\nCommand exited with code 4.\n\nCommand output:\ns\r\ne\r\n\n</SYSTEM_MESSAGE>",
        ])
    }

    func testAgyStartAndSystemNoticeFoldIntoOneFailedTask() {
        var tracker = AgyBackgroundTracker()
        let sessionStart = date("2026-12-04T02:42:00Z")
        tracker.ingest(line: agyStarted, sessionStartedAt: sessionStart, now: Date())
        XCTAssertEqual(tracker.tasks.map(\.id), ["agy-\(conversation)/task-2"])
        XCTAssertEqual(tracker.tasks.first?.status, .running)
        XCTAssertEqual(tracker.tasks.first?.description, "sh -c 'echo s; sleep 40; echo e; exit 4'")
        XCTAssertEqual(tracker.tasks.first?.outputPath,
                       "/Users/me/.gemini/antigravity-cli/brain/\(conversation)/.system_generated/tasks/task-2.log")

        tracker.ingest(line: agyFinished, sessionStartedAt: sessionStart, now: Date())
        XCTAssertEqual(tracker.tasks.first?.status, .failed)
        XCTAssertEqual(tracker.tasks.first?.summary, "exit 4")
        XCTAssertEqual(tracker.tasks.first?.endedAt, date("2026-12-04T02:43:19Z"))
    }

    func testAgyNoticeWithOnlyACapitalTaskIsStillRead() {
        let notice = agyLine([
            "source": "SYSTEM", "type": "SYSTEM_MESSAGE", "status": "DONE",
            "content": "[Message] Task id \"42\" finished with result:\nCommand exited with code 0",
        ])
        XCTAssertEqual(AgyTranscriptEvent.parse(line: notice, fallback: date("2026-12-04T02:43:19Z")),
                       [.finished(taskID: "42", status: .completed, exitCode: 0, at: date("2026-12-04T02:43:19Z"))])
    }

    func testAgyIgnoresTheSamePhrasesInAUserPrompt() {
        let prompt = agyLine([
            "source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE",
            "content": "Tool is running as a background task with task id: x/task-9 and Task id \"x/task-9\" finished with result:",
        ])
        XCTAssertEqual(AgyTranscriptEvent.parse(line: prompt, fallback: Date()), [])
    }

    func testAgyStatusCheckEndsATaskWhenNoNoticeCame() {
        let check = agyLine([
            "source": "MODEL", "type": "GENERIC", "status": "DONE", "created_at": "2026-12-04T02:44:00Z",
            "content": "Created At: x\nCompleted At: x\nTask: \(conversation)/task-2\nStatus: DONE\nLog: file:///x\n",
        ])
        var tracker = AgyBackgroundTracker()
        tracker.ingest(line: agyStarted, sessionStartedAt: date("2026-12-04T02:42:00Z"), now: Date())
        tracker.ingest(line: check, sessionStartedAt: date("2026-12-04T02:42:00Z"), now: Date())
        XCTAssertEqual(tracker.tasks.first?.status, .completed)
        XCTAssertNil(tracker.tasks.first?.summary)

        let stillRunning = agyLine([
            "source": "MODEL", "type": "GENERIC", "status": "DONE",
            "content": "Task: \(conversation)/task-2\nStatus: RUNNING\n",
        ])
        XCTAssertEqual(AgyTranscriptEvent.parse(line: stillRunning, fallback: Date()), [])
    }

    func testAgyResumedConversationDoesNotReviveOldTasks() {
        var tracker = AgyBackgroundTracker()
        tracker.ingest(line: agyStarted, sessionStartedAt: date("2026-12-04T05:00:00Z"), now: Date())
        XCTAssertTrue(tracker.tasks.isEmpty)
    }

    func testAgyExitStopsRunningTasks() {
        var tracker = AgyBackgroundTracker()
        tracker.ingest(line: agyStarted, sessionStartedAt: date("2026-12-04T02:42:00Z"), now: Date())
        tracker.sessionEnded(now: Date())
        XCTAssertEqual(tracker.tasks.first?.status, .stopped)
    }

    func testAgyDiscovery() {
        XCTAssertTrue(AgyPaneSessionDiscovery.isInteractive(arguments: ["agy"]))
        XCTAssertTrue(AgyPaneSessionDiscovery.isInteractive(arguments: ["agy", "-i", "hello"]))
        XCTAssertFalse(AgyPaneSessionDiscovery.isInteractive(arguments: ["agy", "-p=hello"]))
        XCTAssertFalse(AgyPaneSessionDiscovery.isInteractive(arguments: ["agy", "--print", "hello"]))
        XCTAssertFalse(AgyPaneSessionDiscovery.isInteractive(arguments: ["agy", "acp"]))
        XCTAssertEqual(AgyPaneSessionDiscovery.transcriptPaths(inOpenPaths: [
            "/Users/me/.gemini/antigravity-cli/conversations/\(conversation).db",
            "/Users/me/.gemini/antigravity-cli/conversations/\(conversation).db-wal",
            "/Users/me/.gemini/antigravity-cli/conversation_summaries.db",
        ]), ["/Users/me/.gemini/antigravity-cli/brain/\(conversation)/.system_generated/logs/transcript.jsonl"])
    }

    func testAgyLogNamesTheConversationsAProcessRan() throws {
        let log = """
        I1204 11:52:37.965656     312 server.go:1255] Created conversation b2a795c1-34f7-4347-9138-fbd3db855523 (backend=BACKEND_TYPE_UNSPECIFIED)
        I1204 11:52:37.967240     312 conversation_manager.go:1293] Streaming conversation b2a795c1-34f7-4347-9138-fbd3db855523
        I1204 11:58:00.000000     312 conversation_manager.go:1293] Streaming conversation \(conversation)
        I1204 11:58:01.000000     312 server.go:3649] GetConversationDetail: found conversation 11111111-2222-3333-4444-555555555555
        """
        XCTAssertEqual(AgyConversationLogScanner.conversationIDs(inLog: log),
                       ["b2a795c1-34f7-4347-9138-fbd3db855523", conversation])

        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-home-\(UUID().uuidString)")
        let home = root.appendingPathComponent("antigravity-cli")
        let logDir = home.appendingPathComponent("log")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = logDir.appendingPathComponent("cli-20261204_115235.log").path
        try Data("I1204 server.go] Created conversation \(conversation) (x)\nI1204 partial Stream".utf8)
            .write(to: URL(fileURLWithPath: path))
        let scanner = AgyConversationLogScanner()
        let expected = AgyPaneSessionDiscovery.transcriptPath(home: home, conversationID: conversation)
        XCTAssertEqual(scanner.transcriptPaths(inOpenPaths: [path]), [expected])

        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("ing conversation b2a795c1-34f7-4347-9138-fbd3db855523\n".utf8))
        try handle.close()
        XCTAssertEqual(scanner.transcriptPaths(inOpenPaths: [path]).count, 2, "a line split across reads is joined")
        XCTAssertEqual(scanner.transcriptPaths(inOpenPaths: [path]).count, 2, "ids are not counted twice")
    }

    func testAgyWatcherReadsADroppedTranscriptOnlyWhileItsTasksRun() throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-watch-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let left = URL(fileURLWithPath: AgyPaneSessionDiscovery.transcriptPath(home: home, conversationID: conversation))
        try FileManager.default.createDirectory(at: left.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (agyStarted + Data("\n".utf8)).write(to: left)
        let append = { (line: Data) in
            let handle = try XCTUnwrap(FileHandle(forWritingAtPath: left.path))
            try handle.seekToEnd()
            try handle.write(contentsOf: line + Data("\n".utf8))
            try handle.close()
        }

        final class Published: @unchecked Sendable { var tasks: [AgentBackgroundTask] = [] }
        let published = Published()
        let surface = UUID()
        var paths = [left.path]
        let watcher = AgyPaneBackgroundWatcher(
            sessions: { [AgyPaneSession(surfaceID: surface, pid: 7, startedAt: self.date("2026-12-04T02:42:00Z"),
                                        transcriptPaths: paths)] },
            publish: { _, tasks in published.tasks = tasks }
        )
        watcher.tick(now: Date())
        XCTAssertEqual(published.tasks.first?.status, .running)

        paths = [AgyPaneSessionDiscovery.transcriptPath(home: home, conversationID: UUID().uuidString.lowercased())]
        try append(agyFinished)
        watcher.tick(now: Date())
        XCTAssertEqual(published.tasks.first?.status, .failed, "a dropped transcript is read until its task ends")

        try append(agyStarted.replacingTaskNumber(2, with: 3))
        watcher.tick(now: Date())
        XCTAssertEqual(published.tasks.map(\.id), ["agy-\(conversation)/task-2"],
                       "with nothing running there, a dropped transcript is not read again")
    }

    func testAgyLogScannerKeepsEachProcessesLogAcrossARound() throws {
        let logDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("agy-home-\(UUID().uuidString)/antigravity-cli/log")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: logDir.deletingLastPathComponent().deletingLastPathComponent()) }
        let a = logDir.appendingPathComponent("cli-20261204_100000.log").path
        let b = logDir.appendingPathComponent("cli-20261204_110000.log").path
        for log in [a, b] { try Data("I1204 server.go] Created conversation \(conversation) (x)\n".utf8).write(to: URL(fileURLWithPath: log)) }

        let scanner = AgyConversationLogScanner()
        scanner.round {
            _ = scanner.transcriptPaths(inOpenPaths: [a])
            _ = scanner.transcriptPaths(inOpenPaths: [b])
        }
        XCTAssertEqual(scanner.trackedLogs, [a, b], "one process's log does not forget another's read position")
        scanner.round { _ = scanner.transcriptPaths(inOpenPaths: [b]) }
        XCTAssertEqual(scanner.trackedLogs, [b], "a log no process has open is forgotten")
    }

    func testAgyLogScannerFollowsOnlyTheConversationsNamedLast() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("agy-home-\(UUID().uuidString)")
        let home = root.appendingPathComponent("antigravity-cli")
        let logDir = home.appendingPathComponent("log")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let path = logDir.appendingPathComponent("cli-20261204_115235.log").path
        let limit = AgyConversationLogScanner.maxConversations
        let ids = (0...limit).map { String(format: "00000000-0000-0000-0000-%012d", $0) }
        let lines = ids.map { "I1204 server.go] Created conversation \($0) (x)\n" }.joined()
            + "I1204 conversation_manager.go] Streaming conversation \(ids[0])\n"
        try Data(lines.utf8).write(to: URL(fileURLWithPath: path))

        let paths = AgyConversationLogScanner().transcriptPaths(inOpenPaths: [path])
        let expected = (ids.dropFirst(2) + [ids[0]]).map {
            AgyPaneSessionDiscovery.transcriptPath(home: home, conversationID: $0)
        }
        XCTAssertEqual(paths, expected, "a conversation named again moves last; the oldest other one drops")
    }

    // MARK: remote

    private func task(_ id: String, _ type: String, _ status: AgentBackgroundTask.Status,
                      path: String? = nil, summary: String? = nil) -> AgentBackgroundTask {
        AgentBackgroundTask(id: id, runID: nil, taskType: type, subagentType: nil, description: "d \(id)",
                            status: status, startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                            endedAt: status == .running ? nil : Date(timeIntervalSince1970: 1_700_000_060),
                            outputPath: path, summary: summary)
    }

    func testHostFoldedRowsCrossTheWireWithTheirSource() throws {
        let rows: [PaneBackgroundTaskStore.Source: [AgentBackgroundTask]] = [
            .claude: [task("c", "local_bash", .running)],
            .cursor: [task("s", "cursor_shell", .failed, path: "/x/terminals/1.txt", summary: "exit 2")],
            .agy: [task("a", "agy_task", .running, path: "/x/tasks/task-1.log")],
        ]
        let json = try XCTUnwrap(RemoteAgentBackgroundWire.encode(rows))
        guard case .tasks(let decoded) = try XCTUnwrap(RemoteAgentBackgroundWire.decode(json)) else {
            return XCTFail("expected rows")
        }
        XCTAssertNil(decoded[.claude], "claude rows travel on surface.claude_background")
        XCTAssertEqual(decoded[.cursor], rows[.cursor])
        XCTAssertEqual(decoded[.agy], rows[.agy])
    }

    func testDaemonCodexAnswerDecodes() throws {
        let json = """
        {"codex":{"session_id":"019a","started_at":1700000000,"offset":120,"more":false,
         "lines":["x"],"execs":[{"pid":77,"started_at":1700000005.5,"argv":["/bin/bash","-lc","sleep 300"]}]}}
        """
        guard case .codex(let session) = try XCTUnwrap(RemoteAgentBackgroundWire.decode(json)) else {
            return XCTFail("expected codex")
        }
        XCTAssertEqual(session?.offset, 120)
        XCTAssertEqual(session?.execs, [CodexExecProcess(pid: 77, startedAt: Date(timeIntervalSince1970: 1_700_000_005.5),
                                                         command: "sleep 300")])
        XCTAssertEqual(RemoteAgentBackgroundWire.decode(#"{"codex":null}"#), .codex(nil))
        XCTAssertNil(RemoteAgentBackgroundWire.decode(#"{"session_id":null}"#))
    }

    private func codexLines(callAt: String, reportAt: String) -> [String] {
        [
            #"{"timestamp":"\#(callAt)","type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"c1","arguments":"{\"cmd\":\"sleep 300\"}"}}"#,
            #"{"timestamp":"\#(reportAt)","type":"response_item","payload":{"type":"function_call_output","call_id":"c1","output":"{\"session_id\":5,\"wall_time_seconds\":1.0}"}}"#,
        ]
    }

    func testRemoteCodexFollowerFoldsTheHostsRolloutAndEndsWithTheSession() {
        let started = Date(timeIntervalSince1970: 1_764_816_000)
        let exec = CodexExecProcess(pid: 77, startedAt: started.addingTimeInterval(10.2), command: "sleep 300")
        let session = RemoteAgentBackgroundWire.CodexSession(
            sessionID: "019a", startedAt: started, offset: 400,
            lines: codexLines(callAt: "2025-12-04T02:40:10.000Z", reportAt: "2025-12-04T02:40:11.000Z"),
            more: false, execs: [exec]
        )
        var follower = RemoteCodexRolloutFollower()
        follower.apply(session, now: Date())
        XCTAssertEqual(follower.tasks.map(\.id), ["codex-exec-5"])
        XCTAssertEqual(follower.tasks.first?.description, "sleep 300")
        XCTAssertEqual(follower.sessionID, "019a")
        XCTAssertEqual(follower.offset, 400)

        follower.apply(nil, now: Date())
        XCTAssertEqual(follower.tasks.first?.status, .running, "one missed answer is not an exit")
        follower.apply(nil, now: Date())
        XCTAssertEqual(follower.tasks.first?.status, .lost,
                       "a shared app-server keeps the command running after its TUI quits")
    }

    @MainActor
    func testRemoteWatcherPublishesHostRowsAndClearsASourceThatLeft() async {
        let pane = UUID()
        var answers = [
            RemoteAgentBackgroundWire.encode([.cursor: [task("s", "cursor_shell", .running)]])!,
            RemoteAgentBackgroundWire.encode([.agy: [task("a", "agy_task", .running)]])!,
        ]
        var published: [(PaneBackgroundTaskStore.Source, [String])] = []
        let watcher = RemoteAgentPaneBackgroundWatcher(
            panes: { [] },
            publish: { _, source, tasks in published.append((source, tasks.map(\.id))) }
        )
        await watcher.read(panelID: pane) { _, _ in answers.removeFirst() }
        await watcher.read(panelID: pane) { _, _ in answers.removeFirst() }
        XCTAssertEqual(published.map(\.0), [.cursor, .cursor, .agy])
        XCTAssertEqual(published.map(\.1), [["s"], [], ["a"]])
    }

    @MainActor
    func testRemoteWatcherClearsRowsWhenTheHostLosesTheCapabilityAndAsksAgain() async {
        let pane = UUID()
        var published: [(PaneBackgroundTaskStore.Source, [String])] = []
        let watcher = RemoteAgentPaneBackgroundWatcher(
            panes: { [] },
            publish: { _, source, tasks in published.append((source, tasks.map(\.id))) }
        )
        let rows = RemoteAgentBackgroundWire.encode([.cursor: [task("s", "cursor_shell", .running)]])!
        await watcher.read(panelID: pane) { _, _ in rows }
        await watcher.read(panelID: pane) { _, _ in
            throw PeerSessionError.capabilityNotNegotiated(PeerCapability.surfaceAgentBackgroundV1)
        }
        XCTAssertTrue(watcher.isUnsupported(pane))
        XCTAssertEqual(published.last?.1, [], "rows from before are not left running")

        await watcher.read(panelID: pane) { _, _ in rows }
        XCTAssertFalse(watcher.isUnsupported(pane), "a pane that reconnects to an upgraded host is asked again")
        XCTAssertEqual(published.last?.1, ["s"])
    }

    @MainActor
    func testRemoteWatcherKeepsRowsThroughOneFailureAndClearsThemWhenFailuresContinue() async {
        let pane = UUID()
        var published: [(PaneBackgroundTaskStore.Source, [String])] = []
        let watcher = RemoteAgentPaneBackgroundWatcher(
            panes: { [] },
            publish: { _, source, tasks in published.append((source, tasks.map(\.id))) }
        )
        let rows = RemoteAgentBackgroundWire.encode([.agy: [task("a", "agy_task", .running)]])!
        await watcher.read(panelID: pane) { _, _ in rows }
        let failure = PeerSurfaceTranscriptFailure(code: "timeout", message: "late")
        for _ in 1..<RemoteAgentPaneBackgroundWatcher.failuresBeforeClearing {
            await watcher.read(panelID: pane) { _, _ in throw failure }
        }
        await watcher.read(panelID: pane) { _, _ in nil }
        XCTAssertEqual(published.map(\.1), [["a"]], "a few failures and a reconnect keep the rows")
        await watcher.read(panelID: pane) { _, _ in "not json" }
        XCTAssertEqual(published.last?.1, [], "a host that keeps failing loses them")
    }

    func testPeerLogReadsOnlyAJobLogUnderCursorAndAgy() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("peer-logs-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        func make(_ relative: String) throws -> String {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("line\n".utf8).write(to: url)
            return url.path
        }
        let shell = try make("p/terminals/842227.txt")
        let chat = try make("p/agent-transcripts/a.jsonl")
        XCTAssertEqual(BackgroundTaskLogTail.readForPeer(path: shell, allowedRoot: root.path, shape: .cursor),
                       .text("line\n", truncated: false))
        XCTAssertEqual(BackgroundTaskLogTail.readForPeer(path: chat, allowedRoot: root.path, shape: .cursor),
                       .unavailable(reason: "the output path is not a task output file"))

        let log = try make("c/.system_generated/tasks/task-2.log")
        let transcript = try make("c/.system_generated/logs/transcript.jsonl")
        XCTAssertEqual(BackgroundTaskLogTail.readForPeer(path: log, allowedRoot: root.path, shape: .agy),
                       .text("line\n", truncated: false))
        XCTAssertEqual(BackgroundTaskLogTail.readForPeer(path: transcript, allowedRoot: root.path, shape: .agy),
                       .unavailable(reason: "the output path is not a task output file"))
        XCTAssertEqual(BackgroundTaskLogTail.JobLogShape(root: BackgroundTaskLogTail.cursorTerminalRoot), .cursor)
        XCTAssertEqual(BackgroundTaskLogTail.JobLogShape(root: BackgroundTaskLogTail.claudeTaskOutputRoot), .claude)
    }

    // MARK: shared

    func testLogRootsAreTheAgentDirectories() {
        let cursor = BackgroundTaskLogTail.cursorTerminalRoot + "/p/terminals/1.txt"
        XCTAssertEqual(BackgroundTaskLogTail.localRoot(forPath: cursor), BackgroundTaskLogTail.cursorTerminalRoot)
        let agy = BackgroundTaskLogTail.agyTaskLogRoot + "/c/.system_generated/tasks/task-2.log"
        XCTAssertEqual(BackgroundTaskLogTail.localRoot(forPath: agy), BackgroundTaskLogTail.agyTaskLogRoot)
        XCTAssertEqual(BackgroundTaskLogTail.localRoot(forPath: "/etc/passwd"), BackgroundTaskLogTail.claudeTaskOutputRoot)
    }

    @MainActor
    func testPaneStoreListsEverySourceAndPicksTheLatestCLI() {
        func job(_ id: String, at start: TimeInterval) -> AgentBackgroundTask {
            AgentBackgroundTask(id: id, runID: nil, taskType: "cursor_shell", subagentType: nil, description: "",
                                status: .running, startedAt: Date(timeIntervalSince1970: start), endedAt: nil,
                                outputPath: nil, summary: nil)
        }
        let store = PaneBackgroundTaskStore()
        let pane = UUID()
        store.update(panelID: pane, source: .cursor, tasks: [job("c", at: 5)])
        store.update(panelID: pane, source: .agy, tasks: [job("a", at: 9)])
        XCTAssertEqual(store.tasks(forPanel: pane)?.map(\.id), ["a", "c"])
        XCTAssertEqual(store.cli(forPanel: pane), .agy)
        XCTAssertEqual(PaneBackgroundTaskStore.cli(of: [.cursor: []]), .cursor)
    }
}

private extension Data {
    func replacingTaskNumber(_ old: Int, with new: Int) -> Data {
        Data(String(decoding: self, as: UTF8.self).replacingOccurrences(of: "task-\(old)", with: "task-\(new)").utf8)
    }
}
