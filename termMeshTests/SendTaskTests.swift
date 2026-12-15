import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class SendTaskTests: XCTestCase {
    private func template(
        task: String = "Fix the badge",
        branch: String = "", owned: String = "", forbidden: String = "",
        verify: String = "", report: String = "", noMerge: Bool = false
    ) -> SendTaskTemplate {
        SendTaskTemplate(
            task: task, branch: branch, ownedFiles: owned, forbiddenPaths: forbidden,
            verify: verify, reportFormat: report, noMerge: noMerge
        )
    }

    func testBodyAssemblesEverySectionInOrder() {
        let body = template(
            task: "  Fix the badge\nIt lags.  ", branch: "fix/badge",
            owned: "Sources/A.swift, Sources/B/", forbidden: "daemon/**",
            verify: "xcodebuild test", report: "LEADER-REPORT x=<DONE>", noMerge: true
        ).body()
        XCTAssertEqual(body, """
        Fix the badge
        It lags.

        Branch: fix/badge

        Owned files:
        - Sources/A.swift
        - Sources/B/

        Forbidden paths:
        - daemon/**

        Verify: xcodebuild test

        Report format: LEADER-REPORT x=<DONE>

        Do not merge.
        """)
    }

    func testBodyLeavesOutEmptySections() {
        XCTAssertEqual(template(task: "Only this", branch: "  ").body(), "Only this")
    }

    func testTitleIsTheFirstLineCappedAt80() {
        XCTAssertEqual(template(task: "\nFirst line\nsecond").title, "First line")
        XCTAssertEqual(template(task: String(repeating: "a", count: 100)).title.count, 80)
    }

    func testPathsSplitOnLinesAndCommasAndDropRepeats() {
        XCTAssertEqual(SendTaskTemplate.paths(from: "a.swift,\n b.swift ,,a.swift\n\n"), ["a.swift", "b.swift"])
    }

    func testOwnedPathsReadBackFromTheBody() {
        let sent = template(owned: "Sources/A.swift\nSources/B/", forbidden: "x", verify: "v")
        XCTAssertEqual(SendTaskTemplate.ownedPaths(inBody: sent.body()), ["Sources/A.swift", "Sources/B/"])
        XCTAssertEqual(SendTaskTemplate.ownedPaths(inBody: "no list here"), [])
    }

    func testAnEmptyTaskCannotBeSent() {
        XCTAssertNotNil(template(task: " \n ").validationError)
        XCTAssertNil(template().validationError)
    }

    func testOverlapCoversEqualPathsAndFolderPrefixes() {
        XCTAssertTrue(SendTaskOwnership.overlaps("Sources/A.swift", "./Sources/A.swift"))
        XCTAssertTrue(SendTaskOwnership.overlaps("Sources/", "Sources/A.swift"))
        XCTAssertTrue(SendTaskOwnership.overlaps("Sources/Team/X.swift", "Sources/**"))
        XCTAssertTrue(SendTaskOwnership.overlaps("Sources/*", "Sources"))
        XCTAssertFalse(SendTaskOwnership.overlaps("Sources/Team", "Sources/TeamOrchestrator.swift"))
        XCTAssertFalse(SendTaskOwnership.overlaps("Sources/A.swift", "Sources/B.swift"))
        XCTAssertFalse(SendTaskOwnership.overlaps("", "Sources"))
        XCTAssertFalse(SendTaskOwnership.overlaps("**", "Sources"))
    }

    func testConflictsNameTheTaskAndItsOverlappingPaths() {
        let claims = [
            SendTaskOwnership.Claim(taskId: "t1", title: "one", assignee: "local-1",
                                    paths: ["Sources/A.swift", "docs/x.md"]),
            SendTaskOwnership.Claim(taskId: "t2", title: "two", assignee: "local-2", paths: ["daemon/"]),
        ]
        XCTAssertEqual(
            SendTaskOwnership.conflicts(owned: ["Sources/"], claims: claims),
            [SendTaskOwnership.Conflict(taskId: "t1", title: "one", assignee: "local-1", paths: ["Sources/A.swift"])]
        )
        XCTAssertEqual(SendTaskOwnership.conflicts(owned: [], claims: claims), [])
        XCTAssertEqual(SendTaskOwnership.conflicts(owned: ["tests/"], claims: claims), [])
    }

    func testDraftPreselectsALoneMemberOnly() {
        let one = SendTaskRecipient(name: "local-1", panelId: UUID(), badge: .waiting)
        let two = SendTaskRecipient(name: "local-2", panelId: UUID(), badge: .working)
        XCTAssertEqual(SendTaskDraft(workspaceId: UUID(), teamName: "ws-1", recipients: [one]).selected, [one.panelId])
        var draft = SendTaskDraft(workspaceId: UUID(), teamName: "ws-1", recipients: [two, one])
        XCTAssertEqual(draft.recipients.map(\.name), ["local-1", "local-2"])
        XCTAssertEqual(draft.selected, [])
        XCTAssertNotNil(draft.validationError)
        draft.selected = [two.panelId]
        draft.template.task = "go"
        XCTAssertNil(draft.validationError)
        XCTAssertTrue(two.isBusy)
        XCTAssertFalse(one.isBusy)
    }

    func testDelegateParamsTargetThePaneAndCarryTheBody() {
        let recipient = SendTaskRecipient(name: "local-1", panelId: UUID(), badge: nil)
        let sent = template(owned: "Sources/A.swift")
        let single = SendTaskSender.delegateParams(
            teamName: "ws-1", recipient: recipient, template: sent, waveId: nil, requestId: "r1"
        )
        XCTAssertEqual(single["team"] as? String, "ws-1")
        XCTAssertEqual(single["agent"] as? String, "local-1")
        XCTAssertEqual(single["panel_id"] as? String, recipient.panelId.uuidString)
        XCTAssertEqual(single["text"] as? String, sent.body())
        XCTAssertEqual(single["description"] as? String, sent.body())
        XCTAssertEqual(single["task_title"] as? String, "Fix the badge")
        XCTAssertEqual(single["submit_return"] as? Bool, true)
        XCTAssertEqual(single["request_id"] as? String, "r1")
        XCTAssertNil(single["wave_id"])
        let grouped = SendTaskSender.delegateParams(
            teamName: "ws-1", recipient: recipient, template: sent, waveId: "send-1", requestId: "r2"
        )
        XCTAssertEqual(grouped["wave_id"] as? String, "send-1")
    }

    func testOutcomeReadsTheTaskIdOrTheError() {
        XCTAssertEqual(
            SendTaskSender.outcome(name: "a", response: #"{"id":1,"ok":true,"result":{"task":{"id":"t9"}}}"#),
            SendTaskSender.Outcome(name: "a", taskId: "t9", error: nil)
        )
        XCTAssertEqual(
            SendTaskSender.outcome(name: "a", response: #"{"id":1,"ok":false,"error":{"code":"x","message":"busy"}}"#),
            SendTaskSender.Outcome(name: "a", taskId: nil, error: "busy")
        )
    }

    func testAReplyWithoutATaskIdIsAFailure() {
        let outcome = SendTaskSender.outcome(name: "a", response: #"{"id":1,"ok":true,"result":{}}"#)
        XCTAssertNil(outcome.taskId)
        XCTAssertNotNil(outcome.error)
    }

    // MARK: - Dispatch state machine

    private final class IdSource {
        var count = 0
        func next() -> String { count += 1; return "id\(count)" }
    }

    /// Runs one try the way the sheet does, answering from `answers`, and
    /// returns the request ids it put on the wire.
    private func run(_ dispatch: inout SendTaskDispatch, answers: [UUID: SendTaskSender.Outcome]) -> [(UUID, String)] {
        var wire: [(UUID, String)] = []
        while let id = dispatch.next() {
            wire.append((id, dispatch.requestIds[id]!))
            dispatch.record(id, answers[id]!)
        }
        return wire
    }

    func testARetryAfterAPartialFailureSendsOnlyToTheFailedRecipientWithItsFirstRequestId() {
        let a = UUID(), b = UUID()
        let ids = IdSource()
        var dispatch = SendTaskDispatch()
        XCTAssertEqual(dispatch.start([a, b], newId: ids.next), [a, b])
        let wave = dispatch.waveId
        XCTAssertNotNil(wave)
        let first = run(&dispatch, answers: [
            a: .init(name: "a", taskId: "t1", error: nil),
            b: .init(name: "b", taskId: nil, error: "socket closed"),
        ])
        XCTAssertFalse(dispatch.isRunning)
        XCTAssertFalse(dispatch.isComplete)
        XCTAssertEqual(dispatch.sentIds, [a])
        XCTAssertEqual(dispatch.failures.map(\.id), [b])
        XCTAssertEqual(dispatch.failures.first?.reason, "socket closed")

        // Even if the sent recipient is still selected, it is not sent again.
        XCTAssertEqual(dispatch.start([a, b], newId: ids.next), [b])
        let retry = run(&dispatch, answers: [b: .init(name: "b", taskId: "t2", error: nil)])
        XCTAssertEqual(retry.map(\.0), [b])
        XCTAssertEqual(retry.first?.1, first.first { $0.0 == b }?.1, "a retry reuses the recipient's request id")
        XCTAssertEqual(dispatch.waveId, wave, "a retry stays in the same dispatch")
        XCTAssertTrue(dispatch.isComplete)

        let wire = first + retry
        XCTAssertEqual(wire.filter { $0.0 == a }.count, 1, "the recipient that got the task is never sent to again")
        XCTAssertEqual(Set(wire.filter { $0.0 == b }.map(\.1)).count, 1)
        XCTAssertEqual(dispatch.start([a, b], newId: ids.next), [], "nothing is left to send")
    }

    func testCancelStopsTheRecipientsNotYetSentTo() {
        let a = UUID(), b = UUID(), c = UUID()
        var dispatch = SendTaskDispatch()
        _ = dispatch.start([a, b, c], newId: IdSource().next)
        XCTAssertEqual(dispatch.next(), a)
        dispatch.cancel()
        XCTAssertNil(dispatch.next(), "no recipient is sent to after a cancel")
        // The request already on the wire still lands.
        dispatch.record(a, .init(name: "a", taskId: "t1", error: nil))
        XCTAssertEqual(dispatch.states[b], .cancelled)
        XCTAssertEqual(dispatch.states[c], .cancelled)
        XCTAssertEqual(dispatch.sentIds, [a])
        XCTAssertEqual(dispatch.closeStep(), .confirm(sentCount: 1, inFlightCount: 0))
    }

    func testCancellingWhileARequestIsOnTheWireAsksAndCountsItOnceItLands() {
        let a = UUID(), b = UUID()
        var dispatch = SendTaskDispatch()
        _ = dispatch.start([a, b], newId: IdSource().next)
        XCTAssertEqual(dispatch.next(), a)
        dispatch.cancel()
        XCTAssertEqual(dispatch.inFlightCount, 1)
        XCTAssertTrue(dispatch.isBusy)
        XCTAssertEqual(dispatch.closeStep(), .confirm(sentCount: 0, inFlightCount: 1),
                       "nothing is known sent yet, but the request may already have delivered the task")
        XCTAssertEqual(dispatch.submitStep(canSend: true, hasOverlap: false, overlapAcknowledged: false), .none,
                       "Send waits for the answer")
        XCTAssertEqual(dispatch.start([a, b], newId: IdSource().next), [], "no retry while a request is out")

        dispatch.record(a, .init(name: "a", taskId: "t1", error: nil))
        XCTAssertEqual(dispatch.inFlightCount, 0)
        XCTAssertFalse(dispatch.isBusy)
        XCTAssertEqual(dispatch.sentIds, [a])
        XCTAssertEqual(dispatch.closeStep(), .confirm(sentCount: 1, inFlightCount: 0))
        XCTAssertEqual(dispatch.start([a, b], newId: IdSource().next), [b], "afterwards only the unsent recipient is left")
    }

    func testTheCloseConfirmationFollowsAnswersThatLandWhileItIsUp() {
        let a = UUID(), b = UUID()
        var dispatch = SendTaskDispatch()
        _ = dispatch.start([a, b], newId: IdSource().next)
        XCTAssertEqual(dispatch.next(), a)
        dispatch.cancel()
        XCTAssertEqual(dispatch.closePrompt(asked: false), .hidden)
        XCTAssertEqual(dispatch.closePrompt(asked: true), .ask(sent: 0, inFlight: 1))
        dispatch.record(a, .init(name: "a", taskId: "t1", error: nil))
        XCTAssertEqual(dispatch.closePrompt(asked: true), .ask(sent: 1, inFlight: 0),
                       "the landed request now counts as sent, not as still sending")
    }

    func testTheCloseConfirmationTurnsIntoACloseWhenTheAnswerLeavesNothingToLose() {
        let a = UUID(), b = UUID()
        var failed = SendTaskDispatch()
        _ = failed.start([a, b], newId: IdSource().next)
        _ = failed.next()
        failed.cancel()
        failed.record(a, .init(name: "a", taskId: nil, error: "not_found"))
        XCTAssertEqual(failed.closePrompt(asked: true), .close, "nobody has the task")

        var only = SendTaskDispatch()
        _ = only.start([a], newId: IdSource().next)
        _ = only.next()
        only.cancel()
        XCTAssertEqual(only.closePrompt(asked: true), .ask(sent: 0, inFlight: 1))
        only.record(a, .init(name: "a", taskId: "t1", error: nil))
        XCTAssertEqual(only.closePrompt(asked: true), .close, "every recipient has the task")
    }

    func testWaitingOutTheOnlyRequestThatLandsCompletesTheSend() {
        let a = UUID()
        var dispatch = SendTaskDispatch()
        _ = dispatch.start([a], newId: IdSource().next)
        XCTAssertEqual(dispatch.next(), a)
        dispatch.cancel()
        XCTAssertEqual(dispatch.closeStep(), .confirm(sentCount: 0, inFlightCount: 1))
        dispatch.record(a, .init(name: "a", taskId: "t1", error: nil))
        XCTAssertTrue(dispatch.isComplete, "the sheet closes once the answer lands")
        XCTAssertEqual(dispatch.closeStep(), .close)
    }

    func testClosingAsksOnlyWhenSomeoneAlreadyHasTheTask() {
        let a = UUID()
        var dispatch = SendTaskDispatch()
        XCTAssertEqual(dispatch.closeStep(), .close)
        _ = dispatch.start([a], newId: IdSource().next)
        XCTAssertNil(dispatch.waveId, "one recipient is not a dispatch group")
        _ = run(&dispatch, answers: [a: .init(name: "a", taskId: nil, error: "busy")])
        XCTAssertEqual(dispatch.closeStep(), .close, "nothing was sent, so closing loses nothing")
    }

    func testAFailedSendKeepsTheSheetOpenWithTheReason() {
        let a = UUID(), b = UUID()
        var dispatch = SendTaskDispatch()
        _ = dispatch.start([a, b], newId: IdSource().next)
        _ = run(&dispatch, answers: [
            a: .init(name: "a", taskId: nil, error: "agent_busy"),
            b: .init(name: "b", taskId: nil, error: "not_found"),
        ])
        XCTAssertFalse(dispatch.isComplete, "the sheet closes only when every recipient has the task")
        XCTAssertEqual(dispatch.failures.map(\.reason), ["agent_busy", "not_found"])
    }

    func testTheFirstSendOverAnOverlapOnlyArmsTheWarning() {
        var dispatch = SendTaskDispatch()
        XCTAssertEqual(dispatch.submitStep(canSend: true, hasOverlap: true, overlapAcknowledged: false), .acknowledgeOverlap)
        XCTAssertEqual(dispatch.submitStep(canSend: true, hasOverlap: true, overlapAcknowledged: true), .send)
        XCTAssertEqual(dispatch.submitStep(canSend: true, hasOverlap: false, overlapAcknowledged: false), .send)
        XCTAssertEqual(dispatch.submitStep(canSend: false, hasOverlap: false, overlapAcknowledged: false), .none)
        _ = dispatch.start([UUID()], newId: IdSource().next)
        XCTAssertEqual(dispatch.submitStep(canSend: true, hasOverlap: false, overlapAcknowledged: false), .none,
                       "Send does nothing while a try is running")
    }

    // MARK: - Palette entry

    @MainActor
    func testThePaletteCommandPostsNothingWhenTheSwitchIsOff() {
        let suite = "send-task-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var posted = 0
        let token = NotificationCenter.default.addObserver(forName: .sendTaskSheetRequested, object: nil, queue: nil) { _ in
            posted += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }
        XCTAssertFalse(SendTaskSheet.paletteRequest(
            workspaceId: UUID(), windowID: UUID(), store: WorkspaceTeamSwitchStore(defaults: defaults)
        ))
        XCTAssertEqual(posted, 0)
    }

    @MainActor
    func testASheetRequestNamesOneWindow() {
        let workspaceId = UUID(), windowID = UUID()
        var received: Notification?
        let token = NotificationCenter.default.addObserver(forName: .sendTaskSheetRequested, object: nil, queue: nil) {
            received = $0
        }
        defer { NotificationCenter.default.removeObserver(token) }
        SendTaskSheet.request(workspaceId: workspaceId, windowID: windowID)
        let note = try? XCTUnwrap(received)
        XCTAssertEqual(note?.userInfo?[SendTaskSheet.workspaceIDUserInfoKey] as? UUID, workspaceId)
        XCTAssertEqual(note.flatMap { MainWindowPresentationRouter.targetWindowID(from: $0) }, windowID)
        XCTAssertFalse(note.map { MainWindowPresentationRouter.targets($0, windowID: UUID()) } ?? true,
                       "another window does not open the sheet")
    }

    @MainActor
    func testDraftIsOfferedOnlyWhenTheSwitchIsOn() {
        let suite = "send-task-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceTeamSwitchStore(defaults: defaults)
        XCTAssertNil(TeamOrchestrator.shared.sendTaskDraft(workspaceId: UUID(), store: store))
    }
}
