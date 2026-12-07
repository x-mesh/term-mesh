import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class DiagnosticCenterTests: XCTestCase {
    nonisolated private static let aliceKey = "ssh:testuser@alice-host:/run/tm-peer.sock"
    private static let orphanKey = "ssh:root@orphan:/run/tm-peer.sock"

    private func relayPane(
        key: String = aliceKey, surfaceID: String = "surface-1", health: String = "live"
    ) -> RelayPaneSnapshot {
        RelayPaneSnapshot(
            hostKey: key, hostLabel: "alice-host", title: "shell", surfaceID: surfaceID,
            startupState: health == "live" ? "started" : health,
            liveness: health == "live" ? "live" : "ended", health: health,
            bytesReceived: 1, bytesDelivered: 1, bytesDropped: 0, chunksReceived: 1,
            outputP95Ms: nil, inputP95Ms: nil
        )
    }
    private final class ProbeRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(path: String, onMain: Bool)] = []
        var answer: Bool

        init(answer: Bool) { self.answer = answer }

        func probe(_ path: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            calls.append((path, Thread.isMainThread))
            return answer
        }

        var count: Int { lock.lock(); defer { lock.unlock() }; return calls.count }
        var anyOnMain: Bool { lock.lock(); defer { lock.unlock() }; return calls.contains { $0.onMain } }
    }

    private static let peerSocketPath = "/tmp/term-meshd-peer.sock"

    private func connectedStatus(connected: Bool = true) -> TermMeshDaemon.DaemonStatus {
        var value = status(connected: connected)
        value.peerSocketPath = connected ? Self.peerSocketPath : nil
        return value
    }

    private func center(
        probe: ProbeRecorder, connected: Bool = true, now: @escaping () -> Date = { Date(timeIntervalSince1970: 0) }
    ) -> DiagnosticCenter {
        DiagnosticCenter(
            daemonStatusProvider: { self.connectedStatus(connected: connected) },
            snapshotProvider: { status in self.snapshot(daemon: status) },
            clock: now,
            peerSocketProbe: probe.probe
        )
    }

    private func status(connected: Bool = true, socketExists: Bool = true) -> TermMeshDaemon.DaemonStatus {
        TermMeshDaemon.DaemonStatus(
            connected: connected,
            pid: connected ? 42 : nil,
            uptimeSecs: connected ? 10 : nil,
            binaryPath: "/Users/alice/term-meshd",
            binaryExists: connected,
            socketPath: "/tmp/term-meshd.sock",
            socketExists: socketExists,
            logPath: "/Users/alice/term-meshd.log",
            logExists: connected,
            appVariant: "Debug",
            bundleIdentifier: "com.termmesh.app.debug",
            subsystems: []
        )
    }

    private func snapshot(
        daemon: TermMeshDaemon.DaemonStatus? = nil,
        capturedAt: Date = Date(timeIntervalSince1970: 100),
        hostState: String = "connected",
        includeMissingSurface: Bool = false,
        leaderProcessActive: Bool = true,
        leaderProcessActiveKnown: Bool = true,
        relayPanes: [RelayPaneSnapshot] = []
    ) -> DiagnosticsSnapshot {
        DiagnosticsSnapshot(
            capturedAt: capturedAt,
            daemonStatus: daemon,
            peerHosts: [PeerHostSnapshot(
                id: "peer-1",
                displayName: "alice-host",
                state: hostState,
                sshTarget: "testuser@198.51.100.7:22",
                remoteSockPath: "\(NSHomeDirectory())/run/peer.sock",
                activeSockPath: "/tmp/peer.sock",
                servingAppVersion: "0.297.0",
                workspaceCount: 1,
                teamCount: 1,
                projectRecords: [ProjectRecordSnapshot(
                    name: "rca",
                    projectID: "project-1",
                    workingDirectory: "\(NSHomeDirectory())/work/rca",
                    revision: 1,
                    ownedByRequester: true,
                    leaderSurfacePresent: !includeMissingSurface,
                    leaderProcessActive: leaderProcessActive,
                    leaderProcessActiveKnown: leaderProcessActiveKnown,
                    agentCount: 1
                )],
                isLaunchable: true,
                teamHostReadiness: "ready",
                failureReason: hostState == "failed" ? "connection refused" : nil,
                healthBaseline: nil,
                endpointKeys: [Self.aliceKey]
            )],
            relayPanes: relayPanes
        )
    }

    func test_localSnapshotIsAvailableBeforeDaemonRefresh() {
        let expectedDate = Date(timeIntervalSince1970: 100)
        let center = DiagnosticCenter(
            daemonStatusProvider: { XCTFail("daemon status must not be requested during init"); return self.status() },
            snapshotProvider: { _ in self.snapshot(capturedAt: expectedDate) }
        )

        XCTAssertEqual(center.liveSnapshot.capturedAt, expectedDate)
        XCTAssertTrue(center.daemonAwaitingStatus)
        XCTAssertEqual(center.topologyRows.first?.kind, .app)
        XCTAssertEqual(center.topologyRows.first?.state, .observed)
    }

    func test_daemonRefreshIsSingleFlight() async {
        let lock = NSLock()
        var callCount = 0
        let center = DiagnosticCenter(
            daemonStatusProvider: {
                lock.lock()
                callCount += 1
                lock.unlock()
                Thread.sleep(forTimeInterval: 0.05)
                return self.status()
            },
            snapshotProvider: { status in self.snapshot(daemon: status) }
        )

        async let first: Void = center.refreshDaemonStatus()
        async let second: Void = center.refreshDaemonStatus()
        _ = await (first, second)

        XCTAssertEqual(callCount, 1)
        XCTAssertFalse(center.daemonAwaitingStatus)
        XCTAssertEqual(center.daemonStatus?.connected, true)
    }

    func test_hiddenCenterStopsPeriodicRefresh() async throws {
        let center = DiagnosticCenter(
            daemonStatusProvider: { self.status() },
            snapshotProvider: { status in self.snapshot(daemon: status) }
        )

        center.setVisible(true, refreshInterval: 0.01)
        XCTAssertTrue(center.isPeriodicRefreshing)
        center.setVisible(false)
        try await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertFalse(center.isPeriodicRefreshing)
        XCTAssertFalse(center.isVisible)
    }

    func test_liveHealthDoesNotUseCapturedBaselineAndUnknownIsExplicit() {
        var live = snapshot()
        live.peerHosts[0].healthBaseline = PeerHostHealthBaseline(
            serviceActive: true,
            controlPathPresent: false,
            controlRPC: .unavailable,
            peerPathPresent: true
        )
        let evidence = DiagnosticsTriage.liveEvidence(for: live)
        XCTAssertFalse(evidence.contains { $0.state == .problem && $0.id.contains("health") })

        let unknown = DiagnosticsTriage.liveEvidence(for: DiagnosticsSnapshot())
        XCTAssertTrue(unknown.contains { $0.id == "daemon.unknown" && $0.state == .unknown })
    }

    func test_exportUsesOneRedactorForStructuredSnapshotAndText() {
        let center = DiagnosticCenter(
            snapshotProvider: { _ in self.snapshot() }
        )
        let safe = center.safeSnapshotForExport()
        let text = center.exportText()

        XCTAssertEqual(safe.peerHosts.first?.displayName, "<host-1>")
        XCTAssertFalse(text.contains("198.51.100.7"))
        XCTAssertFalse(text.contains("/Users/testuser"))
        XCTAssertTrue(text.contains("<host-1>"))
    }

    func test_topologyRowsRepresentOnlyObservedRelationships() {
        let center = DiagnosticCenter(
            snapshotProvider: { _ in self.snapshot(includeMissingSurface: true) }
        )

        XCTAssertEqual(center.topologyRows.map(\.kind), [.app, .daemon, .peer, .workspace, .surface])
        XCTAssertEqual(center.topologyRows.last?.state, .problem)
        XCTAssertEqual(center.topologyRows.last?.parentID, "workspace:peer-1:project-1")
    }

    func test_topologyMarksRecordedButInactiveLeaderAsProblem() {
        let center = DiagnosticCenter(
            snapshotProvider: { _ in self.snapshot(leaderProcessActive: false) }
        )

        let leader = center.topologyRows.last
        XCTAssertEqual(leader?.kind, .surface)
        XCTAssertEqual(leader?.state, .problem)
        XCTAssertEqual(leader?.title, "Leader inactive")
    }

    func test_topologyLeaderStateFollowsMeasuredProcess() {
        let active = DiagnosticCenter(snapshotProvider: { _ in self.snapshot() })
        XCTAssertEqual(active.topologyRows.last?.state, .observed)

        let unmeasured = DiagnosticCenter(
            snapshotProvider: { _ in self.snapshot(leaderProcessActive: false, leaderProcessActiveKnown: false) }
        )
        XCTAssertEqual(unmeasured.topologyRows.last?.state, .unknown)
    }

    func test_liveSamplesAreBoundedAndKeepMeasuredValues() {
        var tick = 0
        let center = DiagnosticCenter(
            snapshotProvider: { _ in
                tick += 1
                var value = self.snapshot(capturedAt: Date(timeIntervalSince1970: Double(tick)))
                value.activityTail = Array(repeating: "activity", count: tick)
                value.daemonLogTail = Array(repeating: "daemon", count: tick / 2)
                return value
            }
        )

        for _ in 0..<130 { center.refreshLocalSnapshot() }

        XCTAssertEqual(center.liveSamples.count, 120)
        XCTAssertEqual(center.liveSamples.last?.activityEventCount, 131)
        XCTAssertEqual(center.liveSamples.last?.daemonEventCount, 65)
    }

    func test_liveRelayOverridesSavedHostAndAddsSurfaceEvidence() {
        var value = snapshot(relayPanes: [RelayPaneSnapshot(
            hostKey: "ssh:testuser@alice-host:/run/tm-peer.sock",
            hostLabel: "alice-host", title: "shell", surfaceID: "surface-1",
            startupState: "started", liveness: "live", health: "live",
            bytesReceived: 2048, bytesDelivered: 2048, bytesDropped: 0, chunksReceived: 4,
            outputP95Ms: 1.5, inputP95Ms: 2.0,
            hostResources: PeerHostResourceSnapshot(
                load1M: 1.2, load5M: 0.8, load15M: 0.5, memoryPercent: 63,
                netRxBytesPerSec: 1_500_000, netTxBytesPerSec: 240_000
            ),
            workspaceID: "workspace-1", workspaceTitle: "Project rca",
            workingDirectoryName: "rca", surfaceShortID: "a3c249ca"
        )])
        value.peerHosts[0].state = "saved"
        let center = DiagnosticCenter(snapshotProvider: { _ in value })

        let host = center.topologyRows.first { $0.kind == .peer }
        let surface = center.topologyRows.first { $0.id == "relay-surface:surface-1" }
        let workspace = center.topologyRows.first {
            $0.kind == .workspace && $0.title == "Project rca"
        }
        XCTAssertEqual(host?.state, .observed)
        XCTAssertTrue(host?.detail.contains("1 attached") == true)
        XCTAssertTrue(host?.detail.contains("load 1.2 0.8 0.5") == true)
        XCTAssertTrue(host?.detail.contains("mem 63%") == true)
        XCTAssertEqual(host?.edgeDetail, "host net ↓1.5 MB/s ↑240 KB/s")
        XCTAssertEqual(workspace?.parentID, host?.id)
        XCTAssertEqual(surface?.parentID, workspace?.id)
        XCTAssertEqual(surface?.title, "shell · a3c249ca · rca")
        XCTAssertEqual(surface?.state, .observed)
        XCTAssertTrue(surface?.detail.contains("delivered") == true)
        XCTAssertTrue(surface?.detail.contains("output p95 1.5 ms") == true)
        XCTAssertTrue(surface?.detail.contains("input p95 2.0 ms") == true)
        XCTAssertEqual(center.liveSummary.liveRelayCount, 1)
        XCTAssertEqual(center.liveSummary.relayBytesDelivered, 2048)
    }

    func test_sameHostNameWithDifferentUserDoesNotAttachToTheSavedHost() {
        let rootKey = "ssh:root@alice-host:/run/tm-peer.sock"
        let value = snapshot(relayPanes: [relayPane(key: rootKey)])
        let center = DiagnosticCenter(snapshotProvider: { _ in value })

        let host = center.topologyRows.first { $0.id == "peer:peer-1" }
        let standalone = center.topologyRows.first { $0.id == "relay-peer:\(rootKey)" }
        let workspace = center.topologyRows.first { $0.parentID == standalone?.id && $0.kind == .workspace }
        let surface = center.topologyRows.first { $0.id == "relay-surface:surface-1" }
        XCTAssertFalse(host?.detail.contains("attached") == true)
        XCTAssertEqual(standalone?.title, "alice-host")
        XCTAssertTrue(standalone?.detail.hasPrefix("\(rootKey) · 1 attached") == true)
        XCTAssertEqual(surface?.parentID, workspace?.id)
    }

    func test_hostTakesPanesOfEveryEndpointKeyButNotAnotherPort() {
        let teamKey = "ssh:testuser@alice-host:/run/tm-session.sock"
        let otherPortKey = "ssh:testuser@alice-host#2222:/run/tm-peer.sock"
        var value = snapshot(relayPanes: [
            relayPane(key: Self.aliceKey, surfaceID: "surface-pane"),
            relayPane(key: teamKey, surfaceID: "surface-team"),
            relayPane(key: otherPortKey, surfaceID: "surface-port"),
        ])
        value.peerHosts[0].endpointKeys = [Self.aliceKey, teamKey]
        let center = DiagnosticCenter(snapshotProvider: { _ in value })

        func hostOf(_ surfaceID: String) -> String? {
            let surface = center.topologyRows.first { $0.id == "relay-surface:\(surfaceID)" }
            return center.topologyRows.first { $0.id == surface?.parentID }?.parentID
        }
        XCTAssertEqual(hostOf("surface-pane"), "peer:peer-1")
        XCTAssertEqual(hostOf("surface-team"), "peer:peer-1")
        XCTAssertEqual(hostOf("surface-port"), "relay-peer:\(otherPortKey)")
        XCTAssertTrue(center.topologyRows.first { $0.id == "peer:peer-1" }?.detail
            .hasPrefix("2 attached") == true)
    }

    func test_twoHostsSharingAKeyDoNotDuplicateItsSurfaces() {
        var value = snapshot(relayPanes: [relayPane()])
        var twin = value.peerHosts[0]
        twin.id = "peer-2"
        value.peerHosts.append(twin)
        let center = DiagnosticCenter(snapshotProvider: { _ in value })

        XCTAssertEqual(center.topologyRows.filter { $0.id == "relay-surface:surface-1" }.count, 1)
        let surface = center.topologyRows.first { $0.id == "relay-surface:surface-1" }
        XCTAssertEqual(center.topologyRows.first { $0.id == surface?.parentID }?.parentID, "peer:peer-1")
    }

    func test_aKeyListedTwiceByOneHostAttachesItsPanesOnce() {
        var value = snapshot(relayPanes: [relayPane()])
        value.peerHosts[0].endpointKeys = [Self.aliceKey, Self.aliceKey]
        let center = DiagnosticCenter(snapshotProvider: { _ in value })

        XCTAssertEqual(center.topologyRows.filter { $0.id == "relay-surface:surface-1" }.count, 1)
        XCTAssertTrue(center.topologyRows.first { $0.id == "peer:peer-1" }?.detail
            .contains("1 attached") == true)
    }

    func test_hostWithoutEndpointKeysTakesNoPanes() {
        var value = snapshot(relayPanes: [relayPane()])
        value.peerHosts[0].endpointKeys = []
        let center = DiagnosticCenter(snapshotProvider: { _ in value })

        XCTAssertNotNil(center.topologyRows.first { $0.id == "relay-peer:\(Self.aliceKey)" })
        XCTAssertFalse(center.topologyRows.first { $0.id == "peer:peer-1" }?.detail
            .contains("attached") == true)
    }

    func test_failedHostIsAProblemEvenWithALivePane() {
        let center = DiagnosticCenter(snapshotProvider: { _ in
            self.snapshot(hostState: "failed", relayPanes: [self.relayPane()])
        })
        let host = center.topologyRows.first { $0.id == "peer:peer-1" }
        XCTAssertEqual(host?.state, .problem)
        XCTAssertTrue(host?.detail.contains("1 live") == true)
        XCTAssertTrue(host?.detail.hasSuffix(" · host connection failed: connection refused") == true)
    }

    func test_failedHostWithOnlyEndedPanesShowsItsReason() {
        let center = DiagnosticCenter(snapshotProvider: { _ in
            self.snapshot(hostState: "failed", relayPanes: [self.relayPane(health: "failed")])
        })
        let host = center.topologyRows.first { $0.id == "peer:peer-1" }
        XCTAssertEqual(host?.state, .problem)
        XCTAssertTrue(host?.detail.contains("0 live") == true)
        XCTAssertTrue(host?.detail.hasSuffix("connection refused") == true)
    }

    func test_failedHostWithoutPanesKeepsItsReasonAsTheDetail() {
        let center = DiagnosticCenter(snapshotProvider: { _ in self.snapshot(hostState: "failed") })
        let host = center.topologyRows.first { $0.id == "peer:peer-1" }
        XCTAssertEqual(host?.state, .problem)
        XCTAssertEqual(host?.detail, "connection refused")
    }

    func test_failedHostWithoutAReasonStillSaysItFailed() {
        var value = snapshot(hostState: "failed", relayPanes: [relayPane()])
        value.peerHosts[0].failureReason = nil
        let center = DiagnosticCenter(snapshotProvider: { _ in value })
        let host = center.topologyRows.first { $0.id == "peer:peer-1" }
        XCTAssertEqual(host?.state, .problem)
        XCTAssertTrue(host?.detail.hasSuffix(" · host connection failed") == true)
    }

    func test_unmatchedLiveRelayCreatesStandalonePeerHierarchy() {
        let pane = RelayPaneSnapshot(
            hostKey: "ssh:root@orphan:/run/tm-peer.sock", hostLabel: "orphan",
            title: "shell", surfaceID: "surface-orphan", startupState: "started",
            liveness: "live", health: "live", bytesReceived: 10, bytesDelivered: 10,
            bytesDropped: 0, chunksReceived: 1, outputP95Ms: nil, inputP95Ms: nil,
            surfaceShortID: "aabbccdd"
        )
        let center = DiagnosticCenter(
            snapshotProvider: { _ in DiagnosticsSnapshot(relayPanes: [pane]) }
        )
        let peer = center.topologyRows.first { $0.id == "relay-peer:\(Self.orphanKey)" }
        let workspace = center.topologyRows.first {
            $0.parentID == peer?.id && $0.kind == .workspace
        }
        let surface = center.topologyRows.first { $0.id == "relay-surface:surface-orphan" }

        XCTAssertEqual(peer?.state, .observed)
        XCTAssertEqual(workspace?.title, "Unscoped surfaces")
        XCTAssertEqual(surface?.parentID, workspace?.id)
        XCTAssertEqual(surface?.title, "shell · aabbccdd")
    }

    func test_topologyNodesShowVersionsAndFlagAVersionUnlikeTheApp() async {
        var daemon = status()
        daemon.version = "0.301.0"
        let value = snapshot(relayPanes: [RelayPaneSnapshot(
            hostKey: "ssh:testuser@alice-host:/run/tm-peer.sock",
            hostLabel: "alice-host", title: "shell", surfaceID: "surface-1",
            startupState: "started", liveness: "live", health: "live",
            bytesReceived: 1, bytesDelivered: 1, bytesDropped: 0, chunksReceived: 1,
            outputP95Ms: nil, inputP95Ms: nil, hostKind: "daemon", hostVersion: "0.297.0"
        )])
        let center = DiagnosticCenter(
            daemonStatusProvider: { daemon },
            snapshotProvider: { _ in value },
            appVersion: "0.301.0"
        )
        await center.refreshDaemonStatus()

        let app = center.topologyRows.first { $0.kind == .app }
        let daemonRow = center.topologyRows.first { $0.kind == .daemon }
        let peer = center.topologyRows.first { $0.kind == .peer }
        XCTAssertEqual(app?.version, "v0.301.0")
        XCTAssertEqual(app?.versionDiffers, false)
        XCTAssertEqual(daemonRow?.version, "v0.301.0")
        XCTAssertEqual(daemonRow?.versionDiffers, false)
        XCTAssertEqual(peer?.version, "daemon v0.297.0")
        XCTAssertEqual(peer?.versionDiffers, true)
        XCTAssertEqual(peer?.state, .observed, "a version difference is not a problem state")
    }

    func test_topologyShowsButDoesNotJudgeAnUnparsableOrMissingVersion() {
        var value = snapshot()
        value.peerHosts[0].servingAppVersion = "dev-build"
        let unparsable = DiagnosticCenter(snapshotProvider: { _ in value }, appVersion: "0.301.0")
        let peer = unparsable.topologyRows.first { $0.kind == .peer }
        XCTAssertEqual(peer?.version, "dev-build")
        XCTAssertEqual(peer?.versionDiffers, false)
        XCTAssertNil(unparsable.topologyRows.first { $0.kind == .daemon }?.version)

        let noAppVersion = DiagnosticCenter(snapshotProvider: { _ in self.snapshot() }, appVersion: nil)
        XCTAssertNil(noAppVersion.topologyRows.first { $0.kind == .app }?.version)
        XCTAssertEqual(noAppVersion.topologyRows.first { $0.kind == .peer }?.version, "v0.297.0")
        XCTAssertEqual(noAppVersion.topologyRows.first { $0.kind == .peer }?.versionDiffers, false)
    }

    func test_unmatchedRelayPeerTakesItsVersionFromThePane() {
        let pane = RelayPaneSnapshot(
            hostKey: "ssh:root@orphan:/run/tm-peer.sock", hostLabel: "orphan",
            title: "shell", surfaceID: "surface-orphan", startupState: "started",
            liveness: "live", health: "live", bytesReceived: 10, bytesDelivered: 10,
            bytesDropped: 0, chunksReceived: 1, outputP95Ms: nil, inputP95Ms: nil,
            hostKind: "app", hostVersion: "v0.301.0"
        )
        let center = DiagnosticCenter(
            snapshotProvider: { _ in DiagnosticsSnapshot(relayPanes: [pane]) },
            appVersion: "0.301.0"
        )
        let peer = center.topologyRows.first { $0.id == "relay-peer:\(Self.orphanKey)" }
        XCTAssertEqual(peer?.version, "app v0.301.0")
        XCTAssertEqual(peer?.versionDiffers, false)
    }

    func test_topologyGraphHeightGivesEveryNodeOfTheTallestColumnRoom() {
        func row(_ id: String, _ kind: DiagnosticsTopologyKind, version: String? = nil) -> DiagnosticsTopologyRow {
            DiagnosticsTopologyRow(
                id: id, kind: kind, title: id, state: .observed,
                detail: "", parentID: nil, version: version
            )
        }
        let small = [row("app", .app, version: "v1"), row("d", .daemon, version: "v1")]
        XCTAssertEqual(TopologyGraphLayout.height(for: small), TopologyGraphLayout.minimumHeight)

        let surfaces = (0..<23).map { row("s\($0)", .surface) }
        let crowded = small + surfaces
        let height = TopologyGraphLayout.height(for: crowded)
        // Positions put count nodes on count + 1 equal gaps.
        XCTAssertGreaterThanOrEqual(height / 24, TopologyGraphLayout.plainNodePitch)

        let peers = (0..<6).map { row("p\($0)", .peer, version: "daemon v1") }
        XCTAssertGreaterThanOrEqual(
            TopologyGraphLayout.height(for: small + peers) / 8,
            TopologyGraphLayout.versionedNodePitch,
            "a column with version lines uses the taller pitch"
        )
    }

    func test_graphPositionsKeepNodesApartAndLeaveRoomForEdgeLabels() {
        func row(_ id: String, _ kind: DiagnosticsTopologyKind, edge: String? = nil) -> DiagnosticsTopologyRow {
            DiagnosticsTopologyRow(
                id: id, kind: kind, title: id, state: .observed, detail: "",
                parentID: nil, edgeDetail: edge
            )
        }
        var rows = [row("app", .app), row("daemon", .daemon)]
        rows += (0..<7).map { row("p\($0)", .peer, edge: "host net ↓1 KB/s ↑2 KB/s") }
        rows += (0..<4).map { row("s\($0)", .surface) }
        let size = CGSize(width: 980, height: TopologyGraphLayout.height(for: rows))
        let points = TopologyGraphLayout.positions(for: rows, size: size)
        XCTAssertEqual(points.count, rows.count)

        let width = TopologyGraphLayout.nodeWidth
        let app = points["app"]!, peer = points["p0"]!
        XCTAssertGreaterThanOrEqual(peer.x - app.x - width, 150, "labelled gap fits an edge label")
        for point in points.values {
            XCTAssertGreaterThanOrEqual(point.x - width / 2, 0)
            XCTAssertLessThanOrEqual(point.x + width / 2, size.width)
        }
        let peerYs = (0..<7).map { points["p\($0)"]!.y }.sorted()
        for pair in zip(peerYs, peerYs.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.1 - pair.0, TopologyGraphLayout.plainNodePitch - 1)
        }
    }

    func test_unmountedRelayPaneIsNotAProblemButAFailedOneIs() {
        func pane(_ id: String, health: String, startup: String, liveness: String) -> RelayPaneSnapshot {
            RelayPaneSnapshot(
                hostKey: "ssh:testuser@alice-host:/run/tm-peer.sock",
                hostLabel: "alice-host", title: "shell", surfaceID: id,
                startupState: startup, liveness: liveness, health: health,
                bytesReceived: 0, bytesDelivered: 0, bytesDropped: 0, chunksReceived: 0,
                workspaceID: "workspace-1", workspaceTitle: "Project aic"
            )
        }
        let value = snapshot(relayPanes: [
            pane("surface-pending", health: "pending", startup: "pending", liveness: "live"),
            pane("surface-starting", health: "starting", startup: "starting", liveness: "live"),
            pane("surface-failed", health: "failed", startup: "failed", liveness: "ended"),
        ])
        let center = DiagnosticCenter(snapshotProvider: { _ in value })
        let row = { (id: String) in center.topologyRows.first { $0.id == "relay-surface:\(id)" } }

        XCTAssertEqual(row("surface-pending")?.state, .unknown)
        XCTAssertEqual(row("surface-pending")?.relayHealth, "pending")
        XCTAssertEqual(row("surface-pending")?.peerSurfaceID, "surface-pending")
        XCTAssertEqual(row("surface-starting")?.state, .unknown)
        XCTAssertEqual(row("surface-failed")?.state, .problem)
    }

    func test_savedHostsWithoutLiveEvidenceAreCollapsed() {
        var value = snapshot()
        value.peerHosts[0].state = "saved"
        value.peerHosts[0].projectRecords = []
        value.peerHosts.append(value.peerHosts[0])
        let center = DiagnosticCenter(snapshotProvider: { _ in value })
        let saved = center.topologyRows.filter { $0.id == "saved-profiles" }
        guard let savedNode = saved.first else {
            return XCTFail("saved host profiles were not collapsed: \(center.topologyRows)")
        }
        XCTAssertEqual(saved.count, 1)
        XCTAssertTrue(savedNode.detail.contains("2 configured"))
        XCTAssertFalse(center.topologyRows.contains { $0.title == "alice-host" })
    }

    func test_peerSocketThatAcceptsNoConnectionMakesTheDaemonAProblem() async {
        let probe = ProbeRecorder(answer: false)
        let center = center(probe: probe)
        await center.refreshDaemonStatus()

        let daemon = center.topologyRows.first { $0.kind == .daemon }
        XCTAssertEqual(daemon?.state, .problem)
        XCTAssertTrue(daemon?.detail.contains(Self.peerSocketPath) == true)
        XCTAssertEqual(probe.count, 1)
        XCTAssertFalse(probe.anyOnMain, "the connect probe must run off the main thread")
    }

    func test_listeningPeerSocketKeepsTheDaemonObserved() async {
        let probe = ProbeRecorder(answer: true)
        let center = center(probe: probe)
        await center.refreshDaemonStatus()

        let daemon = center.topologyRows.first { $0.kind == .daemon }
        XCTAssertEqual(daemon?.state, .observed)
        XCTAssertTrue(daemon?.detail.hasSuffix(" Peer socket listening.") == true)
    }

    func test_unansweredDaemonIsNotProbed() async {
        let probe = ProbeRecorder(answer: true)
        let center = center(probe: probe, connected: false)
        await center.refreshDaemonStatus()

        XCTAssertEqual(probe.count, 0)
        XCTAssertNil(center.daemonStatus?.peerSocketListening)
    }

    func test_peerSocketIsProbedAtMostOncePerInterval() async {
        var now = Date(timeIntervalSince1970: 1_000)
        let probe = ProbeRecorder(answer: true)
        let center = center(probe: probe, now: { now })

        await center.refreshDaemonStatus()
        now = now.addingTimeInterval(59)
        probe.answer = false
        await center.refreshDaemonStatus()
        XCTAssertEqual(probe.count, 1)
        XCTAssertEqual(center.daemonStatus?.peerSocketListening, true, "inside the interval the last answer is reused")

        now = now.addingTimeInterval(2)
        await center.refreshDaemonStatus()
        XCTAssertEqual(probe.count, 2)
        XCTAssertEqual(center.daemonStatus?.peerSocketListening, false)
    }

    func test_relayLatencyPercentilesMatchLiveStatusShapes() {
        let output: [String: Any] = [
            "receive_to_feed": ["n": 7, "p95_ms": 1.25]
        ]
        let input: [String: Any] = [
            "total": ["n": 17, "p95_ms": 0.175459]
        ]

        XCTAssertEqual(
            PeerClientCoordinator.nestedPercentile(
                output, section: "receive_to_feed", stage: nil, key: "p95_ms"
            ),
            1.25
        )
        XCTAssertEqual(
            PeerClientCoordinator.nestedPercentile(
                input, section: "total", stage: nil, key: "p95_ms"
            ),
            0.175459
        )
    }
}
