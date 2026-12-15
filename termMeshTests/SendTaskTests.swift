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

    @MainActor
    func testDraftIsOfferedOnlyWhenTheSwitchIsOn() {
        let suite = "send-task-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceTeamSwitchStore(defaults: defaults)
        XCTAssertNil(TeamOrchestrator.shared.sendTaskDraft(workspaceId: UUID(), store: store))
    }
}
