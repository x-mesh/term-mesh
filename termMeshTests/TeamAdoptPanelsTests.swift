import AppKit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// `team.adopt_panels`: the request checks that need no app state, and the
/// team the pure planner would leave behind. The planner is tested instead of
/// `adoptPanels` so no test writes a roster the app would sync to a daemon.
@MainActor
final class TeamAdoptPanelsTests: XCTestCase {
    private typealias Orchestrator = TeamOrchestrator
    private typealias Request = TeamOrchestrator.AdoptPanelsRequest

    private let workspaceId = UUID()
    private let leader = UUID()
    private let first = UUID()
    private let second = UUID()

    private func params(
        leader: UUID? = nil,
        members: [[String: Any]]? = nil
    ) -> [String: Any] {
        [
            "workspace_id": workspaceId.uuidString,
            "leader_panel_id": (leader ?? self.leader).uuidString,
            "members": members ?? [
                ["panel_id": first.uuidString, "name": "local-1"],
                ["panel_id": second.uuidString, "name": "mac-sub"],
            ],
        ]
    }

    private func parseError(_ params: [String: Any]) -> Orchestrator.AdoptPanelsError? {
        if case .failure(let error) = Orchestrator.parseAdoptPanelsRequest(params) { return error }
        return nil
    }

    private var request: Request {
        Request(workspaceId: workspaceId, leaderPanelId: leader, members: [
            .init(panelId: first, name: "local-1"),
            .init(panelId: second, name: "mac-sub"),
        ])
    }

    private var titles: [UUID: String] {
        [leader: "✳ Claude Code", first: "codex — build", second: "zsh"]
    }

    private func team(
        name: String? = nil,
        workspaceId: UUID? = nil,
        leaderPanelId: UUID? = nil,
        agents: [Orchestrator.AgentMember] = []
    ) -> Orchestrator.Team {
        let workspace = workspaceId ?? self.workspaceId
        return Orchestrator.Team(
            id: name ?? Orchestrator.workspaceTeamName(for: workspace),
            leaderSessionId: "leader-test",
            leaderMode: "adopted",
            leaderModel: "sonnet",
            leaderCli: nil,
            leaderPanelId: leaderPanelId ?? leader,
            leaderWorkspaceId: workspace,
            workingDirectory: "/tmp",
            workspaceId: workspace,
            agents: agents,
            createdAt: Date(),
            gitRepoRoot: nil,
            worktreeMode: "off",
            sharedWorktreeName: nil,
            sharedWorktreePath: nil,
            sharedWorktreeBranch: nil,
            teamUuid: UUID().uuidString
        )
    }

    private func member(name: String, panelId: UUID, teamName: String) -> Orchestrator.AgentMember {
        Orchestrator.AgentMember(
            id: "\(name)@\(teamName)", name: name, teamName: teamName, cli: "claude",
            launchCommand: "claude", model: "sonnet", agentType: name, color: "blue",
            instructions: "", workspaceId: workspaceId, panelId: panelId,
            parentSessionId: nil, claudeSessionId: nil, createdAt: Date(),
            worktreeName: nil, worktreePath: nil, worktreeBranch: nil,
            originalSpawnCommand: "claude", originalAgentWorkDir: nil
        )
    }

    private func plan(
        existing: [String: Orchestrator.Team] = [:],
        titles: [UUID: String]? = nil,
        panelWorkspace: @escaping (UUID) -> UUID? = { _ in nil }
    ) -> Result<(team: Orchestrator.Team, adopted: [Orchestrator.AgentMember]), Orchestrator.AdoptPanelsError> {
        Orchestrator.planAdoptPanels(
            request,
            existingTeams: existing,
            workspacePanelTitles: titles ?? self.titles,
            workspaceDirectory: "/tmp/ws",
            panelWorkspace: panelWorkspace
        )
    }

