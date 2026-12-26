import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// Reading a finished turn off the pipe.
///
/// These pin two things that were measured going wrong, and one that could not
/// be measured at all because the agent refused to cooperate — which is exactly
/// why it needs a test rather than another run.
@MainActor
final class AgentPipeCompletionTests: XCTestCase {

    // MARK: - The verdict

    func testReadsTheHeaderTheAgentWrote() {
        let event = AgentPipeCompletion.headerEvent(from: """
            STATUS: BLOCKED
            FILES: none
            VERIFY: n/a
            NEXT: ask the leader
            FULL_REPORT: n/a
            """)
        XCTAssertEqual(event.status, "BLOCKED")
        XCTAssertEqual(event.next, "ask the leader")
    }

    /// Observed live: the agent ended a turn with `STATUS: BLOCKED` alone.
    func testOneHeaderLineIsEnough() {
        XCTAssertEqual(AgentPipeCompletion.headerEvent(from: "STATUS: BLOCKED").status, "BLOCKED")
    }

    /// The failure this exists to prevent.
    ///
    /// Defaulting a missing STATUS to DONE was measured turning
    /// "I could not do this because the file is missing" into a completed
    /// task. The turn did end — the task should not sit open — but nobody said
    /// it worked, and inventing the good verdict is the worst guess available.
    ///
    /// Live reproduction is not possible: told to answer without the protocol,
    /// the agent read the instruction as a prompt injection against its
    /// runbook and called `tm-agent reply` anyway. Correct of it, and the
    /// reason this is pinned here instead.
    func testATurnWithNoVerdictIsNotASuccess() {
        let event = AgentPipeCompletion.headerEvent(
            from: "I could not do this because the file is missing.")
        XCTAssertNotEqual(event.status, "DONE", "a failure must not become a completed task")
        XCTAssertEqual(event.status, "NEEDS_REVIEW")
        XCTAssertTrue(event.body.contains("file is missing"),
                      "what the agent actually said has to survive")
    }

    func testHeaderWinsOverProseAroundIt() {
        let event = AgentPipeCompletion.headerEvent(from: """
            Ran the build and it passed.

            STATUS: DONE
            FILES: Sources/Thing.swift
            VERIFY: xcodebuild -scheme term-mesh build
            NEXT: NONE
            FULL_REPORT: n/a
            """)
        XCTAssertEqual(event.status, "DONE")
        XCTAssertEqual(event.files, "Sources/Thing.swift")
        XCTAssertEqual(event.verify, "xcodebuild -scheme term-mesh build")
    }

    /// First occurrence wins, so a header quoted later in a summary cannot
    /// overwrite the one the agent actually meant.
    func testTheFirstStatusIsTheAnswer() {
        let event = AgentPipeCompletion.headerEvent(from: """
            STATUS: BLOCKED
            NEXT: ask the leader

            (earlier I had written STATUS: DONE by mistake)
            """)
        XCTAssertEqual(event.status, "BLOCKED")
    }

    /// The failure a real codex turn produced.
    ///
    /// It answered `STATUS: DONE|FILES: none|VERIFY: n/a|NEXT: NONE|
    /// FULL_REPORT: n/a` on one line, and a line-based parser reads that status
    /// as everything after "DONE". The cause was the template writing
    /// `DONE|BLOCKED|NEEDS_REVIEW`, where the bar means "pick one" — codex read
    /// it as the separator. That wording is fixed; this is the safety net,
    /// because models improvise.
    func testAHeaderPackedOntoOneLineStillParses() {
        let event = AgentPipeCompletion.headerEvent(
            from: "내 CLI는 Codex CLI입니다.\n\nSTATUS: DONE|FILES: none|VERIFY: n/a|NEXT: NONE|FULL_REPORT: n/a")
        XCTAssertEqual(event.status, "DONE")
        XCTAssertEqual(event.files, "none")
        XCTAssertEqual(event.next, "NONE")
    }

    /// A pipeline in a VERIFY command is not a packed header. Splitting on
    /// every bar would cut the command in half.
    func testAPipeInsideAFieldIsNotASeparator() {
        let event = AgentPipeCompletion.headerEvent(from: """
            STATUS: DONE
            FILES: none
            VERIFY: swift build 2>&1 | grep error
            NEXT: NONE
            FULL_REPORT: n/a
            """)
        XCTAssertEqual(event.verify, "swift build 2>&1 | grep error")
    }

    /// `headerEvent` answers NEEDS_REVIEW whether or not the agent wrote it.
    /// Only a STATUS that was actually stated, and is one of the three
    /// verdicts, counts as the agent's last word on a task.
    func testExplicitStatusIsOnlyAStatedVerdict() {
        XCTAssertNil(AgentPipeCompletion.explicitStatus(in: ""))
        XCTAssertNil(AgentPipeCompletion.explicitStatus(
            in: "I started the build in the background and will report back."))
        XCTAssertNil(AgentPipeCompletion.explicitStatus(
            in: "the last run said STATUS: DONE, but that was another task"),
            "a STATUS inside prose is not a header")
        XCTAssertNil(AgentPipeCompletion.explicitStatus(in: "STATUS: in progress"))
        XCTAssertNil(AgentPipeCompletion.explicitStatus(in: "STATUS:"))
        XCTAssertNil(AgentPipeCompletion.explicitStatus(in: "STATUS: done"))
        XCTAssertNil(AgentPipeCompletion.explicitStatus(in: "status: DONE"))
        XCTAssertEqual(AgentPipeCompletion.explicitStatus(
            in: "summary\n\nSTATUS: DONE|FILES: none|VERIFY: n/a|NEXT: NONE|FULL_REPORT: n/a"),
            "DONE")
        XCTAssertEqual(AgentPipeCompletion.explicitStatus(in: "STATUS: DONE"), "DONE")
        XCTAssertEqual(AgentPipeCompletion.explicitStatus(in: "STATUS: BLOCKED\nNEXT: ask"), "BLOCKED")
        XCTAssertEqual(AgentPipeCompletion.explicitStatus(in: "  STATUS: NEEDS_REVIEW  "), "NEEDS_REVIEW")
        XCTAssertEqual(
            AgentPipeCompletion.headerEvent(from: "no verdict here").status, "NEEDS_REVIEW",
            "the pipe path keeps its default; only the explicit question is new")
    }

