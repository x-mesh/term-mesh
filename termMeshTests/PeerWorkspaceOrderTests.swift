import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class PeerWorkspaceOrderTests: XCTestCase {
    private func workspace(_ id: String, window: String = "w") -> WorkspaceSummary {
        WorkspaceSummary(
            id: Data(id.utf8), title: id, hostSockPath: "/tmp/peer-order.sock",
            windowID: Data(window.utf8), windowTitle: window, isDefault: false,
            paneCount: 0, surfaceCount: 0, busyCount: 0, panes: []
        )
    }

    private func ids(_ names: String...) -> [Data] { names.map { Data($0.utf8) } }

    private func titles(_ workspaces: [WorkspaceSummary], _ saved: [Data]) -> [[String]] {
        PeerWorkspaceOrder.groups(workspaces, saved: saved).map { $0.items.map(\.title) }
    }

    func testHostOrderHoldsUntilARowIsMoved() {
        XCTAssertEqual(titles([workspace("b"), workspace("a")], []), [["b", "a"]])
    }

    func testANewWorkspaceComesLastAndAGoneOneIsIgnored() {
        let roster = [workspace("new1"), workspace("a"), workspace("new2"), workspace("b")]
        XCTAssertEqual(titles(roster, ids("b", "gone", "a")), [["b", "a", "new1", "new2"]])
    }

    func testWindowsKeepTheHostOrder() {
        let roster = [workspace("a", window: "1"), workspace("c", window: "2"),
                      workspace("b", window: "1"), workspace("d", window: "2")]
        XCTAssertEqual(titles(roster, ids("d", "c", "b", "a")), [["b", "a"], ["d", "c"]])
    }

    func testMovingInsertsBesideTheTarget() {
        let order = ids("a", "b", "c")
        XCTAssertEqual(PeerWorkspaceOrder.moving(order[0], to: .bottom, of: order[2], in: order), ids("b", "c", "a"))
        XCTAssertEqual(PeerWorkspaceOrder.moving(order[2], to: .top, of: order[0], in: order), ids("c", "a", "b"))
        XCTAssertNil(PeerWorkspaceOrder.moving(order[0], to: .top, of: order[1], in: order), "already there")
        XCTAssertNil(PeerWorkspaceOrder.moving(order[0], to: .top, of: order[0], in: order))
        XCTAssertNil(PeerWorkspaceOrder.moving(order[0], to: .top, of: Data("x".utf8), in: order))
    }

    func testAMoveIsSavedPerHostAndOutlivesARosterUpdate() {
        let store = RemoteHostStore.shared
        let hostID = "ssh:peer-order-\(UUID().uuidString)"
        let savedOrders = SidebarLayoutSettings.hostWorkspaceOrders()
        defer {
            store.removePeerShellCleanupCacheForTesting(hostID: hostID)
            SidebarLayoutSettings.setHostWorkspaceOrders(savedOrders)
        }
        let roster = [workspace("a", window: "1"), workspace("b", window: "1"), workspace("c", window: "2")]
        store.installPeerShellCleanupCacheForTesting(
            hostID: hostID, sockPath: "/tmp/peer-order.sock", workspaces: roster
        )

        store.moveWorkspace(ids("a")[0], to: .bottom, of: ids("c")[0], hostID: hostID)
        XCTAssertNil(store.workspaceOrders[hostID], "a workspace stays in its host window")

        store.moveWorkspace(ids("a")[0], to: .bottom, of: ids("b")[0], hostID: hostID)
        XCTAssertEqual(store.workspaceOrders[hostID], ids("b", "a", "c"))
        XCTAssertEqual(SidebarLayoutSettings.hostWorkspaceOrders()[hostID], ids("b", "a", "c"))

        store.installPeerShellCleanupCacheForTesting(
            hostID: hostID, sockPath: "/tmp/peer-order.sock", workspaces: roster + [workspace("d", window: "1")]
        )
        XCTAssertEqual(titles(roster + [workspace("d", window: "1")], store.workspaceOrders[hostID] ?? []),
                       [["b", "a", "d"], ["c"]])
    }

    func testAPeerRowWithoutAMirrorIsADragThatNoWindowCanTake() {
        let drag = SidebarActiveDrag()
        let peer = SidebarActiveDrag.PeerWorkspaceDrag(
            hostID: "ssh:h", workspaceID: Data("a".utf8), sourceWindow: ObjectIdentifier(self)
        )
        drag.begin(tabId: nil, peerWorkspace: peer)
        XCTAssertNil(drag.tabId)
        XCTAssertEqual(drag.peerWorkspace, peer)
        drag.end(reason: "test")
        XCTAssertNil(drag.peerWorkspace)

        drag.begin(tabId: nil, peerWorkspace: peer)
        drag.begin(tabId: UUID())
        XCTAssertNil(drag.peerWorkspace, "a local drag clears the peer row")
        drag.end(reason: "test")
    }
}
