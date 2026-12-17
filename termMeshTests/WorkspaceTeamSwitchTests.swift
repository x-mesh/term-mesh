import AppKit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class WorkspaceTeamSwitchTests: XCTestCase {
    func testProjectRestoreRetry() {
        let first = UUID().uuidString
        let second = UUID().uuidString
        XCTAssertTrue(TeamOrchestrator.updateRestoreNeedsRetry(expected: [first, second, first], known: [first.lowercased()], attempt: 3, limit: 30))
        XCTAssertFalse(TeamOrchestrator.updateRestoreNeedsRetry(expected: [first, second], known: [first.lowercased(), second], attempt: 3, limit: 30))
        XCTAssertFalse(TeamOrchestrator.updateRestoreNeedsRetry(expected: [first], known: [], attempt: 29, limit: 30))
        XCTAssertFalse(TeamOrchestrator.updateRestoreNeedsRetry(expected: ["invalid"], known: [], attempt: 0, limit: 30))
        let now = Date()
        let deadline = now.addingTimeInterval(30)
        XCTAssertTrue(TeamOrchestrator.shouldRetryUpdateResume(responseMissing: true, always: true, expected: true, now: now, deadline: deadline))
        XCTAssertFalse(TeamOrchestrator.shouldRetryUpdateResume(responseMissing: false, always: true, expected: true, now: now, deadline: deadline))
        XCTAssertFalse(TeamOrchestrator.shouldRetryUpdateResume(responseMissing: true, always: false, expected: true, now: now, deadline: deadline))
        XCTAssertFalse(TeamOrchestrator.shouldRetryUpdateResume(responseMissing: true, always: true, expected: true, now: deadline, deadline: deadline))
        var requested: Set<String> = []
        XCTAssertTrue(TeamOrchestrator.claimRestoreNotification(first, requested: &requested))
        XCTAssertFalse(TeamOrchestrator.claimRestoreNotification(first.lowercased(), requested: &requested))
    }

    func testPeerLeaderIsNotEligibleForUpdateSnapshot() {
        XCTAssertFalse(TeamOrchestrator.keepsLiveSnapshotForQuit(
            updating: true, restoreEnabled: true, leaderMode: "claude",
            ownsRemotePresentation: true, teamUUID: UUID().uuidString,
            leaderEndpoint: .peer(hostKey: "mac-sub")
        ))
    }

    func testOnlyLocalProjectUpdatesKeepLiveSnapshots() {
        func keep(update: Bool = true, enabled: Bool = true, mode: String = "claude",
                  owner: Bool = true, uuid: String? = UUID().uuidString) -> Bool {
            TeamOrchestrator.keepsLiveSnapshotForQuit(
                updating: update, restoreEnabled: enabled, leaderMode: mode,
                ownsRemotePresentation: owner, teamUUID: uuid
            )
        }
        XCTAssertTrue(keep())
        XCTAssertFalse(keep(update: false))
        XCTAssertFalse(keep(enabled: false))
        XCTAssertFalse(keep(mode: "adopted"))
        XCTAssertFalse(keep(owner: false))
        XCTAssertFalse(keep(uuid: nil))
    }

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

    func testAFocusedShellLeavesTheLeadToTheAgentPaneFocusedLast() {
        let shell = pane("a-shell")
        let first = pane("b-claude", cli: "claude")
        let last = pane("c-codex", cli: "codex")
        let draft = WorkspaceTeamAdoptDraft(
            workspaceId: UUID(),
            panes: [shell, first, last],
            focusedPanelId: shell.panelId,
            recentlyFocusedPanelIds: [shell.panelId, last.panelId, first.panelId]
        )
        XCTAssertEqual(draft.leaderPanelId, last.panelId)
        XCTAssertEqual(draft.memberRows.map(\.panelId), [first.panelId])
        XCTAssertEqual(draft.memberRows.map(\.name), ["local-1"])
    }

    func testAFocusedShellWithoutFocusHistoryOffersTheFirstAgentPane() {
        let shell = pane("a-shell")
        let first = pane("b-claude", cli: "claude")
        let second = pane("c-codex", cli: "codex")
        let editor = pane("d-editor", cli: "neovim")
        let draft = WorkspaceTeamAdoptDraft(
            workspaceId: UUID(), panes: [shell, editor, second, first], focusedPanelId: shell.panelId
        )
        XCTAssertEqual(draft.leaderPanelId, first.panelId)
    }

    func testAFocusedAgentPaneLeadsEvenWhenAnotherWasFocusedBefore() {
        let first = pane("a-claude", cli: "claude")
        let second = pane("b-codex", cli: "codex")
        let draft = WorkspaceTeamAdoptDraft(
            workspaceId: UUID(),
            panes: [first, second],
            focusedPanelId: second.panelId,
            recentlyFocusedPanelIds: [first.panelId]
        )
        XCTAssertEqual(draft.leaderPanelId, second.panelId)
    }

    func testAWorkspaceWithoutAgentPanesOffersTheFocusedPane() {
        let first = pane("a-shell")
        let focused = pane("b-shell")
        let draft = WorkspaceTeamAdoptDraft(workspaceId: UUID(), panes: [first, focused], focusedPanelId: focused.panelId)
        XCTAssertEqual(draft.leaderPanelId, focused.panelId)
    }

    func testFocusingPanesKeepsEachOnceMostRecentFirstAndDropsClosedOnes() throws {
        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let first = try XCTUnwrap(workspace.focusedPanelId)
        let second = try XCTUnwrap(workspace.newTerminalSplit(from: first, orientation: .horizontal, focus: false)).id
        let third = try XCTUnwrap(workspace.newTerminalSplit(from: second, orientation: .horizontal, focus: false)).id

        workspace.focusPanel(second)
        workspace.focusPanel(third)
        workspace.focusPanel(second)
        XCTAssertEqual(Array(workspace.recentlyFocusedPanelIds.prefix(2)), [second, third])
        XCTAssertEqual(workspace.recentlyFocusedPanelIds.filter { $0 == second }.count, 1)

        XCTAssertTrue(workspace.closePanel(third, force: true))
        workspace.focusPanel(first)
        XCTAssertEqual(workspace.recentlyFocusedPanelIds, [first, second])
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
        draft.leaderPanelId = shell.panelId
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

    func testAShellThisMacsDaemonOwnsIsLocalThoughARelayShowsIt() {
        XCTAssertFalse(TerminalPanel.shellRunsOnAnotherMachine(isRemoteOrigin: true, isDaemonOwned: true))
        XCTAssertTrue(TerminalPanel.shellRunsOnAnotherMachine(isRemoteOrigin: true, isDaemonOwned: false))
        XCTAssertFalse(TerminalPanel.shellRunsOnAnotherMachine(isRemoteOrigin: false, isDaemonOwned: false))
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

    /// A daemon-owned pane is shown through a relay like another Mac's pane.
    /// Leaving it out kept every saved switch of daemon panes from re-forming
    /// after a relaunch, although its workspace came back.
    func testSavedSwitchReFormsAroundDaemonPanesButNotAnotherMachinesPane() throws {
        let daemonLeader = UUID(), daemonMember = UUID(), remote = UUID()
        let candidates = Orchestrator.workspaceTeamRestoreCandidates([
            (daemonLeader, TerminalPanel.shellRunsOnAnotherMachine(isRemoteOrigin: true, isDaemonOwned: true), "runner-leader"),
            (daemonMember, TerminalPanel.shellRunsOnAnotherMachine(isRemoteOrigin: true, isDaemonOwned: true), "runner-member"),
            (remote, TerminalPanel.shellRunsOnAnotherMachine(isRemoteOrigin: true, isDaemonOwned: false), nil),
        ])
        XCTAssertEqual(Set(candidates.keys), [daemonLeader, daemonMember])
        let record = WorkspaceTeamSwitchRecord(
            leaderPanelId: UUID(), leaderRunnerKey: "runner-leader",
            members: [.init(name: "local-1", panelId: UUID(), runnerKey: "runner-member")]
        )
        let request = try XCTUnwrap(Orchestrator.resolveWorkspaceTeamSwitch(record, workspaceId: UUID(), livePanels: candidates))
        XCTAssertEqual(request.leaderPanelId, daemonLeader)
        XCTAssertEqual(request.members.map(\.panelId), [daemonMember])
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

    // MARK: - Badge from the task alone

    func testABlockedOrFailedTaskShowsBlockedWhateverTheAgentReports() {
        typealias Badge = WorkspaceTeamPaneBadge
        XCTAssertEqual(Badge.derive(agentState: "idle", waitingInput: false, latestTaskStatus: "failed"), .blocked)
        XCTAssertEqual(Badge.derive(agentState: "idle", waitingInput: false, latestTaskStatus: "blocked"), .blocked)
        XCTAssertEqual(Badge.derive(agentState: "idle", waitingInput: true, latestTaskStatus: "failed"), .blocked)
        XCTAssertEqual(Badge.derive(agentState: "parked", waitingInput: false, latestTaskStatus: "blocked"), .blocked)
    }

    // MARK: - Restore and automatic cleanup

    private struct LiveWorkspace {
        let app: AppDelegate
        let window: NSWindow
        let manager: TabManager
        let workspace: Workspace
        let leader: UUID
        let members: [UUID]
    }

    /// A registered main window whose first workspace has a leader pane and
    /// `memberCount` more terminal panes. `cleanUp` removes the window, any
    /// team the test made for `teamWorkspaces`, and the store.
    private func liveWorkspace(memberCount: Int) throws -> LiveWorkspace {
        _ = NSApplication.shared
        let app = try XCTUnwrap(AppDelegate.shared)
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
        var members: [UUID] = []
        for _ in 0..<memberCount {
            let pane = try XCTUnwrap(workspace.newTerminalSplit(from: leader, orientation: .horizontal, focus: false))
            members.append(pane.id)
        }
        return LiveWorkspace(app: app, window: window, manager: manager, workspace: workspace, leader: leader, members: members)
    }

    private func cleanUp(_ live: LiveWorkspace, teamWorkspaces: [UUID], store: WorkspaceTeamSwitchStore, cleanStore: () -> Void) {
        let orchestrator = TeamOrchestrator.shared
        for workspaceId in teamWorkspaces {
            let teamName = Orchestrator.workspaceTeamName(for: workspaceId)
            let teamUuid = orchestrator.teams[teamName]?.teamUuid
            orchestrator.teams.removeValue(forKey: teamName)
            TeamDataStore.shared.unregisterTeam(teamName)
            TeamDataStore.shared.drainBoardIOForTests()
            if let teamUuid {
                try? FileManager.default.removeItem(
                    at: TeamDataStore.boardFileURL(teamUuid: teamUuid).deletingLastPathComponent()
                )
            }
            store.remove(for: workspaceId)
        }
        orchestrator.refreshWorkspaceTeamSwitches(store: store)
        cleanStore()
        live.app.unregisterMainWindow(live.window)
        live.window.orderOut(nil)
    }

    private func withScriptedDaemon(_ body: () throws -> Void) rethrows {
        let orchestrator = TeamOrchestrator.shared
        let previous = orchestrator.daemon
        orchestrator.daemon = ScriptedDaemon()
        defer { orchestrator.daemon = previous }
        try body()
    }

    private func record(leader: UUID, members: [UUID]) -> WorkspaceTeamSwitchRecord {
        WorkspaceTeamSwitchRecord(
            leaderPanelId: leader, leaderRunnerKey: nil,
            members: members.enumerated().map { .init(name: "local-\($0.offset + 1)", panelId: $0.element, runnerKey: nil) }
        )
    }

    /// Each window wires its board once its workspaces are restored, and each
    /// time is a new chance for a saved switch to find its workspace.
    func testRestoreSchedulesItsRetriesEachTimeAWindowIsWired() {
        let (store, cleanStore) = isolatedStore()
        defer { cleanStore() }
        var delays: [TimeInterval] = []
        let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, _ in delays.append(delay) }

        TeamOrchestrator.shared.restoreWorkspaceTeamSwitches(store: store, schedule: schedule)
        TeamOrchestrator.shared.restoreWorkspaceTeamSwitches(store: store, schedule: schedule)

        XCTAssertEqual(delays, [1, 3, 8, 1, 3, 8])
    }

    /// A saved switch comes back with its panes. The last retry drops a
    /// workspace that came back without them, and keeps one whose window is
    /// not there yet: a later window can still restore it.
    func testRestoreBringsASwitchBackAndTheLastRetryDropsOnlyWorkspacesThatCameBack() throws {
        let (store, cleanStore) = isolatedStore()
        let live = try liveWorkspace(memberCount: 1)
        let empty = live.manager.addWorkspace(select: false)
        let notYetOpen = UUID()
        defer { cleanUp(live, teamWorkspaces: [live.workspace.id, empty.id], store: store, cleanStore: cleanStore) }
        try withScriptedDaemon {
            store.save(record(leader: live.leader, members: live.members), for: live.workspace.id)
            store.save(record(leader: UUID(), members: [UUID()]), for: empty.id)
            store.save(record(leader: UUID(), members: [UUID()]), for: notYetOpen)
            let orchestrator = TeamOrchestrator.shared

            let start = Date()
            orchestrator.restoreWorkspaceTeamSwitchesNow(store: store, dropUnresolved: false, now: start)
            let teamName = Orchestrator.workspaceTeamName(for: live.workspace.id)
            XCTAssertEqual(orchestrator.teams[teamName]?.leaderPanelId, live.leader)
            XCTAssertEqual(orchestrator.teams[teamName]?.agents.compactMap(\.panelId), live.members)
            XCTAssertNotNil(store.record(for: empty.id), "an early retry keeps everything")
            XCTAssertNotNil(store.record(for: notYetOpen))

            // An earlier window's last retry, one second after this workspace
            // was first seen: its shells may still be reattaching.
            orchestrator.restoreWorkspaceTeamSwitchesNow(
                store: store, dropUnresolved: true, now: start.addingTimeInterval(1)
            )
            XCTAssertNotNil(store.record(for: empty.id), "it has not had its own retries yet")

            orchestrator.restoreWorkspaceTeamSwitchesNow(
                store: store, dropUnresolved: true, now: start.addingTimeInterval(8)
            )
            XCTAssertNil(store.record(for: empty.id), "its workspace came back without its panes")
            XCTAssertNotNil(store.record(for: notYetOpen), "its window is not there yet")
            XCTAssertNotNil(store.record(for: live.workspace.id))
            store.remove(for: notYetOpen)
        }
    }

    private func assertReleasedAfterRefresh(
        _ live: LiveWorkspace, store: WorkspaceTeamSwitchStore,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let orchestrator = TeamOrchestrator.shared
        let teamName = Orchestrator.workspaceTeamName(for: live.workspace.id)
        orchestrator.refreshWorkspaceTeamSwitches(store: store)
        XCTAssertNil(orchestrator.teams[teamName], file: file, line: line)
        XCTAssertNil(store.record(for: live.workspace.id), file: file, line: line)
        XCTAssertFalse(orchestrator.isWorkspaceTeamRefreshTimerRunning, "no switch team is left to watch", file: file, line: line)
    }

    private func enableSwitch(_ live: LiveWorkspace, store: WorkspaceTeamSwitchStore) throws {
        let request = Orchestrator.AdoptPanelsRequest(
            workspaceId: live.workspace.id, leaderPanelId: live.leader,
            members: live.members.enumerated().map { .init(panelId: $0.element, name: "local-\($0.offset + 1)") }
        )
        guard case .success = TeamOrchestrator.shared.enableWorkspaceTeam(request, tabManager: live.manager, store: store) else {
            XCTFail("enable failed")
            throw CancellationError()
        }
        XCTAssertTrue(TeamOrchestrator.shared.isWorkspaceTeamRefreshTimerRunning)
    }

    func testClosingTheLastMemberReleasesTheTeam() throws {
        let (store, cleanStore) = isolatedStore()
        let live = try liveWorkspace(memberCount: 1)
        defer { cleanUp(live, teamWorkspaces: [live.workspace.id], store: store, cleanStore: cleanStore) }
        try withScriptedDaemon {
            try enableSwitch(live, store: store)
            XCTAssertTrue(live.workspace.closePanel(live.members[0], force: true))
            assertReleasedAfterRefresh(live, store: store)
        }
    }

    func testClosingTheLeaderReleasesTheTeam() throws {
        let (store, cleanStore) = isolatedStore()
        let live = try liveWorkspace(memberCount: 2)
        defer { cleanUp(live, teamWorkspaces: [live.workspace.id], store: store, cleanStore: cleanStore) }
        try withScriptedDaemon {
            try enableSwitch(live, store: store)
            XCTAssertTrue(live.workspace.closePanel(live.leader, force: true))
            assertReleasedAfterRefresh(live, store: store)
        }
    }

    /// The window closed: no tracked pane can be found anywhere, so nothing
    /// is left for the team to stand for.
    func testLosingEveryTrackedPaneReleasesTheTeam() throws {
        let (store, cleanStore) = isolatedStore()
        let live = try liveWorkspace(memberCount: 1)
        defer { cleanUp(live, teamWorkspaces: [live.workspace.id], store: store, cleanStore: cleanStore) }
        try withScriptedDaemon {
            try enableSwitch(live, store: store)
            live.app.unregisterMainWindow(live.window)
            assertReleasedAfterRefresh(live, store: store)
        }
    }

    /// A saved switch that is not restored yet has no team, so it neither
    /// keeps the timer running nor gets released by it.
    func testTheTimerRunsOnlyWhileASwitchTeamExists() {
        let (store, cleanStore) = isolatedStore()
        defer { cleanStore() }
        let workspaceId = UUID()
        store.save(record(leader: UUID(), members: [UUID()]), for: workspaceId)

        TeamOrchestrator.shared.refreshWorkspaceTeamSwitches(store: store)

        XCTAssertFalse(TeamOrchestrator.shared.isWorkspaceTeamRefreshTimerRunning)
        XCTAssertNotNil(store.record(for: workspaceId), "a switch waiting for restore is not released")
    }

    /// Quitting closes panes and windows while the run loop still turns. The
    /// saved switch must survive that, so the next launch can restore it.
    func testQuittingDoesNotReleaseTheSwitch() throws {
        let (store, cleanStore) = isolatedStore()
        let live = try liveWorkspace(memberCount: 1)
        let wasQuitting = DaemonOwnedPanes.appIsQuitting
        defer {
            DaemonOwnedPanes.appIsQuitting = wasQuitting
            cleanUp(live, teamWorkspaces: [live.workspace.id], store: store, cleanStore: cleanStore)
        }
        try withScriptedDaemon {
            try enableSwitch(live, store: store)
            DaemonOwnedPanes.appIsQuitting = true
            live.app.unregisterMainWindow(live.window)

            TeamOrchestrator.shared.refreshWorkspaceTeamSwitches(store: store)

            XCTAssertNotNil(TeamOrchestrator.shared.teams[Orchestrator.workspaceTeamName(for: live.workspace.id)])
            XCTAssertNotNil(store.record(for: live.workspace.id))
        }
    }

    /// Tasks made over the socket (`tm-agent delegate`, `team.task.create`)
    /// live in `TeamDataStore`; the switch's off guard and badges read them.
    func testUnfinishedCountAndBadgeReadTheTeamsTaskBoard() throws {
        let (store, cleanStore) = isolatedStore()
        let live = try liveWorkspace(memberCount: 1)
        defer { cleanUp(live, teamWorkspaces: [live.workspace.id], store: store, cleanStore: cleanStore) }
        try withScriptedDaemon {
            try enableSwitch(live, store: store)
            let orchestrator = TeamOrchestrator.shared
            let teamName = Orchestrator.workspaceTeamName(for: live.workspace.id)
            let task = try XCTUnwrap(TeamDataStore.shared.createTask(
                teamName: teamName, title: "open work", assignee: "local-1"
            ))
            XCTAssertEqual(orchestrator.unfinishedTaskCount(teamName: teamName), 1)

            _ = TeamDataStore.shared.updateTask(teamName: teamName, taskId: task.id, status: "failed")
            orchestrator.refreshWorkspaceTeamSwitches(store: store)

            XCTAssertEqual(orchestrator.unfinishedTaskCount(teamName: teamName), 0)
            XCTAssertEqual(orchestrator.workspaceTeamBadge(forPanelId: live.members[0]), .blocked)
        }
    }
}
