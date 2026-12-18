import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class LocalDaemonAgentsTests: XCTestCase {
    /// The daemon names an ensured surface `surface_id_from_name(key)`; every
    /// terminate after a detach or destroy depends on the app deriving the
    /// same bytes. Vector from Python's `uuid.uuid5` under the daemon's
    /// `SURFACE_NAMESPACE`.
    func testSurfaceIDMatchesTheDaemonDerivation() {
        let id = LocalDaemonAgents.surfaceID(forKey: "termmesh/team/t/agent/a/1234abcd")
        XCTAssertEqual(id.map { String(format: "%02x", $0) }.joined(), "5d143a0e77b659b7a01f35ddbf8399c9")
    }

    @MainActor
    func testEachLaunchGetsItsOwnKeyUnderTheMemberKey() {
        func spec() -> PeerRunnerSurfaceSpec {
            LocalDaemonAgents.claudeSurfaceSpec(
                teamName: "t", agentInstanceId: "a", claudePath: "/usr/local/bin/claude",
                model: "", effort: "", instructions: "", extraArgs: [], workingDirectory: "/tmp"
            )
        }
        let first = spec()
        let second = spec()
        let memberKey = TeamOrchestrator.peerAgentEnsureKey(teamName: "t", agentInstanceId: "a")
        XCTAssertTrue(first.key.hasPrefix(memberKey + "/"))
        XCTAssertNotEqual(first.key, second.key)
        XCTAssertEqual(first.kind, SessionHostPanes.agentSurfaceType)
        XCTAssertEqual(first.restartPolicy, .never)
        XCTAssertEqual(first.cwd, "/tmp")
    }

    func testEnvironmentMarksTheAgentAsShownHereAndDropsValuesTheDaemonRefuses() {
        let env = LocalDaemonAgents.environment(paneEnvironment: [
            "TERMMESH_SOCKET": "/tmp/app.sock",
            "TOO_LONG": String(repeating: "x", count: 4_097),
        ])
        XCTAssertEqual(env["TERMMESH_VIEWED_ON_THIS_MACHINE"], "1")
        XCTAssertEqual(env["TERMMESH_SOCKET"], "/tmp/app.sock")
        XCTAssertNil(env["TOO_LONG"])
    }

    func testOffUnlessTheSettingOrTheEnvironmentTurnsItOn() throws {
        let suite = "LocalDaemonAgentsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(LocalDaemonAgents.isEnabled(defaults: defaults, environment: [:]))
        XCTAssertTrue(LocalDaemonAgents.isEnabled(
            defaults: defaults, environment: ["TERMMESH_LOCAL_DAEMON_AGENTS": "1"]
        ))
        defaults.set(true, forKey: LocalDaemonAgents.defaultsKey)
        XCTAssertTrue(LocalDaemonAgents.isEnabled(defaults: defaults, environment: [:]))
    }
}
