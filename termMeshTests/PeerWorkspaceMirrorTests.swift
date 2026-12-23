import XCTest
import Bonsplit
import PeerProto

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class PeerWorkspaceMirrorTests: XCTestCase {

    func test_workspaceMirrorPrunePolicy_keepsOwnedWorkspace() {
        let workspaceID = UUID()
        XCTAssertFalse(
            PeerClientCoordinator.WorkspaceMirrorPrunePolicy.shouldPrune(
                isTornDown: false,
                workspaceID: workspaceID,
                contextContainsWorkspace: { $0 == workspaceID }
            )
        )
    }

    func test_workspaceMirrorPrunePolicy_prunesMissingWorkspaceAndOrphan() {
        XCTAssertTrue(
            PeerClientCoordinator.WorkspaceMirrorPrunePolicy.shouldPrune(
                isTornDown: false,
                workspaceID: nil,
                contextContainsWorkspace: { _ in false }
            )
        )

        XCTAssertTrue(
            PeerClientCoordinator.WorkspaceMirrorPrunePolicy.shouldPrune(
                isTornDown: false,
                workspaceID: UUID(),
                contextContainsWorkspace: { _ in false }
            )
        )
    }

    func test_workspaceMirrorPrunePolicy_ignoresAlreadyTornDownMirror() {
        XCTAssertFalse(
            PeerClientCoordinator.WorkspaceMirrorPrunePolicy.shouldPrune(
                isTornDown: true,
                workspaceID: nil,
                contextContainsWorkspace: { _ in false }
            )
        )
    }

    // MARK: - Layout builders

    private func leaf(_ id: UInt8, title: String = "") -> Termmesh_Peer_V1_WorkspaceLayout {
        var pane = Termmesh_Peer_V1_WorkspacePane()
        pane.surfaceID = Data([id])
        pane.title = title
        pane.cols = 80
        pane.rows = 24
        var node = Termmesh_Peer_V1_WorkspaceLayout()
        node.pane = pane
        return node
    }

    private func split(
        _ orientation: String,
        _ ratio: Double,
        id: UInt8,
        _ first: Termmesh_Peer_V1_WorkspaceLayout,
        _ second: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspaceLayout {
        var s = Termmesh_Peer_V1_WorkspaceSplit()
        s.orientation = orientation
        s.dividerPosition = ratio
        s.splitID = Data([id])
        s.first = first
        s.second = second
        var node = Termmesh_Peer_V1_WorkspaceLayout()
        node.split = s
        return node
    }

    private func workspace(_ id: UInt8) -> Termmesh_Peer_V1_Workspace {
        var workspace = Termmesh_Peer_V1_Workspace()
        workspace.workspaceID = Data([id])
        workspace.layout = leaf(id)
        return workspace
    }

    private func remotePane(
        _ id: UInt8,
        cwd: String?,
        projectRoot: String? = nil
    ) -> RemotePaneSummary {
        RemotePaneSummary(
            id: Data([id]),
            surfaceIDs: [Data([id])],
            title: "pane-\(id)",
            workingDirectoryPath: cwd,
            workingDirectoryName: cwd.flatMap { ($0 as NSString).lastPathComponent },
            projectRootPath: projectRoot,
            tabCount: 1,
            columns: 80,
            rows: 24,
            isBusy: false
        )
    }

    // MARK: - peerProjectIdentity

    func test_peerProjectIdentity_usesCommonAncestorForSiblingPaneDirectories() {
        let identity = peerProjectIdentity(for: [
            remotePane(1, cwd: "/Users/jinwoo/work/project/term-mesh/Sources"),
            remotePane(2, cwd: "/Users/jinwoo/work/project/term-mesh/termMeshTests"),
        ])

        XCTAssertEqual(identity.label, "term-mesh")
        XCTAssertFalse(identity.isUnknown)
    }

    func test_peerProjectIdentity_normalizesTrailingSlashesAndCaseForKey() {
        let a = peerProjectIdentity(for: [
            remotePane(1, cwd: "/Users/jinwoo/work/project/Term-Mesh///Sources"),
            remotePane(2, cwd: "/Users/jinwoo/work/project/Term-Mesh/Tests"),
        ])
        let b = peerProjectIdentity(for: [
            remotePane(3, cwd: "/users/jinwoo/work/project/term-mesh/src"),
            remotePane(4, cwd: "/users/jinwoo/work/project/term-mesh/tests"),
        ])

        XCTAssertEqual(a.key, b.key)
        XCTAssertEqual(a.label, "Term-Mesh")
    }

    func test_peerProjectIdentity_fallsBackToUnknownWithoutCwd() {
        let identity = peerProjectIdentity(for: [
            remotePane(1, cwd: nil),
            remotePane(2, cwd: ""),
        ])

        XCTAssertEqual(identity, .unknown)
    }

    func test_peerProjectIdentity_homeDirectoryIsNotAProject() {
        // A peer shelling in `/root` used to surface a "root" project.
        XCTAssertEqual(peerProjectIdentity(for: [remotePane(1, cwd: "/root")]), .unknown)
        XCTAssertEqual(peerProjectIdentity(for: [remotePane(2, cwd: "/Users/jinwoo")]), .unknown)
        XCTAssertEqual(peerProjectIdentity(for: [remotePane(3, cwd: "/home/ubuntu")]), .unknown)
        XCTAssertEqual(peerProjectIdentity(for: [remotePane(4, cwd: "/")]), .unknown)
    }

    func test_peerProjectIdentity_unrelatedPanesCollapseToUnknownNotTheHome() {
        let identity = peerProjectIdentity(for: [
            remotePane(1, cwd: "/root/term-mesh"),
            remotePane(2, cwd: "/root/x-kit"),
        ])

        XCTAssertEqual(identity, .unknown)
    }

    func test_peerProjectIdentity_homeChildIsAProject() {
        let identity = peerProjectIdentity(for: [remotePane(1, cwd: "/root/term-mesh")])

        XCTAssertEqual(identity.label, "term-mesh")
        XCTAssertFalse(identity.isUnknown)
    }

    /// Without a reported root, cwd alone cannot locate the project, so a
    /// lone pane in a subdirectory names that subdirectory. This is the
    /// fallback path for hosts predating `project_root`.
    func test_peerProjectIdentity_loneSubdirectoryPaneNamesTheSubdirectory() {
        let identity = peerProjectIdentity(for: [remotePane(1, cwd: "/root/term-mesh/daemon")])

        XCTAssertEqual(identity.label, "daemon")
    }

    func test_peerProjectIdentity_reportedRootBeatsTheCwdGuess() {
        let identity = peerProjectIdentity(for: [
            remotePane(1, cwd: "/root/term-mesh/daemon", projectRoot: "/root/term-mesh"),
        ])

        XCTAssertEqual(identity.label, "term-mesh")
        XCTAssertFalse(identity.isUnknown)
    }

    func test_peerProjectIdentity_rootedPanesInUnrelatedTreesDoNotCollapse() {
        // Without roots these two would share only `/root` and go unassigned.
        let identity = peerProjectIdentity(for: [
            remotePane(1, cwd: "/root/term-mesh/Sources", projectRoot: "/root/term-mesh"),
            remotePane(2, cwd: "/root/term-mesh/daemon", projectRoot: "/root/term-mesh"),
            remotePane(3, cwd: "/root/x-kit", projectRoot: "/root/x-kit"),
        ])

        XCTAssertEqual(identity.label, "term-mesh")
    }

    func test_peerProjectIdentity_rootTieGoesToTheFirstPane() {
        let identity = peerProjectIdentity(for: [
            remotePane(1, cwd: "/root/x-kit", projectRoot: "/root/x-kit"),
            remotePane(2, cwd: "/root/term-mesh", projectRoot: "/root/term-mesh"),
        ])

        XCTAssertEqual(identity.label, "x-kit")
    }

    func test_peerProjectIdentity_paneOutsideARepoFallsBackToCwd() {
        // Host reported no root for this pane (empty → nil), so the cwd
        // heuristic still applies and a bare home stays unassigned.
        XCTAssertEqual(peerProjectIdentity(for: [remotePane(1, cwd: "/root")]), .unknown)
    }

    /// The local axis feeds raw panel directories through the same entry
    /// point, so both sides must agree on what counts as a project.
    func test_projectIdentity_localPanelDirectoriesUseTheSameRules() {
        let local = projectIdentity(forWorkingDirectories: [
            "/Users/jinwoo/work/project/term-mesh",
            "/Users/jinwoo/work/project/term-mesh/daemon",
        ])
        let peer = peerProjectIdentity(for: [remotePane(1, cwd: "/root/term-mesh")])

        XCTAssertEqual(local.label, "term-mesh")
        XCTAssertEqual(local.key, peer.key)
        XCTAssertEqual(projectIdentity(forWorkingDirectories: ["/Users/jinwoo"]), .unknown)
        XCTAssertEqual(projectIdentity(forWorkingDirectories: []), .unknown)
    }

    func test_peerProjectIdentity_sameProjectAcrossHostsSharesKey() {
        // Local checkout and a peer checkout of one project must land in the
        // same group even though their absolute paths differ.
        let local = peerProjectIdentity(for: [
            remotePane(1, cwd: "/Users/jinwoo/work/project/term-mesh/Sources"),
            remotePane(2, cwd: "/Users/jinwoo/work/project/term-mesh/daemon"),
        ])
        let peer = peerProjectIdentity(for: [remotePane(3, cwd: "/root/term-mesh")])

        XCTAssertEqual(local.key, peer.key)
        XCTAssertFalse(local.isUnknown)
    }

    // MARK: - preorderLeaves / shapeHash

    func test_preorderLeaves_ordersDepthFirst() {
        let layout = split("horizontal", 0.5, id: 9,
                           leaf(1),
                           split("vertical", 0.3, id: 8, leaf(2), leaf(3)))
        let leaves = PeerWorkspaceMirrorController.preorderLeaves(layout)
        XCTAssertEqual(leaves.map { $0.surfaceID }, [Data([1]), Data([2]), Data([3])])
        XCTAssertEqual(
            PeerWorkspaceMirrorController.shapeHash(layout),
            "h(p[01],v(p[02],p[03]))"
        )
    }

    // MARK: - layoutsEquivalent

    func test_layoutsEquivalent_titleChangesAreEquivalent() {
        let a = split("horizontal", 0.5, id: 9, leaf(1, title: "old"), leaf(2))
        let b = split("horizontal", 0.5, id: 9, leaf(1, title: "new"), leaf(2))
        XCTAssertTrue(PeerWorkspaceMirrorController.layoutsEquivalent(a, b))
    }

    func test_layoutsEquivalent_dividerBeyondEpsilonDiffers() {
        let a = split("horizontal", 0.50, id: 9, leaf(1), leaf(2))
        let b = split("horizontal", 0.60, id: 9, leaf(1), leaf(2))
        XCTAssertFalse(PeerWorkspaceMirrorController.layoutsEquivalent(a, b))
        let c = split("horizontal", 0.501, id: 9, leaf(1), leaf(2))
        XCTAssertTrue(PeerWorkspaceMirrorController.layoutsEquivalent(a, c))
    }

    func test_layoutsEquivalent_leafSwapDiffers() {
        let a = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        let b = split("horizontal", 0.5, id: 9, leaf(2), leaf(1))
        XCTAssertFalse(PeerWorkspaceMirrorController.layoutsEquivalent(a, b))
    }

    // MARK: - Host tabs

    private func tabbedLeaf(active: UInt8, tabs: [UInt8]) -> Termmesh_Peer_V1_WorkspaceLayout {
        var node = leaf(active, title: "active")
        node.pane.tabs = tabs.map { id in
            var tab = Termmesh_Peer_V1_PaneTab()
            tab.surfaceID = Data([id])
            tab.title = "tab \(id)"
            return tab
        }
        return node
    }

    func test_mirroredTabs_keepsHostOrderAndTitles() {
        let tabs = PeerWorkspaceMirrorController.mirroredTabs(of: tabbedLeaf(active: 2, tabs: [1, 2, 3]).pane)
        XCTAssertEqual(tabs.map(\.surfaceID), [Data([1]), Data([2]), Data([3])])
        XCTAssertEqual(tabs.map(\.title), ["tab 1", "active", "tab 3"])
        XCTAssertEqual(tabs.map(\.cols), [80, 80, 80])
    }

    func test_mirroredTabs_hostWithoutTabsListMirrorsItsActiveTab() {
        let tabs = PeerWorkspaceMirrorController.mirroredTabs(of: leaf(7).pane)
        XCTAssertEqual(tabs.map(\.surfaceID), [Data([7])])
    }

    func test_mirroredTabs_keepsAnActiveTabMissingFromTabs() {
        let tabs = PeerWorkspaceMirrorController.mirroredTabs(of: tabbedLeaf(active: 9, tabs: [1, 1]).pane)
        XCTAssertEqual(tabs.map(\.surfaceID), [Data([1]), Data([9])])
    }

    func test_mirroredTabs_carryTheHostDaemonIDOfADaemonOwnedTab() {
        var node = tabbedLeaf(active: 2, tabs: [1, 2, 3])
        node.pane.sessionOwnerSurfaceID = Data([0xB2])
        node.pane.tabs[2].sessionOwnerSurfaceID = Data([0xB3])
        let tabs = PeerWorkspaceMirrorController.mirroredTabs(of: node.pane)
        // Keyed by the host app's id; the daemon id rides along for attach.
        XCTAssertEqual(tabs.map(\.surfaceID), [Data([1]), Data([2]), Data([3])])
        XCTAssertEqual(tabs.map(\.sessionOwnerSurfaceID), [Data(), Data([0xB2]), Data([0xB3])])
    }

    func test_sessionOwnerSpec_reachesTheDaemonTheWayTheHostIsReached() {
        let ssh = PeerPaneHostSpec.ssh(
            target: "mac-sub2", remoteSockPath: "/tmp/term-mesh-peer-501/peer.sock",
            port: 2222, identityFile: "/k"
        )
        XCTAssertEqual(
            ssh.sessionOwner(sockPath: "/var/folders/x/T/term-meshd-peer.sock"),
            .ssh(target: "mac-sub2", remoteSockPath: "/var/folders/x/T/term-meshd-peer.sock",
                 port: 2222, identityFile: "/k")
        )
        // A loopback mirror: the host is this Mac, so its daemon is local.
        XCTAssertEqual(
            PeerPaneHostSpec.direct(sockPath: "/tmp/a.sock")
                .sessionOwner(sockPath: "/tmp/d.sock", localDaemonSockPath: "/tmp/d.sock"),
            .direct(sockPath: "/tmp/d.sock")
        )
    }

    func test_sessionOwnerRekeys_movesADaemonPaneTheHostRelistedUnderANewID() {
        typealias Tab = PeerWorkspaceMirrorController.MirroredTab
        let daemonPanel = UUID(), appPanel = UUID()
        let attached: [UUID: Data] = [daemonPanel: Data([0xD1]), appPanel: Data([0x0A])]
        // The relaunched host app: new ids for both panes; the daemon id is unchanged.
        let target = [
            Tab(surfaceID: Data([0x1B]), title: "", cols: 80, rows: 24),
            Tab(surfaceID: Data([0x1D]), title: "", cols: 80, rows: 24, sessionOwnerSurfaceID: Data([0xD1])),
        ]
        let moves = PeerWorkspaceMirrorController.sessionOwnerRekeys(
            targetTabs: target,
            panelBySurfaceID: [Data([0x0D]): daemonPanel, Data([0x0A]): appPanel],
            attachedSurfaceID: { attached[$0] }
        )
        XCTAssertEqual(moves.map(\.old), [Data([0x0D])])
        XCTAssertEqual(moves.map(\.new), [Data([0x1D])])
    }

    func test_sessionOwnerRekeys_leavesMappingsTheHostStillLists() {
        typealias Tab = PeerWorkspaceMirrorController.MirroredTab
        let panel = UUID(), other = UUID()
        let owned = Tab(surfaceID: Data([0x1D]), title: "", cols: 80, rows: 24, sessionOwnerSurfaceID: Data([0xD1]))
        // Already mapped under its current id: nothing to move.
        XCTAssertTrue(PeerWorkspaceMirrorController.sessionOwnerRekeys(
            targetTabs: [owned],
            panelBySurfaceID: [Data([0x1D]): panel, Data([0x0D]): other],
            attachedSurfaceID: { _ in Data([0xD1]) }
        ).isEmpty)
        // The old id is still listed: it is not the same pane relisted.
        let stillListed = Tab(surfaceID: Data([0x0D]), title: "", cols: 80, rows: 24)
        XCTAssertTrue(PeerWorkspaceMirrorController.sessionOwnerRekeys(
            targetTabs: [owned, stillListed],
            panelBySurfaceID: [Data([0x0D]): panel],
            attachedSurfaceID: { _ in Data([0xD1]) }
        ).isEmpty)
    }

    func test_sessionOwnerSpec_isNilForADirectSocketToAnotherMac() {
        // A forwarded socket reaches the host app only; the host's daemon
        // path names nothing on this Mac.
        let forwarded = PeerPaneHostSpec.direct(sockPath: "/tmp/fwd/peer.sock")
        XCTAssertNil(forwarded.sessionOwner(
            sockPath: "/var/folders/r/T/term-meshd-peer.sock", localDaemonSockPath: "/tmp/d.sock"
        ))
        XCTAssertNil(forwarded.sessionOwner(sockPath: "/tmp/d.sock", localDaemonSockPath: ""))
    }

    func test_sessionOwnerSpec_isNilWithoutAUsableSocket() {
        let ssh = PeerPaneHostSpec.ssh(target: "h", remoteSockPath: "/tmp/d.sock", port: nil, identityFile: nil)
        XCTAssertNil(ssh.sessionOwner(sockPath: ""))
        XCTAssertNil(ssh.sessionOwner(sockPath: "relative.sock"))
        // A daemon host names itself: there is nowhere else to go.
        XCTAssertNil(ssh.sessionOwner(sockPath: "/tmp/d.sock"))
    }

    func test_mirroredSurfaceIDs_includesInactiveTabs() {
        let layout = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 1, tabs: [1, 4]), leaf(2))
        XCTAssertEqual(
            PeerWorkspaceMirrorController.mirroredSurfaceIDs(layout),
            [Data([1]), Data([4]), Data([2])]
        )
    }

    func test_withoutSurfaces_foldsASplitWhoseOnlyLeafTheHostRefused() {
        // A | (B / D), D refused: the split under it folds into B.
        let layout = split("horizontal", 0.5, id: 9, leaf(1), split("vertical", 0.5, id: 8, leaf(2), leaf(3)))
        let kept = PeerWorkspaceMirrorController.withoutSurfaces([Data([3])], in: layout)
        XCTAssertEqual(kept.map(PeerWorkspaceMirrorController.mirroredSurfaceIDs), [Data([1]), Data([2])])
        XCTAssertEqual(kept?.split.splitID, Data([9]))
        XCTAssertEqual(kept?.split.second.pane.surfaceID, Data([2]))
    }

    func test_withoutSurfaces_keepsAPaneUnderItsLiveTabWhenItsActiveTabIsRefused() {
        let kept = PeerWorkspaceMirrorController.withoutSurfaces([Data([2])], in: tabbedLeaf(active: 2, tabs: [1, 2, 3]))
        XCTAssertEqual(kept?.pane.surfaceID, Data([1]))
        XCTAssertEqual(kept?.pane.title, "tab 1")
        XCTAssertEqual(kept?.pane.tabs.map(\.surfaceID), [Data([1]), Data([3])])
    }

    func test_withoutSurfaces_dropsAPaneWithNothingLeftAndKeepsAnUnrefusedLayout() {
        XCTAssertNil(PeerWorkspaceMirrorController.withoutSurfaces([Data([7])], in: leaf(7)))
        XCTAssertNil(PeerWorkspaceMirrorController.withoutSurfaces([Data([1]), Data([2])], in: tabbedLeaf(active: 1, tabs: [1, 2])))
        let layout = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        XCTAssertEqual(PeerWorkspaceMirrorController.withoutSurfaces([], in: layout), layout)
        XCTAssertEqual(PeerWorkspaceMirrorController.withoutSurfaces([Data([5])], in: layout), layout)
    }

    func test_stillRefused_asksAgainForAPaneListedUnderItsDaemonShell() {
        // Refused by the host app while the pane waited for its daemon shell.
        let refused = [Data([3]): Data()]
        XCTAssertEqual(PeerWorkspaceMirrorController.stillRefused(refused, in: leaf(3)), refused)
        var adopted = leaf(3)
        adopted.pane.sessionOwnerSurfaceID = Data([0x2A])
        let layout = split("horizontal", 0.5, id: 9, leaf(1), adopted)
        XCTAssertEqual(PeerWorkspaceMirrorController.stillRefused(refused, in: layout), [:])
    }

    func test_stillRefused_keepsADaemonShellTheDaemonRefused() {
        var gone = leaf(3)
        gone.pane.sessionOwnerSurfaceID = Data([0x2A])
        let refused = [Data([3]): Data([0x2A])]
        XCTAssertEqual(PeerWorkspaceMirrorController.stillRefused(refused, in: gone), refused)
        XCTAssertEqual(PeerWorkspaceMirrorController.stillRefused(refused, in: leaf(1)), [:])
    }

    func test_allTargetLeavesMapped_requiresInactiveTabs() {
        let leaves = PeerWorkspaceMirrorController.preorderLeaves(tabbedLeaf(active: 1, tabs: [1, 4]))
        XCTAssertFalse(
            PeerWorkspaceMirrorController.allTargetLeavesMapped(leaves, panelBySurfaceID: [Data([1]): UUID()])
        )
        XCTAssertTrue(
            PeerWorkspaceMirrorController.allTargetLeavesMapped(
                leaves, panelBySurfaceID: [Data([1]): UUID(), Data([4]): UUID()]
            )
        )
    }

    func test_layoutsEquivalent_addedBackgroundTabDiffers() {
        // The active tab is unchanged, so comparing only `surface_id` would
        // swallow the new tab without a reconcile.
        let a = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 1, tabs: [1]), leaf(2))
        let b = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 1, tabs: [1, 5]), leaf(2))
        XCTAssertFalse(PeerWorkspaceMirrorController.layoutsEquivalent(a, b))
        XCTAssertFalse(PeerWorkspaceMirrorController.isDividerOnlyDelta(a, b))
        XCTAssertFalse(PeerWorkspaceMirrorController.isSelectionOnlyDelta(a, b))
    }

    func test_selectionOnlyDelta_switchToAnExistingTab() {
        let a = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 1, tabs: [1, 5]), leaf(2))
        let b = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 5, tabs: [1, 5]), leaf(2))
        XCTAssertTrue(PeerWorkspaceMirrorController.isSelectionOnlyDelta(a, b))
        XCTAssertFalse(PeerWorkspaceMirrorController.isDividerOnlyDelta(a, b))
    }

    func test_selectionOnlyDelta_newActiveTabIsStructural() {
        // A tab opened on the host becomes active at once (both host kinds),
        // so the new active surface has no local panel yet.
        let a = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 1, tabs: [1]), leaf(2))
        let b = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 5, tabs: [1, 5]), leaf(2))
        XCTAssertFalse(PeerWorkspaceMirrorController.isSelectionOnlyDelta(a, b))
    }

    func test_selectionOnlyDelta_identicalLayoutIsNot() {
        let a = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 1, tabs: [1, 5]), leaf(2))
        XCTAssertFalse(PeerWorkspaceMirrorController.isSelectionOnlyDelta(a, a))
    }

    func test_selectionOnlyDelta_changedSplitIdIsNot() {
        // The fast path skips B5, so a new split id would leave
        // hostSplitToLocal keyed by the old one.
        let a = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 1, tabs: [1, 5]), leaf(2))
        let b = split("horizontal", 0.5, id: 7, tabbedLeaf(active: 5, tabs: [1, 5]), leaf(2))
        XCTAssertFalse(PeerWorkspaceMirrorController.isSelectionOnlyDelta(a, b))
    }

    func test_activationNeedsRequest_switchBackBeforeConfirmationIsSent() {
        let x = Data([1]), a = Data([2])
        // Host on X; the user picked A, whose request is unconfirmed.
        XCTAssertTrue(PeerWorkspaceMirrorController.activationNeedsRequest(selected: a, hostActive: x, pending: nil))
        // Switching back to X must be sent, or the host ends on A.
        XCTAssertTrue(PeerWorkspaceMirrorController.activationNeedsRequest(selected: x, hostActive: x, pending: a))
        // Re-selecting the confirmed active tab with nothing outstanding sends nothing.
        XCTAssertFalse(PeerWorkspaceMirrorController.activationNeedsRequest(selected: x, hostActive: x, pending: nil))
        // Re-selecting an unconfirmed pick resends it: the first request may
        // have failed, or its confirming push may be lost.
        XCTAssertTrue(PeerWorkspaceMirrorController.activationNeedsRequest(selected: a, hostActive: x, pending: a))
    }

    // MARK: - Focus after a split this viewer requested

    func test_splitAddedSurface_findsNewSiblingOfSource() {
        let layout = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        XCTAssertEqual(
            PeerWorkspaceMirrorController.splitAddedSurface(source: Data([1]), known: [Data([1])], in: layout),
            Data([2])
        )
    }

    func test_splitAddedSurface_findsNewPaneInsertedBeforeSource() {
        let layout = split("vertical", 0.5, id: 9, leaf(2), leaf(1))
        XCTAssertEqual(
            PeerWorkspaceMirrorController.splitAddedSurface(source: Data([1]), known: [Data([1])], in: layout),
            Data([2])
        )
    }

    func test_splitAddedSurface_findsNestedSplitOfSource() {
        let layout = split("horizontal", 0.5, id: 9,
                           leaf(3),
                           split("vertical", 0.5, id: 8, leaf(1), leaf(4)))
        XCTAssertEqual(
            PeerWorkspaceMirrorController.splitAddedSurface(source: Data([1]), known: [Data([1]), Data([3])], in: layout),
            Data([4])
        )
    }

    func test_splitAddedSurface_matchesSourceHeldAsInactiveTab() {
        let layout = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 5, tabs: [1, 5]), leaf(2))
        XCTAssertEqual(
            PeerWorkspaceMirrorController.splitAddedSurface(source: Data([1]), known: [Data([1]), Data([5])], in: layout),
            Data([2])
        )
    }

    func test_splitAddedSurface_ignoresKnownSibling() {
        let layout = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        XCTAssertNil(
            PeerWorkspaceMirrorController.splitAddedSurface(source: Data([1]), known: [Data([1]), Data([2])], in: layout)
        )
    }

    func test_splitAddedSurface_ignoresNewPaneAwayFromSource() {
        // Another viewer split pane 3; this viewer's split of pane 1 has not arrived.
        let layout = split("horizontal", 0.5, id: 9,
                           leaf(1),
                           split("vertical", 0.5, id: 8, leaf(3), leaf(4)))
        XCTAssertNil(
            PeerWorkspaceMirrorController.splitAddedSurface(source: Data([1]), known: [Data([1]), Data([3])], in: layout)
        )
    }

    func test_splitAddedSurface_twoSplitsOfOneSourceInOnePush_oldestTakesOuterPane() {
        // Pane 1 split twice: the first split's pane 2 now hangs one level up.
        let layout = split("horizontal", 0.5, id: 9, split("horizontal", 0.5, id: 8, leaf(1), leaf(3)), leaf(2))
        XCTAssertEqual(
            PeerWorkspaceMirrorController.splitAddedSurface(source: Data([1]), known: [Data([1])], in: layout),
            Data([2])
        )
        XCTAssertEqual(
            PeerWorkspaceMirrorController.splitAddedSurface(source: Data([1]), known: [Data([1]), Data([2])], in: layout),
            Data([3])
        )
    }

    private func pendingSplit(_ source: UInt8, known: [UInt8], at time: TimeInterval) -> PeerWorkspaceMirrorController.PendingSplitFocus {
        PeerWorkspaceMirrorController.PendingSplitFocus(
            source: Data([source]),
            known: Set(known.map { Data([$0]) }),
            requestedAt: Date(timeIntervalSince1970: time)
        )
    }

    func test_resolveSplitFocus_burstAcrossTwoPushesFocusesEachNewPane() {
        let pending = [pendingSplit(1, known: [1], at: 100), pendingSplit(1, known: [1], at: 100.1)]
        let now = Date(timeIntervalSince1970: 101)
        let first = PeerWorkspaceMirrorController.resolveSplitFocus(
            pending: pending,
            layout: split("horizontal", 0.5, id: 9, leaf(1), leaf(2)),
            now: now,
            isMapped: { _ in true }
        )
        XCTAssertEqual(first.focus, Data([2]))
        XCTAssertEqual(first.remaining.count, 1)
        XCTAssertTrue(first.remaining[0].known.contains(Data([2])))

        let second = PeerWorkspaceMirrorController.resolveSplitFocus(
            pending: first.remaining,
            layout: split("horizontal", 0.5, id: 9, split("horizontal", 0.5, id: 8, leaf(1), leaf(3)), leaf(2)),
            now: now,
            isMapped: { _ in true }
        )
        XCTAssertEqual(second.focus, Data([3]))
        XCTAssertTrue(second.remaining.isEmpty)
    }

    func test_resolveSplitFocus_burstInOnePushFocusesNewestPane() {
        let resolved = PeerWorkspaceMirrorController.resolveSplitFocus(
            pending: [pendingSplit(1, known: [1], at: 100), pendingSplit(1, known: [1], at: 100.1)],
            layout: split("horizontal", 0.5, id: 9, split("horizontal", 0.5, id: 8, leaf(1), leaf(3)), leaf(2)),
            now: Date(timeIntervalSince1970: 101),
            isMapped: { _ in true }
        )
        XCTAssertEqual(resolved.focus, Data([3]))
        XCTAssertTrue(resolved.remaining.isEmpty)
    }

    func test_resolveSplitFocus_olderUnmappedPaneDoesNotBlockNewerPane() {
        let resolved = PeerWorkspaceMirrorController.resolveSplitFocus(
            pending: [pendingSplit(1, known: [1], at: 100), pendingSplit(1, known: [1], at: 100.1)],
            layout: split("horizontal", 0.5, id: 9, split("horizontal", 0.5, id: 8, leaf(1), leaf(3)), leaf(2)),
            now: Date(timeIntervalSince1970: 101),
            isMapped: { $0 != Data([2]) }
        )
        XCTAssertEqual(resolved.focus, Data([3]))
        XCTAssertTrue(resolved.remaining.isEmpty)
    }

    func test_resolveSplitFocus_newerUnmappedPaneStaysPendingPastOlderClaim() {
        let resolved = PeerWorkspaceMirrorController.resolveSplitFocus(
            pending: [pendingSplit(1, known: [1], at: 100), pendingSplit(1, known: [1], at: 100.1)],
            layout: split("horizontal", 0.5, id: 9, split("horizontal", 0.5, id: 8, leaf(1), leaf(3)), leaf(2)),
            now: Date(timeIntervalSince1970: 101),
            isMapped: { $0 != Data([3]) }
        )
        XCTAssertEqual(resolved.focus, Data([2]))
        XCTAssertEqual(resolved.remaining.count, 1)
        XCTAssertEqual(resolved.remaining.first?.known, [Data([1]), Data([2])])
    }

    func test_resolveSplitFocus_unmappedPaneStaysPending() {
        let resolved = PeerWorkspaceMirrorController.resolveSplitFocus(
            pending: [pendingSplit(1, known: [1], at: 100)],
            layout: split("horizontal", 0.5, id: 9, leaf(1), leaf(2)),
            now: Date(timeIntervalSince1970: 101),
            isMapped: { _ in false }
        )
        XCTAssertNil(resolved.focus)
        XCTAssertEqual(resolved.remaining.count, 1)
    }

    func test_resolveSplitFocus_expiredRequestIsDropped() {
        let resolved = PeerWorkspaceMirrorController.resolveSplitFocus(
            pending: [pendingSplit(1, known: [1], at: 100)],
            layout: split("horizontal", 0.5, id: 9, leaf(1), leaf(2)),
            now: Date(timeIntervalSince1970: 100 + PeerWorkspaceMirrorController.splitFocusLifetime),
            isMapped: { _ in true }
        )
        XCTAssertNil(resolved.focus)
        XCTAssertTrue(resolved.remaining.isEmpty)
    }

    func test_splitAddedSurface_singlePaneHasNoAddition() {
        XCTAssertNil(
            PeerWorkspaceMirrorController.splitAddedSurface(source: Data([1]), known: [], in: leaf(1))
        )
    }

    func test_unsettledActivations_dropOnlyPanesWhoseActiveMoved() {
        let pending: [Data: Data] = [Data([1]): Data([2]), Data([3]): Data([4])]
        XCTAssertEqual(
            PeerWorkspaceMirrorController.unsettledActivations(pending, hostActives: [Data([2]), Data([3])]),
            [Data([3]): Data([4])]
        )
    }

    func test_selectionOnlyDelta_dividerMoveIsNot() {
        let a = split("horizontal", 0.5, id: 9, tabbedLeaf(active: 1, tabs: [1, 5]), leaf(2))
        let b = split("horizontal", 0.7, id: 9, tabbedLeaf(active: 5, tabs: [1, 5]), leaf(2))
        XCTAssertFalse(PeerWorkspaceMirrorController.isSelectionOnlyDelta(a, b))
    }

    // MARK: - isDividerOnlyDelta

    func test_dividerOnlyDelta_positive() {
        let a = split("horizontal", 0.5, id: 9, leaf(1), split("vertical", 0.5, id: 8, leaf(2), leaf(3)))
        let b = split("horizontal", 0.7, id: 9, leaf(1), split("vertical", 0.2, id: 8, leaf(2), leaf(3)))
        XCTAssertTrue(PeerWorkspaceMirrorController.isDividerOnlyDelta(a, b))
    }

    func test_dividerOnlyDelta_structuralChangeIsNot() {
        let a = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        let b = split("horizontal", 0.5, id: 9, leaf(1), split("vertical", 0.5, id: 8, leaf(2), leaf(3)))
        XCTAssertFalse(PeerWorkspaceMirrorController.isDividerOnlyDelta(a, b))
    }

    func test_dividerOnlyDelta_activeTabChangeIsNot() {
        // The leaf's surface_id changed to a surface the pane never listed,
        // so there is no local panel to select — not divider-only.
        let a = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        let b = split("horizontal", 0.5, id: 9, leaf(1), leaf(4))
        XCTAssertFalse(PeerWorkspaceMirrorController.isDividerOnlyDelta(a, b))
    }

    func test_dividerOnlyDelta_requiresStableSplitIds() {
        // Empty split ids can't drive the fast path's split map.
        var a = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        var b = split("horizontal", 0.7, id: 9, leaf(1), leaf(2))
        a.split.splitID = Data()
        b.split.splitID = Data()
        XCTAssertFalse(PeerWorkspaceMirrorController.isDividerOnlyDelta(a, b))
    }

    // MARK: - allTargetLeavesMapped (P2-1: fast-path retry guard)

    func test_allTargetLeavesMapped_trueWhenEveryLeafHasAPanel() {
        let layout = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        let leaves = PeerWorkspaceMirrorController.preorderLeaves(layout)
        let panelBySurfaceID: [Data: UUID] = [
            Data([1]): UUID(),
            Data([2]): UUID(),
        ]
        XCTAssertTrue(
            PeerWorkspaceMirrorController.allTargetLeavesMapped(leaves, panelBySurfaceID: panelBySurfaceID)
        )
    }

    func test_allTargetLeavesMapped_falseWhenALeafAttachIsMissing() {
        // Mirrors a leaf whose PeerPaneSession.attach() failed on a
        // prior reconcile pass: it never made it into panelBySurfaceID,
        // so the fast paths must not treat this layout as fully applied.
        let layout = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        let leaves = PeerWorkspaceMirrorController.preorderLeaves(layout)
        let panelBySurfaceID: [Data: UUID] = [Data([1]): UUID()]
        XCTAssertFalse(
            PeerWorkspaceMirrorController.allTargetLeavesMapped(leaves, panelBySurfaceID: panelBySurfaceID)
        )
    }

    func test_allTargetLeavesMapped_trueForEmptyLeaves() {
        XCTAssertTrue(
            PeerWorkspaceMirrorController.allTargetLeavesMapped([], panelBySurfaceID: [:])
        )
    }

    // MARK: - reconnect workspace identity adoption

    @MainActor
    func test_matchedWorkspaceIdentity_adoptsChangedIDForSingleWorkspaceReconnect() {
        let match = PeerWorkspaceMirrorController.matchedWorkspaceIdentity(
            [workspace(9)],
            currentID: Data([1])
        )

        XCTAssertEqual(match?.workspace.workspaceID, Data([9]))
        XCTAssertEqual(match?.adoptedID, Data([9]))
    }

    @MainActor
    func test_matchedWorkspaceIdentity_doesNotAdoptForeignIDWithMultipleWorkspaces() {
        let match = PeerWorkspaceMirrorController.matchedWorkspaceIdentity(
            [workspace(8), workspace(9)],
            currentID: Data([1])
        )

        XCTAssertNil(match)
    }

    @MainActor
    func test_workspaceIDAliases_preservesOldIDWhenAdoptingReconnectID() {
        let oldID = Data([1])
        let newID = Data([9])

        let aliases = PeerWorkspaceMirrorController.workspaceIDAliases(
            [oldID],
            adopting: newID
        )

        XCTAssertEqual(aliases, [oldID, newID])
    }

    @MainActor
    func test_matchesHostWorkspaceID_acceptsCachedAndCurrentIDsForDedupe() {
        let oldID = Data([1])
        let currentID = Data([9])
        let aliases: Set<Data> = [oldID, currentID]

        XCTAssertTrue(
            PeerWorkspaceMirrorController.matchesHostWorkspaceID(oldID, aliases: aliases)
        )
        XCTAssertTrue(
            PeerWorkspaceMirrorController.matchesHostWorkspaceID(currentID, aliases: aliases)
        )
        XCTAssertFalse(
            PeerWorkspaceMirrorController.matchesHostWorkspaceID(Data([8]), aliases: aliases)
        )
    }

    // MARK: - walkParallelSplits mismatch detection

    func test_walkParallelSplits_flagsShapeMismatch() {
        let host = split("horizontal", 0.5, id: 9, leaf(1), leaf(2))
        // Local tree is a bare pane — shape diverged.
        let local = ExternalTreeNode.pane(
            ExternalPaneNode(
                id: UUID().uuidString,
                frame: PixelRect(x: 0, y: 0, width: 100, height: 100),
                tabs: [],
                selectedTabId: nil
            )
        )
        var mismatch = false
        var visited = 0
        PeerWorkspaceMirrorController.walkParallelSplits(
            host: host, local: local,
            visit: { _, _ in visited += 1 },
            onMismatch: { mismatch = true }
        )
        XCTAssertTrue(mismatch)
        XCTAssertEqual(visited, 0)
    }

    // MARK: - receiveLoopAction (t5: WorkspaceRemoved mirror routing)

    func test_receiveLoopAction_appliesLayoutForOwnWorkspace() {
        let hostID = Data([1])
        let layout = leaf(1)
        let action = PeerWorkspaceMirrorController.receiveLoopAction(
            for: .workspaceLayoutChanged(workspaceID: hostID, layout: layout),
            hostWorkspaceID: hostID
        )
        XCTAssertEqual(action, .applyLayout(layout))
    }

    func test_receiveLoopAction_ignoresLayoutForForeignWorkspace() {
        let hostID = Data([1])
        let action = PeerWorkspaceMirrorController.receiveLoopAction(
            for: .workspaceLayoutChanged(workspaceID: Data([2]), layout: leaf(1)),
            hostWorkspaceID: hostID
        )
        XCTAssertEqual(action, .ignore)
    }

    func test_receiveLoopAction_hostDisconnectGoodbyeStopsInsteadOfReconnecting() {
        let hostID = Data([1])
        XCTAssertEqual(
            PeerWorkspaceMirrorController.receiveLoopAction(
                for: .goodbye(reason: PeerGoodbyeReason.disconnectedByHost),
                hostWorkspaceID: hostID
            ),
            .disconnectedByHost
        )
        XCTAssertEqual(
            PeerWorkspaceMirrorController.receiveLoopAction(
                for: .goodbye(reason: "shutting down"),
                hostWorkspaceID: hostID
            ),
            .lost(reason: "host closed connection: shutting down")
        )
    }

    @MainActor
    func test_hostDisconnect_cancelsAReconnectInProgressAndLabelsTheWorkspace() async throws {
        let spec = PeerPaneHostSpec.direct(sockPath: "/tmp/psp-unit-\(getpid())-host-disconnect.sock")
        let lease = try await PeerPaneHostRegistry.shared.acquire(spec)
        let workspace = Workspace(title: "mirror")
        let mirror = PeerWorkspaceMirrorController(
            workspace: workspace, lease: lease, spec: spec,
            hostWorkspaceID: Data([1]), hostWorkspaceTitle: "remote-ws"
        )
        defer { mirror.teardown() }

        mirror.handleConnectionLost(reason: "socket dropped")
        XCTAssertTrue(mirror.debugHasReconnectTask, "an ordinary loss reconnects by itself")
        XCTAssertTrue(workspace.title.hasSuffix("— reconnecting…"))

        mirror.handleDisconnectedByHost()
        XCTAssertFalse(mirror.debugHasReconnectTask, "the host ended it, so nothing reconnects")
        XCTAssertFalse(mirror.subscriptionAlive)
        XCTAssertTrue(workspace.title.hasSuffix("— disconnected by host"), workspace.title)
    }

    func test_receiveLoopAction_marksHostGoneForOwnWorkspaceRemoved() {
        let hostID = Data([1])
        let action = PeerWorkspaceMirrorController.receiveLoopAction(
            for: .workspaceRemoved(workspaceID: hostID),
            hostWorkspaceID: hostID
        )
        XCTAssertEqual(action, .hostGone)
    }

    func test_receiveLoopAction_ignoresForeignWorkspaceRemoved() {
        // A DeleteWorkspaceRequest against some OTHER workspace on the same
        // host must not tear down this mirror.
        let hostID = Data([1])
        let action = PeerWorkspaceMirrorController.receiveLoopAction(
            for: .workspaceRemoved(workspaceID: Data([9])),
            hostWorkspaceID: hostID
        )
        XCTAssertEqual(action, .ignore)
    }

    func test_receiveLoopAction_goodbyeIsAlwaysLost() {
        let action = PeerWorkspaceMirrorController.receiveLoopAction(
            for: .goodbye(reason: "bye"),
            hostWorkspaceID: Data([1])
        )
        XCTAssertEqual(action, .lost(reason: "host closed connection: bye"))
    }

    func test_receiveLoopAction_ignoresOtherMessages() {
        let action = PeerWorkspaceMirrorController.receiveLoopAction(
            for: .other,
            hostWorkspaceID: Data([1])
        )
        XCTAssertEqual(action, .ignore)
    }

    // MARK: - partitionForReconnect (keeping panes whose relay recovered)

    /// A pane's own relay reconnects independently of the mirror's layout
    /// subscription and usually finishes first, so a mirror reconnect used to
    /// discard panes that were already working — a fresh helper process and
    /// Ghostty surface for each, and the live one closed. These pin which
    /// side of the split each pane lands on.
    ///
    /// The split is three-way and must stay that way. A two-way keep/respawn
    /// rule has to answer "recovered?" with a single predicate, and the only
    /// one available (`isRelayStarted`) latches at the first successful start
    /// — so it keeps dead panes as readily as live ones, and a kept mapping
    /// now survives the reconnect that used to give the dead one a fresh
    /// attach.

    func test_partitionForReconnect_keepsOnlyLivePanes() {
        let live = UUID()
        let ended = UUID()
        let split = PeerWorkspaceMirrorController.partitionForReconnect(
            panelBySurfaceID: [Data([1]): live, Data([2]): ended],
            classify: { $0 == live ? .keep : .respawn }
        )
        XCTAssertEqual(split.keep, [Data([1]): live])
        XCTAssertEqual(split.respawn, [Data([2]): ended])
        XCTAssertTrue(split.watch.isEmpty)
    }

    func test_partitionForReconnect_allLiveRespawnsNothing() {
        // The case the change exists for: every pane came back on its own,
        // so the reconnect should cost nothing at all.
        let a = UUID(), b = UUID()
        let split = PeerWorkspaceMirrorController.partitionForReconnect(
            panelBySurfaceID: [Data([1]): a, Data([2]): b],
            classify: { _ in .keep }
        )
        XCTAssertEqual(split.keep.count, 2)
        XCTAssertTrue(split.watch.isEmpty)
        XCTAssertTrue(split.respawn.isEmpty)
    }

    func test_partitionForReconnect_reconnectingPanesAreWatchedNotKeptOutright() {
        // A pane mid-reconnect is worth keeping — respawning it throws away a
        // recovery already in flight — but its retry loop is uncapped, so it
        // must land somewhere the grace deadline can find it. Folding it into
        // `keep` is what would leave a pane blank forever.
        let recovering = UUID()
        let split = PeerWorkspaceMirrorController.partitionForReconnect(
            panelBySurfaceID: [Data([1]): recovering],
            classify: { _ in .watch }
        )
        XCTAssertTrue(split.keep.isEmpty)
        XCTAssertEqual(split.watch, [Data([1]): recovering])
        XCTAssertTrue(split.respawn.isEmpty)
    }

    func test_partitionForReconnect_noneKeptOrWatchedFallsBackToFullWipe() {
        // Degenerate case, and the caller reads it as its signal to fall back
        // to the full wipe. A pane still `.pending` or `.starting` lands here
        // on purpose: respawning it wastes work, whereas keeping one that
        // never comes up leaves the user a pane that does nothing.
        let split = PeerWorkspaceMirrorController.partitionForReconnect(
            panelBySurfaceID: [Data([1]): UUID(), Data([2]): UUID()],
            classify: { _ in .respawn }
        )
        XCTAssertTrue(split.keep.isEmpty)
        XCTAssertTrue(split.watch.isEmpty)
        XCTAssertEqual(split.respawn.count, 2)
    }

    func test_partitionForReconnect_everyPaneLandsOnExactlyOneSide() {
        // No mapping may be dropped on the floor: one lost here is a pane
        // that is never respawned and never closed — a ghost tab holding a
        // relay helper process open.
        let panels = (0..<6).map { _ in UUID() }
        var map: [Data: UUID] = [:]
        for (index, panel) in panels.enumerated() {
            map[Data([UInt8(index)])] = panel
        }
        let dispositions: [PeerWorkspaceMirrorController.ReconnectDisposition] =
            [.keep, .watch, .respawn]
        let split = PeerWorkspaceMirrorController.partitionForReconnect(
            panelBySurfaceID: map,
            classify: { panelId in
                dispositions[panels.firstIndex(of: panelId)! % dispositions.count]
            }
        )
        XCTAssertEqual(
            split.keep.count + split.watch.count + split.respawn.count,
            map.count
        )
        let keys = [Set(split.keep.keys), Set(split.watch.keys), Set(split.respawn.keys)]
        for (i, a) in keys.enumerated() {
            for b in keys[(i + 1)...] {
                XCTAssertTrue(a.isDisjoint(with: b))
            }
        }
    }

    func test_partitionForReconnect_emptyMapIsEmptyOnEverySide() {
        let split = PeerWorkspaceMirrorController.partitionForReconnect(
            panelBySurfaceID: [:],
            classify: { _ in .keep }
        )
        XCTAssertTrue(split.keep.isEmpty)
        XCTAssertTrue(split.watch.isEmpty)
        XCTAssertTrue(split.respawn.isEmpty)
    }

    func test_recoveringPaneGraceIsBoundedAndShorterThanTheMirrorRetryCadence() {
        // The grace exists only because `PeerRelaySession`'s owned retry loop
        // is uncapped: "reconnecting" is a state a pane can hold forever, so
        // an unbounded grace is the same permanent blank pane by another
        // name. It must also stay under the subscription's own 30s reconnect
        // cadence, or a flapping mirror would re-arm the deadline before it
        // ever fires and the net would never catch anything.
        XCTAssertGreaterThan(PeerWorkspaceMirrorController.recoveringPaneGraceSeconds, 0)
        XCTAssertLessThan(PeerWorkspaceMirrorController.recoveringPaneGraceSeconds, 30)
    }

    func test_recoveringPaneGraceDoesNotCountSystemSleep() {
        // A continuous clock let a Mac that slept inside the window wake with
        // the deadline already past and respawn six panes 13s before their own
        // reconnects landed.
        XCTAssertTrue(
            type(of: PeerWorkspaceMirrorController.recoveringPaneGraceClock) == SuspendingClock.self
        )
    }

    // MARK: - orphan sweep

    func test_orphanedSurfaceIDs_reportsMappingsWhoseRelayEnded() {
        // The sweep's caller closes what it unmaps when the PANEL still
        // exists. This pins the half that decides which mappings reach that
        // code at all.
        let gone = UUID()
        let alive = UUID()
        let orphaned = PeerWorkspaceMirrorController.orphanedSurfaceIDs(
            panelBySurfaceID: [Data([1]): gone, Data([2]): alive],
            livePanelIDs: [alive]
        )
        XCTAssertEqual(orphaned, [Data([1])])
    }

    func test_ghostPanelIDs_areMirrorPanelsNeitherMappedNorQueued() {
        let mapped = UUID(), queued = UUID(), ghost = UUID(), gone = UUID(), movedIn = UUID()
        let ghosts = PeerWorkspaceMirrorController.ghostPanelIDs(
            everMapped: [mapped, queued, ghost, gone],
            existing: [mapped, queued, ghost, movedIn],
            panelBySurfaceID: [Data([1]): mapped],
            pendingStale: [queued]
        )
        XCTAssertEqual(ghosts, [ghost], "a queued panel is B3b's, a panel the mirror never mapped is not its to close")
    }

    func test_forwardsClose_forMappedAndQueuedPanelsButNotGhosts() {
        // A ghost still points at a live host surface that a mapped pane
        // shows too, so forwarding its close would close that surface.
        let mapped = UUID(), queued = UUID(), ghost = UUID()
        let map = [Data([1]): mapped]
        func forwards(_ id: UUID) -> Bool {
            PeerWorkspaceMirrorController.forwardsClose(panelId: id, panelBySurfaceID: map, pendingStale: [queued])
        }
        XCTAssertTrue(forwards(mapped))
        XCTAssertTrue(forwards(queued))
        XCTAssertFalse(forwards(ghost))
    }

    func test_orphanedSurfaceIDs_keepsEveryMappingWhenAllPanelsAreLive() {
        let a = UUID(), b = UUID()
        XCTAssertTrue(
            PeerWorkspaceMirrorController.orphanedSurfaceIDs(
                panelBySurfaceID: [Data([1]): a, Data([2]): b],
                livePanelIDs: [a, b]
            ).isEmpty
        )
    }
}

