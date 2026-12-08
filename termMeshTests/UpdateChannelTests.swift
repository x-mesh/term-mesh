import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class UpdateChannelTests: XCTestCase {
    private func version(_ raw: String) -> ReleaseVersion {
        guard let parsed = ReleaseVersion(raw) else {
            XCTFail("\(raw) did not parse")
            return ReleaseVersion("0.0.0")!
        }
        return parsed
    }

    func testPreviewSortsBelowTheReleaseItLeadsUpTo() {
        XCTAssertLessThan(version("0.315.0-preview.3"), version("0.315.0"))
        XCTAssertLessThan(version("0.315.0"), version("0.316.0-preview.1"))
        XCTAssertLessThan(version("0.315.0-preview.2"), version("0.315.0-preview.10"))
        XCTAssertLessThan(version("0.9.0"), version("0.100.0"))
        XCTAssertEqual(version("v0.315.0-preview.1"), version("0.315.0-preview.1"))
    }

    func testOnlyStableAndPreviewShapesParse() {
        for raw in ["0.315", "0.315.0-beta.1", "0.315.0-preview.", "0.315.0-preview.x", "", "0"] {
            XCTAssertNil(ReleaseVersion(raw), raw)
        }
        XCTAssertEqual(version("0.315.0-preview.1").description, "0.315.0-preview.1")
        XCTAssertTrue(version("0.315.0-preview.1").isPreview)
        XCTAssertFalse(version("0.315.0").isPreview)
    }

    func testInstalledChannelComesFromTheCaskroom() {
        XCTAssertEqual(UpdateChannel.installed { $0 == "term-mesh" }, .stable)
        XCTAssertEqual(UpdateChannel.installed { $0 == "term-mesh@preview" }, .preview)
        XCTAssertEqual(UpdateChannel.installed { _ in true }, .stable)
        XCTAssertNil(UpdateChannel.installed { _ in false })
    }

    /// A stable release after a preview of the same base must count as newer,
    /// or the bundled commands are not reinstalled when a preview user moves
    /// to stable.
    func testCommandInstallerTreatsStableAsNewerThanItsPreview() {
        XCTAssertTrue(ClaudeCommandInstaller.isNewer("0.315.0", than: "0.315.0-preview.3"))
        XCTAssertTrue(ClaudeCommandInstaller.isNewer("0.315.0-preview.2", than: "0.315.0-preview.1"))
        XCTAssertTrue(ClaudeCommandInstaller.isNewer("0.315.0-preview.1", than: "0.314.0"))
        XCTAssertFalse(ClaudeCommandInstaller.isNewer("0.315.0-preview.1", than: "0.315.0"))
        XCTAssertTrue(ClaudeCommandInstaller.isNewer("0.315.0", than: ""))
    }
}
