import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class WorkspaceRemoteRetrievalModelsTests: XCTestCase {
    func test_typedID_roundTripsWithoutLosingIdentity() throws {
        let id = RemoteSessionID(rawValue: UUID(uuidString: "6E4B5423-EAA7-448A-85FD-2BB8B7842E22")!)

        let data = try JSONEncoder().encode(id)
        let decoded = try JSONDecoder().decode(RemoteSessionID.self, from: data)

        XCTAssertEqual(decoded, id)
    }

    func test_crossWorkspaceTemporaryLink_requiresKeepAlivePromotion() {
        let source = UUID()
        let destination = UUID()

        XCTAssertEqual(
            RemotePaneSafetyPolicy.linkDecision(
                lifetime: .temporary,
                sourceWorkspaceID: source,
                destinationWorkspaceID: destination
            ),
            .promoteToKeepAlive
        )
        XCTAssertEqual(
            RemotePaneSafetyPolicy.linkDecision(
                lifetime: .keepAlive,
                sourceWorkspaceID: source,
                destinationWorkspaceID: destination
            ),
            .link
        )
    }

    func test_presentations_areSidebarOnly() {
        XCTAssertEqual(Set(WorkspaceRetrievalPresentation.allCases), [.sidebar])
    }
}
