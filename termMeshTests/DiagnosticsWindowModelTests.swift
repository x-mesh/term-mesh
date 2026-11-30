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
    private func model(snapshot: DiagnosticsSnapshot = DiagnosticsSnapshot()) -> DiagnosticsWindowModel {
        DiagnosticsWindowModel(
            center: DiagnosticCenter(snapshotProvider: { _ in snapshot }, captureStore: nil),
            inputFocusProvider: InputFocusDiagnosticProvider(duration: 0)
        )
    }

    func testDefaultSectionIsOverviewAndAllSectionsAreReachable() {
        let model = model()
        XCTAssertEqual(model.selectedSection, .overview)
        XCTAssertEqual(DiagnosticsWindowController.Section.allCases.map(\.rawValue), ["overview", "live", "topology", "investigate"])

        model.selectedSection = .topology
        XCTAssertEqual(model.selectedSection, .topology)
    }

    func testUnknownEvidenceIsShownWhenLiveSourceIsMissing() {
        let model = model()
        XCTAssertEqual(model.overviewState, "Unknown")
        XCTAssertFalse(model.hasFindings)
        XCTAssertTrue(model.center.evidence.contains { $0.state == .unknown })
    }

    func testOnlyInputFocusProviderIsAvailable() {
        let model = model()
        XCTAssertTrue(model.providerIsAvailable("input-focus"))
        XCTAssertFalse(model.providerIsAvailable("relay"))
        XCTAssertEqual(model.providerUnavailableReason("render"), "This provider is not available in this build.")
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
}