    private func planError(
        existing: [String: Orchestrator.Team] = [:],
        titles: [UUID: String]? = nil,
        panelWorkspace: @escaping (UUID) -> UUID? = { _ in nil }
    ) -> Orchestrator.AdoptPanelsError? {
        if case .failure(let error) = plan(existing: existing, titles: titles, panelWorkspace: panelWorkspace) {
            return error
        }
        return nil
    }

    // MARK: - Request checks (off-main)

    func testParsesAValidRequest() {
        guard case .success(let parsed) = Orchestrator.parseAdoptPanelsRequest(params()) else {
            return XCTFail("a valid request must parse")
        }
        XCTAssertEqual(parsed, request)
    }

    func testRefusesMissingOrMalformedFields() {
        var noWorkspace = params()
        noWorkspace["workspace_id"] = "not-a-uuid"
        XCTAssertEqual(parseError(noWorkspace)?.code, "invalid_params")
        var noLeader = params()
        noLeader.removeValue(forKey: "leader_panel_id")
        XCTAssertEqual(parseError(noLeader)?.code, "invalid_params")
        XCTAssertEqual(parseError(params(members: []))?.code, "invalid_params")
        XCTAssertEqual(parseError(params(members: [["name": "a"]]))?.code, "invalid_params")
        XCTAssertEqual(parseError(params(members: [["panel_id": first.uuidString]]))?.code, "invalid_params")
    }

    func testRefusesNamesOutsideTheAgentNameRule() {
        for name in ["", "has space", "dot.name", "한글", String(repeating: "a", count: 33)] {
            XCTAssertEqual(
                parseError(params(members: [["panel_id": first.uuidString, "name": name]])),
                .invalidName(name),
                name
            )
        }
        XCTAssertNil(parseError(params(members: [
            ["panel_id": first.uuidString, "name": String(repeating: "a", count: 32)],
            ["panel_id": second.uuidString, "name": "A_b-9"],
        ])))
    }

    func testRefusesDuplicateNamesDuplicatePanelsAndTheLeaderAsAMember() {
        XCTAssertEqual(parseError(params(members: [
            ["panel_id": first.uuidString, "name": "same"],
            ["panel_id": second.uuidString, "name": "same"],
        ])), .duplicateName("same"))
        XCTAssertEqual(parseError(params(members: [
            ["panel_id": first.uuidString, "name": "a"],
            ["panel_id": first.uuidString, "name": "b"],
        ])), .duplicatePanel(first))
        XCTAssertEqual(parseError(params(members: [
            ["panel_id": leader.uuidString, "name": "a"],
        ])), .memberIsLeader(leader))
    }

    // MARK: - Planner (app state)

    func testCreatesTheWorkspaceTeamWithTheLeaderAdoptedAndStartsNothing() {
        guard case .success(let (team, adopted)) = plan() else { return XCTFail("adopt must succeed") }
        XCTAssertEqual(team.id, Orchestrator.workspaceTeamName(for: workspaceId))
        XCTAssertEqual(team.leaderMode, "adopted")
        XCTAssertEqual(team.leaderPanelId, leader)
        XCTAssertEqual(team.leaderCli, "claude")
        XCTAssertEqual(team.workspaceId, workspaceId)
        XCTAssertEqual(adopted.map(\.name), ["local-1", "mac-sub"])
        XCTAssertEqual(adopted.map(\.panelId), [first, second])
        XCTAssertEqual(team.agents.map(\.agentInstanceId), adopted.map(\.agentInstanceId))
        XCTAssertEqual(adopted.map(\.cli), ["codex", ""])
        // No spawn command, no launch command, no worktree: nothing to start or retype.
        for member in adopted {
            XCTAssertNil(member.originalSpawnCommand)
            XCTAssertEqual(member.launchCommand, "")
            XCTAssertNil(member.worktreePath)
            XCTAssertEqual(member.workspaceId, workspaceId)
            XCTAssertNil(member.hostKey)
        }
    }

    func testPlanningDoesNotWriteTheRoster() {
        let before = Set(TeamOrchestrator.shared.teams.keys)
        _ = plan()
        XCTAssertEqual(Set(TeamOrchestrator.shared.teams.keys), before)
    }