/// Deterministic coverage for the P9.2 gap heal's debounce/throttle timing
/// in `RelayResizeCoalescer`.
///
/// R3 (peer-relay-bulk-loss) moved the heal *action* out of this actor: it
/// used to nudge the remote terminal size directly (shrink one column, then
/// restore, so the host SIGWINCHes the child and it redraws); now it invokes
/// the `onHeal` closure supplied by `PeerRelaySession`, which performs a
/// resume re-attach instead. This actor still owns exactly when a heal
/// fires — one trailing-debounce heal once a burst settles, or periodic
/// throttle heals while drops stream with no lull (the slow-network case) —
/// which stays impractical to verify through the flaky live workspace-mirror
/// path, so it's exercised directly here via the `onHeal` callback rather
/// than by counting `Resize` frames.
final class RelayResumeTransitionGateTests: XCTestCase {
    private actor GenerationHealRecorder {
        private var reasons: [String] = []

        func record(_ reason: String) { reasons.append(reason) }
        func all() -> [String] { reasons }
    }

    /// Reconnect replaces the session wholesale, so a transition that was in
    /// flight when the transport died must not keep suppressing output — the
    /// bytes it was holding for belong to a stream that no longer exists.
    func testResetClearsAnInFlightTransition() {
        let gate = RelayResumeTransitionGate()
        let transition = gate.begin()
        XCTAssertEqual(gate.route(endWireSeq: 5, data: Data("held".utf8)), .suppress)

        gate.reset()

        XCTAssertEqual(gate.route(endWireSeq: 1, data: Data("new".utf8)), .forward(Data("new".utf8)))
        XCTAssertEqual(gate.currentWireSeq(), 1)
        XCTAssertNil(gate.abort(transition), "the stale transition must no longer control the gate")
        XCTAssertFalse(gate.commit(transition))
    }

