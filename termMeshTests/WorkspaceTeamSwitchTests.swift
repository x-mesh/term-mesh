import AppKit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class WorkspaceTeamSwitchTests: XCTestCase {
    private typealias Orchestrator = TeamOrchestrator

    private func pane(_ title: String, cli: String? = nil, remote: Bool = false, id: UUID = UUID()) -> WorkspaceTeamPaneSnapshot {
        WorkspaceTeamPaneSnapshot(panelId: id, title: title, isRemote: remote, agentCLI: cli)
    }

    private func isolatedStore() -> (WorkspaceTeamSwitchStore, () -> Void) {
        let suite = "term-mesh.tests.workspace-team-switch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (WorkspaceTeamSwitchStore(defaults: defaults), { defaults.removePersistentDomain(forName: suite) })
    }

    // MARK: - Confirmation sheet

    func testDraftOffersTheFocusedPaneAsLeaderAndEveryOtherLocalAgentPaneAsAMember() {
        let leader = pane("leader", cli: "claude")
        let codex = pane("b-codex", cli: "codex")
        let claude = pane("a-claude", cli: "claude")
        let editor = pane("c-editor", cli: "neovim")
        let shell = pane("d-shell")
        let remote = pane("e-remote", cli: "claude", remote: true)
        let draft = WorkspaceTeamAdoptDraft(
            workspaceId: UUID(),
            panes: [leader, codex, claude, editor, shell, remote],
            focusedPanelId: leader.panelId
        )

        XCTAssertEqual(draft.leaderPanelId, leader.panelId)
        XCTAssertEqual(draft.leaderOptions.map(\.title), ["a-claude", "b-codex", "c-editor", "d-shell", "leader"])
        XCTAssertEqual(draft.memberRows.map(\.title), ["a-claude", "b-codex"])
        XCTAssertEqual(draft.memberRows.map(\.isChecked), [true, true])
        XCTAssertEqual(draft.memberRows.map(\.name), ["local-1", "local-2"])
        XCTAssertEqual(draft.remotePanes.map(\.title), ["e-remote"])
        XCTAssertEqual(
            draft.request?.members.map(\.panelId),
            [claude.panelId, codex.panelId]
        )
    }

    func testMembersAreNumberedFromOneWhenTheFocusedLeaderRunsAnAgent() {
        let leader = pane("a-claude", cli: "claude")
        let member = pane("b-codex", cli: "codex")
        var draft = WorkspaceTeamAdoptDraft(workspaceId: UUID(), panes: [leader, member], focusedPanelId: leader.panelId)
        XCTAssertEqual(draft.memberRows.map(\.name), ["local-1"])
        let shell = pane("c-shell")
        draft = WorkspaceTeamAdoptDraft(workspaceId: UUID(), panes: [leader, member, shell], focusedPanelId: leader.panelId)
        draft.leaderPanelId = shell.panelId
        XCTAssertEqual(draft.memberRows.map(\.name), ["local-2", "local-1"])
        XCTAssertNil(draft.validationError)
    }

    func testARemoteFocusedPaneCannotLeadSoTheFirstLocalPaneIsOffered() {
        let remote = pane("a-remote", cli: "claude", remote: true)
        let local = pane("b-local")
        let draft = WorkspaceTeamAdoptDraft(workspaceId: UUID(), panes: [remote, local], focusedPanelId: remote.panelId)
        XCTAssertEqual(draft.leaderPanelId, local.panelId)
    }

    func testChoosingAnAgentPaneAsLeaderTakesItOutOfTheMembers() {
        let shell = pane("a-shell")
        let first = pane("b-claude", cli: "claude")
        let second = pane("c-codex", cli: "codex")
        var draft = WorkspaceTeamAdoptDraft(workspaceId: UUID(), panes: [shell, first, second], focusedPanelId: shell.panelId)
        draft.leaderPanelId = first.panelId
        XCTAssertEqual(draft.memberRows.map(\.panelId), [second.panelId])
        XCTAssertEqual(draft.request?.leaderPanelId, first.panelId)
        XCTAssertEqual(draft.request?.members.map(\.panelId), [second.panelId])
    }

    func testDraftRefusesBadOrRepeatedNamesAndAnEmptySelection() {
        let shell = pane("a-shell")
        let first = pane("b-claude", cli: "claude")
        let second = pane("c-codex", cli: "codex")
        var draft = WorkspaceTeamAdoptDraft(workspaceId: UUID(), panes: [shell, first, second], focusedPanelId: shell.panelId)
        XCTAssertNil(draft.validationError)

        draft.rows[0].name = "bad name"
        XCTAssertNotNil(draft.validationError)
        XCTAssertNil(draft.request)

        draft.rows[0].name = "same"
        draft.rows[1].name = "same"
        XCTAssertNotNil(draft.validationError)

        draft.rows[1].name = "other"
        draft.rows[0].isChecked = false
        XCTAssertNil(draft.validationError)
        XCTAssertEqual(draft.request?.members.map(\.name), ["other"])

        draft.rows[1].isChecked = false
        XCTAssertNotNil(draft.validationError)
        XCTAssertNil(draft.request)
    }

    func testDraftWithoutAnyLocalPaneHasNoLeader() {
        let draft = WorkspaceTeamAdoptDraft(
            workspaceId: UUID(), panes: [pane("remote", cli: "claude", remote: true)], focusedPanelId: nil
        )
        XCTAssertNil(draft.leaderPanelId)
        XCTAssertNotNil(draft.validationError)
    }

    // MARK: - Pane badge

    func testBadgeFollowsAgentStateAndWaitingInput() {
        typealias Badge = WorkspaceTeamPaneBadge
        XCTAssertEqual(Badge.derive(agentState: "running", waitingInput: false, latestTaskStatus: "in_progress"), .working)
        XCTAssertEqual(Badge.derive(agentState: "running", waitingInput: true, latestTaskStatus: nil), .waiting)
        XCTAssertEqual(Badge.derive(agentState: "idle", waitingInput: false, latestTaskStatus: nil), .waiting)
        XCTAssertEqual(Badge.derive(agentState: "assigned_stale", waitingInput: false, latestTaskStatus: "assigned"), .waiting)
        XCTAssertEqual(Badge.derive(agentState: "parked", waitingInput: false, latestTaskStatus: nil), .waiting)
        XCTAssertEqual(Badge.derive(agentState: "blocked", waitingInput: true, latestTaskStatus: "blocked"), .blocked)
        XCTAssertEqual(Badge.derive(agentState: "error", waitingInput: false, latestTaskStatus: "failed"), .blocked)
        XCTAssertEqual(Badge.derive(agentState: "review_ready", waitingInput: false, latestTaskStatus: "review_ready"), .done)
        XCTAssertEqual(Badge.derive(agentState: "idle", waitingInput: false, latestTaskStatus: "completed"), .done)
    }

    func testUnfinishedTaskStatusesAreTheNonTerminalOnes() {
        for status in ["queued", "assigned", "in_progress", "blocked", "review_ready"] {
            XCTAssertTrue(Orchestrator.isUnfinishedTaskStatus(status), status)
        }
        for status in ["completed", "failed", "abandoned", "cancelled"] {
            XCTAssertFalse(Orchestrator.isUnfinishedTaskStatus(status), status)
        }
    }

    // MARK: - Saved switch

    func testSavedSwitchFindsPanesByIdThenByDaemonRunnerKey() throws {
        let workspaceId = UUID()
        let oldLeader = UUID(), oldMember = UUID(), keptMember = UUID(), lostMember = UUID()
        let newLeader = UUID(), newMember = UUID()
        let record = WorkspaceTeamSwitchRecord(
            leaderPanelId: oldLeader,
            leaderRunnerKey: "runner-leader",
            members: [
                .init(name: "moved", panelId: oldMember, runnerKey: "runner-member"),
                .init(name: "kept", panelId: keptMember, runnerKey: nil),
                .init(name: "lost", panelId: lostMember, runnerKey: "runner-lost"),
            ]
        )
        let request = try XCTUnwrap(Orchestrator.resolveWorkspaceTeamSwitch(
            record,
            workspaceId: workspaceId,
            livePanels: [newLeader: "runner-leader", newMember: "runner-member", keptMember: nil, UUID(): nil]
        ))
        XCTAssertEqual(request.workspaceId, workspaceId)
        XCTAssertEqual(request.leaderPanelId, newLeader)
        XCTAssertEqual(request.members.map(\.name), ["moved", "kept"])
        XCTAssertEqual(request.members.map(\.panelId), [newMember, keptMember])
    }

    func testSavedSwitchWithoutItsLeaderOrAnyMemberIsNotRestored() {
        let leader = UUID(), member = UUID()
        let record = WorkspaceTeamSwitchRecord(
            leaderPanelId: leader, leaderRunnerKey: nil,
            members: [.init(name: "m", panelId: member, runnerKey: nil)]
        )
        XCTAssertNil(Orchestrator.resolveWorkspaceTeamSwitch(record, workspaceId: UUID(), livePanels: [member: nil]))
        XCTAssertNil(Orchestrator.resolveWorkspaceTeamSwitch(record, workspaceId: UUID(), livePanels: [leader: nil]))
    }

    func testStoreKeepsRecordsAcrossInstances() {
        let suite = "term-mesh.tests.workspace-team-switch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspaceId = UUID()
        let record = WorkspaceTeamSwitchRecord(
            leaderPanelId: UUID(), leaderRunnerKey: "k",
            members: [.init(name: "local-1", panelId: UUID(), runnerKey: nil)]
        )
        WorkspaceTeamSwitchStore(defaults: defaults).save(record, for: workspaceId)
        let reopened = WorkspaceTeamSwitchStore(defaults: defaults)
        XCTAssertEqual(reopened.record(for: workspaceId), record)
        reopened.remove(for: workspaceId)
        XCTAssertNil(WorkspaceTeamSwitchStore(defaults: defaults).record(for: workspaceId))
    }

    // MARK: - Live workspace

    /// On, close a member pane, off: the switch never opens or closes a pane
    /// itself, and a member whose pane closed leaves the team.
    func testSwitchAdoptsDropsAClosedMemberAndReleasesWithoutClosingPanes() throws {
        _ = NSApplication.shared
        let app = try XCTUnwrap(AppDelegate.shared)
        let orchestrator = TeamOrchestrator.shared
        let previousDaemon = orchestrator.daemon
        orchestrator.daemon = ScriptedDaemon()
        let (store, cleanStore) = isolatedStore()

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
        let leader = try XCTUnwrap(workspace.focusedPanelId)
        let first = try XCTUnwrap(workspace.newTerminalSplit(from: leader, orientation: .horizontal, focus: false))
        let second = try XCTUnwrap(workspace.newTerminalSplit(from: leader, orientation: .vertical, focus: false))
        let teamName = Orchestrator.workspaceTeamName(for: workspace.id)
        defer {
            let teamUuid = orchestrator.teams[teamName]?.teamUuid
            orchestrator.teams.removeValue(forKey: teamName)
            TeamDataStore.shared.unregisterTeam(teamName)
            TeamDataStore.shared.drainBoardIOForTests()
            if let teamUuid {
                try? FileManager.default.removeItem(
                    at: TeamDataStore.boardFileURL(teamUuid: teamUuid).deletingLastPathComponent()
                )
            }
            orchestrator.refreshWorkspaceTeamSwitches(store: store)
            cleanStore()
            orchestrator.daemon = previousDaemon
            app.unregisterMainWindow(window)
            window.orderOut(nil)
        }
        XCTAssertEqual(orchestrator.workspaceTeamSwitchState(workspaceId: workspace.id, store: store), .off)

        let request = Orchestrator.AdoptPanelsRequest(
            workspaceId: workspace.id, leaderPanelId: leader,
            members: [.init(panelId: first.id, name: "local-1"), .init(panelId: second.id, name: "local-2")]
        )
        guard case .success = orchestrator.enableWorkspaceTeam(request, tabManager: manager, store: store) else {
            return XCTFail("enable failed")
        }
        XCTAssertEqual(
            orchestrator.workspaceTeamSwitchState(workspaceId: workspace.id, store: store),
            .on(teamName: teamName, memberCount: 2)
        )
        XCTAssertEqual(store.record(for: workspace.id)?.members.map(\.name), ["local-1", "local-2"])
        XCTAssertEqual(orchestrator.workspaceTeamBadge(forPanelId: first.id), .waiting)
        XCTAssertNil(orchestrator.workspaceTeamBadge(forPanelId: leader), "the leader gets no badge")

        XCTAssertTrue(workspace.closePanel(second.id, force: true))
        orchestrator.refreshWorkspaceTeamSwitches(store: store)
        XCTAssertEqual(orchestrator.teams[teamName]?.agents.map(\.name), ["local-1"])
        XCTAssertEqual(store.record(for: workspace.id)?.members.map(\.name), ["local-1"])
        XCTAssertNil(orchestrator.workspaceTeamBadge(forPanelId: second.id))

        let panelsBefore = Set(workspace.panels.keys)
        XCTAssertEqual(orchestrator.releaseWorkspaceTeam(workspaceId: workspace.id, store: store), .success(teamName))
        XCTAssertNil(orchestrator.teams[teamName])
        XCTAssertNil(store.record(for: workspace.id))
        XCTAssertEqual(Set(workspace.panels.keys), panelsBefore, "turning the switch off must not close a pane")
        XCTAssertNil(orchestrator.workspaceTeamBadge(forPanelId: first.id))
        XCTAssertEqual(orchestrator.workspaceTeamSwitchState(workspaceId: workspace.id, store: store), .off)
    }

    /// A team the switch did not make (here, a bare `team.adopt_panels`)
    /// blocks the switch instead of being taken over or released by it.
    func testATeamTheSwitchDidNotMakeIsReportedAndNotReleased() throws {
        _ = NSApplication.shared
        let app = try XCTUnwrap(AppDelegate.shared)
        let orchestrator = TeamOrchestrator.shared
        let previousDaemon = orchestrator.daemon
        orchestrator.daemon = ScriptedDaemon()
        let (store, cleanStore) = isolatedStore()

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
        let leader = try XCTUnwrap(workspace.focusedPanelId)
        let member = try XCTUnwrap(workspace.newTerminalSplit(from: leader, orientation: .horizontal, focus: false))
        let teamName = Orchestrator.workspaceTeamName(for: workspace.id)
        defer {
            let teamUuid = orchestrator.teams[teamName]?.teamUuid
            orchestrator.teams.removeValue(forKey: teamName)
            TeamDataStore.shared.unregisterTeam(teamName)
            TeamDataStore.shared.drainBoardIOForTests()
            if let teamUuid {
                try? FileManager.default.removeItem(
                    at: TeamDataStore.boardFileURL(teamUuid: teamUuid).deletingLastPathComponent()
                )
            }
            cleanStore()
            orchestrator.daemon = previousDaemon
            app.unregisterMainWindow(window)
            window.orderOut(nil)
        }

        let request = Orchestrator.AdoptPanelsRequest(
            workspaceId: workspace.id, leaderPanelId: leader,
            members: [.init(panelId: member.id, name: "local-1")]
        )
        guard case .success = orchestrator.adoptPanels(request, tabManager: manager) else {
            return XCTFail("adopt failed")
        }
        XCTAssertEqual(orchestrator.workspaceTeamSwitchState(workspaceId: workspace.id, store: store), .otherTeam(teamName))
        XCTAssertEqual(orchestrator.releaseWorkspaceTeam(workspaceId: workspace.id, store: store), .failure(.noSwitchTeam))
        XCTAssertNotNil(orchestrator.teams[teamName], "the switch must not release a team it did not make")
    }
}
