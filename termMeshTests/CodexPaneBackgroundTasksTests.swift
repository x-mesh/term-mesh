import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// Shapes follow a codex-cli 0.173 `--no-daemon` code-mode rollout: a
/// foreground `sleep 20` (30 s yield), a backgrounded `sleep 40` (1 s yield)
/// and a quick `git log`.
@MainActor
final class CodexPaneBackgroundTasksTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_796_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
    private func stamp(_ s: TimeInterval) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: at(s))
    }

    private func line(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func call(_ id: String, script: String, at s: TimeInterval) -> Data {
        line(["timestamp": stamp(s), "type": "response_item",
              "payload": ["type": "custom_tool_call", "call_id": id, "name": "exec", "input": script]])
    }

    private func output(_ id: String, result: [String: Any], at s: TimeInterval) -> Data {
        let json = String(data: try! JSONSerialization.data(withJSONObject: result), encoding: .utf8)!
        return line(["timestamp": stamp(s), "type": "response_item",
                     "payload": ["type": "custom_tool_call_output", "call_id": id,
                                 "output": [["type": "input_text", "text": "Script completed\nWall time 1.2 seconds\nOutput:\n"],
                                            ["type": "input_text", "text": json]]]])
    }

    private func completed(_ session: String, _ argv: [String], exitCode: Int?, status: String = "completed",
                           at s: TimeInterval) -> Data {
        var item: [String: Any] = ["type": "CommandExecution", "id": "exec-\(session)", "process_id": session,
                                   "command": argv, "source": "unified_exec_startup", "status": status]
        if let exitCode { item["exit_code"] = exitCode }
        return line(["timestamp": stamp(s), "type": "event_msg",
                     "payload": ["type": "item_completed", "item": item,
                                 "started_at_ms": at(s - 1).timeIntervalSince1970 * 1000,
                                 "completed_at_ms": at(s).timeIntervalSince1970 * 1000]])
    }

    private func backgroundedSleep(_ tracker: inout CodexBackgroundTracker, session: Int = 55484,
                                   command: String = "sleep 40", start: TimeInterval = 10) {
        tracker.ingest(line: call("call-\(session)", script: "const r = await tools.exec_command({cmd:\"\(command)\", yield_time_ms:1000}); text(r);", at: start),
                       sessionStartedAt: t0, now: at(start))
        tracker.ingest(line: output("call-\(session)", result: ["chunk_id": "6f2d9b", "wall_time_seconds": 1.0,
                                                                  "session_id": session, "output": ""], at: start + 1),
                       sessionStartedAt: t0, now: at(start + 1))
    }

    func testBackgroundedCommandRunsUntilItsSessionCompletes() {
        var tracker = CodexBackgroundTracker()
        backgroundedSleep(&tracker)
        XCTAssertEqual(tracker.tasks.map(\.status), [.running])
        XCTAssertEqual(tracker.tasks.first?.description, "sleep 40")
        XCTAssertEqual(tracker.tasks.first?.startedAt, at(10))
        XCTAssertEqual(tracker.tasks.first?.displayTag, "CODEX")

        tracker.ingest(line: completed("55484", ["/bin/zsh", "-lc", "sleep 40"], exitCode: 0, at: 50),
                       sessionStartedAt: t0, now: at(50))
        XCTAssertEqual(tracker.tasks.first?.status, .completed)
        XCTAssertEqual(tracker.tasks.first?.summary, "exit 0")
        XCTAssertEqual(tracker.tasks.first?.endedAt, at(50))
    }

    func testForegroundCommandIsNeverListed() {
        var tracker = CodexBackgroundTracker()
        tracker.ingest(line: call("call-fg", script: "const r = await tools.exec_command({cmd:\"sleep 20\", yield_time_ms:30000}); text(r);", at: 5),
                       sessionStartedAt: t0, now: at(5))
        tracker.ingest(line: completed("52780", ["/bin/zsh", "-lc", "sleep 20"], exitCode: 0, at: 25),
                       sessionStartedAt: t0, now: at(25))
        tracker.ingest(line: output("call-fg", result: ["chunk_id": "a3c1e3", "wall_time_seconds": 19.9,
                                                        "exit_code": 0, "output": ""], at: 25),
                       sessionStartedAt: t0, now: at(25))
        XCTAssertTrue(tracker.tasks.isEmpty, "a command that ends inside its yield is foreground work")

        tracker.ingest(line: output("poll", result: ["wall_time_seconds": 2.0, "session_id": 61, "exit_code": 0], at: 30),
                       sessionStartedAt: t0, now: at(30))
        XCTAssertTrue(tracker.tasks.isEmpty, "a result with an exit code is a finished command, whatever session it names")
    }

    func testCompletionIsMatchedByExecSessionNotByCommand() {
        var tracker = CodexBackgroundTracker()
        backgroundedSleep(&tracker, session: 100, command: "sh -c \\\"sleep 30; exit 3\\\"")
        backgroundedSleep(&tracker, session: 200, command: "sh -c \\\"sleep 30; exit 3\\\"")
        XCTAssertEqual(tracker.tasks.first?.description, "sh -c \"sleep 30; exit 3\"")
        tracker.ingest(line: completed("200", ["/bin/zsh", "-lc", "sh -c \"sleep 30; exit 3\""], exitCode: 3,
                                       status: "failed", at: 40),
                       sessionStartedAt: t0, now: at(40))
        let byID = Dictionary(uniqueKeysWithValues: tracker.tasks.map { ($0.id, $0) })
        XCTAssertEqual(byID["codex-exec-200"]?.status, .failed)
        XCTAssertEqual(byID["codex-exec-200"]?.summary, "exit 3")
        XCTAssertEqual(byID["codex-exec-100"]?.status, .running, "the same command started together is another session")
    }

    func testOneScriptCanBackgroundSeveralCommands() {
        var tracker = CodexBackgroundTracker()
        let script = """
        const step2 = await tools.exec_command({cmd:"sleep 45",yield_time_ms:1000});
        const step3 = await tools.exec_command({cmd:"sh -c \\"sleep 30; exit 3\\"",yield_time_ms:1000});
        text(JSON.stringify({step2, step3}));
        """
        tracker.ingest(line: call("multi", script: script, at: 10), sessionStartedAt: t0, now: at(10))
        tracker.ingest(line: output("multi", result: [
            "step2": ["chunk_id": "d6fa1c", "wall_time_seconds": 1.0, "session_id": 1811, "output": ""],
            "step3": ["chunk_id": "fbdf73", "wall_time_seconds": 1.0, "session_id": 1812, "output": ""],
        ], at: 12.4), sessionStartedAt: t0, now: at(12.4))
        XCTAssertEqual(Set(tracker.tasks.map(\.id)), ["codex-exec-1811", "codex-exec-1812"])
        XCTAssertEqual(tracker.tasks.first?.startedAt, at(10))
        XCTAssertEqual(Set(tracker.tasks.map(\.description)), ["background terminal 1811", "background terminal 1812"],
                       "a script that runs two commands does not say which result is which")

        tracker.observe(execs: [CodexExecProcess(pid: 70, startedAt: at(10.3), command: "sleep 45"),
                                CodexExecProcess(pid: 71, startedAt: at(11.4), command: "sleep 30; exit 3")])
        XCTAssertEqual(Set(tracker.tasks.map(\.description)), ["background terminal 1811", "background terminal 1812"],
                       "two processes in the window cannot be told apart either")

        tracker.ingest(line: completed("1812", ["/bin/zsh", "-lc", "sh -c \"sleep 30; exit 3\""], exitCode: 3,
                                       status: "failed", at: 41.4),
                       sessionStartedAt: t0, now: at(41.4))
        XCTAssertEqual(tracker.tasks.first { $0.id == "codex-exec-1812" }?.description, "sh -c \"sleep 30; exit 3\"")
        XCTAssertEqual(tracker.tasks.first { $0.id == "codex-exec-1812" }?.status, .failed)
    }

    func testUnnamedTerminalTakesTheCommandOfItsOnlyProcess() {
        var tracker = CodexBackgroundTracker()
        tracker.ingest(line: output("unnamed", result: ["wall_time_seconds": 1.0, "session_id": 42], at: 5),
                       sessionStartedAt: t0, now: at(5))
        tracker.observe(execs: [CodexExecProcess(pid: 9, startedAt: at(4.1), command: "npm run dev")])
        XCTAssertEqual(tracker.tasks.first?.description, "npm run dev")
    }

    func testProcessSharedByTwoUnnamedTerminalsNamesNeither() {
        var tracker = CodexBackgroundTracker()
        tracker.ingest(line: output("two", result: [
            "a": ["wall_time_seconds": 1.0, "session_id": 1],
            "b": ["wall_time_seconds": 1.0, "session_id": 2],
        ], at: 5), sessionStartedAt: t0, now: at(5))
        tracker.observe(execs: [CodexExecProcess(pid: 9, startedAt: at(4.1), command: "sleep 45")])
        XCTAssertEqual(Set(tracker.tasks.map(\.description)), ["background terminal 1", "background terminal 2"],
                       "the other terminal's process may already be gone")
    }

    func testTerminalWithTwoCandidateProcessesIsNotNamed() {
        var tracker = CodexBackgroundTracker()
        tracker.ingest(line: output("one", result: ["wall_time_seconds": 1.0, "session_id": 1], at: 5),
                       sessionStartedAt: t0, now: at(5))
        tracker.observe(execs: [CodexExecProcess(pid: 9, startedAt: at(4.1), command: "sleep 45"),
                                CodexExecProcess(pid: 10, startedAt: at(4.3), command: "make test")])
        XCTAssertEqual(tracker.tasks.first?.description, "background terminal 1")
    }

    func testReportsFromBeforeThisCodexStartedAreIgnored() {
        var tracker = CodexBackgroundTracker()
        tracker.ingest(line: output("old", result: ["wall_time_seconds": 1.0, "session_id": 9], at: -60),
                       sessionStartedAt: t0, now: at(1))
        XCTAssertTrue(tracker.tasks.isEmpty, "a resumed thread's history left this session open in a run that is over")
    }

    func testOtherToolOutputsThatMentionSessionIDAreIgnored() {
        var tracker = CodexBackgroundTracker()
        let mcp = ["content": [["type": "text", "text": "{\"session_id\": \"3c3b2566\"}"]]]
        tracker.ingest(line: output("mcp", result: mcp, at: 5), sessionStartedAt: t0, now: at(5))
        tracker.ingest(line: output("odd", result: ["session_id": 7], at: 6), sessionStartedAt: t0, now: at(6))
        tracker.ingest(line: line(["type": "response_item", "payload": ["type": "message", "content": "session_id 55484 CommandExecution"]]),
                       sessionStartedAt: t0, now: at(7))
        XCTAssertTrue(tracker.tasks.isEmpty)
    }

    func testCommandNamesComeFromSingleExecScriptsOnly() {
        XCTAssertEqual(CodexRolloutEvent.codeModeCommand(#"const r = await tools.exec_command({cmd:"git log -1 --format=\"%h %s\"", workdir:"/x"}); text(r);"#),
                       #"git log -1 --format="%h %s""#)
        XCTAssertNil(CodexRolloutEvent.codeModeCommand(#"await tools.exec_command({cmd:"a"}); await tools.exec_command({cmd:"b"});"#))
        var tracker = CodexBackgroundTracker()
        tracker.ingest(line: output("unnamed", result: ["wall_time_seconds": 1.0, "session_id": 42], at: 5),
                       sessionStartedAt: t0, now: at(5))
        XCTAssertEqual(tracker.tasks.first?.description, "background terminal 42")
    }

    func testCommandNormalizationJoinsShellAndExecdForms() {
        XCTAssertEqual(CodexExecCommand.normalized(["/bin/zsh", "-lc", "sleep 90"]), "sleep 90")
        XCTAssertEqual(CodexExecCommand.normalized(["sleep", "90"]), "sleep 90")
        XCTAssertEqual(CodexExecCommand.normalized(["python3", "-c", "print(1)"]), "python3 -c print(1)")
    }

    func testCleanExitStopsWhatItsCodexTookDown() {
        var tracker = CodexBackgroundTracker()
        backgroundedSleep(&tracker)
        tracker.observe(execs: [CodexExecProcess(pid: 4804, startedAt: at(10.2), command: "sleep 40")])
        tracker.sessionEnded(now: at(20)) { _ in false }
        XCTAssertEqual(tracker.tasks.first?.status, .stopped)
        XCTAssertEqual(tracker.tasks.first?.endedAt, at(20))
    }

    func testCommandOutlivingAKilledCodexIsLost() {
        var tracker = CodexBackgroundTracker()
        backgroundedSleep(&tracker, session: 1, command: "sleep 300", start: 10)
        backgroundedSleep(&tracker, session: 2, command: "npm run dev", start: 10.5)
        tracker.observe(execs: [
            CodexExecProcess(pid: 500, startedAt: at(10.6), command: "npm run dev"),
            CodexExecProcess(pid: 400, startedAt: at(10.1), command: "sleep 300"),
        ])
        tracker.sessionEnded(now: at(20)) { $0.pid == 400 }
        let byID = Dictionary(uniqueKeysWithValues: tracker.tasks.map { ($0.id, $0.status) })
        XCTAssertEqual(byID["codex-exec-1"], .lost, "a killed codex leaves its commands running under launchd")
        XCTAssertEqual(byID["codex-exec-2"], .stopped, "each terminal is paired with its own process")
    }

    func testTerminalWhoseProcessWasNeverSeenIsLostAtExit() {
        var tracker = CodexBackgroundTracker()
        backgroundedSleep(&tracker)
        tracker.observe(execs: [CodexExecProcess(pid: 4804, startedAt: at(30), command: "sleep 40")])
        tracker.sessionEnded(now: at(40)) { _ in false }
        XCTAssertEqual(tracker.tasks.first?.status, .lost, "a process started far from the report is not this terminal")
    }

    func testLivenessRejectsAPidReusedByALaterProcess() throws {
        let pid = getpid()
        let started = try XCTUnwrap(TerminalController.processStartTime(of: pid))
        let startedAt = Date(timeIntervalSince1970: Double(started) / 1_000_000)
        XCTAssertTrue(CodexPaneSessionDiscovery.isRunning(CodexExecProcess(pid: pid, startedAt: startedAt, command: "")))
        XCTAssertFalse(CodexPaneSessionDiscovery.isRunning(
            CodexExecProcess(pid: pid, startedAt: startedAt.addingTimeInterval(-60), command: "")))
    }

    func testRolloutPathsComeFromOpenFiles() {
        let paths = [
            "/Users/u/.codex/thread-writer-locks/01a2.lock",
            "/Users/u/.codex/sessions/2026/12/03/rollout-2026-12-03T00-15-56-01a2.jsonl",
            "/Users/u/.codex/sessions/2026/12/03/rollout-2026-12-03T00-15-56-01a2.jsonl",
            "/Users/u/.codex/state_5.sqlite",
            "/tmp/rollout-elsewhere.jsonl",
        ]
        XCTAssertEqual(CodexPaneSessionDiscovery.rolloutPaths(inOpenPaths: paths),
                       ["/Users/u/.codex/sessions/2026/12/03/rollout-2026-12-03T00-15-56-01a2.jsonl"])
    }

    func testStoreKeepsClaudeAndCodexRowsOfOnePane() {
        let store = PaneBackgroundTaskStore()
        let panel = UUID()
        func task(_ id: String, _ status: AgentBackgroundTask.Status, _ started: TimeInterval) -> AgentBackgroundTask {
            AgentBackgroundTask(id: id, runID: nil, taskType: "local_bash", subagentType: nil, description: id,
                                status: status, startedAt: at(started), endedAt: nil, outputPath: nil, summary: nil)
        }
        XCTAssertNil(store.tasks(forPanel: panel))
        store.update(panelID: panel, source: .claude, tasks: [task("claude-done", .completed, 30)])
        store.update(panelID: panel, source: .codex, tasks: [task("codex-run", .running, 10)])
        XCTAssertEqual(store.tasks(forPanel: panel)?.map(\.id), ["codex-run", "claude-done"])
        store.update(panelID: panel, source: .codex, tasks: [])
        XCTAssertEqual(store.tasks(forPanel: panel)?.map(\.id), ["claude-done"])
    }

    func testWatcherFollowsTheRolloutAndTheTUI() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-bg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let rollout = dir.appendingPathComponent("rollout-x.jsonl")
        FileManager.default.createFile(atPath: rollout.path, contents: Data("{\"type\":\"session_meta\"}\n".utf8))
        func append(_ lines: Data...) throws {
            let handle = try FileHandle(forWritingTo: rollout)
            try handle.seekToEnd()
            for item in lines { handle.write(item + Data("\n".utf8)) }
            try handle.close()
        }

        let surface = UUID()
        let start = t0
        var execs: [CodexExecProcess] = []
        var listed = true
        let published = CodexPublished()
        let watcher = CodexPaneBackgroundWatcher(sessions: {
            listed ? [CodexPaneSession(surfaceID: surface, pid: 3758, startedAt: start,
                                       rolloutPaths: [rollout.path], execs: execs)] : []
        }, isRunning: { _ in false }) { published.record($0, $1) }

        watcher.tick(now: at(5))
        XCTAssertEqual(published.latest[surface], [])

        try append(call("c1", script: "const r = await tools.exec_command({cmd:\"sleep 40\"}); text(r);", at: 10),
                   output("c1", result: ["wall_time_seconds": 1.0, "session_id": 55484], at: 11))
        execs = [CodexExecProcess(pid: 4804, startedAt: at(10.1), command: "sleep 40")]
        watcher.tick(now: at(12))
        XCTAssertEqual(published.latest[surface]?.map(\.status), [.running])

        try append(completed("55484", ["/bin/zsh", "-lc", "sleep 40"], exitCode: 0, at: 50))
        execs = []
        watcher.tick(now: at(51))
        XCTAssertEqual(published.latest[surface]?.map(\.status), [.completed])

        try append(call("c2", script: "const r = await tools.exec_command({cmd:\"npm run dev\"}); text(r);", at: 60),
                   output("c2", result: ["wall_time_seconds": 1.0, "session_id": 7], at: 61))
        execs = [CodexExecProcess(pid: 5000, startedAt: at(60.1), command: "npm run dev")]
        watcher.tick(now: at(62))
        listed = false
        watcher.tick(now: at(64))
        watcher.tick(now: at(66))
        XCTAssertEqual(published.latest[surface]?.first { $0.description == "npm run dev" }?.status, .stopped,
                       "a TUI that exits takes its commands with it")
    }
}

private final class CodexPublished: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: [AgentBackgroundTask]] = [:]

    func record(_ panel: UUID, _ tasks: [AgentBackgroundTask]) {
        lock.lock(); defer { lock.unlock() }
        values[panel] = tasks
    }

    var latest: [UUID: [AgentBackgroundTask]] { lock.lock(); defer { lock.unlock() }; return values }
}