    func testUnknownStatusDoesNotCompleteOrWriteResult() throws {
        let team = "unknown-status-p0-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        store.registerTeam(team, agents: [.init(name: "executor", instanceId: nil)])
        defer {
            store.clearResults(teamName: team)
            store.unregisterTeam(team)
        }
        let task = try XCTUnwrap(
            store.createTask(teamName: team, title: "must stay open", assignee: "executor")
        )
        let event = AutoReplyEvent(
            status: "UNKNOWN", files: "none", verify: "n/a", next: "NONE",
            fullReport: "n/a", body: "not a verdict", raw: "STATUS: UNKNOWN"
        )

        XCTAssertFalse(AutoReplyEmit.emit(
            teamName: team, agentName: "executor", event: event,
            preferredTaskId: task.id, agentInstanceId: nil, store: store
        ))
        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, task.status)
        XCTAssertNil(store.readResult(teamName: team, taskId: task.id, agentName: "executor"))
        XCTAssertTrue(store.collectResults(teamName: team).isEmpty)
    }

    // MARK: - Settling a native worker's turn

    private func nativeTeam(
        _ label: String,
        agents: [TeamDataStore.AgentRegistration] = [.init(name: "executor", instanceId: nil)]
    ) -> (team: String, store: TeamDataStore) {
        let team = "\(label)-\(UUID().uuidString)"
        TeamDataStore.shared.registerTeam(team, agents: agents)
        return (team, TeamDataStore.shared)
    }

    private func runningTask(
        _ team: String, _ store: TeamDataStore,
        assigneeInstanceId: String? = nil
    ) throws -> TeamOrchestrator.TeamTask {
        let task = try XCTUnwrap(store.createTask(
            teamName: team, title: "work", assignee: "executor",
            assigneeInstanceId: assigneeInstanceId))
        return try XCTUnwrap(store.updateTask(teamName: team, taskId: task.id, status: "in_progress"))
    }

    /// The incident: the worker handed a long job to the background and ended
    /// its turn without a verdict. That turn must not settle the task.
    func testAVerdictlessNativeTurnRecordsProgressAndNothingElse() throws {
        let (team, store) = nativeTeam("native-progress")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store)
        let before = try XCTUnwrap(task.lastProgressAt)

        for final in ["Started the build in the background; waiting for it.",
                      "STATUS: in progress"] {
            AutoReplyEmit.settleNativeTurn(
                teamName: team, agentName: "executor", agentInstanceId: nil,
                final: final, taskId: task.id, store: store)
        }

        let after = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(after.status, "in_progress")
        XCTAssertNil(after.result)
        XCTAssertGreaterThan(try XCTUnwrap(after.lastProgressAt), before)
        XCTAssertEqual(store.getMessages(teamName: team, type: "progress").count, 2)
        XCTAssertTrue(store.getMessages(teamName: team, type: "report").isEmpty)
        XCTAssertNil(store.readResult(teamName: team, taskId: task.id, agentName: "executor"))
        XCTAssertTrue(store.collectResults(teamName: team).isEmpty)
    }

    func testANativeTurnWithNoTaskTouchesNothing() throws {
        let (team, store) = nativeTeam("native-untracked")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store)

        AutoReplyEmit.settleNativeTurn(
            teamName: team, agentName: "executor", agentInstanceId: nil,
            final: "STATUS: DONE", taskId: nil, store: store)

        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "in_progress")
        XCTAssertTrue(store.getMessages(teamName: team).isEmpty)
    }

    private static let tasklessReply =
        "STATUS: DONE\nTASK: none\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a\n\nanswer"

    func testAPrintedTasklessHeaderClosesNoGuessedTask() throws {
        let (team, store) = nativeTeam("printed-taskless")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store)
        let detector = AutoReplyDetector()
        let now = Date()
        detector.pushBytes(Data((Self.tasklessReply + "\n").utf8), at: now)
        let event = try XCTUnwrap(detector.tick(at: now.addingTimeInterval(1)))

        XCTAssertFalse(AutoReplyEmit.emit(teamName: team, agentName: "executor", event: event, store: store))
        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "in_progress")
    }

    func testANativeTurnClosesItsOwnTaskEvenIfTheHeaderSaysNone() throws {
        let (team, store) = nativeTeam("native-taskless-line")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store)

        AutoReplyEmit.settleNativeTurn(
            teamName: team, agentName: "executor", agentInstanceId: nil,
            final: Self.tasklessReply, taskId: task.id, store: store)

        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "completed")
    }

    func testAReportWithoutATaskLeavesTheOpenTaskAlone() throws {
        let (team, store) = nativeTeam("null-task-report")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store)

        let response = TerminalController.shared.teamDataReport(
            params: ["team_name": team, "agent_name": "executor",
                     "content": Self.tasklessReply, "task_id": NSNull()],
            id: 1, store: store)

        XCTAssertTrue(response.contains("\"ok\":true"), response)
        let after = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(after.status, "in_progress")
        XCTAssertNil(after.result)
        XCTAssertNil(store.readResult(teamName: team, taskId: task.id))
        XCTAssertEqual(store.getMessages(teamName: team, type: "report").count, 1)
    }

    func testAGuardedUpdateMutatesNothingOnMismatch() throws {
        let (team, store) = nativeTeam("guarded-update")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store)

        XCTAssertNil(store.updateTask(
            teamName: team, taskId: task.id, status: "blocked",
            blockedReason: "stale", progressNote: "stale", expectedStatus: "review_ready"))
        XCTAssertNil(store.updateTask(
            teamName: team, taskId: task.id, status: "blocked",
            blockedReason: "stale", progressNote: "stale", expectedAssignee: "someone-else"))

        let after = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(after.status, "in_progress")
        XCTAssertNil(after.blockedReason)
        XCTAssertEqual(after.updatedAt, task.updatedAt)
        XCTAssertTrue(store.getMessages(teamName: team, type: "progress").isEmpty)
    }

    func testAnUnsettledTaskIsBlockedOnlyWhileInProgress() throws {
        let (team, store) = nativeTeam("block-unsettled")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store)
        func block() -> Bool {
            AutoReplyEmit.blockUnsettledTask(
                teamName: team, agentName: "executor", agentInstanceId: nil,
                taskId: task.id, reason: "No explicit STATUS", store: store)
        }

        XCTAssertTrue(block(), "an unpinned unique-name task follows emit's identity rule")
        let blocked = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(blocked.status, "blocked")
        XCTAssertEqual(blocked.blockedReason, "No explicit STATUS")
        XCTAssertFalse(block(), "already blocked")

        for status in ["review_ready", "completed"] {
            XCTAssertNotNil(store.updateTask(teamName: team, taskId: task.id, status: status))
            XCTAssertFalse(block(), "\(status) is settled")
            XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, status)
        }
    }

    /// A turn that fails before the worker starts leaves the task assigned;
    /// it is as unsettled as one in progress.
    func testATaskThatNeverStartedIsBlockedToo() throws {
        let (team, store) = nativeTeam("block-unstarted")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "work", assignee: "executor"))
        XCTAssertEqual(task.status, "assigned")

        XCTAssertTrue(AutoReplyEmit.blockUnsettledTask(
            teamName: team, agentName: "executor", agentInstanceId: nil,
            taskId: task.id, reason: "The turn failed before an explicit STATUS: boom", store: store))
        let blocked = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(blocked.status, "blocked")
        XCTAssertEqual(blocked.blockedReason, "The turn failed before an explicit STATUS: boom")
        XCTAssertNotNil(store.unblockTask(teamName: team, taskId: task.id))
        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "assigned",
                       "unblocking returns it to where it was")
    }

    func testAReassignedTaskIsNotBlockedByItsFormerWorker() throws {
        let (team, store) = nativeTeam("block-reassigned", agents: [
            .init(name: "executor", instanceId: nil), .init(name: "other", instanceId: nil),
        ])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store)
        XCTAssertNotNil(store.reassignTask(teamName: team, taskId: task.id, assignee: "other"))
        XCTAssertNotNil(store.updateTask(teamName: team, taskId: task.id, status: "in_progress"))

        XCTAssertFalse(AutoReplyEmit.blockUnsettledTask(
            teamName: team, agentName: "executor", agentInstanceId: nil,
            taskId: task.id, reason: "stale", store: store))
        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "in_progress")
    }

    func testAPinnedTaskIsBlockedOnlyByItsOwnInstance() throws {
        let (team, store) = nativeTeam("block-pinned", agents: [
            .init(name: "executor", instanceId: "instance-a"),
            .init(name: "executor", instanceId: "instance-b"),
        ])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store, assigneeInstanceId: "instance-a")
        XCTAssertEqual(task.assigneeInstanceId, "instance-a")
        func block(_ instance: String?) -> Bool {
            AutoReplyEmit.blockUnsettledTask(
                teamName: team, agentName: "executor", agentInstanceId: instance,
                taskId: task.id, reason: "stale", store: store)
        }

        XCTAssertFalse(block("instance-b"))
        XCTAssertFalse(block(nil))
        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "in_progress")
        XCTAssertTrue(block("instance-a"))
        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "blocked")
    }

    func testAGuardedUpdateComparesThePinnedInstanceUnderTheLock() throws {
        let (team, store) = nativeTeam("guarded-instance", agents: [
            .init(name: "executor", instanceId: "instance-a"),
            .init(name: "executor", instanceId: "instance-b"),
        ])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try runningTask(team, store, assigneeInstanceId: "instance-b")

        for stale in ["instance-a", nil] as [String?] {
            XCTAssertNil(store.updateTask(
                teamName: team, taskId: task.id, status: "blocked",
                blockedReason: "stale", progressNote: "stale",
                expectedStatus: "in_progress", expectedAssignee: "executor",
                expectedAssigneeInstanceId: stale))
        }
        let after = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(after.status, "in_progress")
        XCTAssertEqual(after.assigneeInstanceId, "instance-b")
        XCTAssertNil(after.blockedReason)
        XCTAssertEqual(after.updatedAt, task.updatedAt)
        XCTAssertTrue(store.getMessages(teamName: team, type: "progress").isEmpty)

        XCTAssertNotNil(store.updateTask(
            teamName: team, taskId: task.id, status: "blocked",
            expectedStatus: "in_progress", expectedAssignee: "executor",
            expectedAssigneeInstanceId: "instance-b"))
    }

    /// A worker that states its verdict late still closes the task it named,
    /// whether the pipe path left it review_ready or the native fallback left
    /// it blocked.
    func testALateExplicitDoneClosesAReviewReadyOrBlockedTask() throws {
        let (team, store) = nativeTeam("late-done")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        for parked in ["review_ready", "blocked"] {
            let task = try runningTask(team, store)
            XCTAssertNotNil(store.updateTask(teamName: team, taskId: task.id, status: parked))

            AutoReplyEmit.settleNativeTurn(
                teamName: team, agentName: "executor", agentInstanceId: nil,
                final: "STATUS: DONE\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a",
                taskId: task.id, store: store)

            XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "completed",
                           "from \(parked)")
        }
    }

    // MARK: - Which task the answer belongs to

    /// The correlation the scrollback path can never make.
    ///
    /// An answer appearing on a screen has nothing tying it to a request, so
    /// that path guesses: first `in_progress`, else the first non-terminal
    /// task. `blocked` is not in its terminal set, and an unrelated turn was
    /// measured walking up and marking a blocked task completed while leaving
    /// its own task untouched. The capsule names the task, and this side is
    /// the one writing the capsule.
    func testFindsTheTaskTheCapsuleNames() {
        let capsule = """
            ## Task Capsule
            TASK_ID: e82188a0
            PROTOCOL: TM-PROTOCOL-v1
            [GOAL] do the thing [/GOAL]
            """
        XCTAssertEqual(AgentPipeCompletion.taskId(in: capsule), "e82188a0")
    }

    func testPlainInstructionsCarryNoTask() {
        XCTAssertNil(AgentPipeCompletion.taskId(in: "just have a look at the build"))
        XCTAssertNil(AgentPipeCompletion.taskId(in: "TASK_ID:"))
    }

    // MARK: - The wire format

    func testEncodesOneUserTurnPerLine() throws {
        let data = try AgentPipeTransport.encode(text: "line one\nline two")
        XCTAssertEqual(data.last, 0x0A, "stream-json is newline delimited")
        let obj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["type"] as? String, "user")
        let message = try XCTUnwrap(obj["message"] as? [String: Any])
        // Newlines survive: nothing here has a composer that would submit on
        // one, which is why the terminal path flattens instructions and this
        // one does not.
        XCTAssertEqual(message["content"] as? String, "line one\nline two")
    }

    // MARK: - Which task a reply closes

    private func task(_ id: String, _ status: String, minutesAgo: Int) -> TeamOrchestrator.TeamTask {
        TeamOrchestrator.TeamTask(
            id: id, title: id, details: nil, acceptanceCriteria: [], labels: [],
            estimatedSize: nil, assignee: "executor", status: status, priority: 2,
            dependsOn: [], parentTaskId: nil, childTaskIds: [],
            reassignmentCount: 0,
            createdBy: "leader", result: nil,
            createdAt: Date().addingTimeInterval(TimeInterval(-60 * minutesAgo)),
            updatedAt: Date().addingTimeInterval(TimeInterval(-60 * minutesAgo))
        )
    }

    /// The one that was measured going wrong.
    ///
    /// A turn parked task A as blocked. An unrelated turn then finished, and
    /// the old rule — first non-terminal in list order, with `blocked` counted
    /// as non-terminal — handed it task A. A was marked completed, its block
    /// reason lost, and B's own task was left untouched.
    func testAReplyDoesNotCompleteSomebodyElsesBlockedTask() {
        let tasks = [task("A", "blocked", minutesAgo: 10),
                     task("B", "assigned", minutesAgo: 1)]
        let picked = AutoReplyEmit.selectTask(from: tasks, preferredTaskId: nil)
        XCTAssertEqual(picked?.id, "B", "the reply belongs to the open task, not the parked one")
    }

    /// Parking is a decision. Only a reply that names the task may undo one.
    func testABlockedTaskCanStillBeClosedWhenNamed() {
        let tasks = [task("A", "blocked", minutesAgo: 10)]
        XCTAssertNil(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: nil))
        XCTAssertEqual(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: "A")?.id, "A")
    }

    func testTheNamedTaskWinsOverEverything() {
        let tasks = [task("A", "in_progress", minutesAgo: 5),
                     task("B", "assigned", minutesAgo: 1)]
        XCTAssertEqual(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: "B")?.id, "B")
    }

    /// Without a name, a reply is likelier to answer the instruction just
    /// given than the oldest one still open.
    func testTheMostRecentOpenTaskIsTheBetterGuess() {
        let tasks = [task("old", "assigned", minutesAgo: 30),
                     task("new", "assigned", minutesAgo: 1)]
        XCTAssertEqual(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: nil)?.id, "new")
    }

    func testRunningWorkBeatsMerelyAssignedWork() {
        let tasks = [task("assigned-newer", "assigned", minutesAgo: 1),
                     task("running", "in_progress", minutesAgo: 20)]
        XCTAssertEqual(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: nil)?.id, "running")
    }

    func testFinishedWorkIsNeverReopened() {
        let tasks = [task("done", "completed", minutesAgo: 1),
                     task("gone", "abandoned", minutesAgo: 2)]
        XCTAssertNil(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: nil))
    }

    func testANamedFinishedTaskIsNotReopened() {
        let tasks = [task("done", "completed", minutesAgo: 1),
                     task("open", "in_progress", minutesAgo: 5)]
        XCTAssertNil(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: "done"))
    }

    func testAMissingNamedTaskIsNotReplacedByAGuess() {
        let tasks = [task("open", "in_progress", minutesAgo: 5)]
        XCTAssertNil(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: "gone"))
    }

    func testAnUnnamedReplyLeavesAReviewReadyTaskAlone() {
        let tasks = [task("review", "review_ready", minutesAgo: 1)]
        XCTAssertNil(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: nil))
    }

    func testANamedReviewReadyTaskCanStillBeClosed() {
        let tasks = [task("review", "review_ready", minutesAgo: 1)]
        XCTAssertEqual(AutoReplyEmit.selectTask(from: tasks, preferredTaskId: "review")?.id, "review")
    }

    /// `exec` takes only the first word, and the caller prefixes the launch
    /// line with it when the agent works in a worktree. Handing back a bare
    /// `rm -f … && …` chain replaced the pane's shell with `rm`, which did its
    /// one job and left — the pane closed half a second after opening.
    func testLaunchesAsOneCommandSoExecCannotSwallowIt() {
        let cmd = AgentPipeTransport.launchCommand(
            claudePath: "/usr/local/bin/claude",
            fifoPath: "/tmp/pipes/executor@team.stdin",
            model: "sonnet",
            instructions: "",
            extraArgs: []
        )
        XCTAssertFalse(cmd.hasPrefix("rm "),
                       "`exec` would consume only this and drop the rest")
        XCTAssertTrue(cmd.contains(" -c "), "the chain travels as one command's argument")
        XCTAssertTrue(cmd.contains("mkfifo"))
        XCTAssertTrue(cmd.contains("--input-format stream-json"))
        XCTAssertTrue(cmd.contains("--replay-user-messages"),
                      "the receipt is what makes delivery verifiable")
        // The chain is itself single-quoted for `sh -c`, so the value's own
        // quotes arrive as '\'' and the JSON stays one word after both parses.
        XCTAssertTrue(cmd.contains("--settings '\\''\(AgentSession.workerSettingsJSON)'\\''"),
                      "a terminal-pane worker turns the same plugins off as a native one")
    }

    /// The events file must be a new inode for every launch.
    ///
    /// A hard restart reuses the agent id, and `tee` without `-a` truncates in
    /// place — which keeps the inode. The dead pane's events file was
    /// therefore the *same file* as the one the new pane writes, so the
    /// completion watch's identity check could never fire, and its only other
    /// detector — the file shrinking — misses whenever the new process writes
    /// past the old size inside one 250 ms tick. The watch then reads from the
    /// middle of the new file, losing the turn's early events and splitting
    /// the line it landed in.
    ///
    /// The unlink belongs in the launch chain and nowhere else: from the app
    /// side it would race a `tee` that had already opened, leaving it writing
    /// to an unnamed inode that no later `FileHandle(forReadingAtPath:)` can
    /// reach — the same silent hang, permanently.
    func testLaunchUnlinksTheEventsFileSoEachPaneGetsANewInode() {
        let fifo = "/tmp/pipes/executor@team.stdin"
        let claude = AgentPipeTransport.launchCommand(
            claudePath: "/usr/local/bin/claude",
            fifoPath: fifo,
            model: "sonnet",
            instructions: "",
            extraArgs: []
        )
        let bridge = AgentPipeTransport.bridgeLaunchCommand(
            cli: "codex",
            fifoPath: fifo,
            model: "sonnet",
            bridgePath: "/repo/scripts/spike/tm-agent-bridge.py",
            rendererPath: nil,
            workingDirectory: "/repo"
        )

        for (label, cmd) in [("claude", claude), ("bridge", bridge)] {
            guard let rm = cmd.range(of: "rm -f ") else {
                return XCTFail("\(label): the launch chain must start by removing both files")
            }
            let removal = cmd[rm.lowerBound...].prefix(while: { $0 != "&" })
            XCTAssertTrue(
                removal.contains(".events"),
                "\(label): the events file must be unlinked, not just truncated by tee"
            )
            // Ordering is the whole point: the unlink has to precede the
            // pipeline that opens the file.
            let events = try? XCTUnwrap(cmd.range(of: ".events"))
            XCTAssertNotNil(events)
            XCTAssertLessThan(
                rm.lowerBound, cmd.range(of: "mkfifo")!.lowerBound,
                "\(label): the removal must come before the pane starts writing"
            )
        }
    }

    /// Taking the channel took the keyboard with it.
    ///
    /// On the typing path the pane *was* the agent's stdin, so a person could
    /// always break in mid-session — half of what makes a running agent
    /// watchable. On the pipe the agent reads a FIFO and nothing reads the
    /// terminal, so that goes unless something gives it back. The renderer is
    /// the last stage of the pipeline and `/dev/tty` is reachable from there
    /// regardless of redirection, so it reads the keys and writes them into the
    /// same FIFO — measured live: a typed question answered from the context of
    /// a turn the leader had sent.
    func testTheRendererIsGivenThePipeSoAPersonCanBreakIn() {
        let cmd = AgentPipeTransport.launchCommand(
            claudePath: "/usr/local/bin/claude",
            fifoPath: "/tmp/pipes/executor@team.stdin",
            model: "sonnet",
            instructions: "",
            extraArgs: [],
            rendererPath: "/repo/scripts/spike/tm-render-claude.py"
        )
        XCTAssertTrue(cmd.contains("tm-render-claude.py'\'' --fifo")
                      || cmd.contains("tm-render-claude.py") && cmd.contains("--fifo"),
                      "without the pipe the renderer has nowhere to put what is typed")
    }

    // MARK: - Which agents are on a pipe

    /// The regression this replaces.
    ///
    /// Delivery used to ask whether the FIFO existed. A team's first
    /// instruction goes out while the panes are still starting, so for the
    /// first second the answer is no — and the code read that as "not on a
    /// pipe" and typed instead. Typing at a `--print` process reaches nobody:
    /// it reads its stdin and never the terminal. The text vanished and the
    /// send reported success. Measured: `explorer` never received its init
    /// prompt while `executor`, launched four seconds later, did.
    func testAnAgentIsOnAPipeFromLaunch_notFromWhetherItsFifoExistsYet() {
        let id = "explorer@pipe-test"
        AgentPipeTransport.forgetDriven(agentId: id)
        XCTAssertFalse(AgentPipeTransport.isDriven(agentId: id))

        AgentPipeTransport.markDriven(agentId: id)
        XCTAssertTrue(AgentPipeTransport.isDriven(agentId: id),
                      "the pane is on the pipe before it has made the pipe")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: AgentPipeTransport.fifoPath(agentId: id)),
            "and that is exactly the window the old check got wrong")

        AgentPipeTransport.discard(agentId: id)
        XCTAssertFalse(AgentPipeTransport.isDriven(agentId: id),
                       "a torn-down agent is not still on a pipe")
    }

    // MARK: - Which shapes the bridge covers

    /// Three shapes, one vocabulary.
    ///
    /// Claude writes NDJSON to stdin, so a FIFO is the whole delivery. Codex
    /// and kiro are request/response — an id comes back that every later turn
    /// must carry — so delivering means reading the replies, which a one-way
    /// pipe cannot do. Cursor and agy have no stdin channel at all: a turn is a
    /// process, resumed by an id handed back in the answer (cursor) or
    /// announced in a log file (agy). Everything but claude goes behind the
    /// bridge, so upstream only ever sees claude's events.
    func testEveryCliBehindTheBridgeIsStillSupported() {
        for cli in ["codex", "kiro", "cursor", "agy"] {
            XCTAssertTrue(AgentPipeTransport.needsBridge(cli: cli), cli)
            XCTAssertTrue(AgentPipeTransport.supports(cli: cli), cli)
        }
        XCTAssertTrue(AgentPipeTransport.supports(cli: "claude"))
        XCTAssertFalse(AgentPipeTransport.needsBridge(cli: "claude"),
                       "a FIFO is claude's whole delivery")
    }

    func testNativeAgentPanesAreEnabledByDefaultAndRespectStoredChoices() {
        let suiteName = "AgentPipeTransportDefaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(AgentPipeTransport.transportEnabled(defaults: defaults))
        XCTAssertTrue(AgentPipeTransport.nativePanelEnabled(defaults: defaults))

        defaults.set(false, forKey: AgentPipeTransport.enabledKey)
        defaults.set(false, forKey: AgentPipeTransport.nativePanelKey)
        XCTAssertFalse(AgentPipeTransport.transportEnabled(defaults: defaults))
        XCTAssertFalse(AgentPipeTransport.nativePanelEnabled(defaults: defaults))
    }

    /// A turn-per-process CLI has no interactive UI to host and no stdin to
    /// type into, so the pane path cannot run one at all.
    func testTurnPerProcessClisExistOnlyOnThePipe() {
        XCTAssertTrue(AgentPipeTransport.isPipeOnly(cli: "cursor"))
        XCTAssertTrue(AgentPipeTransport.isPipeOnly(cli: "agy"))
        for cli in ["claude", "codex", "kiro", "gemini"] {
            XCTAssertFalse(AgentPipeTransport.isPipeOnly(cli: cli),
                           "\(cli) has a pane path and must keep it")
        }
    }

    func testAgentsAreTrackedApart() {
        AgentPipeTransport.markDriven(agentId: "a@t")
        AgentPipeTransport.forgetDriven(agentId: "b@t")
        XCTAssertTrue(AgentPipeTransport.isDriven(agentId: "a@t"))
        XCTAssertFalse(AgentPipeTransport.isDriven(agentId: "b@t"))
        AgentPipeTransport.forgetDriven(agentId: "a@t")
    }

    func testTaskResultsKeepDuplicateAgentInstancesSeparateAndRejectMismatch() throws {
        let team = "result-instance-test-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        let first = TeamDataStore.AgentRegistration(name: "executor", instanceId: "instance-a")
        let second = TeamDataStore.AgentRegistration(name: "executor", instanceId: "instance-b")
        store.registerTeam(team, agents: [first, second])
        defer {
            store.clearResults(teamName: team)
            store.unregisterTeam(team)
        }

        let taskA = try XCTUnwrap(store.createTask(teamName: team, title: "A", assignee: "executor"))
        // Re-register with the second duplicate first, mirroring panel-targeted
        // assignment selection for the next task.
        store.registerTeam(team, agents: [second, first])
        let taskB = try XCTUnwrap(store.createTask(teamName: team, title: "B", assignee: "executor"))
        XCTAssertEqual(taskA.assigneeInstanceId, "instance-a")
        XCTAssertEqual(taskB.assigneeInstanceId, "instance-b")

        XCTAssertTrue(store.writeResult(teamName: team, agentName: "executor",
                                        agentInstanceId: "instance-a", taskId: taskA.id,
                                        content: "A done"))
        XCTAssertTrue(store.writeResult(teamName: team, agentName: "executor",
                                        agentInstanceId: "instance-b", taskId: taskB.id,
                                        content: "B done"))
        XCTAssertFalse(store.writeResult(teamName: team, agentName: "executor",
                                         agentInstanceId: "instance-a", taskId: taskB.id,
                                         content: "wrong pane"))

        let results = store.collectResults(teamName: team)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(Set(results.compactMap { $0["task_id"] as? String }), Set([taskA.id, taskB.id]))
    }

    func testExactInstanceClaimSkipsBusySiblingAndCompensatesOnlyItsOwnDelivery() throws {
        let team = "claim-instance-test-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        let first = TeamDataStore.AgentRegistration(name: "executor", instanceId: "instance-a")
        let second = TeamDataStore.AgentRegistration(name: "executor", instanceId: "instance-b")
        store.registerTeam(team, agents: [first, second])
        defer { store.unregisterTeam(team) }

        let task = try XCTUnwrap(store.createTask(teamName: team, title: "pooled"))
        store.setAgentBusy(teamName: team, agentName: "executor", agentInstanceId: "instance-b", busy: true)
        XCTAssertNil(
            store.claimTask(teamName: team, agentName: "executor", agentInstanceId: "instance-b"),
            "a busy duplicate must not be selected for auto-claim"
        )

        let claimed = try XCTUnwrap(
            store.claimTask(teamName: team, agentName: "executor", agentInstanceId: "instance-a")
        )
        XCTAssertEqual(claimed.id, task.id)
        XCTAssertEqual(claimed.assigneeInstanceId, "instance-a")

        // A stale completion for the sibling cannot release this exact claim.
        XCTAssertNil(store.releaseClaim(
            teamName: team, taskId: task.id, assigneeInstanceId: "instance-b"
        ))
        let released = try XCTUnwrap(store.releaseClaim(
            teamName: team, taskId: task.id, assigneeInstanceId: "instance-a"
        ))
        XCTAssertNil(released.assignee)
        XCTAssertNil(released.assigneeInstanceId)
        XCTAssertEqual(released.status, "queued")
    }

    /// Integration-sized board scenario for one local and one peer checkout:
    /// readiness is driven by task IDs, ownership by instance IDs, and a hard
    /// timebox blocks unfinished work rather than manufacturing success.
    func testCheckoutDependencyWaveAndTimeboxKeepCorrelationVisible() throws {
        let team = "wave-matrix-test-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        let local = TeamDataStore.AgentRegistration(name: "executor", instanceId: "local-instance")
        let peer = TeamDataStore.AgentRegistration(name: "executor", instanceId: "peer-instance")
        store.registerTeam(team, agents: [local, peer])
        defer { store.unregisterTeam(team) }

        let localTask = try XCTUnwrap(store.createTask(
            teamName: team, title: "local write", assignee: "executor", assigneeInstanceId: local.instanceId
        ))
        let peerTask = try XCTUnwrap(store.createTask(
            teamName: team, title: "peer dependent write", dependsOn: [localTask.id]
        ))
        _ = store.updateTask(teamName: team, taskId: localTask.id, worktreePath: "/local/project")
        _ = store.updateTask(teamName: team, taskId: peerTask.id, worktreePath: "/peer/project")

        XCTAssertNil(store.claimTask(teamName: team, agentName: "executor", agentInstanceId: peer.instanceId),
                     "DAG gate must hold the peer wave until its exact parent completes")
        _ = store.updateTask(teamName: team, taskId: localTask.id, status: "completed")
        let claimed = try XCTUnwrap(store.claimTask(
            teamName: team, agentName: "executor", agentInstanceId: peer.instanceId
        ))
        XCTAssertEqual(claimed.id, peerTask.id)
        XCTAssertEqual(claimed.assigneeInstanceId, peer.instanceId)

        let localRow = try XCTUnwrap(store.getTask(teamName: team, taskId: localTask.id))
        let peerRow = try XCTUnwrap(store.getTask(teamName: team, taskId: peerTask.id))
        let localTelemetry = try XCTUnwrap(store.taskDictionary(localRow)["parallel_telemetry"] as? [String: Any])
        let peerTelemetry = try XCTUnwrap(store.taskDictionary(peerRow)["parallel_telemetry"] as? [String: Any])
        XCTAssertEqual(localTelemetry["task_id"] as? String, localTask.id)
        XCTAssertEqual(localTelemetry["agent_instance_id"] as? String, local.instanceId)
        XCTAssertEqual(localTelemetry["checkout"] as? String, "/local/project")
        XCTAssertEqual(peerTelemetry["task_id"] as? String, peerTask.id)
        XCTAssertEqual(peerTelemetry["agent_instance_id"] as? String, peer.instanceId)
        XCTAssertEqual(peerTelemetry["checkout"] as? String, "/peer/project")

        let timedOut = store.convergeTimebox(teamName: team, taskIds: [localTask.id, peerTask.id])
        XCTAssertEqual(timedOut.map(\.id), [peerTask.id])
        let convergedPeer = try XCTUnwrap(store.getTask(teamName: team, taskId: peerTask.id))
        XCTAssertEqual(convergedPeer.status, "blocked")
        XCTAssertNotEqual(convergedPeer.status, "completed")
        XCTAssertEqual(convergedPeer.assigneeInstanceId, peer.instanceId,
                       "timebox must retain task_id + agent_instance_id correlation")
        XCTAssertTrue(convergedPeer.blockedReason?.contains("Timebox hard deadline") == true)
    }

    func testStatusAndResultRowsPreserveDuplicateInstanceTaskAttribution() throws {
        let team = "status-instance-test-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        store.registerTeam(team, agents: [
            .init(name: "executor", instanceId: "instance-a"),
            .init(name: "executor", instanceId: "instance-b"),
        ])
        defer { store.unregisterTeam(team) }

        let first = try XCTUnwrap(store.createTask(
            teamName: team, title: "A", assignee: "executor", assigneeInstanceId: "instance-a"
        ))
        let second = try XCTUnwrap(store.createTask(
            teamName: team, title: "B", assignee: "executor", assigneeInstanceId: "instance-b"
        ))
        XCTAssertEqual(
            store.agentDataEnrichment(teamName: team, agentName: "executor", agentInstanceId: "instance-a")["active_task_id"] as? String,
            first.id
        )
        XCTAssertEqual(
            store.agentDataEnrichment(teamName: team, agentName: "executor", agentInstanceId: "instance-b")["active_task_id"] as? String,
            second.id
        )

        let rows = store.resultStatus(teamName: team)["agents"] as? [[String: Any]]
        XCTAssertEqual(Set(rows?.compactMap { $0["agent_instance_id"] as? String } ?? []), Set(["instance-a", "instance-b"]))
        XCTAssertEqual(Set(rows?.compactMap { $0["task_id"] as? String } ?? []), Set([first.id, second.id]))
    }

    func testTaskTelemetryIsAdditiveAndContainsNoPromptOrResultBody() throws {
        let team = "telemetry-test-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        store.registerTeam(team, agents: [.init(name: "executor", instanceId: "instance-a")])
        defer { store.unregisterTeam(team) }

        let task = try XCTUnwrap(store.createTask(
            teamName: team, title: "secret title", details: "secret prompt",
            assignee: "executor", assigneeInstanceId: "instance-a"
        ))
        let row = store.taskDictionary(task)
        let telemetry = try XCTUnwrap(row["parallel_telemetry"] as? [String: Any])
        XCTAssertEqual(telemetry["task_id"] as? String, task.id)
        XCTAssertEqual(telemetry["agent_instance_id"] as? String, "instance-a")
        XCTAssertNotNil(telemetry["wave_id"])
        XCTAssertNotNil(telemetry["host"])
        XCTAssertFalse(telemetry.values.contains { "\($0)".contains("secret") })
    }

    /// The bug this pins: the plain pipe/bridge completion path (claude
    /// without a native panel, or codex/kiro/cursor/agy behind the bridge)
    /// read a turn's end off `.events` and called `AutoReplyEmit.emit`
    /// without an `agentInstanceId` at all — unlike the native-panel and
    /// remote-agent paths, which always pass theirs. For a duplicate-role
    /// task carrying a real `assigneeInstanceId`, that `nil` can never equal
    /// the expected instance, so the completion is silently dropped: the
    /// task sits open forever even though the agent finished and said so.
    func testPipeCompletionWithoutInstanceIdIsRejectedAgainstADuplicateTask() throws {
        let team = "mixed-transport-test-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        store.registerTeam(team, agents: [
            .init(name: "executor", instanceId: "instance-a"),
            .init(name: "executor", instanceId: "instance-b"),
        ])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }

        let task = try XCTUnwrap(store.createTask(
            teamName: team, title: "pooled", assignee: "executor", assigneeInstanceId: "instance-a"
        ))

        // What the buggy pipe path did: no agentInstanceId at all.
        let droppedByMissingInstance = AutoReplyEmit.emit(
            teamName: team, agentName: "executor",
            event: AutoReplyEvent(status: "DONE", files: "none", verify: "n/a",
                                   next: "NONE", fullReport: "n/a", body: "", raw: ""),
            preferredTaskId: task.id, agentInstanceId: nil, store: store
        )
        XCTAssertFalse(droppedByMissingInstance,
                       "a completion with no instance must not close a task that names one")
        XCTAssertEqual(store.collectResults(teamName: team).count, 0,
                       "the missing-instance turn must not have filed a result either")

        // The fixed path: the watch now carries the instance it was opened for.
        let closedByMatchingInstance = AutoReplyEmit.emit(
            teamName: team, agentName: "executor",
            event: AutoReplyEvent(status: "DONE", files: "none", verify: "n/a",
                                   next: "NONE", fullReport: "n/a", body: "", raw: ""),
            preferredTaskId: task.id, agentInstanceId: "instance-a", store: store
        )
        XCTAssertTrue(closedByMatchingInstance)
    }

    /// Backward compatibility for the common case: a team with no duplicate
    /// role names never populates `assigneeInstanceId`, and the pipe
    /// completion path must keep closing those tasks exactly as it did
    /// before instance tracking existed — a `nil` reported against a `nil`
    /// expectation is still a match, not a mismatch.
    func testPipeCompletionStillClosesUniqueNameTasksWithNoInstanceTracking() throws {
        let team = "unique-name-test-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        store.registerTeam(team, agents: [.init(name: "executor", instanceId: nil)])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }

        let task = try XCTUnwrap(store.createTask(teamName: team, title: "solo", assignee: "executor"))
        XCTAssertNil(task.assigneeInstanceId, "a non-duplicate assignment tracks no instance")

        let closed = AutoReplyEmit.emit(
            teamName: team, agentName: "executor",
            event: AutoReplyEvent(status: "DONE", files: "none", verify: "n/a",
                                   next: "NONE", fullReport: "n/a", body: "", raw: ""),
            preferredTaskId: task.id, agentInstanceId: nil, store: store
        )
        XCTAssertTrue(closed, "no duplicates in play means nil vs nil is a legitimate match")
    }

    /// The unsafe half of the same legacy allowance: two siblings sharing a
    /// name with neither tracking an instance id are exactly as
    /// indistinguishable from each other as they would be with tracking
    /// turned off entirely. Letting a `nil` report clear a `nil` expectation
    /// here would let either duplicate close the other's task, so the
    /// shared attribution gate must refuse it rather than guess.
    func testNilIdentityIsRejectedWhenTheNameHasDuplicates() throws {
        let team = "duplicate-nil-test-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        store.registerTeam(team, agents: [
            .init(name: "executor", instanceId: nil),
            .init(name: "executor", instanceId: nil),
        ])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }

        let task = try XCTUnwrap(store.createTask(teamName: team, title: "ambiguous", assignee: "executor"))
        XCTAssertNil(task.assigneeInstanceId, "auto-resolution finds no single instance to pin among duplicates")

        let closed = AutoReplyEmit.emit(
            teamName: team, agentName: "executor",
            event: AutoReplyEvent(status: "DONE", files: "none", verify: "n/a",
                                   next: "NONE", fullReport: "n/a", body: "", raw: ""),
            preferredTaskId: task.id, agentInstanceId: nil, store: store
        )
        XCTAssertFalse(closed, "nil cannot be trusted to mean 'the same one' when two siblings share it")
        XCTAssertEqual(store.collectResults(teamName: team).count, 0)
    }

    func testDuplicateRolePoolPrefersIdleThenAdvancesDeterministically() {
        // Instance 0 is busy, so cursor 0 must skip it and select instance 1.
        let first = try! XCTUnwrap(TeamOrchestrator.nextEligiblePoolIndex(
            candidateCount: 3, cursor: 0, isEligible: { $0 != 0 }
        ))
        XCTAssertEqual(first.index, 1)
        XCTAssertEqual(first.nextCursor, 2)

        // After assigning instance 1, it becomes ineligible in the same
        // serial scheduling turn. The next request cannot duplicate it.
        let second = try! XCTUnwrap(TeamOrchestrator.nextEligiblePoolIndex(
            candidateCount: 3, cursor: first.nextCursor, isEligible: { $0 == 2 }
        ))
        XCTAssertEqual(second.index, 2)
        XCTAssertEqual(second.nextCursor, 0)

        // A wrap returns to the original idle instance in stable roster order.
        let third = try! XCTUnwrap(TeamOrchestrator.nextEligiblePoolIndex(
            candidateCount: 3, cursor: second.nextCursor, isEligible: { $0 == 1 }
        ))
        XCTAssertEqual(third.index, 1)
    }
}

