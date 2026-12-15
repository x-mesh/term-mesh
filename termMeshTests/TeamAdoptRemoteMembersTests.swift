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

    private func tracked(_ agent: Orchestrator.AgentMember) -> [String: AdoptedRemoteRouteRegistry.Tracked] {
        let host = HostEntry(
            id: "ssh:me@host", displayName: "host",
            connectionState: .connected, workspaces: [], activeSockPath: "/tmp/host.sock"
        )
        let target = Orchestrator.AdoptedRemoteTarget(
            teamName: agent.teamName,
            agentName: agent.name,
            agentInstanceID: agent.agentInstanceId,
            workspaceID: workspaceId,
            panelID: member,
            surfaceID: Data(repeating: 1, count: 16),
            host: host,
            routeFileNames: ["surface-aa.json"]
        )
        return [agent.agentInstanceId: .init(target: target, grantID: Data([1]))]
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
}