    func testResetClearsACommittedTransition() {
        let gate = RelayResumeTransitionGate()
        let transition = gate.begin()
        XCTAssertTrue(gate.commit(transition))
        XCTAssertEqual(gate.route(endWireSeq: 2, data: Data("x".utf8)), .suppress)

        gate.reset()

        XCTAssertEqual(gate.route(endWireSeq: 3, data: Data("y".utf8)), .forward(Data("y".utf8)))
    }

    func testOwnedReconnectFromBufferingRejectsOldGenerationAndForwardsFirstNewChunk() {
        let gate = RelayResumeTransitionGate()
        let oldGeneration = gate.currentGeneration()
        let transition = gate.begin()
        XCTAssertEqual(transition.generation, oldGeneration)
        XCTAssertEqual(
            gate.route(
                generation: oldGeneration, endWireSeq: 4, data: Data("held".utf8)
            ),
            .suppress
        )

        let newGeneration = gate.replaceSession(expectedGeneration: oldGeneration)
        XCTAssertNotNil(newGeneration)
        XCTAssertEqual(
            gate.route(
                generation: oldGeneration, endWireSeq: 8, data: Data("stale".utf8)
            ),
            .staleGeneration,
            "a retired pump must not paint or advance the replacement gate"
        )
        XCTAssertEqual(gate.snapshot().wireSeq, 0)
        XCTAssertEqual(
            gate.route(
                generation: newGeneration!, endWireSeq: 3, data: Data("new".utf8)
            ),
            .forward(Data("new".utf8)),
            "the replacement's first PtyData must see an idle gate"
        )
        XCTAssertEqual(gate.snapshot().wireSeq, 3)
        XCTAssertEqual(gate.snapshot().phase, "idle")
    }