/// Replies the poller reads off a pane.
///
/// Every delegated task is pinned to the assignee's instance, and the poller
/// filed what it read with no instance at all, so the reply was refused as
/// possibly a sibling's. A worker that printed its header instead of running
/// `tm-agent reply` — the only way a relay (remote) worker can answer — left
/// its task open for good.
@MainActor
final class ScrollbackReplyIdentityTests: XCTestCase {

    private let header = AutoReplyEvent(status: "DONE", files: "none", verify: "n/a",
                                        next: "NONE", fullReport: "n/a", body: "", raw: "")

    private func member(name: String, panelId: UUID, instance: String) -> TeamOrchestrator.AgentMember {
        var member = TeamOrchestrator.AgentMember(
            id: "\(name)@scrollback-test",
            name: name,
            teamName: "scrollback-test",
            cli: "claude",
            launchCommand: "claude",
            model: "sonnet",
            agentType: "executor",
            color: "green",
            instructions: "",
            workspaceId: UUID(),
            panelId: panelId,
            parentSessionId: nil,
            claudeSessionId: nil,
            claudeSessionIdCapturedAt: nil,
            createdAt: Date(),
            worktreeName: nil,
            worktreePath: nil,
            worktreeBranch: nil,
            remoteSurfaceID: nil,
            remoteSurfaceSpawned: false,
            hostKey: nil,
            originalSpawnCommand: nil,
            originalAgentWorkDir: nil,
            autoRecycleEvery: nil,
            completedTaskCount: 0
        )
        member.agentInstanceId = instance
        return member
    }

