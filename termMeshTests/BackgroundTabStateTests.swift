import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class BackgroundTabStateTests: XCTestCase {
    private func task(_ id: String, status: AgentBackgroundTask.Status = .running) -> AgentBackgroundTask {
        AgentBackgroundTask(id: id, runID: nil, taskType: "local_bash", subagentType: nil,
                            description: "", status: status,
                            startedAt: Date(timeIntervalSince1970: 1_000), endedAt: nil,
                            outputPath: nil, summary: nil)
    }

    private func board(_ agents: [(String, [AgentBackgroundTask]?)]) -> BackgroundTasksBoard {
        BackgroundTasksBoard(agents: agents.map {
            .init(agentName: $0.0, agentInstanceId: "inst-\($0.0)", teamName: "team",
                  isRemote: false, tasks: $0.1)
        })
    }

    func testOpenFromCardShowsBackgroundFilteredToAgent() {
        var state = BackgroundTabState()
        state.selectedTaskID = "old"
        state.openFromCard(taskID: "card-1", agentInstanceId: "inst-a")
        XCTAssertEqual(state.tab, .background)
        XCTAssertEqual(state.filterAgentInstanceId, "inst-a")
        XCTAssertEqual(state.originTaskID, "card-1")
        XCTAssertNil(state.selectedTaskID)
    }

    func testGoBackReturnsToReviewAndKeepsOrigin() {
        var state = BackgroundTabState()
        state.openFromCard(taskID: "card-1", agentInstanceId: "inst-a")
        state.goBack()
        XCTAssertEqual(state.tab, .review)
        XCTAssertEqual(state.originTaskID, "card-1")
    }

    func testClearFilterOnlyDropsFilter() {
        var state = BackgroundTabState()
        state.openFromCard(taskID: "card-1", agentInstanceId: "inst-a")
        state.clearFilter()
        XCTAssertNil(state.filterAgentInstanceId)
        XCTAssertEqual(state.tab, .background)
        XCTAssertEqual(state.originTaskID, "card-1")
    }

    func testSelectSetsSelection() {
        var state = BackgroundTabState()
        state.select(taskID: "t2")
        XCTAssertEqual(state.selectedTaskID, "t2")
    }

    func testKeepSelectionValidKeepsExistingSelection() {
        var state = BackgroundTabState()
        state.select(taskID: "t2")
        state.keepSelectionValid(in: board([("a", [task("t1"), task("t2", status: .completed)])]))
        XCTAssertEqual(state.selectedTaskID, "t2")
    }

    func testKeepSelectionValidPicksFirstRunningWhenSelectionDisappears() {
        var state = BackgroundTabState()
        state.select(taskID: "gone")
        state.keepSelectionValid(in: board([("a", [task("t1", status: .failed), task("t2"), task("t3")])]))
        XCTAssertEqual(state.selectedTaskID, "t2")
    }

    func testKeepSelectionValidClearsWhenNothingRunning() {
        var state = BackgroundTabState()
        state.select(taskID: "gone")
        state.keepSelectionValid(in: board([("a", [task("t1", status: .completed)])]))
        XCTAssertNil(state.selectedTaskID)
    }

    func testKeepSelectionValidIgnoresSummarizedAgents() {
        var state = BackgroundTabState()
        state.select(taskID: "b1")
        let filtered = board([("a", [task("a1")]), ("b", [task("b1")])])
            .filtered(toAgentInstanceId: "inst-a")
        state.keepSelectionValid(in: filtered)
        XCTAssertEqual(state.selectedTaskID, "a1")
    }

    func testPollsOnlyForVisibleBackgroundTabRunningFileLog() {
        var state = BackgroundTabState()
        state.openFromCard(taskID: "c", agentInstanceId: "inst-a")
        let running = task("t1")
        let file = BackgroundTaskLogTail.LogSource.file("/tmp/x")
        XCTAssertTrue(state.shouldPollLog(panelVisible: true, selected: running, source: file))
        XCTAssertFalse(state.shouldPollLog(panelVisible: false, selected: running, source: file))
        XCTAssertFalse(state.shouldPollLog(panelVisible: true, selected: task("t1", status: .completed), source: file))
        XCTAssertFalse(state.shouldPollLog(panelVisible: true, selected: nil, source: file))
        XCTAssertFalse(state.shouldPollLog(panelVisible: true, selected: running, source: .summaryOnly))
        XCTAssertFalse(state.shouldPollLog(panelVisible: true, selected: running, source: .unavailable("x")))
        XCTAssertTrue(state.shouldPollLog(panelVisible: true, selected: running,
                                          source: .remote(path: "/tmp/x", panelID: UUID())))
        state.goBack()
        XCTAssertFalse(state.shouldPollLog(panelVisible: true, selected: running, source: file))
    }
}
