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

    /// The window beside a fake helper and app. The files are real.
    @MainActor
    private final class Stage {
        let directory: URL
        var helperRuns = true
        var appPIDs: Set<pid_t> = []
        var windowShown = false
        var opened: [String] = []
        var quits = 0
        var failures = 0
        private(set) var model: UpdateProgressModel!

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            model = UpdateProgressModel(
                config: UpdateProgressWindow.config(
                    version: "2", caskToken: "term-mesh", appPath: directory.path + "/term-mesh.app", shellCount: 0
                ),
                directory: directory,
                system: .init(
                    helperRuns: { [unowned self] in helperRuns },
                    runningAppPIDs: { [unowned self] _ in appPIDs },
                    showsWindow: { [unowned self] _ in windowShown },
                    openApp: { [unowned self] path, done in opened.append(path); done() },
                    quit: { [unowned self] in quits += 1 }
                )
            )
            model.onFailure = { [unowned self] in failures += 1 }
        }

        func helperReports(_ phase: String) throws {
            try (phase + "\n").write(
                to: directory.appendingPathComponent(UpdateProgressFiles.phase), atomically: true, encoding: .utf8
            )
            model.poll()
        }

        var answer: String? {
            try? String(contentsOf: directory.appendingPathComponent(UpdateProgressFiles.answer), encoding: .utf8)
        }
    }

    private func withStage(_ body: (Stage) throws -> Void) throws {
        let stage = try Stage()
        defer { try? FileManager.default.removeItem(at: stage.directory) }
        try body(stage)
    }

    func testTryAgainTellsTheHelperAndShowsTheInstallUntilTheNextResult() throws {
        try withStage { stage in
            try stage.helperReports("installing")
            try stage.helperReports("failed")
            XCTAssertEqual(stage.model.phase, .failed)
            stage.model.poll()
            XCTAssertEqual(stage.failures, 1, "one failure asks once")

            stage.model.retry()
            XCTAssertEqual(stage.answer, "retry")
            // The helper has not taken the answer yet: its file still says failed.
            stage.model.poll()
            XCTAssertEqual(stage.model.phase, .installing)

            try stage.helperReports("installing")
            try stage.helperReports("failed")
            XCTAssertEqual(stage.model.phase, .failed)
            XCTAssertEqual(stage.failures, 2)
            XCTAssertEqual(stage.quits, 0)
        }
    }

    func testOpenPreviousVersionLeavesTheAppToAHelperThatRuns() throws {
        try withStage { stage in
            try stage.helperReports("failed")
            stage.model.openInstalled()
            XCTAssertEqual(stage.answer, "open")
            XCTAssertEqual(stage.opened, [], "the helper opens it; two launches would race")
            try stage.helperReports("reopening")
            XCTAssertEqual(stage.model.phase, .reopening)
            stage.appPIDs = [11]
            stage.model.poll()
            XCTAssertEqual(stage.quits, 0, "the app has no window yet")
            stage.windowShown = true
            stage.model.poll()
            XCTAssertEqual(stage.quits, 1)
        }
    }

    func testOpenPreviousVersionOpensTheAppWhenTheHelperIsGone() throws {
        try withStage { stage in
            try stage.helperReports("installing")
            stage.helperRuns = false
            stage.model.poll()
            XCTAssertEqual(stage.model.phase, .failed)
            stage.model.openInstalled()
            XCTAssertNil(stage.answer)
            XCTAssertEqual(stage.opened, [stage.model.config.appPath])
            XCTAssertEqual(stage.quits, 1)
        }
    }

    func testTheAppThatIsQuittingIsNotTakenForAReopenedOne() throws {
        try withStage { stage in
            stage.appPIDs = [10]
            try stage.helperReports("installing")
            stage.helperRuns = false
            stage.model.poll()
            XCTAssertEqual(stage.model.phase, .failed)
            XCTAssertEqual(stage.quits, 0)
        }
        try withStage { stage in
            stage.appPIDs = [10]
            try stage.helperReports("installing")
            stage.helperRuns = false
            stage.appPIDs = [11]
            stage.model.poll()
            XCTAssertEqual(stage.quits, 1)
        }
    }

    func testAnAppWithoutItsPlistIsNotComplete() throws {
        try withStage { stage in
            let contents = URL(fileURLWithPath: stage.model.config.appPath).appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            XCTAssertFalse(stage.model.appIsComplete)
            try Data().write(to: contents.appendingPathComponent("Info.plist"))
            XCTAssertTrue(stage.model.appIsComplete)
        }
    }

    func testNoShellCountWithoutShells() {
        let config = UpdateProgressWindow.config(version: "1", caskToken: "term-mesh", appPath: "/a", shellCount: 0)
        XCTAssertEqual(config.shellsKept, "")
    }
}
