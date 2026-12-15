import PeerProto
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// `team.adopt_panels` for relay panes: the route file names the pane's
/// `tm-agent` opens, the payload and scripts that place and remove them, the
/// refusals, and which tracked routes come down. Only static and pure
/// functions run here, so no test mints a grant or reaches a host.
@MainActor
final class TeamAdoptRemoteMembersTests: XCTestCase {
    private typealias Orchestrator = TeamOrchestrator

    /// The vectors `remote_leader.rs` checks `surface_remote_leader_route_file`
    /// against. One file for both sides is what keeps the names equal.
    func testRouteFileNamesMatchTheVectorsTheClientIsTestedAgainst() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("daemon/term-mesh-cli/src/tm_agent/testdata/surface_route_file_names.json")
        let vectors = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [[String: Any]]
        )
        XCTAssertGreaterThanOrEqual(vectors.count, 8)
        for vector in vectors {
            let surfaceID = try XCTUnwrap(vector["surface_id"] as? String)
            XCTAssertEqual(
                Orchestrator.remoteSurfaceRouteFileName(surfaceID: surfaceID),
                vector["file_name"] as? String,
                surfaceID
            )
        }
    }

    func testA16ByteSurfaceIDNamesTheAppAndTheDaemonSpelling() throws {
        let bytes = Data([
            0xF2, 0x02, 0x3E, 0x62, 0x11, 0x11, 0x22, 0x22,
            0x33, 0x33, 0x44, 0x44, 0x55, 0x55, 0x66, 0x66,
        ])
        XCTAssertEqual(Orchestrator.remoteSurfaceRouteFileNames(surfaceID: bytes), [
            "surface-f2023e62-1111-2222-3333-444455556666.json",
            "surface-f2023e62111122223333444455556666.json",
        ])
        XCTAssertNil(Orchestrator.remoteSurfaceRouteFileNames(surfaceID: bytes.prefix(15)))
        XCTAssertNil(Orchestrator.remoteSurfaceRouteFileNames(surfaceID: bytes + Data([0])))
    }

    private func grant() -> Termmesh_Peer_V1_TeamLeaderGrant {
        var grant = Termmesh_Peer_V1_TeamLeaderGrant()
        grant.grantID = Data(repeating: 0xab, count: 32)
        grant.projectID = "name:demo"
        grant.teamUuid = "team-uuid"
        grant.expiresAtUnixSecs = 123
        return grant
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testPayloadCarriesNamesOnlyWhenGiven() throws {
        let plain = try object(Orchestrator.remoteAgentRouteFilePayload(grant()))
        XCTAssertEqual(Set(plain.keys), [
            "version", "grant_id_hex", "project_id", "team_uuid",
            "expires_at_unix_secs", "target_peer_id_hex",
        ])
        let named = try object(Orchestrator.remoteAgentRouteFilePayload(
            grant(), teamName: "ws-546b52d0", agentName: "executor"
        ))
        XCTAssertEqual(named["team_name"] as? String, "ws-546b52d0")
        XCTAssertEqual(named["agent_name"] as? String, "executor")
        XCTAssertEqual(named["grant_id_hex"] as? String, String(repeating: "ab", count: 32))
    }

    func testStagingWritesEveryNameFromStdinAndRemovalChecksTheGrant() {
        let names = ["surface-aa.json", "surface-bb.json"]
        let staging = Orchestrator.adoptedRemoteRouteStagingScript(fileNames: names)
        for name in names { XCTAssertTrue(staging.contains(name), staging) }
        XCTAssertTrue(staging.contains("cat >"), "the payload must come from stdin")
        XCTAssertTrue(staging.contains("mv -f"), "each name must be replaced atomically")
        XCTAssertFalse(staging.contains(String(repeating: "ab", count: 32)))

        let removal = Orchestrator.adoptedRemoteRouteRemovalScript(fileNames: names)
        for name in names { XCTAssertTrue(removal.contains(name), removal) }
        XCTAssertTrue(removal.contains("expected=$(cat)"), "the grant must come from stdin")
        XCTAssertTrue(removal.contains("case"), "only a file holding this grant is removed")
    }

    /// Run a script the way the host's SSH shell would, with `home` as HOME.
    private func runShell(_ script: String, home: URL, stdin: Data) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(stdin)
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testScriptsPlaceAndRemoveOnlyThisGrantsRouteFiles() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("adopt-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let names = [
            "surface-f2023e62-1111-2222-3333-444455556666.json",
            "surface-f2023e62111122223333444455556666.json",
        ]
        let payload = Orchestrator.remoteAgentRouteFilePayload(
            grant(), teamName: "ws-546b52d0", agentName: "executor"
        )
        let directory = home.appendingPathComponent(".term-mesh/agent-routes")

        let placed = try runShell(
            Orchestrator.adoptedRemoteRouteStagingScript(fileNames: names), home: home, stdin: payload
        )
        XCTAssertEqual(placed, "placed\n")
        XCTAssertEqual(try mode(directory), 0o700)
        for name in names {
            let file = directory.appendingPathComponent(name)
            XCTAssertEqual(try Data(contentsOf: file), payload, name)
            XCTAssertEqual(try mode(file), 0o600, name)
        }
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            names.sorted(),
            "no temporary file is left behind"
        )

        let removal = Orchestrator.adoptedRemoteRouteRemovalScript(fileNames: names)
        _ = try runShell(removal, home: home, stdin: Data(String(repeating: "cd", count: 32).utf8))
        for name in names {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path),
                "another grant's route stays: \(name)"
            )
        }
        let removed = try runShell(removal, home: home, stdin: Data(String(repeating: "ab", count: 32).utf8))
        XCTAssertEqual(removed, "removed\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testRefusalsNameWhyARelayPaneCannotReply() {
        let surface = Data(repeating: 1, count: 16)
        XCTAssertNotNil(Orchestrator.adoptedRemoteRefusal(
            surfaceID: Data(repeating: 1, count: 8), hostFound: true, sshTarget: "me@host"
        ))
        XCTAssertNotNil(Orchestrator.adoptedRemoteRefusal(
            surfaceID: surface, hostFound: false, sshTarget: nil
        ))
        let noSSH = Orchestrator.adoptedRemoteRefusal(surfaceID: surface, hostFound: true, sshTarget: "")
        XCTAssertTrue(noSSH?.contains("SSH") == true, noSSH ?? "nil")
        XCTAssertNil(Orchestrator.adoptedRemoteRefusal(
            surfaceID: surface, hostFound: true, sshTarget: "me@host"
        ))
        let error = Orchestrator.AdoptPanelsError.remoteMemberUnavailable(
            panelId: UUID(), reason: noSSH ?? ""
        )
        XCTAssertEqual(error.code, "remote_member_unavailable")
        XCTAssertTrue(error.description.contains("SSH"))
    }

    // MARK: Which routes come down

    private let workspaceId = UUID()
    private let leader = UUID()
    private let member = UUID()

    private func adoptedTeam() throws -> (Orchestrator.Team, Orchestrator.AgentMember) {
        let request = Orchestrator.AdoptPanelsRequest(
            workspaceId: workspaceId,
            leaderPanelId: leader,
            members: [.init(panelId: member, name: "executor")]
        )
        let planned = try Orchestrator.planAdoptPanels(
            request,
            existingTeams: [:],
            workspacePanelTitles: [leader: "claude", member: "claude"],
            workspaceDirectory: "/tmp/ws",
            panelWorkspace: { _ in nil }
        ).get()
        let agent = try XCTUnwrap(planned.adopted.first)
        // Adoption fills in only `remoteSurfaceID`. A `hostKey` would route
        // detach through `releaseRemoteAgent`, which stops the person's CLI.
        XCTAssertNil(agent.hostKey)
        XCTAssertFalse(agent.remoteSurfaceSpawned)
        XCTAssertFalse(agent.remoteAgentSurface)
        return (planned.team, agent)
    }

    private func target(_ agent: Orchestrator.AgentMember) -> Orchestrator.AdoptedRemoteTarget {
        let host = HostEntry(
            id: "ssh:me@host", displayName: "host",
            connectionState: .connected, workspaces: [], activeSockPath: "/tmp/host.sock"
        )
        return Orchestrator.AdoptedRemoteTarget(
            teamName: agent.teamName,
            agentName: agent.name,
            agentInstanceID: agent.agentInstanceId,
            workspaceID: workspaceId,
            panelID: member,
            surfaceID: Data(repeating: 1, count: 16),
            host: host,
            routeFileNames: ["surface-aa.json", "surface-bb.json"]
        )
    }

    private func tracked(_ agent: Orchestrator.AgentMember) -> [String: AdoptedRemoteRouteRegistry.Tracked] {
        [agent.agentInstanceId: .init(target: target(agent), grantID: Data([1]))]
    }

    func testARouteStaysWhileItsMemberAndPaneDo() throws {
        let (team, agent) = try adoptedTeam()
        let live: (UUID) -> Set<UUID>? = { [leader, member] _ in [leader, member] }
        XCTAssertEqual(AdoptedRemoteRouteRegistry.releasable(
            tracked: tracked(agent), teams: [team.id: team], livePanelIDs: live
        ), [])
    }

    func testARouteComesDownWhenItsMemberLeavesItsTeamGoesOrItsPaneCloses() throws {
        let (team, agent) = try adoptedTeam()
        let entries = tracked(agent)
        let live: (UUID) -> Set<UUID>? = { [leader, member] _ in [leader, member] }

        var without = team
        without.agents.removeAll()
        XCTAssertEqual(AdoptedRemoteRouteRegistry.releasable(
            tracked: entries, teams: [team.id: without], livePanelIDs: live
        ), [agent.agentInstanceId], "member detached")
        XCTAssertEqual(AdoptedRemoteRouteRegistry.releasable(
            tracked: entries, teams: [:], livePanelIDs: live
        ), [agent.agentInstanceId], "team deleted")
        XCTAssertEqual(AdoptedRemoteRouteRegistry.releasable(
            tracked: entries, teams: [team.id: team], livePanelIDs: { [leader] _ in [leader] }
        ), [agent.agentInstanceId], "pane closed")
        XCTAssertEqual(AdoptedRemoteRouteRegistry.releasable(
            tracked: entries, teams: [team.id: team], livePanelIDs: { _ in nil }
        ), [agent.agentInstanceId], "workspace closed")
    }

    // MARK: Placing and releasing, with the host and the control plane faked

    private struct MintFailed: Error {}

    /// Records every effect the route paths ask for, in place of SSH, the
    /// grant control plane, the roster save, and the log.
    @MainActor
    private final class FakeEffects {
        let grantID = Data(repeating: 0x5a, count: 32)
        var mintFails = false
        var stageSucceeds = true
        var livePanels: Set<UUID>?
        var minted: [(teamName: String, teamUUID: String?)] = []
        var revoked: [Data] = []
        var staged: [(fileNames: [String], payload: Data)] = []
        var removed: [(fileNames: [String], grantID: Data)] = []
        var saved: [Orchestrator.Team] = []
        var logs: [String] = []
        var leaseWhileStaging: Data?
        var stagingInstanceID: String?

        init(livePanels: Set<UUID>) { self.livePanels = livePanels }

        var effects: AdoptedRemoteRouteEffects {
            AdoptedRemoteRouteEffects(
                mintGrant: { [self] teamName, teamUUID in
                    minted.append((teamName, teamUUID))
                    if mintFails { throw MintFailed() }
                    var grant = Termmesh_Peer_V1_TeamLeaderGrant()
                    grant.grantID = grantID
                    grant.teamUuid = teamUUID ?? ""
                    return grant
                },
                revokeGrant: { [self] in revoked.append($0) },
                stage: { [self] _, fileNames, payload in
                    staged.append((fileNames, payload))
                    if let id = stagingInstanceID {
                        leaseWhileStaging = TeamOrchestrator.shared.remoteAgentRouteLeases[id]?.grantID
                    }
                    return stageSucceeds
                },
                remove: { [self] _, fileNames, grantID in
                    removed.append((fileNames, grantID))
                    return true
                },
                saveTeam: { [self] in saved.append($0) },
                log: { [self] in logs.append($0) }
            )
        }
    }

    private var liveTeamName: String?
    private var liveInstanceID: String?

    override func tearDown() async throws {
        if let liveTeamName { TeamOrchestrator.shared.teams[liveTeamName] = nil }
        if let liveInstanceID {
            TeamOrchestrator.shared.stopRemoteAgentRouteKeepalive(
                agentInstanceID: liveInstanceID, revoke: false
            )
        }
        try await super.tearDown()
    }

    /// The adopted team installed in the app's orchestrator, as
    /// `adoptPanels` leaves it, with a registry that uses `fake`.
    private func installed(
        _ fake: FakeEffects
    ) throws -> (Orchestrator.Team, Orchestrator.AgentMember, AdoptedRemoteRouteRegistry) {
        let (team, agent) = try adoptedTeam()
        TeamOrchestrator.shared.teams[team.id] = team
        liveTeamName = team.id
        liveInstanceID = agent.agentInstanceId
        fake.stagingInstanceID = agent.agentInstanceId
        let registry = AdoptedRemoteRouteRegistry(effects: fake.effects) { [fake] _ in fake.livePanels }
        return (team, agent, registry)
    }

    private func isMember(_ agent: Orchestrator.AgentMember, of team: Orchestrator.Team) -> Bool {
        TeamOrchestrator.shared.teams[team.id]?.agents
            .contains(where: { $0.agentInstanceId == agent.agentInstanceId }) == true
    }

    func testAGrantThatCannotBeIssuedTakesTheMemberBackOutAndSaysWhy() async throws {
        let fake = FakeEffects(livePanels: [leader, member])
        fake.mintFails = true
        let (team, agent, registry) = try installed(fake)

        await TeamOrchestrator.shared.placeAdoptedRemoteRoute(
            target(agent), teamUUID: team.teamUuid, registry: registry
        )

        XCTAssertEqual(fake.minted.map(\.teamName), [team.id])
        XCTAssertEqual(fake.minted.map(\.teamUUID), [team.teamUuid])
        XCTAssertFalse(isMember(agent, of: team))
        XCTAssertEqual(fake.saved.count, 1)
        XCTAssertFalse(fake.saved[0].agents.contains(where: { $0.agentInstanceId == agent.agentInstanceId }))
        XCTAssertTrue(fake.logs.contains(where: { $0.contains("no route grant could be issued") }), "\(fake.logs)")
        XCTAssertTrue(fake.staged.isEmpty, "nothing is written without a grant")
        XCTAssertNil(TeamOrchestrator.shared.remoteAgentRouteLeases[agent.agentInstanceId])
        XCTAssertTrue(registry.tracked.isEmpty)
        XCTAssertTrue(fake.revoked.isEmpty)
        XCTAssertTrue(fake.removed.isEmpty)
    }

    func testARouteFileThatCannotBeWrittenTakesTheMemberBackOutAndRevokesItsGrant() async throws {
        let fake = FakeEffects(livePanels: [leader, member])
        fake.stageSucceeds = false
        let (team, agent, registry) = try installed(fake)
        let route = target(agent)

        await TeamOrchestrator.shared.placeAdoptedRemoteRoute(
            route, teamUUID: team.teamUuid, registry: registry
        )

        XCTAssertEqual(fake.leaseWhileStaging, fake.grantID, "the lease is registered before the file is written")
        XCTAssertEqual(fake.staged.map(\.fileNames), [route.routeFileNames])
        XCTAssertFalse(isMember(agent, of: team))
        XCTAssertTrue(fake.logs.contains(where: { $0.contains("could not be written") }), "\(fake.logs)")
        XCTAssertNil(TeamOrchestrator.shared.remoteAgentRouteLeases[agent.agentInstanceId])
        XCTAssertTrue(registry.tracked.isEmpty)
        XCTAssertEqual(fake.revoked, [fake.grantID])
        XCTAssertEqual(fake.removed.map(\.fileNames), [route.routeFileNames])
        XCTAssertEqual(fake.removed.map(\.grantID), [fake.grantID])
    }

    /// A placed route: the member stays, the lease and the tracked entry hold
    /// the grant, and the file carries the team and member names.
    private func placed(
        _ fake: FakeEffects
    ) async throws -> (Orchestrator.Team, Orchestrator.AgentMember, AdoptedRemoteRouteRegistry) {
        let (team, agent, registry) = try installed(fake)
        await TeamOrchestrator.shared.placeAdoptedRemoteRoute(
            target(agent), teamUUID: team.teamUuid, registry: registry
        )
        XCTAssertTrue(isMember(agent, of: team))
        XCTAssertEqual(TeamOrchestrator.shared.remoteAgentRouteLeases[agent.agentInstanceId]?.grantID, fake.grantID)
        XCTAssertEqual(registry.tracked[agent.agentInstanceId]?.grantID, fake.grantID)
        let payload = try object(try XCTUnwrap(fake.staged.first?.payload))
        XCTAssertEqual(payload["team_name"] as? String, team.id)
        XCTAssertEqual(payload["agent_name"] as? String, agent.name)
        XCTAssertTrue(fake.revoked.isEmpty)
        XCTAssertTrue(fake.removed.isEmpty)
        XCTAssertTrue(fake.saved.isEmpty)
        return (team, agent, registry)
    }

    private func assertReleased(
        _ agent: Orchestrator.AgentMember,
        _ registry: AdoptedRemoteRouteRegistry,
        _ fake: FakeEffects,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let inFlight = registry.reconcile()
        XCTAssertEqual(inFlight.count, 1, file: file, line: line)
        for task in inFlight { await task.value }
        XCTAssertNil(TeamOrchestrator.shared.remoteAgentRouteLeases[agent.agentInstanceId], file: file, line: line)
        XCTAssertTrue(registry.tracked.isEmpty, file: file, line: line)
        XCTAssertEqual(fake.revoked, [fake.grantID], file: file, line: line)
        XCTAssertEqual(fake.removed.map(\.fileNames), [target(agent).routeFileNames], file: file, line: line)
        XCTAssertEqual(fake.removed.map(\.grantID), [fake.grantID], file: file, line: line)
        XCTAssertTrue(registry.reconcile().isEmpty, "a second pass finds nothing", file: file, line: line)
    }

    func testRemovingTheMemberRevokesAndDeletesItsRoute() async throws {
        let fake = FakeEffects(livePanels: [leader, member])
        let (team, agent, registry) = try await placed(fake)

        TeamOrchestrator.shared.teams[team.id]?.agents.removeAll {
            $0.agentInstanceId == agent.agentInstanceId
        }

        await assertReleased(agent, registry, fake)
    }

    func testDeletingTheTeamRevokesAndDeletesItsRoute() async throws {
        let fake = FakeEffects(livePanels: [leader, member])
        let (team, agent, registry) = try await placed(fake)

        TeamOrchestrator.shared.teams[team.id] = nil

        await assertReleased(agent, registry, fake)
    }

    func testClosingThePaneRevokesAndDeletesItsRouteButKeepsTheMember() async throws {
        let fake = FakeEffects(livePanels: [leader, member])
        let (team, agent, registry) = try await placed(fake)

        fake.livePanels = [leader]

        await assertReleased(agent, registry, fake)
        XCTAssertTrue(isMember(agent, of: team))
    }
}
