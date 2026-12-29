import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class UpdateProgressTests: XCTestCase {
    private func decide(
        _ phase: UpdateProgressPhase, age: TimeInterval = 0, helperRuns: Bool = true, appRuns: Bool = false,
        appWasReopened: Bool = false, appShowsWindow: Bool = false
    ) -> UpdateProgressDecision {
        .decide(
            phase: phase, phaseAge: age, helperRuns: helperRuns, appRuns: appRuns,
            appWasReopened: appWasReopened, appShowsWindow: appShowsWindow
        )
    }

    func testWindowClosesOnceTheAppIsBackOrOverdue() {
        XCTAssertEqual(decide(.reopening), .show(.reopening))
        // The helper exits right after it opens the app.
        XCTAssertEqual(decide(.reopening, helperRuns: false), .show(.reopening))
        XCTAssertEqual(decide(.reopening, appShowsWindow: true), .close)
        XCTAssertEqual(decide(.reopening, age: UpdateProgressDecision.reopenLimit), .close)
    }

    func testAHelperThatDiesDuringTheInstallIsAFailure() {
        XCTAssertEqual(decide(.installing, age: 600), .show(.installing))
        XCTAssertEqual(decide(.installing, helperRuns: false), .show(.failed))
        XCTAssertEqual(decide(.failed, age: 600), .show(.failed))
    }

    func testAFailureLeavesOnceTheUserOpensTheApp() {
        XCTAssertEqual(decide(.failed, appRuns: true), .close)
        XCTAssertEqual(decide(.installing, helperRuns: false, appRuns: true, appWasReopened: true), .close)
        // The app is still quitting when the window comes up.
        XCTAssertEqual(decide(.installing, appRuns: true), .show(.installing))
        XCTAssertEqual(decide(.installing, helperRuns: false, appRuns: true), .show(.failed))
    }

    func testPrepareCopiesTheWindowOutOfTheBundle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        for version in ["1.0", "2.0"] {
            let path = try UpdateProgressWindow.prepare(
                version: version, caskToken: "term-mesh@preview", directory: directory, shellCount: 3
            )
            XCTAssertEqual(path, directory.path)
            XCTAssertTrue(FileManager.default.isExecutableFile(
                atPath: directory.appendingPathComponent(UpdateProgressFiles.executable).path
            ))
            let data = try Data(contentsOf: directory.appendingPathComponent(UpdateProgressFiles.config))
            let config = try JSONDecoder().decode(UpdateProgressConfig.self, from: data)
            XCTAssertEqual(config.appPath, Bundle.main.bundlePath)
            XCTAssertTrue(config.installing.contains(version))
            XCTAssertTrue(config.shellsKept.contains("3"))
            XCTAssertTrue(config.failedAppMissing.contains("x-mesh/tap/term-mesh@preview"))
        }
    }

    func testNoShellCountWithoutShells() {
        let config = UpdateProgressWindow.config(version: "1", caskToken: "term-mesh", appPath: "/a", shellCount: 0)
        XCTAssertEqual(config.shellsKept, "")
    }
}
