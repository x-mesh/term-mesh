import XCTest
#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class ClaudeCommandInstallerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("retired-commands-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ name: String, managed: Bool) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let head = managed ? "<!-- term-mesh-managed: v1 -->\n" : ""
        try (head + "# \(name)\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func isManaged(_ url: URL) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8))?.hasPrefix("<!-- term-mesh-managed:") == true
    }

    func testRemovesOnlyTheManagedCopyOfARetiredCommand() throws {
        let managed = try write("release.md", managed: true)
        let users = try write("other.md", managed: false)

        try ClaudeCommandInstaller.removeRetiredCommands(
            ["release.md", "other.md", "missing.md"], in: dir,
            isManaged: isManaged
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: users.path), "a user's own file is never removed")
    }

    /// The caller keeps the install retry armed only when this throws, so a
    /// removal that fails must not look like a finished cleanup.
    func testAFailedRemovalThrowsSoTheInstallIsRetried() throws {
        let managed = try write("release.md", managed: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)

        XCTAssertThrowsError(try ClaudeCommandInstaller.removeRetiredCommands(
            ["release.md"], in: dir, isManaged: isManaged
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: managed.path))
    }
}