    func testOwnedReconnectFromCommittedRejectsOldGenerationAndForwardsFirstNewChunk() {
        let gate = RelayResumeTransitionGate()
        let oldGeneration = gate.currentGeneration()
        let transition = gate.begin()
        XCTAssertTrue(gate.commit(transition))
        XCTAssertEqual(
            gate.route(
                generation: oldGeneration, endWireSeq: 4, data: Data("old".utf8)
            ),
            .suppress
        )

        let newGeneration = gate.replaceSession(expectedGeneration: oldGeneration)!
        XCTAssertEqual(gate.snapshot().phase, "idle")
        XCTAssertEqual(
            gate.route(
                generation: newGeneration, endWireSeq: 5, data: Data("first".utf8)
            ),
            .forward(Data("first".utf8))
        )
        XCTAssertFalse(gate.commit(transition), "the retired transition cannot recommit")
        XCTAssertNil(gate.abort(transition), "the retired transition cannot drain into the new stream")
    }

    func testStaleReconnectCommitCannotReplaceOrResetWinningGeneration() {
        let gate = RelayResumeTransitionGate()
        let original = gate.currentGeneration()
        let winner = gate.replaceSession(expectedGeneration: original)!
        XCTAssertEqual(
            gate.route(generation: winner, endWireSeq: 3, data: Data("one".utf8)),
            .forward(Data("one".utf8))
        )

        XCTAssertNil(
            gate.replaceSession(expectedGeneration: original),
            "late async work from the retired generation must lose the commit CAS"
        )
        let snapshot = gate.snapshot()
        XCTAssertEqual(snapshot.generation, winner)
        XCTAssertEqual(snapshot.wireSeq, 3, "a stale commit must not reset the winner's progress")
        XCTAssertEqual(snapshot.phase, "idle")
        XCTAssertEqual(
            gate.route(generation: winner, endWireSeq: 6, data: Data("two".utf8)),
            .forward(Data("two".utf8))
        )
    }

    func testStaleHealCannotOpenBufferingOnWinningGeneration() {
        let gate = RelayResumeTransitionGate()
        let retired = gate.currentGeneration()
        let winner = gate.replaceSession(expectedGeneration: retired)!

        XCTAssertNil(gate.begin(generation: retired))
        XCTAssertEqual(gate.snapshot().phase, "idle")
        XCTAssertEqual(
            gate.route(generation: winner, endWireSeq: 5, data: Data("live".utf8)),
            .forward(Data("live".utf8)),
            "stale heal setup must not suppress the winning session"
        )
    }

    func testStaleHealFailureCannotAbortNewGenerationGapCapture() {
        let gate = RelayResumeTransitionGate()
        let retired = gate.currentGeneration()
        let winner = gate.replaceSession(expectedGeneration: retired)!
        gate.beginGapCapture(generation: winner)

        XCTAssertNil(
            gate.activeGapCapture(generation: retired),
            "stale cleanup must not manufacture a token for the winner's capture"
        )
        let current = gate.activeGapCapture(generation: winner)
        XCTAssertNotNil(current)
        XCTAssertEqual(current?.generation, winner)
        XCTAssertEqual(gate.snapshot().phase, "gap-capture")
    }

    func testDebouncedHealFromRetiredGenerationIsDiscarded() async throws {
        let gate = RelayResumeTransitionGate()
        let retired = gate.currentGeneration()
        let healed = GenerationHealRecorder()
        let scheduler = RelayGapHealScheduler(
            healDebounceMs: 20,
            generationIsCurrent: { generation in
                gate.currentGeneration() == generation
            },
            onHeal: { reason, _ in await healed.record(reason) }
        )

        await scheduler.noteGap(generation: retired)
        _ = gate.replaceSession(expectedGeneration: retired)
        try await Task.sleep(nanoseconds: 100_000_000)

        let reasons = await healed.all()
        XCTAssertTrue(
            reasons.isEmpty,
            "a debounce scheduled by the dead stream must not heal its replacement"
        )
        await scheduler.cancel()
    }

    /// `begin()` reports the wire position as a side effect of starting to
    /// buffer; reconnect needs the value without that.
    func testCurrentWireSeqDoesNotOpenATransition() {
        let gate = RelayResumeTransitionGate()
        _ = gate.route(endWireSeq: 9, data: Data("a".utf8))

        XCTAssertEqual(gate.currentWireSeq(), 9)
        XCTAssertEqual(gate.route(endWireSeq: 10, data: Data("b".utf8)), .forward(Data("b".utf8)))
    }

    /// `.buffering` is capped; `.draining` must be too, or a busy stream grows
    /// it without limit while the abort flush is in flight.
    func testDrainingIsBoundedLikeBuffering() {
        let gate = RelayResumeTransitionGate(maxBufferedBytes: 4)
        let transition = gate.begin()
        XCTAssertEqual(gate.route(endWireSeq: 1, data: Data("ab".utf8)), .suppress)
        XCTAssertEqual(gate.abort(transition), Data("ab".utf8))

        // `abort` emptied the buffer, so the cap applies to what accumulates
        // after it: 2 bytes fit, the next 3 do not.
        XCTAssertEqual(gate.route(endWireSeq: 2, data: Data("cd".utf8)), .suppress)
        XCTAssertEqual(
            gate.route(endWireSeq: 3, data: Data("efg".utf8)),
            .overflowFlush(Data("cdefg".utf8)),
            "an over-cap drain must flush in order instead of growing"
        )
        XCTAssertEqual(gate.route(endWireSeq: 4, data: Data("h".utf8)), .forward(Data("h".utf8)))
        XCTAssertNil(gate.finishDrain(transition))
    }


    func testOldOutputBeforeBoundaryPassesAndLaterOutputBuffers() {
        let gate = RelayResumeTransitionGate()
        XCTAssertEqual(gate.route(endWireSeq: 3, data: Data("old".utf8)), .forward(Data("old".utf8)))

        let transition = gate.begin()
        XCTAssertEqual(transition.resumeWireSeq, 3)
        XCTAssertEqual(gate.route(endWireSeq: 7, data: Data("held".utf8)), .suppress)
    }

    func testSuccessfulAttachDiscardsOldBytesAndForwardsReplayOnce() {
        let gate = RelayResumeTransitionGate()
        var displayed = Data()
        if case .forward(let data) = gate.route(endWireSeq: 3, data: Data("one".utf8)) {
            displayed.append(data)
        }

        let transition = gate.begin()
        XCTAssertEqual(gate.route(endWireSeq: 6, data: Data("two".utf8)), .suppress)
        XCTAssertTrue(gate.commit(transition))
        XCTAssertEqual(gate.route(endWireSeq: 9, data: Data("old".utf8)), .suppress)

        gate.adoptCommittedSession()
        if case .forward(let replay) = gate.route(endWireSeq: 6, data: Data("two".utf8)) {
            displayed.append(replay)
        }
        XCTAssertEqual(displayed, Data("onetwo".utf8), "old live bytes and replay must not both render")
    }

    func testFailedAttachFlushesBufferedOutputInOrder() {
        let gate = RelayResumeTransitionGate()
        _ = gate.route(endWireSeq: 1, data: Data("0".utf8))
        let transition = gate.begin()
        XCTAssertEqual(gate.route(endWireSeq: 2, data: Data("1".utf8)), .suppress)

        XCTAssertEqual(gate.abort(transition), Data("1".utf8))
        XCTAssertEqual(gate.route(endWireSeq: 3, data: Data("2".utf8)), .suppress)
        XCTAssertEqual(gate.finishDrain(transition), Data("2".utf8))
        XCTAssertNil(gate.finishDrain(transition))
        XCTAssertEqual(gate.route(endWireSeq: 4, data: Data("3".utf8)), .forward(Data("3".utf8)))
    }

    func testOverflowRestoresOldStreamAndInvalidatesAttach() {
        let gate = RelayResumeTransitionGate(maxBufferedBytes: 3)
        let transition = gate.begin()
        XCTAssertEqual(gate.route(endWireSeq: 2, data: Data("12".utf8)), .suppress)
        XCTAssertEqual(
            gate.route(endWireSeq: 4, data: Data("34".utf8)),
            .overflowFlush(Data("1234".utf8))
        )
        XCTAssertFalse(gate.commit(transition))
        XCTAssertEqual(gate.route(endWireSeq: 5, data: Data("5".utf8)), .forward(Data("5".utf8)))
    }
}

final class PeerTerminalReplayBufferTests: XCTestCase {
    func testFreshAttachAllowsAnEmptyViewport() {
        let replay = PeerTerminalReplayBuffer()

        XCTAssertEqual(
            replay.freshInitialBytes(snapshot: nil, capturedAt: 0, tapSeqAtCall: 0),
            Data(),
            "a fresh empty pane is an attachable empty surface"
        )
    }