    func testAdoptWithoutTheWorkspaceIsRefusedAndWritesNothing() {
        let before = Set(TeamOrchestrator.shared.teams.keys)
        guard case .failure(let error) = TeamOrchestrator.shared.adoptPanels(request, tabManager: nil) else {
            return XCTFail("a missing workspace must be refused")
        }
        XCTAssertEqual(error, .workspaceNotFound)
        XCTAssertEqual(Set(TeamOrchestrator.shared.teams.keys), before)
    }

    /// R7, the same rule `attachToWorkspace` applies.
    func testRefusesAWorkspaceThatAlreadyHasACreateBasedTeam() {
        XCTAssertEqual(
            planError(existing: ["review": team(name: "review")]),
            .existingGuiTeam(name: "review")
        )
    }

    func testRefusesAMissingWorkspaceOrPanel() {
        XCTAssertEqual(
            Orchestrator.planAdoptPanels(
                request, existingTeams: [:], workspacePanelTitles: nil,
                workspaceDirectory: "", panelWorkspace: { _ in nil }
            ).failureValue,
            .workspaceNotFound
        )
        var withoutSecond = titles
        withoutSecond.removeValue(forKey: second)
        XCTAssertEqual(planError(titles: withoutSecond), .panelNotFound(second))
        var withoutLeader = titles
        withoutLeader.removeValue(forKey: leader)
        XCTAssertEqual(planError(titles: withoutLeader), .panelNotFound(leader))
    }

    func testRefusesAPanelFromAnotherWorkspace() {
        var withoutFirst = titles
        withoutFirst.removeValue(forKey: first)
        let elsewhere = UUID()
        XCTAssertEqual(
            planError(titles: withoutFirst, panelWorkspace: { $0 == self.first ? elsewhere : nil }),
            .panelInOtherWorkspace(first)
        )
    }

    func testReusesTheWorkspaceTeamAndKeepsItsMembers() {
        let teamName = Orchestrator.workspaceTeamName(for: workspaceId)
        let existingPanel = UUID()
        var withExisting = titles
        withExisting[existingPanel] = "claude"
        let existing = team(agents: [member(name: "executor", panelId: existingPanel, teamName: teamName)])
        guard case .success(let (team, adopted)) = plan(existing: [teamName: existing], titles: withExisting) else {
            return XCTFail("adopt into the existing team must succeed")
        }
        XCTAssertEqual(team.leaderSessionId, existing.leaderSessionId)
        XCTAssertEqual(team.teamUuid, existing.teamUuid)
        XCTAssertEqual(team.agents.map(\.name), ["executor", "local-1", "mac-sub"])
        XCTAssertEqual(adopted.map(\.parentSessionId), [existing.leaderSessionId, existing.leaderSessionId])
    }

    func testRefusesAnotherLeaderAnExistingMemberPanelOrName() {
        let teamName = Orchestrator.workspaceTeamName(for: workspaceId)
        let otherLeader = UUID()
        XCTAssertEqual(
            planError(existing: [teamName: team(leaderPanelId: otherLeader)]),
            .leaderMismatch(team: teamName, leaderPanelId: otherLeader)
        )
        XCTAssertEqual(
            planError(existing: [teamName: team(agents: [member(name: "executor", panelId: first, teamName: teamName)])]),
            .panelAlreadyMember(panelId: first, name: "executor")
        )
        XCTAssertEqual(
            planError(existing: [teamName: team(agents: [member(name: "mac-sub", panelId: UUID(), teamName: teamName)])]),
            .agentNameConflict(name: "mac-sub", team: teamName)
        )
    }

    // MARK: - RPC entry point

