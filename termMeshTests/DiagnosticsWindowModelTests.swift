import AppKit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class DiagnosticsWindowModelTests: XCTestCase {
    @MainActor
    private func model(
        snapshot: DiagnosticsSnapshot = DiagnosticsSnapshot(),
        sampledProviders: [SampledDiagnosticProvider] = []
    ) -> DiagnosticsWindowModel {
        DiagnosticsWindowModel(
            center: DiagnosticCenter(snapshotProvider: { _ in snapshot }, captureStore: nil),
            inputFocusProvider: InputFocusDiagnosticProvider(duration: 0),
            sampledProviders: sampledProviders
        )
    }

    private func sampledProvider(id: String, implemented: Bool, directory: URL) -> SampledDiagnosticProvider {
        SampledDiagnosticProvider(
            id: id, title: "Title \(id)", symptom: "Symptom \(id)", isImplemented: implemented,
            recorder: DiagnosticSessionRecorder(id: id, directory: directory),
            sampler: EmptyDiagnosticSampler()
        )
    }

    func testDefaultSectionIsOverviewAndAllSectionsAreReachable() {
        let model = model()
        XCTAssertEqual(model.selectedSection, .overview)
        XCTAssertEqual(DiagnosticsWindowController.Section.allCases.map(\.rawValue), ["overview", "live", "topology", "history", "investigate"])

        model.selectedSection = .topology
        XCTAssertEqual(model.selectedSection, .topology)
    }

    func testLegacyActivityTabsOpenTheSectionThatNowHoldsThem() {
        typealias Section = DiagnosticsWindowController.Section
        XCTAssertEqual(Section(legacyActivityTab: "logs"), .live)
        XCTAssertEqual(Section(legacyActivityTab: "connections"), .topology)
        XCTAssertEqual(Section(legacyActivityTab: "remote_work"), .history)
        XCTAssertEqual(Section(legacyActivityTab: "diagnostics"), .overview)
        XCTAssertNil(Section(legacyActivityTab: "unknown"))
        XCTAssertNil(Section(legacyActivityTab: "history"))
    }

    func testHistoryHasNoWorkspaceUntilOneIsAdopted() {
        let model = model()
        XCTAssertNil(model.workspace)
        XCTAssertNil(model.workspaceID)
        XCTAssertEqual(model.debugSnapshot(window: nil)["history_has_workspace"] as? Bool, false)
    }

    func testHistoryAdoptsTheSelectedWorkspace() {
        let model = model()
        let workspace = Workspace(title: "history-adopt")
        model.adopt(workspace)
        XCTAssertTrue(model.workspace === workspace)
        XCTAssertEqual(model.workspaceID, workspace.id)
        XCTAssertEqual(model.debugSnapshot(window: nil)["history_has_workspace"] as? Bool, true)
    }

    func testClosingTheShownWorkspaceMovesHistoryToTheNewSelection() {
        let model = model()
        let closing = Workspace(title: "history-closing")
        let next = Workspace(title: "history-next")
        model.adopt(closing)
        model.workspaceDidClose(closing.id, selectedAfterClose: next)
        XCTAssertTrue(model.workspace === next)
        XCTAssertEqual(model.workspaceID, next.id)
    }

    func testClosingTheShownWorkspaceWithNoSelectionClearsHistory() {
        let model = model()
        let closing = Workspace(title: "history-last")
        model.adopt(closing)
        model.workspaceDidClose(closing.id, selectedAfterClose: nil)
        XCTAssertNil(model.workspace)
        XCTAssertNil(model.workspaceID)

        model.adopt(closing)
        model.workspaceDidClose(closing.id, selectedAfterClose: closing)
        XCTAssertNil(model.workspace, "a selection that still names the closed workspace is not adopted")
    }

    func testClosingAnotherWorkspaceKeepsHistory() {
        let model = model()
        let shown = Workspace(title: "history-shown")
        model.adopt(shown)
        model.workspaceDidClose(UUID(), selectedAfterClose: nil)
        XCTAssertTrue(model.workspace === shown)
    }

    func testWorkspaceCloseNotificationReachesHistory() {
        let model = model()
        let closing = Workspace(title: "history-notified")
        model.adopt(closing)
        NotificationCenter.default.post(
            name: .peerWorkspaceDidClose,
            object: nil,
            userInfo: ["workspaceID": closing.id]
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNotEqual(model.workspaceID, closing.id)
    }

    func testWorkspaceCloseNotificationWithoutAUUIDKeepsHistory() {
        let model = model()
        let shown = Workspace(title: "history-malformed")
        model.adopt(shown)
        for userInfo: [AnyHashable: Any]? in [nil, [:], ["workspaceID": shown.id.uuidString]] {
            NotificationCenter.default.post(name: .peerWorkspaceDidClose, object: nil, userInfo: userInfo)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(model.workspace === shown)
        XCTAssertEqual(model.workspaceID, shown.id)
    }

    func testCopiedLogTextPassesTheDiagnosticsRedactor() {
        let model = model()
        let home = NSHomeDirectory()
        let copied = model.redactForCopy("checkpoint failed in \(home)/work/project")
        XCTAssertFalse(copied.contains(home), copied)
    }

    func testCopiedLogTextMasksKnownPeerHosts() {
        let host = PeerHostSnapshot(
            id: "peer-1",
            displayName: "alice-host",
            state: "connected",
            sshTarget: "testuser@198.51.100.7:22",
            remoteSockPath: nil,
            activeSockPath: "/tmp/peer.sock",
            servingAppVersion: nil,
            workspaceCount: 0,
            teamCount: 0,
            isLaunchable: true,
            teamHostReadiness: "ready"
        )
        let model = model(snapshot: DiagnosticsSnapshot(peerHosts: [host]))
        let copied = model.redactForCopy("relay to testuser@198.51.100.7:22 dropped")
        XCTAssertFalse(copied.contains("198.51.100.7"), copied)
        XCTAssertFalse(copied.contains("testuser"), copied)
    }

    func testUnknownEvidenceIsShownWhenLiveSourceIsMissing() {
        let model = model()
        XCTAssertEqual(model.overviewState, "Unknown")
        XCTAssertFalse(model.hasFindings)
        XCTAssertTrue(model.center.evidence.contains { $0.state == .unknown })
    }

    func testProviderAvailabilityFollowsImplementation() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-diag-model-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = model(sampledProviders: [
            sampledProvider(id: "done", implemented: true, directory: directory),
            sampledProvider(id: "todo", implemented: false, directory: directory),
        ])
        XCTAssertTrue(model.providerIsAvailable("input-focus"))
        XCTAssertTrue(model.providerIsAvailable("done"))
        XCTAssertFalse(model.providerIsAvailable("todo"))
        XCTAssertFalse(model.providerIsAvailable("relay"))
        XCTAssertNil(model.providerUnavailableReason("done"))
        XCTAssertEqual(model.providerUnavailableReason("todo"), "Title todo is not implemented yet.")
        XCTAssertEqual(model.providerUnavailableReason("relay"), "This provider does not exist.")

        model.start(id: "todo")
        XCTAssertEqual(model.sampledProvider("todo")?.status.state, .stopped)
        model.start(id: "done")
        XCTAssertEqual(model.sampledProvider("done")?.status.state, .recording)
        model.stop(id: "done")
        XCTAssertEqual(model.sampledProvider("done")?.status.state, .stopped)
    }

    func testSampledExportFailureIsReported() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-diag-model-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = model(sampledProviders: [sampledProvider(id: "done", implemented: true, directory: directory)])
        let destination = directory.appendingPathComponent("missing-dir/export.log")
        XCTAssertFalse(model.export(id: "done", to: destination))
        XCTAssertNotNil(model.lastExportError)
        XCTAssertFalse(model.export(id: "unknown", to: destination))
    }

    func testDebugSnapshotListsEveryProvider() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-diag-model-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = model(sampledProviders: [sampledProvider(id: "todo", implemented: false, directory: directory)])
        let providers = model.debugSnapshot(window: nil)["providers"] as? [[String: Any]]
        XCTAssertEqual(providers?.compactMap { $0["id"] as? String }, ["input-focus", "todo"])
        XCTAssertEqual(providers?.compactMap { $0["implemented"] as? Bool }, [true, false])
        XCTAssertEqual(providers?.last?["state"] as? String, "stopped")
    }

    func testDebugSnapshotExposesSectionProviderUnknownAndMinimumFrameContract() {
        let model = model()
        model.selectedSection = .investigate
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        let payload = model.debugSnapshot(window: window)

        XCTAssertEqual(payload["section"] as? String, "investigate")
        XCTAssertEqual(payload["overview_state"] as? String, "Unknown")
        XCTAssertEqual(payload["unknown_count"] as? Int, 2)
        let frame = payload["frame"] as? [String: Any]
        XCTAssertEqual(frame?["width"] as? CGFloat, 800)
        XCTAssertEqual(frame?["height"] as? CGFloat, 600)
        let provider = payload["provider"] as? [String: Any]
        XCTAssertEqual(provider?["id"] as? String, "input-focus")
        XCTAssertEqual(payload["topology_edge_count"] as? Int, 1)
        XCTAssertEqual((payload["topology_resource_details"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(payload["topology_workspace_count"] as? Int, 0)
        XCTAssertEqual(payload["topology_unscoped_surface_count"] as? Int, 0)
        XCTAssertEqual(payload["topology_identified_surface_count"] as? Int, 0)
        XCTAssertEqual(payload["live_sample_count"] as? Int, 1)
    }

    func testInputFocusLabelsUseProviderValues() {
        let model = model()
        XCTAssertEqual(model.inputFocusEventCountText, "0")
        XCTAssertTrue(model.inputFocusBytesText.contains("0"))
        XCTAssertTrue(model.inputFocusBytesText.localizedCaseInsensitiveContains("B"))
    }

    func testDebugSnapshotReportsResourcesAndDistinguishesRealUnscopedTitle() {
        let resources = PeerHostResourceSnapshot(
            load1M: 1.2, load5M: 0.8, load15M: 0.5, memoryPercent: 63,
            netRxBytesPerSec: 1_500_000, netTxBytesPerSec: 240_000
        )
        let mapped = RelayPaneSnapshot(
            hostKey: "ssh:root@host:/run/tm-peer.sock", hostLabel: "host",
            title: "shell", surfaceID: "surface-mapped",
            startupState: "started", liveness: "live", health: "live",
            bytesReceived: 1, bytesDelivered: 1, bytesDropped: 0, chunksReceived: 1,
            outputP95Ms: nil, inputP95Ms: nil, hostResources: resources,
            workspaceID: "real-workspace", workspaceTitle: "Unscoped surfaces",
            workingDirectoryName: "project", surfaceShortID: "01020304"
        )
        let unscoped = RelayPaneSnapshot(
            hostKey: mapped.hostKey, hostLabel: mapped.hostLabel, title: "shell",
            surfaceID: "surface-unscoped", startupState: "started",
            liveness: "live", health: "live", bytesReceived: 1, bytesDelivered: 1,
            bytesDropped: 0, chunksReceived: 1, outputP95Ms: nil, inputP95Ms: nil,
            hostResources: resources, surfaceShortID: "05060708"
        )
        let model = model(snapshot: DiagnosticsSnapshot(relayPanes: [mapped, unscoped]))
        let payload = model.debugSnapshot(window: nil)
        let details = payload["topology_resource_details"] as? [[String: Any]]

        XCTAssertEqual(details?.count, 1)
        XCTAssertTrue((details?.first?["detail"] as? String)?.contains("load 1.2 0.8 0.5") == true)
        XCTAssertEqual(details?.first?["edge_detail"] as? String, "host net ↓1.5 MB/s ↑240 KB/s")
        XCTAssertEqual(payload["topology_workspace_count"] as? Int, 2)
        XCTAssertEqual(payload["topology_unscoped_surface_count"] as? Int, 1)
        XCTAssertEqual(payload["topology_identified_surface_count"] as? Int, 2)
    }
}