    func testFreshAttachReconcilesOutputAfterAnEmptyViewportRead() {
        var replay = PeerTerminalReplayBuffer()
        replay.push(Data("late".utf8))

        XCTAssertEqual(
            replay.freshInitialBytes(snapshot: nil, capturedAt: 0, tapSeqAtCall: 4),
            Data("late".utf8)
        )
    }

    func testBusySnapshotFallsBackToLastCaptureAndItsEarlierBoundary() {
        var boundaries: [UInt64] = [0, 1, 2, 3, 4, 5, 6]
        var captures = [Data("first".utf8), Data("second".utf8), Data("last".utf8)]

        let result = PtyTapHub.stableSnapshot(
            attempts: 3,
            boundary: { boundaries.removeFirst() },
            capture: { captures.removeFirst() }
        )

        XCTAssertEqual(result.bytes, Data("last".utf8))
        XCTAssertEqual(result.seq, 5)
    }

    func testStableSnapshotUsesQuietPostCaptureBoundary() {
        var boundaries: [UInt64] = [7, 8, 8]

        let result = PtyTapHub.stableSnapshot(
            attempts: 3,
            boundary: { boundaries.removeFirst() },
            capture: { Data("screen".utf8) }
        )

        XCTAssertEqual(result.bytes, Data("screen".utf8))
        XCTAssertEqual(result.seq, 8)
    }

    /// A viewer whose resume point is host seq 0 sends `resumeFromSeq == 0`,
    /// which the wire reads as "no resume". On this host that costs nothing:
    /// seq 0 is the hub's origin, so an unevicted ring replays the same bytes
    /// either way.
    func testResumeFromHubOriginEqualsFreshReplayOnUnevictedRing() {
        var replay = PeerTerminalReplayBuffer()
        replay.push(Data("prompt$ ".utf8))
        replay.push(Data("ls\r\n".utf8))
        let tapSeq = UInt64(replay.totalBytes)

        XCTAssertTrue(replay.isSafeForCompleteReplay)
        XCTAssertEqual(
            replay.exactBytes(from: 0, tapSeqAtCall: tapSeq),
            replay.concatenatedBytes()
        )
    }

    /// Once the ring has evicted, an exact resume from the origin is gone, so
    /// both readings of a 0 end in the same viewport snapshot.
    func testResumeFromHubOriginOnEvictedRingMatchesFreshSnapshot() {
        var replay = PeerTerminalReplayBuffer()
        let chunk = Data(repeating: 0x41, count: 16 * 1024)
        for _ in 0..<5 { replay.push(chunk) }
        let tapSeq = UInt64(5 * chunk.count)
        let snapshot = Data("\u{1b}[2J\u{1b}[Hscreen".utf8)

        XCTAssertFalse(replay.isSafeForCompleteReplay)
        XCTAssertNil(replay.exactBytes(from: 0, tapSeqAtCall: tapSeq))
        XCTAssertEqual(
            replay.snapshotBytes(snapshot, capturedAt: tapSeq, tapSeqAtCall: tapSeq),
            replay.freshInitialBytes(snapshot: snapshot, capturedAt: tapSeq, tapSeqAtCall: tapSeq)
        )
    }

    func testExactResumeReturnsOnlyUnseenTail() {
        var replay = PeerTerminalReplayBuffer()
        replay.push(Data("hello".utf8))
        replay.push(Data(" world".utf8))

        XCTAssertEqual(
            replay.exactBytes(from: 6, tapSeqAtCall: 11),
            Data("world".utf8)
        )
        XCTAssertEqual(
            replay.exactBytes(from: 11, tapSeqAtCall: 11),
            Data(),
            "a caught-up viewer has an exact empty continuation"
        )
    }

    func testEvictedResumeNeverFallsBackToOldTailReplay() {
        var replay = PeerTerminalReplayBuffer()
        replay.push(Data(repeating: 0x41, count: PtyTapHub.replayCapacityBytes))
        replay.push(Data("new".utf8))

        XCTAssertTrue(replay.hasEvicted)
        XCTAssertNil(
            replay.exactBytes(
                from: 0,
                tapSeqAtCall: UInt64(PtyTapHub.replayCapacityBytes + 3)
            ),
            "an evicted resume must repaint the viewport, not replay retained PTY history"
        )
    }

    func testSnapshotReconciliationAppendsOutputBeforeRegistration() {
        var replay = PeerTerminalReplayBuffer()
        replay.push(Data("old".utf8))
        let snapshotSeq: UInt64 = 3
        replay.push(Data("new".utf8))

        XCTAssertEqual(
            replay.snapshotBytes(
                Data("screen".utf8),
                capturedAt: snapshotSeq,
                tapSeqAtCall: 6
            ),
            Data("screennew".utf8)
        )
    }

    func testSnapshotReconciliationFailsAfterInterveningTailEviction() {
        var replay = PeerTerminalReplayBuffer()
        replay.push(Data(repeating: 0x41, count: PtyTapHub.replayCapacityBytes + 1))

        XCTAssertNil(
            replay.snapshotBytes(
                Data("stale".utf8),
                capturedAt: 0,
                tapSeqAtCall: UInt64(PtyTapHub.replayCapacityBytes + 1)
            )
        )
    }

    func testRawToFilteredCheckpointPreservesEmptyFilteredCallbackBoundary() {
        var checkpoints = RawToFilteredCheckpointStore()
        checkpoints.append(rawEnd: 10, rawByteCount: 0, filteredEnd: 0)
        checkpoints.append(rawEnd: 15, rawByteCount: 5, filteredEnd: 3)
        checkpoints.append(rawEnd: 22, rawByteCount: 7, filteredEnd: 3)

        XCTAssertEqual(checkpoints.filteredEnd(forRawEnd: 15), 3)
        XCTAssertEqual(checkpoints.filteredEnd(forRawEnd: 22), 3)
    }

    func testRawToFilteredCheckpointFailsClosedForDiscontinuousOrEvictedBoundaries() {
        var discontinuous = RawToFilteredCheckpointStore()
        discontinuous.append(rawEnd: 10, rawByteCount: 0, filteredEnd: 0)
        discontinuous.append(rawEnd: 15, rawByteCount: 4, filteredEnd: 4)
        XCTAssertNil(discontinuous.filteredEnd(forRawEnd: 15))

        var bounded = RawToFilteredCheckpointStore()
        bounded.append(rawEnd: 0, rawByteCount: 0, filteredEnd: 0)
        for rawEnd in 1...1_025 {
            bounded.append(rawEnd: UInt64(rawEnd), rawByteCount: 1, filteredEnd: UInt64(rawEnd))
        }
        XCTAssertNil(bounded.filteredEnd(forRawEnd: 0))
        XCTAssertEqual(bounded.filteredEnd(forRawEnd: 1_025), 1_025)
    }

    /// One raw-drain overflow used to invalidate the store for the pane's
    /// lifetime, so every later overflow snapshot timed out.
    func testRawToFilteredCheckpointResumesAfterADiscontinuity() {
        var checkpoints = RawToFilteredCheckpointStore()
        checkpoints.append(rawEnd: 10, rawByteCount: 0, filteredEnd: 0)
        checkpoints.append(rawEnd: 15, rawByteCount: 4, filteredEnd: 4)
        checkpoints.append(rawEnd: 20, rawByteCount: 5, filteredEnd: 9)

        XCTAssertNil(checkpoints.filteredEnd(forRawEnd: 10))
        XCTAssertNil(checkpoints.filteredEnd(forRawEnd: 15))
        XCTAssertEqual(checkpoints.filteredEnd(forRawEnd: 20), 9)
    }

    func testRawToFilteredCheckpointRejectsDuplicateWrappedBoundary() {
        var checkpoints = RawToFilteredCheckpointStore()
        checkpoints.append(rawEnd: UInt64.max, rawByteCount: 0, filteredEnd: 0)
        checkpoints.append(rawEnd: 0, rawByteCount: 1, filteredEnd: 1)
        XCTAssertEqual(checkpoints.filteredEnd(forRawEnd: 0), 1)

        checkpoints.append(rawEnd: 0, rawByteCount: 0, filteredEnd: 1)
        XCTAssertNil(checkpoints.filteredEnd(forRawEnd: 0))
    }

    func testRawOutputDrainBufferBatchesInOrderAndPreservesFinalWatermark() {
        var buffer = RawOutputDrainBuffer()
        let firstCallback = PtyTapCallback(boundary: 3, atNs: 10)
        let secondCallback = PtyTapCallback(boundary: 6, atNs: 20)
        XCTAssertTrue(appendRawOutput("one", rawEnd: 3, callback: firstCallback, into: &buffer))
        XCTAssertTrue(appendRawOutput("two", rawEnd: 6, callback: secondCallback, into: &buffer))

        let first = buffer.take()
        XCTAssertEqual(first?.bytes, Data("onetwo".utf8))
        XCTAssertEqual(first?.rawEnd, 6)
        XCTAssertEqual(first?.events.count, 2)
        XCTAssertEqual(first?.events[0].callback, firstCallback)
        XCTAssertEqual(first?.events[1].callback, secondCallback)

        XCTAssertTrue(appendRawOutput("!", rawEnd: 7, into: &buffer))
        let second = buffer.take()
        XCTAssertEqual(second?.bytes, Data("!".utf8))
        XCTAssertEqual(second?.rawEnd, 7)
        XCTAssertNil(buffer.take())
    }

    func testRawOutputDrainBufferRejectsInputBeyondItsBound() {
        var buffer = RawOutputDrainBuffer()
        let oversized = Data(repeating: 0x78, count: RawOutputDrainBuffer.byteLimit + 1)
        let accepted = oversized.withUnsafeBytes { bytes in
            buffer.append(
                bytes.bindMemory(to: UInt8.self).baseAddress!,
                count: bytes.count,
                rawEnd: UInt64(bytes.count)
            )
        }

        XCTAssertFalse(accepted)
        XCTAssertNil(buffer.take())

        buffer.discard()
        XCTAssertTrue(appendRawOutput("ok", rawEnd: UInt64(oversized.count) + 2, into: &buffer))
        XCTAssertEqual(buffer.take()?.bytes, Data("ok".utf8))
    }

    /// A resync capture lands on a raw callback boundary. While one is in
    /// flight every append must stay a separate event, or the boundary sits
    /// inside one merged chunk and can never be mapped.
    func testRawOutputDrainBufferKeepsEveryBoundaryWhileTracking() {
        var buffer = RawOutputDrainBuffer()
        XCTAssertTrue(appendRawOutput("ab", rawEnd: 2, into: &buffer))
        XCTAssertTrue(appendRawOutput("cd", rawEnd: 4, recordBoundary: true, into: &buffer))
        XCTAssertTrue(appendRawOutput("ef", rawEnd: 6, recordBoundary: true, into: &buffer))

        let batch = buffer.take()

        XCTAssertEqual(batch?.events.map(\.rawEnd), [2, 4, 6])
        XCTAssertEqual(batch?.events.map(\.byteCount), [2, 2, 2])
    }

    func testRawToFilteredCheckpointReportsTheFrontier() {
        var checkpoints = RawToFilteredCheckpointStore()
        XCTAssertNil(checkpoints.latestRawEnd)
        checkpoints.append(rawEnd: 0, rawByteCount: 0, filteredEnd: 0)
        checkpoints.append(rawEnd: 8, rawByteCount: 8, filteredEnd: 8)

        XCTAssertEqual(checkpoints.latestRawEnd, 8)
        XCTAssertNil(checkpoints.filteredEnd(forRawEnd: 4), "a boundary inside a merged chunk stays unmapped")
    }

    private func appendRawOutput(
        _ text: String,
        rawEnd: UInt64,
        callback: PtyTapCallback? = nil,
        recordBoundary: Bool = false,
        into buffer: inout RawOutputDrainBuffer
    ) -> Bool {
        let data = Data(text.utf8)
        return data.withUnsafeBytes { bytes in
            buffer.append(
                bytes.bindMemory(to: UInt8.self).baseAddress!,
                count: bytes.count,
                rawEnd: rawEnd,
                callback: callback,
                recordBoundary: recordBoundary
            )
        }
    }
}

final class RelayResizeCoalescerHealTests: XCTestCase {

    /// Accumulates the `cols` of every `Resize` frame the coalescer sends
    /// (still exercised by `submit`/`flushNow` — the ordinary resize path is
    /// untouched by R3, only the heal action moved out).
    private actor ResizeColsCollector {
        private var pending = Data()
        private var collected: [UInt32] = []
        private var collectedRows: [UInt32] = []
        private var authorityClaims: [Bool] = []
        private var smallestGridPreferences: [Bool] = []

        func add(_ data: Data) {
            pending.append(data)
            while let env = try? decodeFrame(from: &pending) {
                if case .resize(let r)? = env.payload {
                    collected.append(r.cols)
                    collectedRows.append(r.rows)
                    authorityClaims.append(r.claimAuthority)
                    smallestGridPreferences.append(r.preferSmallestGrid)
                }
            }
        }

        func cols() -> [UInt32] { collected }
        func rows() -> [UInt32] { collectedRows }
        func claims() -> [Bool] { authorityClaims }
        func smallestGrid() -> [Bool] { smallestGridPreferences }
    }

    /// The host keeps each viewer's rule with its size request, so a changed
    /// setting only reaches it on a Resize, and the helper reports geometry
    /// changes only. The coalescer must resend the size it already has,
    /// carrying the new rule, without claiming size authority.
    func testSizeRuleChangeResendsTheCurrentSizePassivelyWithTheNewRule() async throws {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: PeerFederationSettings.sharedSizeRuleKey)
        defer { defaults.removeObject(forKey: PeerFederationSettings.sharedSizeRuleKey) }

        let collector = ResizeColsCollector()
        let coalescer = RelayResizeCoalescer(
            session: makeSession(collector),
            surfaceID: Data(repeating: 0xD8, count: 16),
            initialCols: 80,
            initialRows: 24,
            authorityEligible: true,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )
        await coalescer.submit(cols: 120, rows: 36)
        await coalescer.flushNow()