    func testThePaneOwnerIsFoundByPaneNotByRoleName() {
        let first = UUID(), second = UUID()
        let agents = [
            member(name: "executor", panelId: first, instance: "instance-a"),
            member(name: "executor", panelId: second, instance: "instance-b"),
        ]
        XCTAssertEqual(AutoReplyPoller.paneOwner(panelId: second, in: agents)?.agentInstanceId, "instance-b")
        XCTAssertNil(AutoReplyPoller.paneOwner(panelId: UUID(), in: agents))
    }

    func testAHeaderOnTheAssigneesPaneClosesItsTaskAndOnASiblingsPaneDoesNot() throws {
        let team = "scrollback-reply-test-\(UUID().uuidString)"
        let store = TeamDataStore.shared
        store.registerTeam(team, agents: [
            .init(name: "executor", instanceId: "instance-a"),
            .init(name: "executor", instanceId: "instance-b"),
        ])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(
            teamName: team, title: "delegated", assignee: "executor", assigneeInstanceId: "instance-a"
        ))
        let assigneePane = UUID(), siblingPane = UUID()
        let agents = [
            member(name: "executor", panelId: assigneePane, instance: "instance-a"),
            member(name: "executor", panelId: siblingPane, instance: "instance-b"),
        ]

        let sibling = try XCTUnwrap(AutoReplyPoller.paneOwner(panelId: siblingPane, in: agents))
        XCTAssertFalse(AutoReplyEmit.emit(
            teamName: team, agentName: sibling.name, event: header,
            agentInstanceId: sibling.agentInstanceId, store: store
        ), "a header on the sibling's pane must not close another instance's task")

