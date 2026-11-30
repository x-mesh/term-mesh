import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class ActivityWindowModelTests: XCTestCase {
    func testActivityTabsKeepExistingOperationalPaths() {
        XCTAssertEqual(
            ActivityWindowController.Tab.allCases.map(\.key),
            ["logs", "connections", "remote_work"]
        )
        XCTAssertEqual(ActivityWindowController.Tab(key: "logs"), .logs)
        XCTAssertEqual(ActivityWindowController.Tab(key: "connections"), .connections)
        XCTAssertEqual(ActivityWindowController.Tab(key: "remote_work"), .remoteWork)
    }

    func testLegacyDiagnosticsTabRedirectsToOverview() {
        XCTAssertEqual(
            ActivityWindowController.debugTabRoute(for: "diagnostics"),
            .diagnosticsOverview
        )
    }

    func testInvalidActivityTabDoesNotRedirect() {
        XCTAssertNil(ActivityWindowController.debugTabRoute(for: "unknown"))
    }

    func testActivityModelKeepsLogsAsDefaultAndWorkspaceAdoption() {
        let model = ActivityWindowModel()
        XCTAssertEqual(model.selectedTab, .logs)
        XCTAssertNil(model.workspaceID)
        model.adoptSelectedWorkspace()
    }
}
