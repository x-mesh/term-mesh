import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// Shapes below follow claude 2.1.334 stream-json captures of a background
/// Bash and a background Agent.
@MainActor
final class AgentBackgroundTaskTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    private let bashOutput = "/tmp/claude/tasks/b5pqsm95k.output"

    private func listing(_ tasks: [[String: Any]]) -> [String: Any] {
        ["type": "system", "subtype": "background_tasks_changed", "tasks": tasks]
    }

    private func bashEntry(_ id: String = "b5pqsm95k", run: String = "run-1") -> [String: Any] {
        ["task_id": id, "run_id": run, "task_type": "local_bash", "description": "Run sleep 4"]
    }

    private func agentEntry(_ id: String = "ae2682ed", run: String = "run-a") -> [String: Any] {
        ["task_id": id, "run_id": run, "task_type": "local_agent",
         "subagent_type": "general-purpose", "description": "Pong check"]
    }

    private func started(_ id: String = "b5pqsm95k", run: String = "run-1",
                         type: String = "local_bash", backgrounded: Bool = true) -> [String: Any] {
        ["type": "system", "subtype": "task_started", "task_id": id, "run_id": run,
         "description": "Run sleep 4", "is_backgrounded": backgrounded, "task_type": type]
    }

    private func updated(_ id: String = "b5pqsm95k", run: String = "run-1",
                         status: String = "completed") -> [String: Any] {
        ["type": "system", "subtype": "task_updated", "task_id": id, "run_id": run,
         "patch": ["status": status, "end_time": 1_005_000.0]]
    }

    private func notification(_ id: String = "b5pqsm95k", run: String = "run-1",
                              status: String = "completed", file: String? = nil,
                              summary: String = "done") -> [String: Any] {
        var e: [String: Any] = ["type": "system", "subtype": "task_notification", "task_id": id,
                                "run_id": run, "status": status, "summary": summary]
        if let file { e["output_file"] = file }
        return e
    }

    private func backgroundResult(_ id: String = "b5pqsm95k") -> [String: Any] {
        ["stdout": "", "stderr": "", "interrupted": false, "backgroundTaskId": id,
         "backgroundOutputPath": bashOutput]
    }

    func testBashRunsThenCompletesWithOutputPath() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([bashEntry()]), now: at(0))
        l.apply(system: started(), now: at(0))
        l.apply(toolUseResult: backgroundResult())
        XCTAssertEqual(l.tasks.count, 1)
        XCTAssertTrue(l.tasks[0].isRunning)
        XCTAssertEqual(l.tasks[0].outputPath, bashOutput)
        XCTAssertEqual(l.tasks[0].displayTag, "BASH")
        XCTAssertTrue(l.tasks[0].hasReadableLog)
        XCTAssertEqual(l.tasks[0].description, "Run sleep 4")

        l.apply(system: updated(), now: at(5))
        l.apply(system: notification(file: bashOutput), now: at(5))
        l.apply(system: listing([]), now: at(5))
        XCTAssertEqual(l.tasks[0].status, .completed)
        XCTAssertEqual(l.tasks[0].endedAt, Date(timeIntervalSince1970: 1_005))
        XCTAssertEqual(l.tasks[0].summary, "done")
        XCTAssertEqual(l.tasks[0].outputPath, bashOutput)
    }

    func testBackgroundAgentHasNoPathUntilNotification() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([agentEntry()]), now: at(0))
        l.apply(system: started("ae2682ed", run: "run-a", type: "local_agent"), now: at(0))
        XCTAssertNil(l.tasks[0].outputPath)
        XCTAssertEqual(l.tasks[0].displayTag, "AGENT")
        XCTAssertEqual(l.tasks[0].subagentType, "general-purpose")
        XCTAssertFalse(l.tasks[0].hasReadableLog)

        l.apply(system: updated("ae2682ed", run: "run-a"), now: at(5))
        l.apply(system: notification("ae2682ed", run: "run-a", file: "/tmp/a.output"), now: at(5))
        XCTAssertEqual(l.tasks[0].status, .completed)
        XCTAssertEqual(l.tasks[0].outputPath, "/tmp/a.output")
    }

    func testUnknownTaskTypeTagIsUppercasedRawValue() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([["task_id": "m1", "task_type": "monitor"]]), now: at(0))
        XCTAssertEqual(l.tasks[0].displayTag, "MONITOR")
        XCTAssertFalse(l.tasks[0].hasReadableLog)
    }

    func testFailedAndStoppedNotifications() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([bashEntry("a"), bashEntry("b")]), now: at(0))
        l.apply(system: notification("a", status: "failed"), now: at(3))
        l.apply(system: notification("b", status: "stopped"), now: at(4))
        XCTAssertEqual(l.tasks.first { $0.id == "a" }?.status, .failed)
        XCTAssertEqual(l.tasks.first { $0.id == "b" }?.status, .stopped)
    }

    func testUpdatePatchMapsFailedAndKilled() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([bashEntry("a"), bashEntry("b")]), now: at(0))
        l.apply(system: updated("a", status: "failed"), now: at(3))
        l.apply(system: updated("b", status: "killed"), now: at(3))
        XCTAssertEqual(l.tasks.first { $0.id == "a" }?.status, .failed)
        XCTAssertEqual(l.tasks.first { $0.id == "b" }?.status, .stopped)
    }

    func testForegroundWorkIsIgnored() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: started("fg", backgrounded: false), now: at(0))
        l.apply(system: updated("fg"), now: at(1))
        l.apply(system: notification("fg"), now: at(1))
        XCTAssertTrue(l.tasks.isEmpty)
    }

    func testUpdateAdmitsOnlyWhenBackgrounded() {
        var l = AgentBackgroundTaskLedger()
        var e = updated("u1", status: "completed")
        l.apply(system: e, now: at(0))
        XCTAssertTrue(l.tasks.isEmpty)
        e["is_backgrounded"] = true
        l.apply(system: e, now: at(0))
        XCTAssertEqual(l.tasks.first?.status, .completed)
    }

    func testNotificationForUnknownTaskIsIgnored() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: notification("ghost"), now: at(0))
        XCTAssertTrue(l.tasks.isEmpty)
    }

    func testToolResultAdmitsAndFillsPath() {
        var l = AgentBackgroundTaskLedger()
        l.apply(toolUseResult: ["stdout": "ok"])
        XCTAssertTrue(l.tasks.isEmpty)
        l.apply(toolUseResult: backgroundResult())
        XCTAssertEqual(l.tasks.first?.id, "b5pqsm95k")
        XCTAssertEqual(l.tasks.first?.outputPath, bashOutput)
        XCTAssertTrue(l.tasks[0].isRunning)
    }

    func testNewRunIDRestartsTheTask() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([bashEntry(run: "run-1")]), now: at(0))
        l.apply(toolUseResult: backgroundResult())
        l.apply(system: notification(status: "failed"), now: at(2))
        l.apply(system: started(run: "run-2"), now: at(10))
        XCTAssertEqual(l.tasks.count, 1)
        XCTAssertTrue(l.tasks[0].isRunning)
        XCTAssertEqual(l.tasks[0].runID, "run-2")
        XCTAssertEqual(l.tasks[0].startedAt, at(10))
        XCTAssertNil(l.tasks[0].endedAt)
        XCTAssertNil(l.tasks[0].outputPath)
        XCTAssertNil(l.tasks[0].summary)

        l.apply(system: notification(run: "run-1", status: "failed"), now: at(11))
        XCTAssertTrue(l.tasks[0].isRunning, "a late notice of the old run is stale")
    }

    func testLeavingTheListWithoutNotificationIsLost() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([bashEntry("a"), bashEntry("b")]), now: at(0))
        l.apply(system: listing([bashEntry("b")]), now: at(7))
        let a = l.tasks.first { $0.id == "a" }
        XCTAssertEqual(a?.status, .lost)
        XCTAssertEqual(a?.endedAt, at(7))
        XCTAssertEqual(l.tasks.first { $0.id == "b" }?.status, .running)
    }

    func testAgentExitStopsRunningEntriesOnly() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([bashEntry("a"), bashEntry("b")]), now: at(0))
        l.apply(system: notification("a"), now: at(1))
        l.agentExited(now: at(9))
        XCTAssertEqual(l.tasks.first { $0.id == "a" }?.status, .completed)
        let b = l.tasks.first { $0.id == "b" }
        XCTAssertEqual(b?.status, .stopped)
        XCTAssertEqual(b?.endedAt, at(9))
    }

    func testRepeatedEventsChangeNothing() {
        var l = AgentBackgroundTaskLedger()
        let events: [[String: Any]] = [
            listing([bashEntry()]), started(), updated(), notification(file: bashOutput), listing([]),
        ]
        for e in events { l.apply(system: e, now: at(0)) }
        l.apply(toolUseResult: backgroundResult())
        let once = l
        for e in events { l.apply(system: e, now: at(50)) }
        l.apply(toolUseResult: backgroundResult())
        XCTAssertEqual(l, once)
    }

    func testEventsWithoutAStringTaskIDAreIgnored() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: ["subtype": "task_started", "is_backgrounded": true], now: at(0))
        l.apply(system: ["subtype": "task_started", "task_id": 7, "is_backgrounded": true], now: at(0))
        l.apply(system: listing([["task_type": "local_bash"], ["task_id": 3]]), now: at(0))
        l.apply(toolUseResult: ["backgroundTaskId": 5])
        XCTAssertTrue(l.tasks.isEmpty)
    }

    func testRetentionDropsOldestEndedAndKeepsRunning() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([bashEntry("run-forever")]), now: at(0))
        let total = AgentBackgroundTaskLedger.maxRetainedEnded + 5
        for i in 0..<total {
            let id = "t\(i)"
            l.apply(system: listing([bashEntry("run-forever"), bashEntry(id)]), now: at(Double(i + 1)))
            l.apply(system: notification(id), now: at(Double(i + 1)))
        }
        let ended = l.tasks.filter { !$0.isRunning }
        XCTAssertEqual(ended.count, AgentBackgroundTaskLedger.maxRetainedEnded)
        XCTAssertFalse(l.tasks.contains { $0.id == "t0" })
        XCTAssertTrue(l.tasks.contains { $0.id == "t\(total - 1)" })
        XCTAssertEqual(l.tasks.first?.id, "run-forever")
    }

    func testOrderIsRunningFirstThenNewestStart() {
        var l = AgentBackgroundTaskLedger()
        l.apply(system: listing([bashEntry("old")]), now: at(0))
        l.apply(system: listing([bashEntry("old"), bashEntry("mid")]), now: at(1))
        l.apply(system: listing([bashEntry("old"), bashEntry("mid"), bashEntry("new")]), now: at(2))
        l.apply(system: notification("new"), now: at(3))
        XCTAssertEqual(l.tasks.map(\.id), ["mid", "old", "new"])
    }

    // MARK: - Through AgentSession

    private func line(_ obj: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)!
    }

    func testSessionFoldsStreamFramesIntoBackgroundTasks() {
        let s = AgentSession()
        XCTAssertFalse(s.isRemoteSession)
        s.startRemote { _ in }
        XCTAssertTrue(s.isRemoteSession)

        s.ingestForTesting(line(listing([bashEntry()])))
        s.ingestForTesting(line(started()))
        s.ingestForTesting(line(["type": "user", "message": ["role": "user", "content": []],
                                 "tool_use_result": backgroundResult()]))
        XCTAssertEqual(s.backgroundTasks.map(\.id), ["b5pqsm95k"])
        XCTAssertEqual(s.backgroundTasks.first?.outputPath, bashOutput)

        s.ingestForTesting(line(updated()))
        s.ingestForTesting(line(notification(file: bashOutput)))
        s.ingestForTesting(line(listing([])))
        XCTAssertEqual(s.backgroundTasks.first?.status, .completed)
    }

    func testSessionIgnoresForegroundTaskFrames() {
        let s = AgentSession()
        s.ingestForTesting(line(started("fg", backgrounded: false)))
        s.ingestForTesting(line(notification("fg")))
        XCTAssertTrue(s.backgroundTasks.isEmpty)
    }
}