        await MainActor.run {
            UserDefaults.standard.set(PeerSharedSizeRule.smallest.rawValue, forKey: PeerFederationSettings.sharedSizeRuleKey)
        }
        NotificationCenter.default.post(name: PeerFederationSettings.sharedSizeRuleDidChange, object: nil)
        for _ in 0..<200 {
            await coalescer.flushNow()
            if await collector.cols().count == 2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let cols = await collector.cols()
        let rows = await collector.rows()
        let claims = await collector.claims()
        let smallest = await collector.smallestGrid()
        XCTAssertEqual(cols, [120, 120], "the rule change resends the size already shown")
        XCTAssertEqual(rows, [36, 36])
        XCTAssertEqual(claims, [false, false], "changing a setting must not take size authority")
        XCTAssertEqual(smallest, [false, true])
        await coalescer.cancel()

        NotificationCenter.default.post(name: PeerFederationSettings.sharedSizeRuleDidChange, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        await coalescer.flushNow()
        let afterCancel = await collector.cols()
        XCTAssertEqual(afterCancel.count, 2, "a cancelled coalescer stops listening")
    }

    func testFocusedInitialResizeRemainsPassiveForExistingAuthority() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC4, count: 16),
            initialCols: 80,
            initialRows: 24,
            authorityEligible: true,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 120, rows: 36)
        await coalescer.flushNow()

        let cols = await collector.cols()
        let claims = await collector.claims()
        XCTAssertEqual(cols, [120])
        XCTAssertEqual(claims, [false],
                       "the helper's initial reconcile must not steal authority from another viewer")
        await coalescer.cancel()
    }

    func testUnfocusedInitialResizeRemainsPassive() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC5, count: 16),
            initialCols: 80,
            initialRows: 24,
            authorityEligible: false,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 120, rows: 36)
        await coalescer.flushNow()

        let cols = await collector.cols()
        let claims = await collector.claims()
        XCTAssertEqual(cols, [120])
        XCTAssertEqual(claims, [false])
        await coalescer.cancel()
    }

    func testFocusRegainReassertsLastHelperObservedSizeExactlyOnceWithoutSubmit() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC6, count: 16),
            initialCols: 80,
            initialRows: 24,
            authorityEligible: false,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 120, rows: 36)
        await coalescer.flushNow()

        await coalescer.setAuthorityEligible(true)
        await coalescer.flushNow()
        await coalescer.setAuthorityEligible(true)
        await coalescer.flushNow()

        let cols = await collector.cols()
        let rows = await collector.rows()
        let claims = await collector.claims()
        XCTAssertEqual(cols, [120, 120],
                       "focus regain must resend the last helper-observed size exactly once")
        XCTAssertEqual(rows, [36, 36],
                       "focus regain must preserve the last helper-observed rows")
        XCTAssertEqual(claims, [false, true],
                       "the focus-regain resend must claim authority")
        await coalescer.cancel()
    }

    func testAdoptResendsLastHelperObservedSizeToReplacementSession() async throws {
        let retired = ResizeColsCollector()
        let replacement = ResizeColsCollector()
        let coalescer = RelayResizeCoalescer(
            session: makeSession(retired),
            surfaceID: Data(repeating: 0xD0, count: 16),
            initialCols: 95,
            initialRows: 52,
            authorityEligible: false,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 78, rows: 34)
        await coalescer.flushNow()
        await coalescer.adopt(session: makeSession(replacement))
        await coalescer.flushNow()

        let retiredCols = await retired.cols()
        let cols = await replacement.cols()
        let rows = await replacement.rows()
        let claims = await replacement.claims()
        XCTAssertEqual(retiredCols, [78], "the resend must not go to the retired session")
        XCTAssertEqual(cols, [78],
                       "the host reverted the PTY to its own size when the old session left; the replacement must hear this pane's size again")
        XCTAssertEqual(rows, [34])
        XCTAssertEqual(claims, [false], "an unfocused pane's resend stays passive")
        await coalescer.cancel()
    }

    func testAdoptResendClaimsAuthorityOnlyForFocusedPane() async throws {
        let replacement = ResizeColsCollector()
        let coalescer = RelayResizeCoalescer(
            session: makeSession(ResizeColsCollector()),
            surfaceID: Data(repeating: 0xD1, count: 16),
            initialCols: 95,
            initialRows: 52,
            authorityEligible: true,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 78, rows: 34)
        await coalescer.flushNow()
        await coalescer.adopt(session: makeSession(replacement))
        await coalescer.flushNow()

        let cols = await replacement.cols()
        let claims = await replacement.claims()
        XCTAssertEqual(cols, [78])
        XCTAssertEqual(claims, [true], "the focused pane takes back the size it held before the drop")
        await coalescer.cancel()
    }

    /// A reconnect is not the person moving to this window. When it claimed,
    /// an unattended viewer took the size from the host pane somebody was
    /// typing in each time its connection came back.
    func testAdoptResendStaysPassiveWhenHostKeepsSizeRecord() async throws {
        let replacement = ResizeColsCollector()
        let coalescer = RelayResizeCoalescer(
            session: makeSession(ResizeColsCollector()),
            surfaceID: Data(repeating: 0xD3, count: 16),
            initialCols: 95,
            initialRows: 52,
            authorityEligible: true,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 78, rows: 34)
        await coalescer.flushNow()
        await coalescer.adopt(session: makeSession(replacement), hostKeepsSizeRecord: true)
        await coalescer.flushNow()

        let cols = await replacement.cols()
        let claims = await replacement.claims()
        XCTAssertEqual(cols, [78])
        XCTAssertEqual(claims, [false])
        await coalescer.cancel()
    }

    func testAdoptWithoutObservedSizeSendsNothing() async throws {
        let replacement = ResizeColsCollector()
        let coalescer = RelayResizeCoalescer(
            session: makeSession(ResizeColsCollector()),
            surfaceID: Data(repeating: 0xD2, count: 16),
            initialCols: 95,
            initialRows: 52,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.adopt(session: makeSession(replacement))
        await coalescer.flushNow()

        let cols = await replacement.cols()
        XCTAssertEqual(cols, [], "the attach seed is the host's echo, not this pane's grid")
        await coalescer.cancel()
    }

    func testAdoptLeavesQueuedHelperResizeAndItsPassiveClaimAlone() async throws {
        let replacement = ResizeColsCollector()
        let coalescer = RelayResizeCoalescer(
            session: makeSession(ResizeColsCollector()),
            surfaceID: Data(repeating: 0xD3, count: 16),
            initialCols: 95,
            initialRows: 52,
            authorityEligible: true,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 78, rows: 34)
        await coalescer.adopt(session: makeSession(replacement))
        await coalescer.flushNow()

        let cols = await replacement.cols()
        let claims = await replacement.claims()
        XCTAssertEqual(cols, [78], "the queued helper resize already carries this geometry; one write, not two")
        XCTAssertEqual(claims, [false],
                       "the helper's initial reconcile stays passive; the adopt must not turn it into a claim")
        await coalescer.cancel()
    }

    func testAdoptAfterCancelSendsNothing() async throws {
        let replacement = ResizeColsCollector()
        let coalescer = RelayResizeCoalescer(
            session: makeSession(ResizeColsCollector()),
            surfaceID: Data(repeating: 0xD4, count: 16),
            initialCols: 95,
            initialRows: 52,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 78, rows: 34)
        await coalescer.flushNow()
        await coalescer.cancel()
        await coalescer.adopt(session: makeSession(replacement))
        await coalescer.flushNow()

        let cols = await replacement.cols()
        XCTAssertEqual(cols, [])
    }

    func testPendingResizeClaimsWhenFocusArrivesDuringDelayWithoutDuplicateReassert() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC8, count: 16),
            initialCols: 80,
            initialRows: 24,
            authorityEligible: false,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 80, rows: 24)
        await coalescer.flushNow()
        await coalescer.submit(cols: 130, rows: 42)
        await coalescer.setAuthorityEligible(true)
        await coalescer.flushNow()
        await coalescer.flushNow()

        let cols = await collector.cols()
        let rows = await collector.rows()
        let claims = await collector.claims()
        XCTAssertEqual(cols, [80, 130])
        XCTAssertEqual(rows, [24, 42])
        XCTAssertEqual(claims, [false, true],
                       "the pending helper resize should claim once at flush, without a stale duplicate")
        await coalescer.cancel()
    }

    func testFocusLossBeforeReassertFlushDropsStaleAuthorityClaim() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC9, count: 16),
            initialCols: 80,
            initialRows: 24,
            authorityEligible: false,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 120, rows: 36)
        await coalescer.flushNow()
        await coalescer.setAuthorityEligible(true)
        await coalescer.setAuthorityEligible(false)
        await coalescer.flushNow()

        let cols = await collector.cols()
        let claims = await collector.claims()
        XCTAssertEqual(cols, [120])
        XCTAssertEqual(claims, [false],
                       "focus loss must remove a queued focus-only reassert before it can flush")
        await coalescer.cancel()
    }

    /// The grid took a size and went back before it was sent. The rows it
    /// shows moved, so the host must hear both sizes, apart from each other.
    func testSizeThatCameBackBeforeItWasSentReachesTheHostFirst() async throws {
        let collector = ResizeColsCollector()
        let coalescer = RelayResizeCoalescer(
            session: makeSession(collector),
            surfaceID: Data(repeating: 0xE1, count: 16),
            initialCols: 101,
            initialRows: 39,
            delayMs: 20,
            detourDwellMs: 60,
            onHeal: { _, _ in }
        )
        func waitForSends(_ count: Int) async throws {
            for _ in 0..<200 {
                if await collector.cols().count >= count { return }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        await coalescer.submit(cols: 101, rows: 39)
        try await waitForSends(1)
        await coalescer.submit(cols: 101, rows: 14)
        await coalescer.submit(cols: 101, rows: 39)
        try await waitForSends(2)
        let first = await collector.rows()
        XCTAssertEqual(first, [39, 14], "the current size waits until the program saw the other one")
        try await waitForSends(3)
        try await Task.sleep(nanoseconds: 120_000_000)
        let rows = await collector.rows()
        XCTAssertEqual(rows, [39, 14, 39])
        await coalescer.cancel()
    }

    /// The connection was down while the grid changed and came back, as over
    /// a sleep. The session a reconnect adopts gets both sizes.
    func testSizeWhoseSendFailedReachesTheNextSession() async throws {
        actor Link {
            var isDown = false
            func setDown(_ down: Bool) { isDown = down }
        }
        struct LinkDown: Error {}
        let collector = ResizeColsCollector()
        let link = Link()
        let session = PeerSession(
            read: {
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
                return Data()
            },
            write: { data in
                if await link.isDown { throw LinkDown() }
                await collector.add(data)
            }
        )
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xE3, count: 16),
            initialCols: 101,
            initialRows: 39,
            delayMs: 1,
            detourDwellMs: 20,
            onHeal: { _, _ in }
        )
        await coalescer.submit(cols: 101, rows: 39)
        try await Task.sleep(nanoseconds: 60_000_000)
        await link.setDown(true)
        await coalescer.submit(cols: 101, rows: 14)
        try await Task.sleep(nanoseconds: 150_000_000)
        await coalescer.submit(cols: 101, rows: 39)
        try await Task.sleep(nanoseconds: 150_000_000)
        let whileDown = await collector.rows()
        XCTAssertEqual(whileDown, [39])

        let replacement = ResizeColsCollector()
        await coalescer.adopt(session: makeSession(replacement), hostKeepsSizeRecord: true)
        try await Task.sleep(nanoseconds: 150_000_000)
        let rows = await replacement.rows()
        XCTAssertEqual(rows, [14, 39])
        await coalescer.cancel()
    }

    /// Sizes passed on the way to a new one are still dropped: the program
    /// redraws for the size it ends at.
    func testSizesPassedOnTheWayToANewOneAreNotSent() async throws {
        let collector = ResizeColsCollector()
        let coalescer = RelayResizeCoalescer(
            session: makeSession(collector),
            surfaceID: Data(repeating: 0xE2, count: 16),
            initialCols: 80,
            initialRows: 24,
            delayMs: 20,
            detourDwellMs: 20,
            onHeal: { _, _ in }
        )
        await coalescer.submit(cols: 90, rows: 30)
        await coalescer.flushNow()
        await coalescer.submit(cols: 100, rows: 30)
        await coalescer.submit(cols: 110, rows: 32)
        try await Task.sleep(nanoseconds: 150_000_000)
        let cols = await collector.cols()
        XCTAssertEqual(cols, [90, 110])
        await coalescer.cancel()
    }

    func testRelayGridWaitsForAStillSizeButNotForever() {
        var settle = RelayGridSettle()
        XCTAssertEqual(settle.noteChange(at: 10), RelayGridSettle.quiet, accuracy: 0.001)
        XCTAssertEqual(settle.noteChange(at: 10.1), RelayGridSettle.quiet, accuracy: 0.001)
        XCTAssertEqual(settle.noteChange(at: 10.25), 0.05, accuracy: 0.001)
        XCTAssertEqual(settle.noteChange(at: 10.4), 0, accuracy: 0.001)
        settle.finish()
        XCTAssertEqual(settle.noteChange(at: 10.4), RelayGridSettle.quiet, accuracy: 0.001)
    }

    func testCancelIsTerminalForFocusAndResizeScheduling() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xCA, count: 16),
            initialCols: 80,
            initialRows: 24,
            authorityEligible: false,
            delayMs: 1,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 120, rows: 36)
        await coalescer.cancel()
        await coalescer.setAuthorityEligible(true)
        await coalescer.submit(cols: 140, rows: 48)
        await coalescer.flushNow()
        try await Task.sleep(nanoseconds: 20_000_000)

        let cols = await collector.cols()
        XCTAssertTrue(cols.isEmpty,
                      "cancel must prevent focus and resize events from recreating flush tasks")
    }

    /// A resize held for the coalescing delay must be passive if focus leaves
    /// before it is written. Authority is deliberately evaluated at flush.
    func testResizeFlushedAfterFocusLossRemainsPassive() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC7, count: 16),
            initialCols: 80,
            initialRows: 24,
            authorityEligible: true,
            delayMs: 10_000,
            onHeal: { _, _ in }
        )

        await coalescer.submit(cols: 120, rows: 36)
        await coalescer.setAuthorityEligible(false)
        await coalescer.flushNow()

        let cols = await collector.cols()
        let claims = await collector.claims()
        XCTAssertEqual(cols, [120], "the delayed size itself must still be sent")
        XCTAssertEqual(claims, [false],
                       "a resize flushed after focus left must not claim authority")
        await coalescer.cancel()
    }

    /// Records every `onHeal(reason)` invocation.
    private actor HealRecorder {
        private var reasons: [String] = []

        func record(_ reason: String) { reasons.append(reason) }
        func all() -> [String] { reasons }
    }

    // MARK: Two views of one host surface on this Mac

    private func makeView(
        _ collector: ResizeColsCollector,
        key: RelayLocalSurfaceViews.Key?,
        views: RelayLocalSurfaceViews,
        smallest: Bool = true,
        authorityEligible: Bool = false
    ) -> RelayResizeCoalescer {
        RelayResizeCoalescer(
            session: makeSession(collector),
            surfaceID: key?.surfaceID ?? Data(repeating: 0x5A, count: 16),
            initialCols: 80,
            initialRows: 24,
            authorityEligible: authorityEligible,
            delayMs: 1,
            localViewsKey: key,
            localViews: views,
            prefersSmallest: { smallest },
            onHeal: { _, _ in }
        )
    }

    private func waitForSends(_ collector: ResizeColsCollector, count: Int) async throws {
        for _ in 0..<200 {
            if await collector.cols().count >= count { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
    }

    private let sameSurface = RelayLocalSurfaceViews.Key(
        hostInstanceID: Data(repeating: 0x11, count: 16),
        surfaceID: Data(repeating: 0x22, count: 16)
    )

    func testLatestViewerZoomAndRestoreIgnoreBackgroundMirror() async throws {
        let views = RelayLocalSurfaceViews()
        let background = ResizeColsCollector(), active = ResizeColsCollector()
        let mirror = makeView(background, key: sameSurface, views: views, smallest: false)
        let pane = makeView(active, key: sameSurface, views: views, smallest: false)
        await mirror.submit(cols: 98, rows: 59)
        await mirror.flushNow()
        await pane.submit(cols: 98, rows: 59)
        await pane.flushNow()
        await pane.resendForSizeRuleChange()
        await pane.setAuthorityEligible(true)
        await pane.flushNow()
        await pane.submit(cols: 275, rows: 117)
        await pane.flushNow()
        await mirror.submit(cols: 80, rows: 24)
        await mirror.flushNow()
        await pane.submit(cols: 98, rows: 59)
        await pane.flushNow()
        let cols = await active.cols()
        let rows = await active.rows()
        let claims = await active.claims()
        XCTAssertEqual(cols, [98, 98, 275, 98])
        XCTAssertEqual(rows, [59, 59, 117, 59])
        XCTAssertEqual(claims, [false, true, true, true])
        await pane.cancel()
        await mirror.cancel()
    }

    /// Smallest viewer keeps even a focused, wider pane within the narrow grid.
    func testTwoViewsOfOneSurfaceBothSendTheSmallerSize() async throws {
        let views = RelayLocalSurfaceViews()
        let narrowSent = ResizeColsCollector(), wideSent = ResizeColsCollector()
        let narrow = makeView(narrowSent, key: sameSurface, views: views)
        let wide = makeView(wideSent, key: sameSurface, views: views, authorityEligible: true)

        await narrow.submit(cols: 59, rows: 18)
        try await waitForSends(narrowSent, count: 1)
        await wide.submit(cols: 121, rows: 40)
        await wide.submit(cols: 121, rows: 40)
        try await waitForSends(wideSent, count: 1)

        let wideCols = await wideSent.cols()
        let wideRows = await wideSent.rows()
        XCTAssertEqual(wideCols.last, 59, "the wide view asks for the narrow view's width")
        XCTAssertEqual(wideRows.last, 18)
        let wideClaims = await wideSent.claims()
        XCTAssertEqual(wideClaims.last, true, "a focused view still claims; only the size is shared")
        await narrow.cancel()
        await wide.cancel()
    }

    /// A view that grows narrower makes the other view resend, passively.
    func testShrinkingOneViewMakesTheOtherResendPassively() async throws {
        let views = RelayLocalSurfaceViews()
        let firstSent = ResizeColsCollector(), secondSent = ResizeColsCollector()
        let first = makeView(firstSent, key: sameSurface, views: views, authorityEligible: true)
        let second = makeView(secondSent, key: sameSurface, views: views)

        await first.submit(cols: 120, rows: 40)
        try await waitForSends(firstSent, count: 1)
        await second.submit(cols: 100, rows: 40)
        try await waitForSends(firstSent, count: 2)
        let firstCols = await firstSent.cols()
        XCTAssertEqual(firstCols, [120, 100], "the first view resends at the new smallest size")
        let firstClaims = await firstSent.claims()
        XCTAssertEqual(firstClaims.last, false, "another view moving is not a claim")
        await first.cancel()
        await second.cancel()
    }

    /// When the narrow view goes away, the one left gets its own size back.
    func testTheViewLeftGetsItsSizeBackWhenTheNarrowOneLeaves() async throws {
        let views = RelayLocalSurfaceViews()
        let narrowSent = ResizeColsCollector(), wideSent = ResizeColsCollector()
        let narrow = makeView(narrowSent, key: sameSurface, views: views)
        let wide = makeView(wideSent, key: sameSurface, views: views)

        await narrow.submit(cols: 60, rows: 20)
        await wide.submit(cols: 120, rows: 40)
        try await waitForSends(wideSent, count: 1)
        await narrow.cancel()
        try await waitForSends(wideSent, count: 2)
        let wideCols = await wideSent.cols()
        let wideRows = await wideSent.rows()
        XCTAssertEqual(wideCols, [60, 120])
        XCTAssertEqual(wideRows, [20, 40])
        await wide.cancel()
    }

    /// Views of different surfaces, and views of a host that sent no instance
    /// ID, keep their own sizes.
    func testOnlyViewsOfTheSameHostSurfaceAreGrouped() async throws {
        let views = RelayLocalSurfaceViews()
        let otherHost = RelayLocalSurfaceViews.Key(
            hostInstanceID: Data(repeating: 0x33, count: 16), surfaceID: sameSurface.surfaceID
        )
        let aSent = ResizeColsCollector(), bSent = ResizeColsCollector(), cSent = ResizeColsCollector()
        let a = makeView(aSent, key: sameSurface, views: views)
        let b = makeView(bSent, key: otherHost, views: views)
        let c = makeView(cSent, key: nil, views: views)

        await a.submit(cols: 50, rows: 20)
        await b.submit(cols: 120, rows: 40)
        await c.submit(cols: 110, rows: 30)
        try await waitForSends(bSent, count: 1)
        try await waitForSends(cSent, count: 1)
        let bCols = await bSent.cols()
        let cCols = await cSent.cols()
        XCTAssertEqual(bCols, [120], "same surface ID on another host is another surface")
        XCTAssertEqual(cCols, [110], "an ungrouped view sends its own size")
        await a.cancel()
        await b.cancel()
        await c.cancel()
    }

    /// A `PeerSession` whose writes flow to `collector`; its read never
    /// completes (these tests only ever write, via `submit`/`flushNow`).
    private func makeSession(_ collector: ResizeColsCollector) -> PeerSession {
        PeerSession(
            read: {
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
                return Data()
            },
            write: { await collector.add($0) }
        )
    }

    /// A single gap, then quiet: the trailing debounce must fire `onHeal`
    /// exactly once, with reason "settle", after the burst settles.
    func testSettleDebounceFiresHealOnceAfterBurstSettles() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let healed = HealRecorder()
        // Short debounce; throttle effectively disabled so ONLY the trailing
        // debounce can fire.
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC0, count: 16),
            initialCols: 80,
            initialRows: 24,
            healDebounceMs: 40,
            healMaxWaitSeconds: 1000,
            onHeal: { reason, _ in await healed.record(reason) }
        )

        await coalescer.noteGapForHeal()
        try await Task.sleep(nanoseconds: 300_000_000)  // well past the 40ms debounce

        let reasons = await healed.all()
        XCTAssertEqual(reasons, ["settle"], "settle heal must fire onHeal exactly once")
        await coalescer.cancel()
    }

    /// Continuous drops with no lull: the trailing debounce never gets to fire,
    /// so the throttle must keep invoking `onHeal` periodically — the
    /// slow-network case a single trailing debounce would otherwise miss.
    func testThrottleFiresHealRepeatedlyUnderContinuousDrops() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let healed = HealRecorder()
        // Short throttle; debounce effectively disabled so the trailing path
        // CANNOT fire during the test — every heal here is a throttle heal.
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC1, count: 16),
            initialCols: 80,
            initialRows: 24,
            healDebounceMs: 1_000_000,
            healMaxWaitSeconds: 0.1,
            onHeal: { reason, _ in await healed.record(reason) }
        )

        // Stream gaps every ~15ms for ~0.5s — never a 100ms lull.
        let deadline = Date().addingTimeInterval(0.5)
        while Date() < deadline {
            await coalescer.noteGapForHeal()
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 200_000_000)  // let the final throttle land

        let reasons = await healed.all()
        // ~0.5s at a 0.1s throttle → several heals.
        XCTAssertGreaterThanOrEqual(
            reasons.count, 2,
            "throttle must fire onHeal repeatedly under continuous drops; got \(reasons)"
        )
        XCTAssertTrue(reasons.allSatisfy { $0 == "throttle" }, "expected only throttle heals; got \(reasons)")
        await coalescer.cancel()
    }

    /// No known size (nil seed) must not crash or invoke `onHeal` — the
    /// heal simply no-ops until a size is available.
    func testHealNoOpsWithoutAKnownSize() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let healed = HealRecorder()
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC2, count: 16),
            initialCols: 0,      // invalid → no seed
            initialRows: 0,
            healDebounceMs: 40,
            healMaxWaitSeconds: 1000,
            onHeal: { reason, _ in await healed.record(reason) }
        )

        await coalescer.noteGapForHeal()
        try await Task.sleep(nanoseconds: 300_000_000)

        let reasons = await healed.all()
        XCTAssertTrue(reasons.isEmpty, "no size known → onHeal must not fire; got \(reasons)")
        await coalescer.cancel()
    }

    /// Regression: a 0-column size (e.g. a transient 0-col resize from the
    /// relay) must not invoke `onHeal` — a resume re-attach still needs a
    /// sane size to send as client_cols/client_rows.
    func testHealDoesNotFireOnZeroColumnSize() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let healed = HealRecorder()
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC3, count: 16),
            initialCols: 80,
            initialRows: 24,
            healDebounceMs: 40,
            healMaxWaitSeconds: 1000,
            onHeal: { reason, _ in await healed.record(reason) }
        )
        await coalescer.submit(cols: 0, rows: 24)  // 0-col size — must not fire the heal
        await coalescer.noteGapForHeal()
        try await Task.sleep(nanoseconds: 300_000_000)

        let reasons = await healed.all()
        XCTAssertTrue(reasons.isEmpty, "a 0-col size must not fire onHeal; got \(reasons)")
        await coalescer.cancel()
    }

    /// A flood that pauses just past the base debounce between bursts used to
    /// heal on every pause, and each heal reconnected into the same flood.
    /// Backoff doubles the quiet period per heal, so only the first pause and
    /// the final settle heal.
    func testSettleBackoffSkipsShortPausesWithinOneFlood() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let healed = HealRecorder()
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC4, count: 16),
            initialCols: 80,
            initialRows: 24,
            healDebounceMs: 40,
            healMaxWaitSeconds: 1000,
            onHeal: { reason, _ in await healed.record(reason) }
        )

        for _ in 0..<6 {
            await coalescer.noteGapForHeal()
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        try await Task.sleep(nanoseconds: 400_000_000)

        let reasons = await healed.all()
        XCTAssertGreaterThanOrEqual(reasons.count, 2, "the flood's end must still heal; got \(reasons)")
        XCTAssertLessThanOrEqual(reasons.count, 3, "pauses inside one flood must back off; got \(reasons)")
        XCTAssertEqual(reasons.last, "settle")
        await coalescer.cancel()
    }

    /// A GridSnapshot from the host already repainted the gap, so the pending
    /// settle heal must not open a second connection for it.
    func testHostResyncCancelsThePendingHeal() async throws {
        let collector = ResizeColsCollector()
        let session = makeSession(collector)
        let healed = HealRecorder()
        let coalescer = RelayResizeCoalescer(
            session: session,
            surfaceID: Data(repeating: 0xC5, count: 16),
            initialCols: 80,
            initialRows: 24,
            healDebounceMs: 60,
            healMaxWaitSeconds: 1000,
            onHeal: { reason, _ in await healed.record(reason) }
        )

        await coalescer.noteGapForHeal()
        await coalescer.noteHostResync()
        try await Task.sleep(nanoseconds: 300_000_000)

        let reasons = await healed.all()
        XCTAssertTrue(reasons.isEmpty, "a host resync must cancel the pending heal; got \(reasons)")
        await coalescer.cancel()
    }

    // MARK: - Orphaned mapping sweep

    private func sid(_ byte: UInt8) -> Data { Data([byte]) }

    /// The condition behind a host reporting 7 panes while 2 render: the
    /// mapping survives, so `missing` skips the leaf and `buildSplits` cannot
    /// seed its split.
    func testOrphanedSurfaceIDsFindsMappingWhosePanelIsGone() {
        let alive = UUID()
        let dead = UUID()
        let orphaned = PeerWorkspaceMirrorController.orphanedSurfaceIDs(
            panelBySurfaceID: [sid(1): alive, sid(2): dead],
            livePanelIDs: [alive]
        )
        XCTAssertEqual(orphaned, [sid(2)])
    }

    /// A healthy mirror must sweep nothing — this runs on every reconcile.
    func testOrphanedSurfaceIDsIsEmptyWhenEveryPanelIsLive() {
        let a = UUID(), b = UUID()
        XCTAssertTrue(
            PeerWorkspaceMirrorController.orphanedSurfaceIDs(
                panelBySurfaceID: [sid(1): a, sid(2): b],
                livePanelIDs: [a, b]
            ).isEmpty
        )
    }

    /// After `markAllPanesStale()` the map is already empty; the sweep must not
    /// invent work for a workspace that legitimately has no panels yet.
    func testOrphanedSurfaceIDsHandlesEmptyInputs() {
        XCTAssertTrue(
            PeerWorkspaceMirrorController.orphanedSurfaceIDs(panelBySurfaceID: [:], livePanelIDs: []).isEmpty
        )
        let only = UUID()
        XCTAssertEqual(
            PeerWorkspaceMirrorController.orphanedSurfaceIDs(
                panelBySurfaceID: [sid(9): only], livePanelIDs: []
            ),
            [sid(9)]
        )
    }

    // MARK: - reconnectStep (F2: post-await cancellation/teardown guard)

    /// The one case where `reconnectLoop` may cross a suspension point (the
    /// transport refresh, the backoff sleep, or the connect/handshake
    /// window) and keep going: the mirror is still live, still has a
    /// workspace, and nothing cancelled it.
    func test_reconnectStep_proceedsWhenLiveWorkspaceUncancelled() {
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectStep(
                isTornDown: false, hasWorkspace: true, isCancelled: false,
                hostLeaseIsActive: true
            ),
            .proceed
        )
    }

    func test_reconnectStep_abandonsWhenTornDown() {
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectStep(
                isTornDown: true, hasWorkspace: true, isCancelled: false,
                hostLeaseIsActive: true
            ),
            .abandon
        )
    }

    func test_reconnectStep_abandonsWhenWorkspaceIsGone() {
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectStep(
                isTornDown: false, hasWorkspace: false, isCancelled: false,
                hostLeaseIsActive: true
            ),
            .abandon
        )
    }

    /// The supersede path: `handleConnectionLost` cancels the prior
    /// `reconnectTask` before starting a fresh one, and `Task.isCancelled`
    /// becoming true inside the superseded loop is how that cancellation
    /// actually reaches it. Every checkpoint in `reconnectLoop` — the entry
    /// guard, the post-refresh guard, the retry `while`, and the
    /// post-handshake guard — must abandon once that happens, or a newer
    /// `handleConnectionLost` would race the old loop into installing a
    /// duplicate subscription (the exact leak the post-handshake guard's
    /// comment warns about: a socket plus a 10s heartbeat alive for the
    /// rest of the process).
    func test_reconnectStep_abandonsWhenSupersedingReconnectCancelledThisTask() {
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectStep(
                isTornDown: false, hasWorkspace: true, isCancelled: true,
                hostLeaseIsActive: true
            ),
            .abandon
        )
    }

    func test_reconnectStep_abandonsWhenEveryConditionFails() {
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectStep(
                isTornDown: true, hasWorkspace: false, isCancelled: true,
                hostLeaseIsActive: true
            ),
            .abandon
        )
    }

    func test_reconnectStep_abandonsWhenHostLeaseWasRetired() {
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectStep(
                isTornDown: false, hasWorkspace: true, isCancelled: false,
                hostLeaseIsActive: false
            ),
            .abandon
        )
    }

    /// A resume that was superseded — cancelled by a newer resume, or whose
    /// lease has moved on — must stay silent: reporting its failure used to
    /// clear the replacement's fresh subscription and cancel its reconnect
    /// task (the clobber both panel review runs flagged).
    func test_supersededResumeNeverReportsItsOutcome() {
        XCTAssertTrue(PeerWorkspaceMirrorController.resumeOutcomeMayReport(
            isCancelled: false, leaseIsCurrent: true
        ))
        XCTAssertFalse(PeerWorkspaceMirrorController.resumeOutcomeMayReport(
            isCancelled: true, leaseIsCurrent: true
        ), "cancellation means a newer resume owns the controller now")
        XCTAssertFalse(PeerWorkspaceMirrorController.resumeOutcomeMayReport(
            isCancelled: false, leaseIsCurrent: false
        ), "a moved lease means this resume's observation is about dead state")
    }

    /// The deeper half of the superseded-resume defense: the outcome gate
    /// stops the REPORT, but the mutations happen inside `start()` itself —
    /// installing the session and cancelling the current receive task. These
    /// pin the commit-point contract: a start attempt that was torn down,
    /// whose dialed lease moved, or whose task was cancelled must not commit
    /// what it acquired (it closes its own transport instead).
    func test_supersededStartAttemptMayNotCommit() {
        XCTAssertTrue(PeerWorkspaceMirrorController.startAttemptMayCommit(
            isTornDown: false, dialedLeaseIsCurrent: true, isCancelled: false
        ))
        XCTAssertFalse(PeerWorkspaceMirrorController.startAttemptMayCommit(
            isTornDown: true, dialedLeaseIsCurrent: true, isCancelled: false
        ), "a torn-down controller must not be given a live session back")
        XCTAssertFalse(PeerWorkspaceMirrorController.startAttemptMayCommit(
            isTornDown: false, dialedLeaseIsCurrent: false, isCancelled: false
        ), "the replacement's fresh state is not this attempt's to overwrite")
        XCTAssertFalse(PeerWorkspaceMirrorController.startAttemptMayCommit(
            isTornDown: false, dialedLeaseIsCurrent: true, isCancelled: true
        ))
    }

    // MARK: - reconnectCommit (what the installed subscription becomes)

    /// The generation only decides who owns layout recovery. A step that
    /// says abandon wins regardless; a proceeding step keeps the
    /// subscription either way.
    func test_reconnectCommit_abandonWinsRegardlessOfGeneration() {
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectCommit(step: .abandon, recoveryGenerationIsCurrent: true),
            .abandon
        )
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectCommit(step: .abandon, recoveryGenerationIsCurrent: false),
            .abandon
        )
    }

    func test_reconnectCommit_currentGenerationCommitsRecoveryToo() {
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectCommit(step: .proceed, recoveryGenerationIsCurrent: true),
            .commit
        )
    }

    /// A newer generation landed during reconcile. The subscription still
    /// goes live — leaving it dead but flagged alive is the defect.
    func test_reconnectCommit_staleGenerationStillInstallsTheSubscription() {
        XCTAssertEqual(
            PeerWorkspaceMirrorController.reconnectCommit(step: .proceed, recoveryGenerationIsCurrent: false),
            .commitSubscriptionOnly
        )
    }

    // MARK: - reconnect failure cleanup

    func test_reconnectFailureClearsOnlyItsOwnSubscriptionState() {
        XCTAssertTrue(
            PeerWorkspaceMirrorController.reconnectAttemptOwnsSubscription(
                currentSessionIsAttempt: true
            )
        )
        XCTAssertFalse(
            PeerWorkspaceMirrorController.reconnectAttemptOwnsSubscription(
                currentSessionIsAttempt: false
            ),
            "a failed old reconnect must not clear a newer subscription"
        )
    }

}

