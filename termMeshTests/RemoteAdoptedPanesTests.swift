import Bonsplit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class RemoteAdoptedPanesTests: XCTestCase {
    private func roundTrip(_ pane: SavedRemotePane) throws -> SavedRemotePane {
        try JSONDecoder().decode(SavedRemotePane.self, from: JSONEncoder().encode(pane))
    }

    func test_rRetriesAFailedPaneAndAnyOtherKeyClosesIt() {
        XCTAssertEqual(RemoteAdoptedPanes.noticeAnswer(Data("r".utf8)), .retry)
        XCTAssertEqual(RemoteAdoptedPanes.noticeAnswer(Data("R".utf8)), .retry)
        XCTAssertEqual(RemoteAdoptedPanes.noticeAnswer(Data("\r".utf8)), .close)
        XCTAssertEqual(RemoteAdoptedPanes.noticeAnswer(Data("q".utf8)), .close)
        XCTAssertEqual(RemoteAdoptedPanes.noticeAnswer(Data("\u{1B}[A".utf8)), .close)
        XCTAssertNil(RemoteAdoptedPanes.noticeAnswer(Data()))
    }

    func test_aDirectPaneReferenceSurvivesJSON() throws {
        let pane = SavedRemotePane(
            host: .direct(sockPath: "/tmp/peer.sock"),
            surfaceIDHex: "0a0b", hostInstanceIDHex: "ff00", title: "build", lifetime: .keepAlive
        )
        XCTAssertEqual(try roundTrip(pane), pane)
    }

    func test_anSSHPaneReferenceSurvivesJSONWithAndWithoutOptions() throws {
        for (port, identity) in [(nil, nil), (2222, "/home/u/.ssh/id")] as [(Int?, String?)] {
            let pane = SavedRemotePane(
                host: .ssh(target: "u@h", remoteSockPath: "/run/peer.sock", port: port, identityFile: identity),
                surfaceIDHex: "01", hostInstanceIDHex: "02", title: "t", lifetime: .temporary
            )
            XCTAssertEqual(try roundTrip(pane), pane)
        }
    }

    func test_aSavedHostConvertsToAndFromTheLiveSpec() {
        let hosts: [SavedRemoteHost] = [
            .direct(sockPath: "/tmp/p.sock"),
            .ssh(target: "u@h", remoteSockPath: "/r.sock", port: nil, identityFile: nil),
            .ssh(target: "u@h", remoteSockPath: "/r.sock", port: 22, identityFile: "/k"),
        ]
        for host in hosts {
            XCTAssertEqual(SavedRemoteHost(host.spec), host)
        }
        let specs: [PeerPaneHostSpec] = [
            .direct(sockPath: "/tmp/p.sock"),
            .ssh(target: "u@h", remoteSockPath: "/r.sock", port: 22, identityFile: "/k"),
        ]
        for spec in specs {
            XCTAssertEqual(SavedRemoteHost(spec).spec, spec)
        }
    }

    func test_aSessionWrittenBeforeTheFieldHasNoRemotePanes() throws {
        let json = #"{"title":"Terminal 1","directory":"/tmp","isPinned":false}"#
        let decoded = try JSONDecoder().decode(SavedWorkspaceState.self, from: Data(json.utf8))
        XCTAssertNil(decoded.remotePanes)
        XCTAssertEqual(decoded.title, "Terminal 1")
    }

    func test_remotePanesItCannotReadCostOnlyThemselves() throws {
        let json = #"{"title":"Terminal 1","directory":"/tmp","isPinned":true,"remotePanes":{"tab-1":7}}"#
        let decoded = try JSONDecoder().decode(SavedWorkspaceState.self, from: Data(json.utf8))
        XCTAssertNil(decoded.remotePanes)
        XCTAssertEqual(decoded.title, "Terminal 1")
        XCTAssertTrue(decoded.isPinned)
    }

    func test_hexRoundTripsAndRejectsBadInput() {
        let data = Data([0x00, 0x0a, 0xff, 0x7e])
        XCTAssertEqual(RemoteAdoptedPanes.hex(data), "000aff7e")
        XCTAssertEqual(RemoteAdoptedPanes.data(hex: "000aff7e"), data)
        XCTAssertEqual(RemoteAdoptedPanes.data(hex: ""), Data())
        XCTAssertNil(RemoteAdoptedPanes.data(hex: "abc"))
        XCTAssertNil(RemoteAdoptedPanes.data(hex: "zz"))
    }

    private func ref(_ surface: String, instance: String = "aa") -> SavedRemotePane {
        SavedRemotePane(
            host: .direct(sockPath: "/tmp/p.sock"),
            surfaceIDHex: surface, hostInstanceIDHex: instance, title: "t", lifetime: .keepAlive
        )
    }

    private func pane(_ ids: [String], selected: String?) -> ExternalPaneNode {
        ExternalPaneNode(
            id: UUID().uuidString,
            frame: PixelRect(x: 0, y: 0, width: 1, height: 1),
            tabs: ids.map { ExternalTab(id: $0, title: $0) },
            selectedTabId: selected
        )
    }

    func test_aListedSurfaceIsAttachedByItsIndex() {
        let result = RemoteAdoptedPanes.check(
            saved: ref("0b"), surfaceIDs: [Data([0x0a]), Data([0x0b])], hostInstanceID: Data([0xaa])
        )
        XCTAssertEqual(result, .attach(index: 1))
    }

    func test_aSurfaceTheHostNoLongerListsIsGone() {
        let result = RemoteAdoptedPanes.check(
            saved: ref("0c"), surfaceIDs: [Data([0x0a])], hostInstanceID: Data([0xaa])
        )
        XCTAssertEqual(result, .surfaceGone)
    }

    func test_aDifferentHostInstanceMeansTheHostRestarted() {
        let result = RemoteAdoptedPanes.check(
            saved: ref("0a", instance: "aa"), surfaceIDs: [Data([0x0a])], hostInstanceID: Data([0xbb])
        )
        XCTAssertEqual(result, .hostRestarted)
    }

    func test_anInstanceNobodyKnowsDoesNotMeanARestart() {
        XCTAssertEqual(
            RemoteAdoptedPanes.check(saved: ref("0a", instance: ""), surfaceIDs: [Data([0x0a])], hostInstanceID: Data([0xbb])),
            .attach(index: 0)
        )
        XCTAssertEqual(
            RemoteAdoptedPanes.check(saved: ref("0a", instance: "aa"), surfaceIDs: [Data([0x0a])], hostInstanceID: Data()),
            .attach(index: 0)
        )
    }

    func test_anAttachWithoutInstanceIDsIsUnverified() {
        XCTAssertTrue(RemoteAdoptedPanes.instanceIsVerifiable(saved: ref("0a", instance: "aa"), hostInstanceID: Data([0xaa])))
        XCTAssertFalse(RemoteAdoptedPanes.instanceIsVerifiable(saved: ref("0a", instance: ""), hostInstanceID: Data([0xaa])))
        XCTAssertFalse(RemoteAdoptedPanes.instanceIsVerifiable(saved: ref("0a", instance: "aa"), hostInstanceID: Data()))
    }

    func test_sshStderrSortsReachFailures() {
        typealias F = RemoteAdoptedPanes.ReachFailure
        let cases: [(String, F)] = [
            ("ssh stderr: root@h: Permission denied (publickey).", .authentication),
            ("Received disconnect: Too many authentication failures", .authentication),
            ("@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@", .hostIdentityChanged),
            ("Host key verification failed.", .hostIdentityChanged),
            ("ssh: Could not resolve hostname nope: nodename nor servname provided", .unreachable),
            ("ssh: connect to host h port 22: Connection refused", .unreachable),
            ("ssh: connect to host h port 22: Operation timed out", .unreachable),
            ("ssh: connect to host h port 22: No route to host", .unreachable),
            ("h's tunnel was replaced and no new connection came up to join", .other),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(RemoteAdoptedPanes.reachFailure(from: text), expected, text)
        }
    }

    func test_eachReachFailureUsesTheExpectedUserMessage() {
        typealias F = RemoteAdoptedPanes.ReachFailure
        let messages: [(F, String)] = [
            (.authentication, "The host refused the SSH login."),
            (.hostIdentityChanged, "The host's SSH identity changed. Another machine may answer at this address."),
            (.unreachable, "Could not reach the host."),
            (.other, "Could not reach the host."),
        ]
        for (failure, expected) in messages {
            XCTAssertEqual(RemoteAdoptedPanes.reachFailureMessage(failure), expected)
        }
    }

    func test_onlyAnSSHHostMissingFromTheListCountsAsRemoved() {
        let ssh = SavedRemoteHost.ssh(target: "u@h", remoteSockPath: "/run/p.sock", port: nil, identityFile: nil)
        XCTAssertTrue(RemoteAdoptedPanes.profileWasRemoved(host: ssh) { _ in false })
        XCTAssertFalse(RemoteAdoptedPanes.profileWasRemoved(host: ssh) { $0 == "u@h" })
        XCTAssertFalse(RemoteAdoptedPanes.profileWasRemoved(host: .direct(sockPath: "/tmp/p.sock")) { _ in false })
    }

    func test_aPaneOfOnlyRemoteTabsRestoresTheSelectedOneFirstAndDropsThePlaceholder() {
        let saved = pane(["a", "b", "c"], selected: "b")
        let plan = RemoteAdoptedPanes.restorePlan(
            for: saved, refs: ["a": ref("01"), "b": ref("02"), "c": ref("03")]
        )
        XCTAssertEqual(plan.refs.map(\.tabID), ["b", "a", "c"])
        XCTAssertFalse(plan.keepsPlaceholder)
    }

    func test_aPaneWithALocalTabKeepsItsPlaceholder() {
        let saved = pane(["a", "local"], selected: "local")
        let plan = RemoteAdoptedPanes.restorePlan(for: saved, refs: ["a": ref("01")])
        XCTAssertEqual(plan.refs.map(\.tabID), ["a"])
        XCTAssertTrue(plan.keepsPlaceholder)
    }

    func test_aPaneWithNoReferencesKeepsItsPlaceholder() {
        let plan = RemoteAdoptedPanes.restorePlan(for: pane(["a"], selected: "a"), refs: [:])
        XCTAssertTrue(plan.refs.isEmpty)
        XCTAssertTrue(plan.keepsPlaceholder)
    }

    func test_aWaitingRemotePaneReadsNothingUntilToldAndCanBeAskedToRetry() throws {
        let script = RemoteAdoptedPanes.RemotePaneHold.script
        let wait = try XCTUnwrap(script.range(of: "sleep 0.02"))
        if let read = script.range(of: "read ") {
            XCTAssertGreaterThan(read.lowerBound, wait.lowerBound)
        }
        XCTAssertTrue(script.contains("$TERMMESH_HOLD_FILE.retry"))

        let hold = RemoteAdoptedPanes.RemotePaneHold()
        XCTAssertTrue(hold.command.hasPrefix("/bin/sh '"))
        let file = try XCTUnwrap(hold.environment["TERMMESH_HOLD_FILE"])
        XCTAssertEqual(hold.retryPath, file + ".retry")
        hold.fail("gone")
        let shown = try String(contentsOfFile: file + ".failed", encoding: .utf8)
        XCTAssertTrue(shown.hasPrefix("gone"))
        try FileManager.default.removeItem(atPath: file + ".failed")
    }
}
