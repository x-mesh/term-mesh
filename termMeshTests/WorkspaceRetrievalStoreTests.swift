import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class WorkspaceRetrievalStoreTests: XCTestCase {
    func test_liveActivityRowSelectionSupportsRangeAndToggleWithoutTextKit() {
        let ids = (0..<5).map { _ in UUID() }
        let first = RetrievalActivitySelection.updating(
            current: [], clicked: ids[1], ordered: ids, anchor: nil,
            extendsRange: false, toggles: false
        )
        XCTAssertEqual(first.selected, [ids[1]])

        let range = RetrievalActivitySelection.updating(
            current: first.selected, clicked: ids[3], ordered: ids, anchor: first.anchor,
            extendsRange: true, toggles: false
        )
        XCTAssertEqual(range.selected, Set(ids[1...3]))

        let toggled = RetrievalActivitySelection.updating(
            current: range.selected, clicked: ids[2], ordered: ids, anchor: range.anchor,
            extendsRange: false, toggles: true
        )
        XCTAssertEqual(toggled.selected, [ids[1], ids[3]])
    }

    func test_liveActivityPreservesErrorSeverity() {
        let suite = "WorkspaceRetrievalStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            RemoteWorkLog.sink = nil
            defaults.removePersistentDomain(forName: suite)
        }
        let store = WorkspaceRetrievalStore(workspaceID: UUID(), defaults: defaults)

        RemoteWorkLog.error("provider authentication failed")

        XCTAssertEqual(store.activity.first?.message, "provider authentication failed")
        XCTAssertEqual(store.activity.first?.severity, .error)
    }

    func test_registerPane_keepsOnePaneAndSelectsIt() {
        let suite = "WorkspaceRetrievalStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceRetrievalStore(workspaceID: UUID(), defaults: defaults)
        let pane = makePane()

        store.registerPane(pane)
        store.registerPane(pane)

        XCTAssertEqual(store.panes.count, 1)
        XCTAssertEqual(store.selectedPaneID, pane.id)
    }

    func test_presentations_keepAHiddenSidebarHidden() {
        let suite = "WorkspaceRetrievalStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspaceID = UUID()
        let store = WorkspaceRetrievalStore(workspaceID: workspaceID, defaults: defaults)

        XCTAssertEqual(store.visiblePresentations, [.sidebar])
        store.togglePresentation(.sidebar)
        let restored = WorkspaceRetrievalStore(workspaceID: workspaceID, defaults: defaults)

        XCTAssertEqual(restored.visiblePresentations, [])
    }

    func test_presentations_dropRetiredPresentationsFromStoredState() {
        let suite = "WorkspaceRetrievalStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspaceID = UUID()
        let key = "workspace.retrieval.presentations.\(workspaceID.uuidString)"

        defaults.set(["sidebar", "inspector"], forKey: key)
        XCTAssertEqual(
            WorkspaceRetrievalStore(workspaceID: workspaceID, defaults: defaults).visiblePresentations,
            [.sidebar]
        )

        // The sidebar was hidden while the removed inspector was shown.
        defaults.set(["inspector"], forKey: key)
        XCTAssertEqual(
            WorkspaceRetrievalStore(workspaceID: workspaceID, defaults: defaults).visiblePresentations,
            []
        )

        defaults.set(["drawer"], forKey: key)
        XCTAssertEqual(
            WorkspaceRetrievalStore(workspaceID: workspaceID, defaults: defaults).visiblePresentations,
            [.sidebar]
        )
    }

    func test_aShellKeptByThisMacsDaemonIsNotListedAsRemoteWork() {
        let store = WorkspaceRetrievalStore(workspaceID: UUID(), defaults: isolatedDefaults())
        let kept = makePane(onThisMac: true)
        store.registerPane(kept)

        XCTAssertTrue(store.listedPanes.isEmpty)
        store.markEnded(panelID: kept.panelID, message: "exited")
        XCTAssertEqual(store.pane(panelID: kept.panelID)?.state, .closed)
    }

    func test_onlyThisMacsPanesLeaveTheRemoteWorkList() {
        let remote = makePane()
        let kept = makePane(onThisMac: true)

        XCTAssertEqual(WorkspaceRetrievalStore.listedPanes([remote]), [remote])
        XCTAssertEqual(WorkspaceRetrievalStore.listedPanes([kept, remote]), [remote])
    }

    private func isolatedDefaults() -> UserDefaults {
        let suite = "WorkspaceRetrievalStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makePane(onThisMac: Bool = false) -> WorkspaceRemotePaneRecord {
        WorkspaceRemotePaneRecord(
            id: RemotePaneID(), panelID: UUID(), sessionID: RemoteSessionID(),
            hostLabel: "jw-server", sshTarget: "root@jw-server", title: "executor",
            remoteRoot: "/srv/project", lifetime: .temporary, bindingRole: .owned,
            state: .running, isOnThisMac: onThisMac
        )
    }
}

@MainActor
final class RemotePaneLinkTargetTests: XCTestCase {
    func testAMirrorNeverTakesALinkedPane() {
        XCTAssertFalse(Workspace.acceptsLinkedRemotePane(isSource: false, isPeerMirror: true))
        XCTAssertFalse(Workspace.acceptsLinkedRemotePane(isSource: true, isPeerMirror: true))
    }

    func testTheSourceWorkspaceIsNotItsOwnTarget() {
        XCTAssertFalse(Workspace.acceptsLinkedRemotePane(isSource: true, isPeerMirror: false))
    }

    func testAnOrdinaryWorkspaceTakesALinkedPane() {
        XCTAssertTrue(Workspace.acceptsLinkedRemotePane(isSource: false, isPeerMirror: false))
    }

    func testTargetsLeaveOutTheSource() {
        let source = Workspace()
        let other = Workspace()
        let targets = source.remotePaneLinkTargets(among: [source, other])
        XCTAssertEqual(targets.map(\.id), [other.id])
    }
}

final class RemoteAgentPaneCloseDutyTests: XCTestCase {
    /// The view that holds the surface records its close, so the
    /// session-host poller does not reopen it, and retires an ended team agent.
    func testTheOwnedViewCarriesTheCloseAndExitDuties() {
        let duties = Workspace.remoteAgentPaneCloseDuties(role: .owned)
        XCTAssertTrue(duties.notesDismissal)
        XCTAssertTrue(duties.retiresEndedAgent)
    }

    /// A linked view is an extra one: closing it must not dismiss the
    /// surface for the original, and an exit is retired once, by the original.
    func testALinkedViewCarriesNeither() {
        let duties = Workspace.remoteAgentPaneCloseDuties(role: .linked)
        XCTAssertFalse(duties.notesDismissal)
        XCTAssertFalse(duties.retiresEndedAgent)
    }
}
