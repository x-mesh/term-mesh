import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class TeamStartCommitTests: XCTestCase {
    private let commitA = String(repeating: "a", count: 40)
    private let commitB = String(repeating: "b", count: 40)

    private func member(startCommit: String?) -> TeamOrchestrator.AgentMember {
        TeamOrchestrator.AgentMember(
            id: "executor@start-commit",
            name: "executor",
            teamName: "start-commit",
            cli: "claude",
            launchCommand: "claude",
            model: "sonnet",
            agentType: "executor",
            color: "green",
            instructions: "",
            workspaceId: UUID(),
            panelId: UUID(),
            parentSessionId: nil,
            claudeSessionId: nil,
            createdAt: Date(),
            worktreeName: "term-mesh_wt_1",
            worktreePath: "/tmp/wt-1",
            worktreeBranch: "team/start-commit/executor/1",
            startCommit: startCommit
        )
    }

    func testMatchingStartCommitsReportTrue() {
        let fields = TeamOrchestrator.startCommitFields(
            memberStartCommit: commitA, leaderStartCommit: commitA.uppercased()
        )
        XCTAssertEqual(fields["start_commit"] as? String, commitA)
        XCTAssertEqual(fields["matches_leader_start"] as? Bool, true)
    }

    func testDifferentStartCommitsReportFalse() {
        let fields = TeamOrchestrator.startCommitFields(
            memberStartCommit: commitA, leaderStartCommit: commitB
        )
        XCTAssertEqual(fields["start_commit"] as? String, commitA)
        XCTAssertEqual(fields["matches_leader_start"] as? Bool, false)
    }

    func testUnknownStartCommitReportsNullNeverTrue() {
        let cases: [(member: String?, leader: String?)] = [
            (nil, nil),
            (commitA, nil),
            (nil, commitA),
            ("", ""),
            // An abbreviated SHA is not a recorded start commit.
            (String(commitA.prefix(12)), String(commitA.prefix(12))),
            (commitA, String(commitA.prefix(12))),
        ]
        for (memberCommit, leaderCommit) in cases {
            let fields = TeamOrchestrator.startCommitFields(
                memberStartCommit: memberCommit, leaderStartCommit: leaderCommit
            )
            XCTAssertTrue(
                fields["matches_leader_start"] is NSNull,
                "member=\(memberCommit ?? "nil") leader=\(leaderCommit ?? "nil")"
            )
            XCTAssertNotNil(fields["start_commit"])
            if TeamOrchestrator.normalizedStartCommit(memberCommit) == nil {
                XCTAssertTrue(fields["start_commit"] is NSNull)
            }
        }
    }

    func testSHA256StartCommitsCompare() {
        let sha256 = String(repeating: "c", count: 64)
        let fields = TeamOrchestrator.startCommitFields(
            memberStartCommit: sha256, leaderStartCommit: sha256
        )
        XCTAssertEqual(fields["matches_leader_start"] as? Bool, true)
    }

    func testHardRestartKeepsStartCommit() {
        let old = member(startCommit: commitA)
        let respawned = member(startCommit: nil)
        for keepDaemonAgent in [false, true] {
            let swapped = TeamOrchestrator.memberAfterHardRestart(
                respawned, replacing: old, keepDaemonAgent: keepDaemonAgent
            )
            XCTAssertEqual(swapped.startCommit, commitA, "keepDaemonAgent=\(keepDaemonAgent)")
            XCTAssertEqual(swapped.panelId, respawned.panelId)
        }
    }

    func testHardRestartKeepsUnknownStartCommitUnknown() {
        let swapped = TeamOrchestrator.memberAfterHardRestart(
            member(startCommit: nil), replacing: member(startCommit: nil), keepDaemonAgent: false
        )
        XCTAssertNil(swapped.startCommit)
    }

    func testHardRestartStillResetsOrKeepsTaskCount() {
        var old = member(startCommit: commitA)
        old.completedTaskCount = 4
        let fresh = TeamOrchestrator.memberAfterHardRestart(
            member(startCommit: nil), replacing: old, keepDaemonAgent: false
        )
        XCTAssertEqual(fresh.completedTaskCount, 0)
        let kept = TeamOrchestrator.memberAfterHardRestart(
            member(startCommit: nil), replacing: old, keepDaemonAgent: true
        )
        XCTAssertEqual(kept.completedTaskCount, 4)
    }

    func testLocalLeaderStartCommitComesFromDaemonReportedWorktrees() {
        XCTAssertEqual(
            TeamOrchestrator.localLeaderStartCommit(
                worktreeMode: "shared", sharedStartCommit: commitA, isolatedStartCommits: []
            ),
            commitA
        )
        XCTAssertEqual(
            TeamOrchestrator.localLeaderStartCommit(
                worktreeMode: "isolated", sharedStartCommit: nil,
                isolatedStartCommits: [commitA, commitA]
            ),
            commitA
        )
        XCTAssertNil(TeamOrchestrator.localLeaderStartCommit(
            worktreeMode: "isolated", sharedStartCommit: nil,
            isolatedStartCommits: [commitA, commitB]
        ))
        XCTAssertNil(TeamOrchestrator.localLeaderStartCommit(
            worktreeMode: "isolated", sharedStartCommit: nil,
            isolatedStartCommits: [commitA, nil]
        ))
        XCTAssertNil(TeamOrchestrator.localLeaderStartCommit(
            worktreeMode: "isolated", sharedStartCommit: nil, isolatedStartCommits: []
        ))
        XCTAssertNil(TeamOrchestrator.localLeaderStartCommit(
            worktreeMode: "off", sharedStartCommit: commitA, isolatedStartCommits: [commitA]
        ))
    }

    func testLocalWorktreesSayNothingAboutTheLeaderWhenGivenABase() {
        XCTAssertNil(TeamOrchestrator.localLeaderStartCommit(
            worktreeMode: "isolated", sharedStartCommit: nil,
            isolatedStartCommits: [commitA, commitA], worktreeBaseCommit: commitA
        ))
    }

    func testRecordedLeaderStartCommitReachesTeamStatus() {
        let orchestrator = TeamOrchestrator.shared
        let name = "start-commit-\(UUID().uuidString.prefix(8))"
        orchestrator.installTeamForTests(name: name, agents: [member(startCommit: commitA)])
        defer { orchestrator.forgetTeamForTests(name) }

        var status = orchestrator.teamStatus(name: name)
        XCTAssertTrue(status?["leader_start_commit"] is NSNull)
        var agent = (status?["agents"] as? [[String: Any]])?.first
        XCTAssertTrue(agent?["matches_leader_start"] is NSNull)

        orchestrator.recordLeaderStartCommit(commitA.uppercased(), teamName: name)
        status = orchestrator.teamStatus(name: name)
        XCTAssertEqual(status?["leader_start_commit"] as? String, commitA)
        agent = (status?["agents"] as? [[String: Any]])?.first
        XCTAssertEqual(agent?["start_commit"] as? String, commitA)
        XCTAssertEqual(agent?["matches_leader_start"] as? Bool, true)

        orchestrator.recordLeaderStartCommit(commitB, teamName: name)
        agent = (orchestrator.teamStatus(name: name)?["agents"] as? [[String: Any]])?.first
        XCTAssertEqual(agent?["matches_leader_start"] as? Bool, false)
    }

    func testSetupReportsACommitOnlyForTheCheckoutItNames() {
        let marker = PeerProjectBootstrap.checkoutCommitMarkerPrefix
        let outcome = PeerProjectBootstrap.outcome(inScriptOutput: """
        noise from a login shell
        \(PeerProjectBootstrap.baseCommitMarkerPrefix)\(commitA)
        \(marker)\(commitB) /srv/my demo
        \(marker) /srv/empty
        \(marker)abc123 /srv/short
        \(marker)\(commitA)
        """)
        XCTAssertEqual(outcome.checkoutCommits, ["/srv/my demo": commitB])
        // The leader started elsewhere, and the base says nothing about this one.
        let fields = TeamOrchestrator.startCommitFields(
            memberStartCommit: outcome.checkoutCommits["/srv/my demo"], leaderStartCommit: commitA
        )
        XCTAssertEqual(fields["matches_leader_start"] as? Bool, false)
        let unknown = TeamOrchestrator.startCommitFields(
            memberStartCommit: outcome.checkoutCommits["/srv/empty"], leaderStartCommit: commitA
        )
        XCTAssertTrue(unknown["matches_leader_start"] is NSNull)
    }
}
