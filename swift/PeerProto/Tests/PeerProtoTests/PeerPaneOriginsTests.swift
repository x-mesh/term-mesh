import XCTest
@testable import PeerProto

final class PeerPaneOriginsTests: XCTestCase {
    private func origin(_ key: UInt8?) -> Termmesh_Peer_V1_PaneOrigin {
        var origin = Termmesh_Peer_V1_PaneOrigin()
        if let key {
            origin.machineKey = Data(repeating: key, count: 32)
            origin.surfaceID = Data([key])
            origin.ownerSocket = "/Users/owner/.term-mesh/peer.sock"
        } else {
            origin.unavailable = .ownerIdentityUnknown
        }
        origin.displayNameHint = "mac-sub"
        return origin
    }

    private func pane(
        _ id: UInt8,
        origin activeOrigin: Termmesh_Peer_V1_PaneOrigin? = nil,
        owner: UInt8? = nil,
        tabs: [(UInt8, Termmesh_Peer_V1_PaneOrigin?)] = []
    ) -> Termmesh_Peer_V1_WorkspaceLayout {
        var pane = Termmesh_Peer_V1_WorkspacePane()
        pane.surfaceID = Data([id])
        pane.title = "pane \(id)"
        if let activeOrigin { pane.origin = activeOrigin }
        if let owner { pane.sessionOwnerSurfaceID = Data([owner]) }
        pane.tabs = tabs.map { surface, tabOrigin in
            var tab = Termmesh_Peer_V1_PaneTab()
            tab.surfaceID = Data([surface])
            if let tabOrigin { tab.origin = tabOrigin }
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

    func test_aLayoutWithoutRelayLeavesIsUnchanged() {
        let layout = split(pane(1, tabs: [(1, nil), (2, nil)]), pane(3))
        XCTAssertEqual(PeerPaneOrigins.stripped(layout), layout)
    }

    /// What every host sent before the field existed: a relay active tab
    /// left its pane out and the split folded onto the other side.
    func test_aRelayActiveTabDropsItsPaneAndFoldsTheSplit() {
        let relay = origin(0xB1)
        let layout = split(pane(1, origin: relay, tabs: [(1, relay), (2, nil)]), pane(3))
        XCTAssertEqual(PeerPaneOrigins.stripped(layout), pane(3))
    }

    func test_aRelayBackgroundTabIsLeftOutOfItsPane() {
        let layout = pane(1, tabs: [(1, nil), (2, origin(0xB2))])
        XCTAssertEqual(PeerPaneOrigins.stripped(layout), pane(1, tabs: [(1, nil)]))
    }

    /// A blocked leaf is still a relay leaf: an older client would attach its
    /// host surface id just the same.
    func test_aLeafWhoseOwnerIsUnknownIsStrippedLikeAnyRelayLeaf() {
        let layout = split(pane(1, origin: origin(nil)), pane(2))
        XCTAssertEqual(PeerPaneOrigins.stripped(layout), pane(2))
    }

    func test_aWorkspaceWithOnlyRelayPanesIsLeftOut() {
        let workspaces = [
            workspace(1, pane(1, origin: origin(0xB1))),
            workspace(2, split(pane(2), pane(3, origin: origin(0xB3)))),
        ]
        let stripped = PeerPaneOrigins.stripped(workspaces)
        XCTAssertEqual(stripped.map(\.workspaceID), [Data([2])])
        XCTAssertEqual(stripped.first?.layout, pane(2))
    }

    /// End to end: relay leaves reach only a client that resolves origins,
    /// and the two gates are independent of each other.
    func test_eachClientReceivesOnlyTheLeavesItAdvertisedItCanHandle() async throws {
        let roster = [
            workspace(1, split(pane(1), pane(2, origin: origin(0xB2)))),
            workspace(2, split(pane(3), pane(4, owner: 0xA4))),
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
        let sockPath = "/tmp/tm-peer-origins-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }
        let server = PeerServer(socketPath: sockPath, provider: RosterProvider(roster))
        try await server.start()
        defer { Task { await server.stop() } }

        func list(_ capabilities: [String]) async throws -> [Termmesh_Peer_V1_Workspace] {
            let transport = try await UnixSocketTransport.connect(socketPath: sockPath)
            let session = PeerSession(transport: transport)
            _ = try await session.handshake(options: PeerSessionOptions(capabilities: capabilities))
            let workspaces = try await session.listWorkspaces()
            try await session.sendGoodbye(reason: "origins test done")
            await transport.close()
            return workspaces
        }
        let withoutOwnerPanes = PeerCapability.supported.filter {
            $0 != PeerCapability.workspaceSessionOwnerPanesV1
        }

        let resolving = try await list(PeerCapability.supported + [PeerCapability.paneOriginV1])
        XCTAssertEqual(resolving, roster)

        let current = try await list(PeerCapability.supported)
        XCTAssertEqual(current, PeerPaneOrigins.stripped(roster))

        let originsOnly = try await list(withoutOwnerPanes + [PeerCapability.paneOriginV1])
        XCTAssertEqual(originsOnly, PeerSessionOwnerPanes.stripped(roster))

        let neither = try await list(withoutOwnerPanes)
        XCTAssertEqual(neither, PeerPaneOrigins.stripped(PeerSessionOwnerPanes.stripped(roster)))
    }

    func test_pushedLayoutsAreFilteredForAClientThatCannotResolveOrigins() async throws {
        let sockPath = "/tmp/tm-peer-origins-push-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: sockPath) }
        let server = PeerServer(socketPath: sockPath, provider: StaticSurfaceProvider(surfaces: []))
        try await server.start()
        defer { Task { await server.stop() } }

        func connect(_ capabilities: [String]) async throws -> (PeerSession, UnixSocketTransport) {
            let transport = try await UnixSocketTransport.connect(socketPath: sockPath)
            let session = PeerSession(transport: transport)
            _ = try await session.handshake(options: PeerSessionOptions(capabilities: capabilities))
            try await session.subscribeWorkspaceList()
            guard case .workspaceListChanged = try await session.receiveNextMessage() else {
                XCTFail("expected the initial roster snapshot")
                return (session, transport)
            }
            return (session, transport)
        }
        let (resolving, resolvingTransport) = try await connect(
            PeerCapability.supported + [PeerCapability.paneOriginV1]
        )
        let (legacy, legacyTransport) = try await connect(PeerCapability.supported)

        let mixed = split(pane(2), pane(3, origin: origin(0xB3)))
        await server.broadcastWorkspaceLayoutChanged(workspaceID: Data([2]), layout: mixed)
        guard case .workspaceLayoutChanged(_, let fullLayout) = try await resolving.receiveNextMessage(),
              case .workspaceLayoutChanged(_, let strippedLayout) = try await legacy.receiveNextMessage()
        else { return XCTFail("expected a layout push on both connections") }
        XCTAssertEqual(fullLayout, mixed)
        XCTAssertEqual(strippedLayout, pane(2))

        // A layout of relay leaves only reaches the resolving client; the
        // legacy client's next message is the layout after it.
        await server.broadcastWorkspaceLayoutChanged(workspaceID: Data([1]), layout: pane(1, origin: origin(0xB1)))
        await server.broadcastWorkspaceLayoutChanged(workspaceID: Data([2]), layout: pane(4))
        guard case .workspaceLayoutChanged(let relayID, _) = try await resolving.receiveNextMessage(),
              case .workspaceLayoutChanged(let nextID, let nextLayout) = try await legacy.receiveNextMessage()
        else { return XCTFail("expected layout pushes") }
        XCTAssertEqual(relayID, Data([1]))
        XCTAssertEqual(nextID, Data([2]))
        XCTAssertEqual(nextLayout, pane(4))

        try await resolving.sendGoodbye(reason: "origins push test done")
        try await legacy.sendGoodbye(reason: "origins push test done")
        await resolvingTransport.close()
        await legacyTransport.close()
    }
}
