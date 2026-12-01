import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class RelayConnectionDiagnosticProviderTests: XCTestCase {
    func testFactoryUsesProviderID() {
        let provider = RelayConnectionDiagnostics.makeProvider(center: DiagnosticCenter(snapshotProvider: { _ in DiagnosticsSnapshot() }))
        XCTAssertEqual(provider.id, "relay-connection")
    }

    private func pane(
        surface: String = "SECRET-SURFACE", host: String = "ssh:secret@example.com:/tmp/secret.sock",
        rx: UInt64 = 0, tx: UInt64 = 0, drop: UInt64 = 0, chunks: UInt64 = 0,
        liveness: String = "live", health: String = "ok", startup: String = "ready",
        lastNs: UInt64? = nil, hostKind: String = "unknown", hostVersion: String? = nil
    ) -> RelayPaneSnapshot {
        RelayPaneSnapshot(
            hostKey: host, hostLabel: "SECRET-LABEL", title: "SECRET-TITLE", surfaceID: surface,
            startupState: startup, liveness: liveness, health: health,
            bytesReceived: rx, bytesDelivered: tx, bytesDropped: drop, chunksReceived: chunks,
            outputP95Ms: nil, inputP95Ms: nil,
            workspaceTitle: "SECRET-WS", workingDirectoryName: "SECRET-CWD", surfaceShortID: "SECRET-SHORT",
            lastHostByteUptimeNs: lastNs, hostKind: hostKind, hostVersion: hostVersion
        )
    }

    private func makeSampler(_ panes: @escaping () -> [RelayPaneSnapshot], uptime: UInt64 = 10_000_000_000) -> RelayConnectionSampler {
        RelayConnectionSampler(snapshotProvider: panes, uptimeNs: { uptime })
    }

    private func value(_ record: DiagnosticSampleRecord, _ key: String) -> String? {
        record.fields.first { $0.key == key }?.value
    }

    func testSampleIsAnonymousAndFirstSampleHasZeroDelta() {
        let sampler = makeSampler { [self.pane(rx: 5)] }
        let records = sampler.sample(now: Date())
        XCTAssertEqual(records.map(\.event), ["relay.appear", "relay.sample"])
        let sample = records[1]
        XCTAssertEqual(value(sample, "pane"), "p1")
        XCTAssertEqual(value(sample, "host"), "h1")
        XCTAssertEqual(value(sample, "rx_delta"), "0")
        XCTAssertEqual(value(sample, "host_kind"), "unknown")
        let text = records.flatMap { [$0.event] + $0.fields.flatMap { [$0.key, $0.value] } }.joined(separator: " ")
        for secret in ["SECRET", "example.com", "secret.sock"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
    }

    func testDeltaAndAge() {
        var current = pane(rx: 10, tx: 8, drop: 1, chunks: 2, lastNs: 9_000_000_000)
        let sampler = makeSampler { [current] }
        _ = sampler.sample(now: Date())
        current = pane(rx: 30, tx: 20, drop: 4, chunks: 7, lastNs: 9_000_000_000)
        let sample = sampler.sample(now: Date())[0]
        XCTAssertEqual(sample.event, "relay.sample")
        XCTAssertEqual(value(sample, "rx_delta"), "20")
        XCTAssertEqual(value(sample, "tx_delta"), "12")
        XCTAssertEqual(value(sample, "drop_delta"), "3")
        XCTAssertEqual(value(sample, "chunk_delta"), "5")
        XCTAssertNil(value(sample, "reset"))
        XCTAssertEqual(value(sample, "last_host_byte_age_ms"), "1000")
    }

    func testCounterDecreaseWritesResetAndRebases() {
        var current = pane(rx: 100)
        let sampler = makeSampler { [current] }
        _ = sampler.sample(now: Date())
        current = pane(rx: 5)
        let reset = sampler.sample(now: Date())[0]
        XCTAssertEqual(value(reset, "reset"), "1")
        XCTAssertEqual(value(reset, "rx_delta"), "0")
        current = pane(rx: 9)
        let next = sampler.sample(now: Date())[0]
        XCTAssertEqual(value(next, "rx_delta"), "4")
        XCTAssertNil(value(next, "reset"))
    }

    func testAgeIsNoneForNilOrZero() {
        var current = pane(lastNs: nil)
        let sampler = makeSampler { [current] }
        XCTAssertEqual(value(sampler.sample(now: Date())[1], "last_host_byte_age_ms"), "none")
        current = pane(lastNs: 0)
        XCTAssertEqual(value(sampler.sample(now: Date())[0], "last_host_byte_age_ms"), "none")
    }

    func testAppearTransitionAndGone() {
        var panes = [pane(surface: "A")]
        let sampler = makeSampler { panes }
        XCTAssertEqual(sampler.sample(now: Date()).map(\.event), ["relay.appear", "relay.sample"])
        panes = [pane(surface: "A", liveness: "stalled", health: "degraded"), pane(surface: "B", host: "other")]
        let records = sampler.sample(now: Date())
        XCTAssertEqual(records.map(\.event), ["relay.transition", "relay.transition", "relay.sample", "relay.appear", "relay.sample"])
        XCTAssertEqual(records[0].fields.map(\.value), ["p1", "liveness", "live", "stalled"])
        XCTAssertEqual(records[1].fields.map(\.value), ["p1", "health", "ok", "degraded"])
        XCTAssertEqual(value(records[4], "pane"), "p2")
        XCTAssertEqual(value(records[4], "host"), "h2")
        panes = [pane(surface: "B", host: "other")]
        let gone = sampler.sample(now: Date())
        XCTAssertEqual(gone.map(\.event), ["relay.sample", "relay.gone"])
        XCTAssertEqual(value(gone[1], "pane"), "p1")
    }

    func testStartupOnlyChangeIsATransition() {
        var current = pane(startup: "arming")
        let sampler = makeSampler { [current] }
        _ = sampler.sample(now: Date())
        current = pane(startup: "ready")
        let transitions = sampler.sample(now: Date()).filter { $0.event == "relay.transition" }
        XCTAssertEqual(transitions.count, 1)
        XCTAssertEqual(value(transitions[0], "field"), "startup")
        XCTAssertEqual(value(transitions[0], "from"), "arming")
        XCTAssertEqual(value(transitions[0], "to"), "ready")
    }

    func testResetForgetsCountersAndNumbers() {
        var panes = [pane(surface: "A", host: "hostA", rx: 10), pane(surface: "B", host: "hostB", rx: 10)]
        let sampler = makeSampler { panes }
        _ = sampler.sample(now: Date())
        sampler.reset()
        panes = [pane(surface: "B", host: "hostB", rx: 50)]
        let records = sampler.sample(now: Date())
        XCTAssertEqual(records.map(\.event), ["relay.appear", "relay.sample"])
        XCTAssertEqual(value(records[1], "pane"), "p1")
        XCTAssertEqual(value(records[1], "host"), "h1")
        XCTAssertEqual(value(records[1], "rx_delta"), "0")
    }

    func testAgeIsZeroWhenTheLastByteIsAfterTheSampleClock() {
        let sampler = makeSampler({ [self.pane(lastNs: 20_000_000_000)] }, uptime: 10_000_000_000)
        let sample = sampler.sample(now: Date()).first { $0.event == "relay.sample" }!
        XCTAssertEqual(value(sample, "last_host_byte_age_ms"), "0")
    }

    func testHostKindFollowsTheAdvertisedSessionOwner() {
        typealias Diagnostics = RelayConnectionDiagnostics
        // No handshake has answered yet.
        XCTAssertEqual(Diagnostics.hostKind(sessionOwnerSocket: nil, servingSocket: "/r/peer.sock"), "unknown")
        // A daemon owns its own sessions: it advertises nothing or its own socket.
        XCTAssertEqual(Diagnostics.hostKind(sessionOwnerSocket: "", servingSocket: "/r/peer.sock"), "daemon")
        XCTAssertEqual(Diagnostics.hostKind(sessionOwnerSocket: "/r/peer.sock", servingSocket: "/r/peer.sock"), "daemon")
        // A Mac app names its separate daemon as the session owner.
        XCTAssertEqual(Diagnostics.hostKind(sessionOwnerSocket: "/r/meshd.sock", servingSocket: "/r/peer.sock"), "app")
        XCTAssertEqual(Diagnostics.hostKind(sessionOwnerSocket: "/r/meshd.sock", servingSocket: nil), "app")
    }

    func testSampleWritesHostKindOnlyFromTheAllowList() {
        for (kind, expected) in [("daemon", "daemon"), ("app", "app"), ("unknown", "unknown"), ("/Users/secret", "unknown")] {
            let sampler = makeSampler { [self.pane(hostKind: kind)] }
            let sample = sampler.sample(now: Date()).first { $0.event == "relay.sample" }
            XCTAssertEqual(sample.flatMap { value($0, "host_kind") }, expected)
        }
    }

    func testAppearRecordsTheHostVersionAndALaterChangeIsATransition() {
        var current = pane(hostVersion: "0.297.0")
        let sampler = makeSampler { [current] }
        let appear = sampler.sample(now: Date()).first { $0.event == "relay.appear" }
        XCTAssertEqual(appear.flatMap { value($0, "host_version") }, "0.297.0")
        current = pane(hostVersion: "0.301.0")
        let transitions = sampler.sample(now: Date()).filter { $0.event == "relay.transition" }
        XCTAssertEqual(transitions.map { $0.fields.map(\.value) }, [["p1", "host_version", "0.297.0", "0.301.0"]])
    }

    func testRecordedVersionKeepsOnlyVersionText() {
        typealias Diagnostics = RelayConnectionDiagnostics
        XCTAssertEqual(Diagnostics.recordedVersion("0.301.0"), "0.301.0")
        XCTAssertEqual(Diagnostics.recordedVersion(" 1.4.1-HEAD+3c9f85e\n"), "1.4.1-HEAD+3c9f85e")
        XCTAssertEqual(Diagnostics.recordedVersion(nil), "unknown")
        XCTAssertEqual(Diagnostics.recordedVersion(""), "unknown")
        XCTAssertEqual(Diagnostics.recordedVersion("/Users/secret"), "unknown")
        XCTAssertEqual(Diagnostics.recordedVersion("0.301.0 alice@host"), "unknown")
        XCTAssertEqual(Diagnostics.recordedVersion(String(repeating: "1", count: 33)), "unknown")
    }

    func testFactoryIsImplemented() {
        let provider = RelayConnectionDiagnostics.makeProvider(center: DiagnosticCenter(snapshotProvider: { _ in DiagnosticsSnapshot() }))
        XCTAssertTrue(provider.isImplemented)
    }
}