final class RelayGapHealPacingTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    func testEachHealDoublesTheQuietPeriodAndThrottleUpToEightTimes() {
        var pacing = RelayGapHealPacing(baseDebounce: 0.4, baseMaxWait: 2)
        XCTAssertEqual(pacing.debounce, 0.4)
        XCTAssertEqual(pacing.maxWait, 2)

        for step in 1...5 {
            pacing.noteHeal(at: start.addingTimeInterval(Double(step)))
        }

        XCTAssertEqual(pacing.level, RelayGapHealPacing.terminalMaxLevel)
        XCTAssertEqual(pacing.debounce, 3.2, accuracy: 1e-9)
        XCTAssertEqual(pacing.maxWait, 16, accuracy: 1e-9)
    }

    func testAGapInsideTheResetWindowKeepsTheBackoff() {
        var pacing = RelayGapHealPacing(baseDebounce: 0.4, baseMaxWait: 2, resetAfter: 20)
        pacing.noteHeal(at: start)
        pacing.noteHeal(at: start.addingTimeInterval(1))

        pacing.noteGap(at: start.addingTimeInterval(20.9))

        XCTAssertEqual(pacing.level, 2)
    }

    func testQuietSinceTheLastHealRestoresTheBasePace() {
        var pacing = RelayGapHealPacing(baseDebounce: 0.4, baseMaxWait: 2, resetAfter: 20)
        pacing.noteHeal(at: start)
        pacing.noteHeal(at: start.addingTimeInterval(1))

        pacing.noteGap(at: start.addingTimeInterval(21))

        XCTAssertEqual(pacing.level, 0)
        XCTAssertEqual(pacing.debounce, 0.4)
        XCTAssertEqual(pacing.maxWait, 2)
    }

    func testCallbackPacingNeverBacksOff() {
        var pacing = RelayGapHealPacing(baseDebounce: 0.4, baseMaxWait: 2, maxLevel: 0)
        pacing.noteHeal(at: start)
        pacing.noteHeal(at: start.addingTimeInterval(1))

        XCTAssertEqual(pacing.debounce, 0.4)
        XCTAssertEqual(pacing.maxWait, 2)
    }

    func testResetWindowOutlastsTheLongestThrottle() {
        let pacing = RelayGapHealPacing(baseDebounce: 0.4, baseMaxWait: 5, resetAfter: 20)
        XCTAssertGreaterThan(pacing.resetAfter, 5 * 8)
    }

    func testAHealThatCouldNotRunKeepsTheLevel() {
        var pacing = RelayGapHealPacing(baseDebounce: 0.4, baseMaxWait: 2)
        pacing.noteHealAttempt(at: start)
        XCTAssertEqual(pacing.level, 0)
        XCTAssertEqual(pacing.lastHealAt, start)
    }

    func testTheFirstGapStartsAtTheBasePace() {
        var pacing = RelayGapHealPacing(baseDebounce: 0.4, baseMaxWait: 2)
        pacing.noteGap(at: start)
        XCTAssertEqual(pacing.level, 0)
    }
}

