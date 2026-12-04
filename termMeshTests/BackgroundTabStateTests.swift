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
        XCTAssertEqual(state.filter, .all)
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
        let shown = board([("a", [task("t1"), task("t2", status: .completed)])])
        state.toggleEnded(shown.groups[0])
        state.select(taskID: "t2")
        state.keepSelectionValid(in: shown)
        XCTAssertEqual(state.selectedTaskID, "t2")
    }

    func testKeepSelectionValidClearsAVanishedSelectionWithoutOpeningAnotherLog() {
        var state = BackgroundTabState()
        state.select(taskID: "gone")
        state.keepSelectionValid(in: board([("a", [task("t1", status: .failed), task("t2"), task("t3")])]))
        XCTAssertNil(state.selectedTaskID)
    }

    func testOpeningFromCardSelectsTheAgentsFirstRunningJobOnce() {
        var state = BackgroundTabState()
        state.openFromCard(taskID: "card", agentInstanceId: "inst-a")
        let shown = board([("a", [task("a0", status: .failed), task("a1")]), ("b", [task("b1")])])
            .filtered(toAgentInstanceId: "inst-a")
        state.keepSelectionValid(in: shown)
        XCTAssertEqual(state.selectedTaskID, "a1")

        state.toggleSelection(taskID: "a1")
        XCTAssertNil(state.selectedTaskID, "clicking the open row closes its log")
        state.keepSelectionValid(in: shown)
        XCTAssertNil(state.selectedTaskID, "a closed log is not reopened by the next refresh")
    }

    func testOpeningFromCardWithNothingRunningDoesNotOpenALaterJob() {
        var state = BackgroundTabState()
        state.openFromCard(taskID: "card", agentInstanceId: "inst-a")
        state.keepSelectionValid(in: board([("a", [task("a0", status: .completed)])])
            .filtered(toAgentInstanceId: "inst-a"))
        XCTAssertNil(state.selectedTaskID)

        state.keepSelectionValid(in: board([("a", [task("a0", status: .completed), task("a1")])])
            .filtered(toAgentInstanceId: "inst-a"))
        XCTAssertNil(state.selectedTaskID, "a job that starts after opening does not open its log")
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
        XCTAssertNil(state.selectedTaskID)
    }

    func testRunningFilterHidesIdleSessionsButKeepsTheFilteredAgent() {
        var state = BackgroundTabState()
        let shown = board([("busy", [task("1")]), ("idle", [task("2", status: .completed)]), ("none", nil)])
        XCTAssertEqual(state.filter, .running)
        XCTAssertEqual(state.visibleGroups(in: shown).map(\.agent.agentName), ["busy"])
        state.filterAgentInstanceId = "inst-idle"
        XCTAssertEqual(state.visibleGroups(in: shown).map(\.agent.agentName), ["busy", "idle"])
        state.filter = .all
        XCTAssertEqual(state.visibleGroups(in: shown).count, 3)
    }

    func testSessionsOpenWhenBusyAndFoldWhenIdleUntilToggled() {
        var state = BackgroundTabState()
        let shown = board([("busy", [task("1"), task("2", status: .completed)]),
                           ("idle", [task("3", status: .completed)])])
        let (busy, idle) = (shown.groups[0], shown.groups[1])
        XCTAssertTrue(state.isSessionExpanded(busy))
        XCTAssertFalse(state.isSessionExpanded(idle))
        XCTAssertFalse(state.isEndedExpanded(busy), "ended jobs fold behind running ones")
        XCTAssertTrue(state.isEndedExpanded(idle), "an opened idle session shows its ended jobs")

        state.toggleSession(busy)
        state.toggleSession(idle)
        state.toggleEnded(busy)
        XCTAssertFalse(state.isSessionExpanded(busy))
        XCTAssertTrue(state.isSessionExpanded(idle))
        XCTAssertTrue(state.isEndedExpanded(busy))
    }

    func testSummarizedSessionNeverExpands() {
        var state = BackgroundTabState()
        let shown = board([("a", [task("a1")]), ("b", [task("b1")])]).filtered(toAgentInstanceId: "inst-a")
        state.toggleSession(shown.groups[1])
        XCTAssertFalse(state.isSessionExpanded(shown.groups[1]))
    }

    func testSelectionInsideAFoldedEndedSectionIsDropped() {
        var state = BackgroundTabState()
        let shown = board([("a", [task("run"), task("done", status: .completed)])])
        state.toggleEnded(shown.groups[0])
        state.select(taskID: "done")
        state.keepSelectionValid(in: shown)
        XCTAssertEqual(state.selectedTaskID, "done")
        state.toggleEnded(shown.groups[0])
        state.keepSelectionValid(in: shown)
        XCTAssertNil(state.selectedTaskID)
    }

    func testTogglesOfSessionsThatLeftTheBoardAreForgotten() {
        var state = BackgroundTabState()
        let before = board([("a", [task("1")]), ("b", [task("2")])])
        state.toggleSession(before.groups[1])
        state.keepSelectionValid(in: board([("a", [task("1")])]))
        XCTAssertNil(state.sessionExpansion["inst-b"])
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