        let owner = try XCTUnwrap(AutoReplyPoller.paneOwner(panelId: assigneePane, in: agents))
        XCTAssertTrue(AutoReplyEmit.emit(
            teamName: team, agentName: owner.name, event: header,
            agentInstanceId: owner.agentInstanceId, store: store
        ))
        let closed = store.listTasks(
            teamName: team, status: nil, assignee: "executor", needsAttention: false,
            priority: nil, staleOnly: false, dependsOn: nil
        ).first { $0.id == task.id }
        XCTAssertEqual(closed?.status, "completed")
    }
}

/// A worker that stops with uncommitted edits and reports NEEDS_REVIEW must
/// not read like ordinary review-ready work (#818).
final class TaskUncommittedCheckTests: XCTestCase {

    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("uncommitted-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func git(_ args: [String], in dir: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", dir.path] + args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "git \(args.joined(separator: " "))")
    }

    /// A repository with one commit, so a later file is the only change.
    private func repository(named name: String) throws -> URL {
        let repo = scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q"], in: repo)
        try "base\n".write(to: repo.appendingPathComponent("base.txt"), atomically: true, encoding: .utf8)
        try git(["add", "base.txt"], in: repo)
        try git(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base"], in: repo)
        return repo
    }

    // MARK: - Reading git status

    func testPorcelainPathsSkipTheSourceOfARename() {
        let raw = "?? new.swift\0 M edited.swift\0R  moved.swift\0old.swift\0A  added.swift\0"
        XCTAssertEqual(
            TaskUncommittedChecker.parsePorcelainZ(Data(raw.utf8)),
            ["new.swift", "edited.swift", "moved.swift", "added.swift"])
        XCTAssertEqual(TaskUncommittedChecker.parsePorcelainZ(Data()), [])
    }

    func testAnUntrackedAndAModifiedFileAreBothCounted() async throws {
        let repo = try repository(named: "dirty")
        try "edited\n".write(to: repo.appendingPathComponent("base.txt"), atomically: true, encoding: .utf8)
        try "new\n".write(to: repo.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)

        let outcome = await TaskUncommittedChecker.run(checkout: repo.path)

        XCTAssertEqual(outcome.state, .checked)
        XCTAssertEqual(outcome.count, 2)
        XCTAssertEqual(Set(outcome.paths ?? []), ["base.txt", "new.txt"])
    }

    func testACleanCheckoutIsCheckedWithNoChanges() async throws {
        let repo = try repository(named: "clean")
        let outcome = await TaskUncommittedChecker.run(checkout: repo.path)
        XCTAssertEqual(outcome, .init(state: .checked, count: 0, paths: []))
    }

    func testCheckoutsThatCannotBeCheckedAreSkippedWithAReasonNotReportedClean() async throws {
        let repo = try repository(named: "outer")
        let inside = repo.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let plain = scratch.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

        let cases: [(String?, String)] = [
            (nil, "no_task_worktree"),
            ("", "no_task_worktree"),
            (scratch.appendingPathComponent("gone").path, "checkout_missing"),
            (plain.path, "not_git_worktree"),
            (inside.path, "not_worktree_root"),
        ]
        for (checkout, reason) in cases {
            let outcome = await TaskUncommittedChecker.run(checkout: checkout)
            XCTAssertEqual(outcome, .init(state: .skipped, reason: reason), checkout ?? "nil")
        }
    }

    // MARK: - Recording it on the task

    private func team(_ label: String) -> String {
        let team = "\(label)-\(UUID().uuidString)"
        TeamDataStore.shared.registerTeam(team, agents: [.init(name: "executor", instanceId: nil)])
        return team
    }

    private func settledCheck(
        _ team: String, _ taskId: String, timeout: TimeInterval = 10
    ) -> TaskUncommittedCheck? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let check = TeamDataStore.shared.getTask(teamName: team, taskId: taskId)?.uncommittedCheck,
               check.state != .pending {
                return check
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return TeamDataStore.shared.getTask(teamName: team, taskId: taskId)?.uncommittedCheck
    }

    /// The incident's path: a native worker settled from its turn text, not
    /// through `tm-agent reply`.
    @MainActor
    func testANativeNeedsReviewTurnRecordsTheEditsItLeftBehind() throws {
        let store = TeamDataStore.shared
        let team = team("uncommitted-native")
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let repo = try repository(named: "worker")
        try "half done\n".write(to: repo.appendingPathComponent("menu.swift"), atomically: true, encoding: .utf8)
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "history menu", assignee: "executor"))
        _ = try XCTUnwrap(store.updateTask(
            teamName: team, taskId: task.id, status: "in_progress", worktreePath: repo.path))

        AutoReplyEmit.settleNativeTurn(
            teamName: team, agentName: "executor", agentInstanceId: nil,
            final: "STATUS: NEEDS_REVIEW\nFILES: menu.swift\nVERIFY: n/a\nNEXT: review\nFULL_REPORT: n/a\n\nExecution wrapper rejected the commit.",
            taskId: task.id, store: store)

        let reported = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(reported.status, "review_ready")
        XCTAssertNotNil(reported.uncommittedCheck)
        let check = try XCTUnwrap(settledCheck(team, task.id))
        XCTAssertEqual(check.state, .checked)
        XCTAssertEqual(check.count, 1)
        XCTAssertEqual(check.paths, ["menu.swift"])
        XCTAssertEqual(check.checkout, repo.path)
        let after = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(after.status, "review_ready")
        XCTAssertEqual(after.updatedAt, reported.updatedAt, "a check result is not a task update")

        let dict = store.taskDictionary(after)
        let field = try XCTUnwrap(dict["uncommitted_check"] as? [String: Any])
        XCTAssertEqual(field["state"] as? String, "checked")
        XCTAssertEqual(field["count"] as? Int, 1)
    }

    func testLeavingAReportedStatusDropsTheCheckAndALateResultIsIgnored() throws {
        let store = TeamDataStore.shared
        let team = team("uncommitted-reopen")
        defer { store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "work", assignee: "executor"))
        let blocked = try XCTUnwrap(store.updateTask(teamName: team, taskId: task.id, status: "blocked"))
        let firstToken = try XCTUnwrap(blocked.uncommittedCheck?.token)

        let reopened = try XCTUnwrap(store.updateTask(teamName: team, taskId: task.id, status: "in_progress"))
        XCTAssertNil(reopened.uncommittedCheck)
        XCTAssertFalse(store.recordUncommittedCheck(
            teamName: team, taskId: task.id, token: firstToken,
            outcome: .init(state: .checked, count: 3, paths: ["a"])))
        XCTAssertNil(store.getTask(teamName: team, taskId: task.id)?.uncommittedCheck)

        let again = try XCTUnwrap(store.updateTask(teamName: team, taskId: task.id, status: "completed"))
        XCTAssertNotEqual(again.uncommittedCheck?.token, firstToken)
        XCTAssertEqual(settledCheck(team, task.id)?.reason, "no_task_worktree")
    }

    /// A status changed by a route other than a report (here an unblock)
    /// must not keep showing the earlier report's check.
    func testAStatusChangedOutsideAReportDropsTheCheck() throws {
        let store = TeamDataStore.shared
        let team = team("uncommitted-unblock")
        defer { store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "work", assignee: "executor"))
        _ = try XCTUnwrap(store.updateTask(teamName: team, taskId: task.id, status: "in_progress"))
        let blocked = try XCTUnwrap(store.updateTask(teamName: team, taskId: task.id, status: "blocked"))
        let token = try XCTUnwrap(blocked.uncommittedCheck?.token)

        let unblocked = try XCTUnwrap(store.unblockTask(teamName: team, taskId: task.id))
        XCTAssertEqual(unblocked.status, "in_progress")
        XCTAssertNil(store.getTask(teamName: team, taskId: task.id)?.uncommittedCheck)
        XCTAssertTrue(store.taskDictionary(unblocked)["uncommitted_check"] is NSNull)
        XCTAssertFalse(store.recordUncommittedCheck(
            teamName: team, taskId: task.id, token: token,
            outcome: .init(state: .checked, count: 1, paths: ["a"])))
    }

    /// A worker that repeats the same report reuses the check in flight
    /// instead of starting another git process pair per retry.
    func testARepeatedReportReusesOnlyAMatchingCheckStillInFlight() {
        let start = Date()
        let check = TaskUncommittedCheck.pending(checkout: "/wt", forStatus: "completed", at: start)
        let soon = start.addingTimeInterval(1)
        XCTAssertTrue(check.answersRepeatedReport(ofStatus: "completed", checkout: "/wt", at: soon))
        XCTAssertFalse(check.answersRepeatedReport(ofStatus: "blocked", checkout: "/wt", at: soon))
        XCTAssertFalse(check.answersRepeatedReport(ofStatus: "completed", checkout: "/other", at: soon))
        XCTAssertFalse(check.answersRepeatedReport(
            ofStatus: "completed", checkout: "/wt",
            at: start.addingTimeInterval(TaskUncommittedCheck.staleAfter + 1)))
        var finished = check
        finished.state = .checked
        XCTAssertFalse(finished.answersRepeatedReport(ofStatus: "completed", checkout: "/wt", at: soon))
    }

    func testTheCheckWritesItsTimesAsISO8601() {
        var check = TaskUncommittedCheck.pending(
            checkout: "/x", forStatus: "completed", at: Date(timeIntervalSince1970: 1_798_167_502))
        XCTAssertEqual(check.dictionary()["requested_at"] as? String, "2026-12-25T02:58:22Z")
        XCTAssertTrue(check.dictionary()["checked_at"] is NSNull)
        check.checkedAt = Date(timeIntervalSince1970: 1_798_167_503)
        XCTAssertEqual(check.dictionary()["checked_at"] as? String, "2026-12-25T02:58:23Z")
    }

    func testAPendingCheckThatNeverFinishesReadsAsUnknown() {
        let start = Date()
        let check = TaskUncommittedCheck.pending(checkout: "/x", forStatus: "blocked", at: start)
        XCTAssertEqual(check.dictionary(now: start)["state"] as? String, "pending")
        let late = check.dictionary(now: start.addingTimeInterval(TaskUncommittedCheck.staleAfter + 1))
        XCTAssertEqual(late["state"] as? String, "unknown")
        XCTAssertEqual(late["reason"] as? String, "check_did_not_finish")
    }

    func testABoardWrittenBeforeTheFieldStillDecodes() throws {
        let store = TeamDataStore.shared
        let team = team("uncommitted-decode")
        defer { store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "old", assignee: "executor"))
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(task)) as? [String: Any])
        object.removeValue(forKey: "uncommittedCheck")
        let decoded = try JSONDecoder().decode(
            TeamOrchestrator.TeamTask.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.uncommittedCheck)
        XCTAssertEqual(decoded.id, task.id)
    }
}

