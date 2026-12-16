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

    private func writeSkill(_ name: String, managed: Bool, extra: String? = nil) throws -> URL {
        let skillDir = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        let marker = managed ? "<!-- term-mesh-managed: do not remove this line -->\n" : ""
        try ("---\nname: \(name)\n---\n" + marker + "# \(name)\n")
            .write(to: skillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        if let extra {
            try "notes".write(to: skillDir.appendingPathComponent(extra), atomically: true, encoding: .utf8)
        }
        return skillDir
    }

    private func isManagedSkill(_ url: URL) -> Bool {
        (try? String(contentsOf: url, encoding: .utf8))?.contains("\n<!-- term-mesh-managed:") == true
    }

    func testRemovesOnlyTheManagedCopyOfARetiredSkill() throws {
        let managed = try writeSkill("term-mesh-cli", managed: true)
        let users = try writeSkill("users-skill", managed: false)

        try ClaudeCommandInstaller.removeRetiredSkills(
            ["term-mesh-cli", "users-skill", "missing"], in: dir, isManaged: isManagedSkill
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.path), "the emptied skill directory goes too")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: users.appendingPathComponent("SKILL.md").path),
            "a user's own skill is never removed"
        )
    }

    func testKeepsFilesTheUserAddedNextToARetiredSkill() throws {
        let managed = try writeSkill("term-mesh-cli", managed: true, extra: "notes.md")

        try ClaudeCommandInstaller.removeRetiredSkills(["term-mesh-cli"], in: dir, isManaged: isManagedSkill)

        XCTAssertFalse(FileManager.default.fileExists(atPath: managed.appendingPathComponent("SKILL.md").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: managed.appendingPathComponent("notes.md").path))
    }

    /// A run that deleted SKILL.md but could not delete the directory leaves it
    /// empty; the retry must still remove it.
    func testARetryRemovesTheEmptyDirectoryLeftBehind() throws {
        let leftover = dir.appendingPathComponent("term-mesh-cli")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        let unrelated = dir.appendingPathComponent("users-empty")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)

        try ClaudeCommandInstaller.removeRetiredSkills(["term-mesh-cli"], in: dir, isManaged: isManagedSkill)

        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path), "only retired names are touched")
    }

    func testAFailedSkillRemovalThrowsSoTheInstallIsRetried() throws {
        let managed = try writeSkill("term-mesh-cli", managed: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: managed.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managed.path) }

        XCTAssertThrowsError(try ClaudeCommandInstaller.removeRetiredSkills(
            ["term-mesh-cli"], in: dir, isManaged: isManagedSkill
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: managed.appendingPathComponent("SKILL.md").path))
    }
}
