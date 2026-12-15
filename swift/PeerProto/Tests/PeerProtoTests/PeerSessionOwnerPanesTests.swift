import XCTest
@testable import PeerProto

final class PeerSessionOwnerPanesTests: XCTestCase {
    private func pane(
        _ id: UInt8, owner: UInt8? = nil, tabs: [(UInt8, UInt8?)] = []
    ) -> Termmesh_Peer_V1_WorkspaceLayout {
        var pane = Termmesh_Peer_V1_WorkspacePane()
        pane.surfaceID = Data([id])
        pane.title = "pane \(id)"
        if let owner { pane.sessionOwnerSurfaceID = Data([owner]) }
        pane.tabs = tabs.map { surface, owner in
            var tab = Termmesh_Peer_V1_PaneTab()
            tab.surfaceID = Data([surface])
            if let owner { tab.sessionOwnerSurfaceID = Data([owner]) }
            return tab
        }
        var layout = Termmesh_Peer_V1_WorkspaceLayout()
        layout.pane = pane
        return layout
    }

    private func split(
        _ first: Termmesh_Peer_V1_WorkspaceLayout, _ second: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspaceLayout {
        var split = Termmesh_Peer_V1_WorkspaceSplit()
        split.orientation = "horizontal"
        split.first = first
        split.second = second
        var layout = Termmesh_Peer_V1_WorkspaceLayout()
        layout.split = split
        return layout
    }

    private func workspace(_ id: UInt8, _ layout: Termmesh_Peer_V1_WorkspaceLayout) -> Termmesh_Peer_V1_Workspace {
        var workspace = Termmesh_Peer_V1_Workspace()
        workspace.workspaceID = Data([id])
        workspace.title = "ws \(id)"
        workspace.layout = layout
        return workspace
    }

    func test_aLayoutWithoutSessionOwnerLeavesIsUnchanged() {
        let layout = split(pane(1, tabs: [(1, nil), (2, nil)]), pane(3))
        XCTAssertEqual(PeerSessionOwnerPanes.stripped(layout), layout)
    }

    /// A host without the field left the pane out when its active tab was
    /// daemon-owned, and folded the split onto the other side.
    func test_aSessionOwnedActiveTabDropsItsPaneAndFoldsTheSplit() {
        let layout = split(pane(1, owner: 0xA1, tabs: [(1, 0xA1), (2, nil)]), pane(3))
        XCTAssertEqual(PeerSessionOwnerPanes.stripped(layout), pane(3))
    }

    func test_aSessionOwnedBackgroundTabIsLeftOutOfItsPane() {
        let layout = pane(1, tabs: [(1, nil), (2, 0xA2)])
        XCTAssertEqual(PeerSessionOwnerPanes.stripped(layout), pane(1, tabs: [(1, nil)]))
    }

    func test_aWorkspaceWithOnlySessionOwnedPanesIsLeftOut() {
        let workspaces = [
            workspace(1, pane(1, owner: 0xA1)),
            workspace(2, split(pane(2), pane(3, owner: 0xA3))),
        ]
        let stripped = PeerSessionOwnerPanes.stripped(workspaces)
        XCTAssertEqual(stripped.map(\.workspaceID), [Data([2])])
        XCTAssertEqual(stripped.first?.layout, pane(2))
    }

    /// End to end: one roster, two clients. Only the client that said it can
    /// attach on the session-owner daemon is told about daemon-owned panes.
    func test_onlyAClientThatAdvertisedTheCapabilityReceivesSessionOwnedLeaves() async throws {
        let roster = [
            workspace(1, pane(1, owner: 0xA1)),
            workspace(2, split(pane(2), pane(3, owner: 0xA3))),
        ]
        final class RosterProvider: PeerSurfaceProvider {
            let roster: [Termmesh_Peer_V1_Workspace]
            init(_ roster: [Termmesh_Peer_V1_Workspace]) { self.roster = roster }
            func listSurfaces() async -> [Termmesh_Peer_V1_SurfaceInfo] { [] }
            func listWorkspaces() async -> [Termmesh_Peer_V1_Workspace] { roster }
            func attach(
                surfaceID: Data, clientCols: UInt32, clientRows: UInt32, resumeFromSeq: UInt64
            ) async -> PeerSurfaceAttachment? { nil }
        }
        let sockPath = "/tmp/tm-peer-owner-panes-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }
        let server = PeerServer(socketPath: sockPath, provider: RosterProvider(roster))
        try await server.start()
        defer { Task { await server.stop() } }

        func list(advertising: Bool) async throws -> [Termmesh_Peer_V1_Workspace] {
            let transport = try await UnixSocketTransport.connect(socketPath: sockPath)
            let session = PeerSession(transport: transport)
            let capabilities = PeerCapability.supported.filter {
                advertising || $0 != PeerCapability.workspaceSessionOwnerPanesV1
            }
            _ = try await session.handshake(options: PeerSessionOptions(capabilities: capabilities))
            let workspaces = try await session.listWorkspaces()
            try await session.sendGoodbye(reason: "owner panes test done")
            await transport.close()
            return workspaces
        }

        let capable = try await list(advertising: true)
        XCTAssertEqual(capable, roster)
        let legacy = try await list(advertising: false)
        XCTAssertEqual(legacy, PeerSessionOwnerPanes.stripped(roster))
        XCTAssertEqual(legacy.map(\.workspaceID), [Data([2])])
    }

    func test_pushedRosterAndLayoutsAreFilteredForAClientWithoutTheCapability() async throws {
        let sockPath = "/tmp/tm-peer-owner-push-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }
        let server = PeerServer(socketPath: sockPath, provider: StaticSurfaceProvider(surfaces: []))
        try await server.start()
        defer { Task { await server.stop() } }

        func connect(advertising: Bool) async throws -> (PeerSession, UnixSocketTransport) {
            let transport = try await UnixSocketTransport.connect(socketPath: sockPath)
            let session = PeerSession(transport: transport)
            let capabilities = PeerCapability.supported.filter {
                advertising || $0 != PeerCapability.workspaceSessionOwnerPanesV1
            }
            _ = try await session.handshake(options: PeerSessionOptions(capabilities: capabilities))
            try await session.subscribeWorkspaceList()
            guard case .workspaceListChanged = try await session.receiveNextMessage() else {
                XCTFail("expected the initial roster snapshot")
                return (session, transport)
            }
            return (session, transport)
        }
        let (capable, capableTransport) = try await connect(advertising: true)
        let (legacy, legacyTransport) = try await connect(advertising: false)

        let roster = [
            workspace(1, pane(1, owner: 0xA1)),
            workspace(2, split(pane(2), pane(3, owner: 0xA3))),
        ]
        await server.broadcastWorkspaceListChanged(roster)
        guard case .workspaceListChanged(let full) = try await capable.receiveNextMessage(),
              case .workspaceListChanged(let stripped) = try await legacy.receiveNextMessage()
        else { return XCTFail("expected a roster push on both connections") }
        XCTAssertEqual(full, roster)
        XCTAssertEqual(stripped, PeerSessionOwnerPanes.stripped(roster))

        let mixed = split(pane(2), pane(3, owner: 0xA3))
        await server.broadcastWorkspaceLayoutChanged(workspaceID: Data([2]), layout: mixed)
        guard case .workspaceLayoutChanged(_, let fullLayout) = try await capable.receiveNextMessage(),
              case .workspaceLayoutChanged(_, let strippedLayout) = try await legacy.receiveNextMessage()
        else { return XCTFail("expected a layout push on both connections") }
        XCTAssertEqual(fullLayout, mixed)
        XCTAssertEqual(strippedLayout, pane(2))

        // A layout with only daemon-owned leaves reaches the capable client
        // only; the next layout is the legacy client's next message.
        await server.broadcastWorkspaceLayoutChanged(workspaceID: Data([1]), layout: pane(1, owner: 0xA1))
        await server.broadcastWorkspaceLayoutChanged(workspaceID: Data([2]), layout: pane(4))
        guard case .workspaceLayoutChanged(let ownedID, _) = try await capable.receiveNextMessage(),
              case .workspaceLayoutChanged(let nextID, let nextLayout) = try await legacy.receiveNextMessage()
        else { return XCTFail("expected layout pushes") }
        XCTAssertEqual(ownedID, Data([1]))
        XCTAssertEqual(nextID, Data([2]))
        XCTAssertEqual(nextLayout, pane(4))

        try await capable.sendGoodbye(reason: "owner push test done")
        try await legacy.sendGoodbye(reason: "owner push test done")
        await capableTransport.close()
        await legacyTransport.close()
    }
}