@MainActor
final class PeerRelayReconnectBackoffTests: XCTestCase {
    /// A heal that replaces the session mid-backoff must end the wait at once;
    /// sleeping out a 16 s backoff left the replacement unread until the host
    /// dropped it.
    func testBackoffEndsAsSoonAsTheSessionIsReplaced() async {
        var replaced = false
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            replaced = true
        }
        let started = Date()

        await PeerRelaySession.waitOutBackoff(seconds: 5, pollSeconds: 0.02) { !replaced }

        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testSettleOutwaitsTheHostSnapshotFloorOnlyWhenTheHostResyncs() {
        let floorMs = UInt64(PeerOverflowResync.minSnapshotInterval * 1000)
        XCTAssertGreaterThan(PeerRelaySession.gapHealDebounceMs(hostResyncsOnOverflow: true), floorMs)
        XCTAssertEqual(PeerRelaySession.gapHealDebounceMs(hostResyncsOnOverflow: false), 400)
    }

    /// A sick host that attaches, sends its snapshot and drops must keep
    /// backing off; only a session that lasted may reset the circuit.
    func testOnlyASessionThatSurvivedRecoversTheCircuit() {
        XCTAssertFalse(PeerRelaySession.failedSessionEarnedRecovery(adoptedAt: 100, failedAt: 100.5))
        XCTAssertFalse(PeerRelaySession.failedSessionEarnedRecovery(adoptedAt: 100, failedAt: 109.9))
        XCTAssertTrue(PeerRelaySession.failedSessionEarnedRecovery(adoptedAt: 100, failedAt: 110))
    }

    func testBackoffRunsItsFullDelayWhileNothingChanges() async {
        let started = Date()

        await PeerRelaySession.waitOutBackoff(seconds: 0.2, pollSeconds: 0.02) { true }

        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.19)
    }
}

final class PeerAttachRedrawTests: XCTestCase {
    func testForegroundGroupBecomesTheSignalTarget() {
        XCTAssertEqual(PeerAttachRedraw.signalTarget(foregroundProcessGroup: 4242), 4242)
    }

    /// 0 means the PTY has no foreground group; 1 is init. A signal to either
    /// would hit the wrong processes.
    func testGroupsThatCouldAddressUnrelatedProcessesAreRejected() {
        XCTAssertNil(PeerAttachRedraw.signalTarget(foregroundProcessGroup: 0))
        XCTAssertNil(PeerAttachRedraw.signalTarget(foregroundProcessGroup: 1))
    }

    func testGroupBeyondPidRangeIsRejected() {
        XCTAssertNil(PeerAttachRedraw.signalTarget(foregroundProcessGroup: UInt64(Int32.max) + 1))
    }
}

/// The resync loop can run for 12 s after its pane closed; every read must re-check liveness.
final class PtyTapHubResyncLivenessTests: XCTestCase {
    func testResyncCaptureDoesNotReadWhenSurfaceIsGone() async {
        let reads = ReadCounter()
        let snapshot = await PtyTapHub.captureLiveSnapshot(
            liveSurface: { nil },
            read: { _ in
                reads.count += 1
                return (Data("screen".utf8), 1)
            }
        )
        XCTAssertNil(snapshot)
        XCTAssertEqual(reads.count, 0, "a freed surface must never be read")
    }

    func testResyncCaptureReadsTheLiveSurface() async {
        let surfaceAddress = 0x1000
        let snapshot = await PtyTapHub.captureLiveSnapshot(
            liveSurface: { UnsafeMutableRawPointer(bitPattern: surfaceAddress) },
            read: { _ in (Data("screen".utf8), 7) }
        )
        XCTAssertEqual(snapshot?.bytes, Data("screen".utf8))
        XCTAssertEqual(snapshot?.rawEnd, 7)
    }
}

private final class ReadCounter: @unchecked Sendable {
    var count = 0
}

final class RemotePaneDragPreviewTextTests: XCTestCase {
    func testKeepsTheLastLinesAndDropsTrailingBlankRows() {
        let text = (1...20).map { "line \($0)" }.joined(separator: "\n") + "\n\n   \n"
        let lines = RemotePaneDragPreviewText.lines(from: text, maxLines: 3, maxColumns: 80)
        XCTAssertEqual(lines, ["line 18", "line 19", "line 20"])
    }

    func testCutsLongLinesAndTrailingSpaces() {
        let lines = RemotePaneDragPreviewText.lines(from: "abcdefgh  \r\nxy   ", maxLines: 5, maxColumns: 4)
        XCTAssertEqual(lines, ["abcd", "xy"])
    }

    func testBlankScreenGivesNoLines() {
        XCTAssertEqual(RemotePaneDragPreviewText.lines(from: "\n   \n\n"), [])
        XCTAssertEqual(RemotePaneDragPreviewText.lines(from: ""), [])
    }
}

/// The Mac host sends `SurfaceExited` when a hub's stream ends, after it reads
/// `exitStatus()` (#1203). These pin the order inside the hub: the shell's
/// last output, still in the 2 ms drain buffer or in a batch in flight, goes
/// out on the stream before the stream ends, and the exit is set by then.
final class PtyTapHubExitOrderTests: XCTestCase {

    private func enqueue(_ hub: PtyTapHub, _ text: String, rawEnd: inout UInt64) {
        let bytes = Array(text.utf8)
        rawEnd += UInt64(bytes.count)
        let end = rawEnd
        bytes.withUnsafeBufferPointer { buffer in
            hub.enqueueRawOutput(buffer.baseAddress, length: buffer.count, rawEnd: end)
        }
    }

    /// Reads the stream to its end and returns what came, and whether the
    /// exit was set at the moment the stream ended.
    private func drain(
        _ stream: AsyncStream<PtyTapChunk>, hub: PtyTapHub
    ) async -> (bytes: Data, exitAtEnd: PeerSurfaceExit?) {
        var received = Data()
        for await chunk in stream {
            received.append(chunk.bytes)
        }
        return (received, hub.exitStatus())
    }

    func testLastOutputLeavesBeforeTheStreamEndsWhenShutdownBeatsTheDrain() async throws {
        let hub = PtyTapHub(surfaceID: UUID())
        let attach = try XCTUnwrap(hub.makeStream(
            fallbackSnapshot: nil, fallbackSnapshotSeq: 0, initialPrefix: nil
        ))
        var rawEnd: UInt64 = 0
        enqueue(hub, "line one\r\n", rawEnd: &rawEnd)
        enqueue(hub, "last line\r\n", rawEnd: &rawEnd)
        hub.recordChildExit(exitCode: 3)
        XCTAssertNil(hub.exitStatus(), "the exit is reported only when the panel closes")
        // No 2 ms drain window has passed: both writes are still buffered.
        hub.shutdown()

        let result = await drain(attach.stream, hub: hub)
        XCTAssertEqual(String(decoding: result.bytes, as: UTF8.self), "line one\r\nlast line\r\n")
        XCTAssertEqual(result.exitAtEnd, PeerSurfaceExit(exitCode: 0, signal: 0, reason: "unknown"))
    }

    /// Shutdown at every point of the drain cycle: before the first batch,
    /// while a batch is in flight, and after it. Each run must deliver every
    /// byte in order, then end the stream with the exit set.
    func testLastOutputLeavesInOrderWhereverShutdownLandsInTheDrain() async throws {
        for run in 0..<60 {
            let hub = PtyTapHub(surfaceID: UUID())
            let attach = try XCTUnwrap(hub.makeStream(
                fallbackSnapshot: nil, fallbackSnapshotSeq: 0, initialPrefix: nil
            ))
            let reader = Task { await drain(attach.stream, hub: hub) }
            var rawEnd: UInt64 = 0
            var expected = ""
            for index in 0..<20 {
                let line = "run \(run) line \(index)\r\n"
                expected += line
                enqueue(hub, line, rawEnd: &rawEnd)
                if index % 5 == 4 {
                    try await Task.sleep(nanoseconds: UInt64(run % 4) * 1_000_000)
                }
            }
            hub.recordChildExit(exitCode: 0)
            hub.shutdown()

            let result = await reader.value
            XCTAssertEqual(String(decoding: result.bytes, as: UTF8.self), expected, "run \(run)")
            XCTAssertNotNil(result.exitAtEnd, "run \(run): the stream ended before the exit was set")
        }
    }

    /// The in-flight case that the sleeps above reach only by chance: the
    /// drain task holds a batch it took and has not sent, and shutdown comes
    /// then. Shutdown must wait for that batch and send the rest after it.
    func testShutdownWaitsForTheBatchInFlightThenSendsTheRest() async throws {
        let hub = PtyTapHub(surfaceID: UUID())
        let attach = try XCTUnwrap(hub.makeStream(
            fallbackSnapshot: nil, fallbackSnapshotSeq: 0, initialPrefix: nil
        ))
        let reader = Task { await drain(attach.stream, hub: hub) }
        let batchTaken = DispatchSemaphore(value: 0)
        let releaseBatch = DispatchSemaphore(value: 0)
        let calls = HookCallCounter()
        // Only the first batch is held; a later one (if the drain wins the
        // lock again before shutdown) passes straight through.
        hub.drainBatchTakenHookForTests = {
            guard calls.next() == 1 else { return }
            batchTaken.signal()
            releaseBatch.wait()
        }
        var rawEnd: UInt64 = 0
        enqueue(hub, "first\r\n", rawEnd: &rawEnd)
        guard await wait(batchTaken, seconds: 5) == .success else {
            releaseBatch.signal()
            hub.shutdown()
            XCTFail("the drain never took the first batch")
            return
        }
        enqueue(hub, "second\r\n", rawEnd: &rawEnd)
        hub.recordChildExit(exitCode: 0)

        let shutdownDone = DispatchSemaphore(value: 0)
        Thread {
            hub.shutdown()
            shutdownDone.signal()
        }.start()
        let early = await wait(shutdownDone, seconds: 0.2)
        XCTAssertEqual(early, .timedOut, "shutdown must wait for the batch in flight")
        releaseBatch.signal()
        let finished = await wait(shutdownDone, seconds: 5)
        XCTAssertEqual(finished, .success)
        XCTAssertTrue(hub.shutdownWaitedForInFlightBatchForTests)

        let result = await reader.value
        XCTAssertEqual(String(decoding: result.bytes, as: UTF8.self), "first\r\nsecond\r\n")
        XCTAssertNotNil(result.exitAtEnd, "the stream ended before the exit was set")
    }

    private func wait(_ semaphore: DispatchSemaphore, seconds: Double) async -> DispatchTimeoutResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: semaphore.wait(timeout: .now() + seconds))
            }
        }
    }

    private final class HookCallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return count
        }
    }

    /// After shutdown the hub takes no more output, so nothing can follow
    /// the exit on the stream.
    func testOutputAfterShutdownIsDropped() async throws {
        let hub = PtyTapHub(surfaceID: UUID())
        let attach = try XCTUnwrap(hub.makeStream(
            fallbackSnapshot: nil, fallbackSnapshotSeq: 0, initialPrefix: nil
        ))
        var rawEnd: UInt64 = 0
        enqueue(hub, "before\r\n", rawEnd: &rawEnd)
        hub.shutdown()
        enqueue(hub, "after\r\n", rawEnd: &rawEnd)

        let result = await drain(attach.stream, hub: hub)
        XCTAssertEqual(String(decoding: result.bytes, as: UTF8.self), "before\r\n")
    }
}