    /// The whole `team.adopt_panels` path a socket request takes: the team
    /// dispatcher, the handler, and the roster write. The daemon is replaced
    /// by `ScriptedDaemon`, so the roster sync reaches no real daemon.
    func testAdoptPanelsRPCRegistersRunningPanesWithoutSpawningOrFocusing() async throws {
        _ = NSApplication.shared
        let app = try XCTUnwrap(AppDelegate.shared)
        let orchestrator = TeamOrchestrator.shared
        let previousDaemon = orchestrator.daemon
        orchestrator.daemon = ScriptedDaemon()

        let windowId = UUID()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 320),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("term-mesh.main.\(windowId.uuidString)")
        let manager = TabManager()
        app.registerMainWindow(
            window, windowId: windowId, tabManager: manager,
            sidebarState: SidebarState(), sidebarSelectionState: SidebarSelectionState()
        )
        let workspace = try XCTUnwrap(manager.tabs.first)
        let leaderPanel = try XCTUnwrap(workspace.focusedPanelId)
        let memberPanel = try XCTUnwrap(
            workspace.newTerminalSplit(from: leaderPanel, orientation: .horizontal, focus: false)
        )
        let teamName = Orchestrator.workspaceTeamName(for: workspace.id)
        defer {
            let teamUuid = orchestrator.teams[teamName]?.teamUuid
            orchestrator.teams.removeValue(forKey: teamName)
            TeamDataStore.shared.unregisterTeam(teamName)
            // Drain first: a roster write still queued would recreate the
            // board directory after it was removed.
            TeamDataStore.shared.drainBoardIOForTests()
            if let teamUuid {
                try? FileManager.default.removeItem(
                    at: TeamDataStore.boardFileURL(teamUuid: teamUuid).deletingLastPathComponent()
                )
            }
            orchestrator.daemon = previousDaemon
            app.unregisterMainWindow(window)
            window.orderOut(nil)
        }
        let panelsBefore = Set(workspace.panels.keys)
        let focusedBefore = workspace.focusedPanelId

        let response = await TerminalController.shared.peerTeamCall(
            method: "team.adopt_panels",
            params: [
                "workspace_id": workspace.id.uuidString,
                "leader_panel_id": leaderPanel.uuidString,
                "members": [["panel_id": memberPanel.id.uuidString, "name": "local-1"]],
            ]
        )

        let json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any], response
        )
        XCTAssertEqual(json["ok"] as? Bool, true, response)
        let result = try XCTUnwrap(json["result"] as? [String: Any], response)
        XCTAssertEqual(result["team_name"] as? String, teamName)
        XCTAssertEqual(result["leader_panel_id"] as? String, leaderPanel.uuidString)
        let adopted = try XCTUnwrap(result["adopted"] as? [[String: Any]])
        XCTAssertEqual(adopted.map { $0["agent_name"] as? String }, ["local-1"])
        XCTAssertEqual(adopted.map { $0["panel_id"] as? String }, [memberPanel.id.uuidString])

        let team = try XCTUnwrap(orchestrator.teams[teamName])
        XCTAssertEqual(team.leaderMode, "adopted")
        XCTAssertEqual(team.leaderPanelId, leaderPanel)
        XCTAssertEqual(team.agents.map(\.panelId), [memberPanel.id])
        XCTAssertEqual(Set(workspace.panels.keys), panelsBefore, "adopting must not open a pane")
        XCTAssertEqual(workspace.focusedPanelId, focusedBefore, "adopting must not move focus")

        // The same request again names a panel that is already a member.
        let repeated = await TerminalController.shared.peerTeamCall(
            method: "team.adopt_panels",
            params: [
                "workspace_id": workspace.id.uuidString,
                "leader_panel_id": leaderPanel.uuidString,
                "members": [["panel_id": memberPanel.id.uuidString, "name": "local-2"]],
            ]
        )
        XCTAssertTrue(repeated.contains("panel_already_member"), repeated)
        XCTAssertEqual(orchestrator.teams[teamName]?.agents.count, 1)
    }

    func testRefusesAWorkspaceTeamNameHeldByAnotherWorkspace() {
        let teamName = Orchestrator.workspaceTeamName(for: workspaceId)
        XCTAssertEqual(
            planError(existing: [teamName: team(name: teamName, workspaceId: UUID())]),
            .teamInOtherWorkspace(name: teamName)
        )
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