final class TaskAttemptFenceTests: XCTestCase {
    private func event(_ attempt: Int?) -> AutoReplyEvent {
        AutoReplyEvent(status: "DONE", files: "none", verify: "n/a", next: "NONE",
                       fullReport: "n/a", body: "turn \(attempt.map(String.init) ?? "-")",
                       raw: "STATUS: DONE", attempt: attempt)
    }

    func testEveryReassignmentStartsANewAttemptEvenToTheSameAgent() throws {
        let store = TeamDataStore.shared
        let team = "attempt-count-\(UUID().uuidString)"
        store.registerTeam(team, agents: [.init(name: "alpha", instanceId: nil), .init(name: "beta", instanceId: nil)])
        defer { store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "t", assignee: "alpha"))
        XCTAssertEqual(task.currentAttempt, 1)
        XCTAssertEqual(store.reassignTask(teamName: team, taskId: task.id, assignee: "beta")?.currentAttempt, 2)
        XCTAssertEqual(store.reassignTask(teamName: team, taskId: task.id, assignee: "alpha")?.currentAttempt, 3)
        XCTAssertEqual(store.reassignTask(teamName: team, taskId: task.id, assignee: "alpha")?.currentAttempt, 4)
        XCTAssertEqual(store.taskDictionary(try XCTUnwrap(store.getTask(teamName: team, taskId: task.id)))["attempt"] as? Int, 4)

        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(task)) as? [String: Any])
        object.removeValue(forKey: "attempt")
        let decoded = try JSONDecoder().decode(
            TeamOrchestrator.TeamTask.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded.currentAttempt, 1, "a board saved before the field is on its first attempt")
    }

    /// The bug this pins: after alpha → beta → alpha, the report of alpha's
    /// first turn closed the third attempt with the first attempt's result.
    func testAHeaderQuotingAnOlderAttemptClosesNothing() throws {
        let store = TeamDataStore.shared
        let team = "attempt-fence-\(UUID().uuidString)"
        store.registerTeam(team, agents: [.init(name: "alpha", instanceId: nil), .init(name: "beta", instanceId: nil)])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "t", assignee: "alpha"))
        _ = store.reassignTask(teamName: team, taskId: task.id, assignee: "beta")
        _ = store.reassignTask(teamName: team, taskId: task.id, assignee: "alpha")

        XCTAssertFalse(AutoReplyEmit.emit(teamName: team, agentName: "alpha", event: event(1),
                                          preferredTaskId: task.id, store: store))
        let afterStale = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(afterStale.status, "assigned")
        XCTAssertNil(afterStale.result)

        XCTAssertTrue(AutoReplyEmit.emit(teamName: team, agentName: "alpha", event: event(3),
                                         preferredTaskId: task.id, store: store))
        let closed = try XCTUnwrap(store.getTask(teamName: team, taskId: task.id))
        XCTAssertEqual(closed.status, "completed")
        XCTAssertTrue(closed.result?.contains("turn 3") == true)
    }

    func testAHeaderWithoutAnAttemptStillCloses() throws {
        let store = TeamDataStore.shared
        let team = "attempt-absent-\(UUID().uuidString)"
        store.registerTeam(team, agents: [.init(name: "alpha", instanceId: nil)])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "t", assignee: "alpha"))
        _ = store.reassignTask(teamName: team, taskId: task.id, assignee: "alpha")

        XCTAssertTrue(AutoReplyEmit.emit(teamName: team, agentName: "alpha", event: event(nil),
                                         preferredTaskId: task.id, store: store))
        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "completed")
    }

    func testAPipeTurnHeaderCarriesItsAttempt() {
        XCTAssertEqual(AgentPipeCompletion.headerEvent(
            from: "STATUS: DONE\nATTEMPT: 2\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a").attempt, 2)
        XCTAssertEqual(AgentPipeCompletion.headerEvent(
            from: "STATUS: DONE|ATTEMPT: 4|FILES: none|VERIFY: n/a|NEXT: NONE|FULL_REPORT: n/a").attempt, 4)
        XCTAssertNil(AgentPipeCompletion.headerEvent(from: "STATUS: DONE\nFILES: none").attempt)
    }

    func testACapsuleNamesItsAttempt() {
        XCTAssertEqual(AgentPipeCompletion.taskAttempt(in: "TASK_ID: t\nTASK_ATTEMPT: 3\n[GOAL]"), 3)
        XCTAssertNil(AgentPipeCompletion.taskAttempt(in: "TASK_ID: t\n[GOAL]"))
    }

    /// The session recorded which delivery started the turn, so a header that
    /// copied the newer number cannot pass an older turn off as current.
    func testANativeTurnIsSettledAgainstTheAttemptItWasDispatchedUnder() throws {
        let store = TeamDataStore.shared
        let team = "attempt-native-\(UUID().uuidString)"
        store.registerTeam(team, agents: [.init(name: "alpha", instanceId: nil), .init(name: "beta", instanceId: nil)])
        defer { store.clearResults(teamName: team); store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "t", assignee: "alpha"))
        _ = store.reassignTask(teamName: team, taskId: task.id, assignee: "beta")
        _ = store.reassignTask(teamName: team, taskId: task.id, assignee: "alpha")
        let header = "STATUS: DONE\nATTEMPT: 3\nFILES: none\nVERIFY: n/a\nNEXT: NONE\nFULL_REPORT: n/a\n\nfirst turn"

        AutoReplyEmit.settleNativeTurn(teamName: team, agentName: "alpha", agentInstanceId: nil,
                                       final: header, taskId: task.id, dispatchedAttempt: 1, store: store)
        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "assigned")

        AutoReplyEmit.settleNativeTurn(teamName: team, agentName: "alpha", agentInstanceId: nil,
                                       final: header, taskId: task.id, dispatchedAttempt: 3, store: store)
        XCTAssertEqual(store.getTask(teamName: team, taskId: task.id)?.status, "completed")
    }

    func testUpdateRefusesAnOlderExpectedAttempt() throws {
        let store = TeamDataStore.shared
        let team = "attempt-update-\(UUID().uuidString)"
        store.registerTeam(team, agents: [.init(name: "alpha", instanceId: nil)])
        defer { store.unregisterTeam(team) }
        let task = try XCTUnwrap(store.createTask(teamName: team, title: "t", assignee: "alpha"))
        _ = store.reassignTask(teamName: team, taskId: task.id, assignee: "alpha")
        XCTAssertNil(store.updateTask(teamName: team, taskId: task.id, status: "completed", expectedAttempt: 1))
        XCTAssertEqual(store.updateTask(teamName: team, taskId: task.id, status: "completed", expectedAttempt: 2)?.status,
                       "completed")
    }
}
