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
}
