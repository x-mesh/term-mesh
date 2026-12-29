import AppKit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// `session.json` restored a workspace's panes, title, and directory but not
/// its identity, so every relaunch handed the same workspace a new UUID. Every
/// sidecar keyed by that UUID — the project declaration that decides where a
/// hosted session's pane belongs, first among them — was therefore unreachable
/// after a restart, and the code reading it concluded the state had never
/// existed.
///
/// The feature that shipped the bug had passing tests: they fed
/// `declaredProjects` in as an argument, so no assertion could reach the state
/// a restart produces. These tests therefore drive the real
/// `savedSessionState()` / `restoreSessionForTests(_:)` round trip rather than
/// a hand-built struct, which is the only place the defect was ever visible.
@MainActor
final class SessionRestoreIdentityTests: XCTestCase {
    func testFutureSessionBytesArePreserved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("session.json")
        let data = Data("{\"version\":999,\"selectedIndex\":0,\"workspaces\":[]}".utf8)
        try data.write(to: url)
        XCTAssertNil(TabManager.loadSavedSession(at: url))
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let backup = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("session.json.unreadable-") })
        XCTAssertEqual(try Data(contentsOf: backup), data)
    }
    func testUpdatePreparationFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("session.json")
        let original = Data("original".utf8)
        try original.write(to: url)
        try FileManager.default.createDirectory(at: url.appendingPathExtension("before-update"), withIntermediateDirectories: false)
        XCTAssertThrowsError(try TabManager.writeSession(manager().savedSessionState(), to: url, backup: true))
        XCTAssertEqual(try Data(contentsOf: url), original)
        let uuid = UUID().uuidString
        let valid = "{\"team_uuid\":\"\(uuid)\",\"snapshot_path\":\"/tmp/snapshot\",\"agents_written\":1}"
        let wrong = "{\"team_uuid\":\"\(UUID().uuidString)\",\"snapshot_path\":\"/tmp/snapshot\",\"agents_written\":1}"
        XCTAssertFalse(TeamOrchestrator.validUpdateSnapshot(nil, uuid: uuid, agentCount: 1))
        XCTAssertFalse(TeamOrchestrator.validUpdateSnapshot(wrong, uuid: uuid, agentCount: 1))
        XCTAssertFalse(TeamOrchestrator.validUpdateSnapshot(valid, uuid: uuid, agentCount: 2))
        XCTAssertTrue(TeamOrchestrator.validUpdateSnapshot(valid, uuid: uuid, agentCount: 1))
    }

#if DEBUG
    private final class RestartProbe: BrewUpdatePreparation {
        enum Failure: Error { case preparation, launch }
        var failure: Failure?
        var confirmed = true
        var caskUpgradeQuit = false
        var appShellsRunningWork = 0
        var confirmText = ""
        var events: [String] = []

        func prepareForUpdate() throws {
            events.append("prepare")
            if failure == .preparation { throw Failure.preparation }
        }

        func finishPreparingUpdate() { events.append("commit") }
        func cancelPreparingUpdate() { events.append("cancel") }

        var progressDirectory: String?
        var helperEnvironment: [String: String] = [:]

        func updater() -> BrewSelfUpdater {
            let actions = BrewSelfUpdater.RestartActions(
                applicationsInstall: true,
                helperPath: { "/test/upgrade.sh" },
                preparation: { self },
                showAlert: { alert in
                    if alert.alertStyle == .warning {
                        self.events.append("warning")
                        return .alertFirstButtonReturn
                    }
                    self.events.append("confirm")
                    self.confirmText = alert.informativeText
                    return self.confirmed ? .alertFirstButtonReturn : .alertSecondButtonReturn
                },
                launch: { process in
                    self.events.append("launch")
                    XCTAssertEqual(process.arguments?.first, "/test/upgrade.sh")
                    self.helperEnvironment = process.environment ?? [:]
                    if self.failure == .launch { throw Failure.launch }
                },
                terminate: { self.events.append($0 ? "delayed quit" : "quit") },
                caskUpgradeIsQuittingApp: { self.caskUpgradeQuit },
                appShellsRunningWork: { self.appShellsRunningWork },
                prepareProgressWindow: { version, caskToken in
                    XCTAssertEqual([version, caskToken], ["2", UpdateChannel.stable.caskToken])
                    return self.progressDirectory
                }
            )
            return BrewSelfUpdater(testingRestart: actions, state: .readyToInstall(installed: "1", latest: "2"))
        }
    }

    /// An update quits the app, which ends every busy shell the app runs
    /// itself. Cmd+Q says so; the update dialog has to as well.
    func testUpdateConfirmationNamesTheBusyAppShellsItEnds() {
        let probe = RestartProbe()
        probe.confirmed = false
        let updater = probe.updater()
        XCTAssertFalse(updater.triggerInstallAndRestart())
        let plain = probe.confirmText
        XCTAssertFalse(plain.isEmpty)

        probe.appShellsRunningWork = 3
        XCTAssertFalse(updater.triggerInstallAndRestart())
        let warning = String(format: LanguageSettings.localized(DaemonOwnedPanes.endsWorkFormat), 3)
        XCTAssertEqual(probe.confirmText, plain + "\n\n" + warning)
    }

    func testHelperIsToldOfTheProgressWindowAndAFreshTap() {
        for (directory, refreshed, fresh) in [
            ("/test/progress", Date(), "1"),
            (nil, Date(timeIntervalSinceNow: -BrewSelfUpdater.helperTapFreshness - 1), nil),
            (nil, nil, nil),
        ] as [(String?, Date?, String?)] {
            let probe = RestartProbe()
            probe.progressDirectory = directory
            let updater = probe.updater()
            if let refreshed { updater.viewModel.recordTapRefresh(at: refreshed) }
            XCTAssertTrue(updater.triggerInstallAndRestart())
            XCTAssertEqual(probe.helperEnvironment["TERMMESH_UPDATE_PROGRESS_DIR"], directory)
            XCTAssertEqual(probe.helperEnvironment["TERMMESH_BREW_TAP_IS_FRESH"], fresh)
            XCTAssertEqual(probe.helperEnvironment["PATH"], ProcessInfo.processInfo.environment["PATH"])
        }
    }

    func testTriggerInstallAndRestartRetriesFailuresAndLaunchesOnlyOnce() {
        let probe = RestartProbe()
        let updater = probe.updater()
        let ready = updater.viewModel.state
        probe.confirmed = false
        XCTAssertFalse(updater.triggerInstallAndRestart())
        XCTAssertEqual(probe.events, ["confirm"])
        XCTAssertFalse(updater.isRestartingForUpdate)

        probe.confirmed = true
        for failure in [RestartProbe.Failure.preparation, .launch] {
            probe.events = []
            probe.failure = failure
            XCTAssertFalse(updater.triggerInstallAndRestart())
            let prefix = failure == .launch ? ["confirm", "prepare", "launch"] : ["confirm", "prepare"]
            XCTAssertEqual(probe.events, prefix + ["cancel", "warning"])
            XCTAssertEqual(updater.viewModel.state, ready)
            XCTAssertTrue(updater.canTriggerRestartAndUpgrade)
            XCTAssertFalse(updater.isRestartingForUpdate)
        }

        probe.failure = nil
        probe.events = []
        XCTAssertTrue(updater.triggerInstallAndRestart())
        XCTAssertTrue(updater.isRestartingForUpdate)
        XCTAssertEqual(probe.events, ["confirm", "prepare", "launch", "commit", "delayed quit"])
        probe.events = []
        XCTAssertFalse(updater.triggerInstallAndRestart())
        XCTAssertEqual(probe.events, ["quit"])
    }

    /// `brew upgrade` run outside the app quits it and relaunches it, as the
    /// in-app update does, so that quit keeps Projects for the relaunch too.
    func testCaskUpgradeQuitCountsAsRestartForUpdate() {
        let probe = RestartProbe()
        let updater = probe.updater()
        XCTAssertFalse(updater.isRestartingForUpdate)
        probe.caskUpgradeQuit = true
        XCTAssertTrue(updater.isRestartingForUpdate)
        XCTAssertEqual(probe.events, [])
    }
#endif

    func testCaskUpgradeMarkerCountsOnlyWhileFresh() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("brew-cask-upgrade").path
        let now = Date()
        XCTAssertFalse(BrewSelfUpdater.caskUpgradeIsQuittingApp(markerPath: marker, now: now))
        XCTAssertTrue(FileManager.default.createFile(atPath: marker, contents: Data()))
        for (age, fresh) in [(0.0, true), (60, true), (119, true), (121, false), (3600, false)] {
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: marker
            )
            XCTAssertEqual(
                BrewSelfUpdater.caskUpgradeIsQuittingApp(markerPath: marker, now: now), fresh, "age \(age)"
            )
        }
        XCTAssertTrue(BrewSelfUpdater.caskUpgradeMarkerPath.hasSuffix("/Library/Caches/term-mesh/brew-cask-upgrade"))
    }

    func testUpdateCheckpointSurvivesLaterAutosaves() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("session.json")
        let original = manager().savedSessionState()
        let replacement = manager().savedSessionState()
        XCTAssertFalse(original.workspaces.isEmpty)
        XCTAssertNotEqual(original.workspaces.first?.id, replacement.workspaces.first?.id)
        try TabManager.writeSession(original, to: url, backup: true)
        try TabManager.writeSession(replacement, to: url, backup: false)
        let checkpoint = TabManager.loadSavedSession(at: url.appendingPathExtension("before-update"))
        XCTAssertEqual(checkpoint?.workspaces.first?.id, original.workspaces.first?.id)
        XCTAssertEqual(TabManager.loadSavedSession(at: url)?.workspaces.first?.id, replacement.workspaces.first?.id)
    }

    func testUnreadableSessionSurvivesNextSave() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("session.json")
        let broken = Data("{".utf8)
        try broken.write(to: url)
        XCTAssertNil(TabManager.loadSavedSession(at: url))
        try TabManager.writeSession(manager().savedSessionState(), to: url, backup: false)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let backup = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("session.json.unreadable-") })
        XCTAssertEqual(try Data(contentsOf: backup), broken)
    }

    private func manager() -> TabManager {
        TabManager(persistsSessionState: false)
    }

    private func savedWorkspace(
        id: UUID?,
        title: String = "Terminal 1",
        customTitle: String? = nil
    ) -> SavedWorkspaceState {
        SavedWorkspaceState(
            id: id,
            title: title,
            customTitle: customTitle,
            directory: NSTemporaryDirectory(),
            isPinned: false,
            customColor: nil,
            paneDirectories: nil,
            splitTree: nil,
            focusedPaneId: nil
        )
    }

    private func session(_ workspaces: [SavedWorkspaceState]) -> SavedSessionState {
        SavedSessionState(
            version: 2, workspaces: workspaces, selectedIndex: 0, windowFrame: nil
        )
    }

    // MARK: - The round trip the bug lived in

    func test_theSavedStateCarriesEachWorkspaceIdentity() {
        let tabs = manager()
        let live = tabs.tabs.map(\.id)
        XCTAssertFalse(live.isEmpty, "a fresh manager owns at least one workspace")

        let saved = tabs.savedSessionState()
        XCTAssertEqual(
            saved.workspaces.compactMap(\.id), live,
            "a workspace whose ID is not written cannot be restored under it"
        )
    }

    func test_theRestoreKeepsEachSavedIdentity() {
        let tabs = manager()
        let first = UUID()
        let second = UUID()

        tabs.restoreSessionForTests(session([
            savedWorkspace(id: first),
            savedWorkspace(id: second, title: "Terminal 2"),
        ]))

        XCTAssertEqual(tabs.tabs.map(\.id), [first, second])
    }

    /// The whole point of persisting the ID: a UUID-keyed sidecar written
    /// before the restart is still reachable after it.
    func test_aDeclarationSurvivesTheRoundTrip() {
        let tabs = manager()
        let workspace = tabs.tabs[0]
        WorkspaceProjectNames.shared.declare(
            workspaceId: workspace.id, projectName: "term-mesh"
        )
        defer { WorkspaceProjectNames.shared.forget(workspaceId: workspace.id) }

        let saved = tabs.savedSessionState()
        let relaunched = manager()
        relaunched.restoreSessionForTests(saved)

        XCTAssertEqual(
            relaunched.tabs.compactMap {
                WorkspaceProjectNames.shared.projectName(for: $0.id)
            },
            ["term-mesh"],
            "the declaration is unreachable again if the restore mints a new ID"
        )
    }

    /// Two workspaces under one ID would share every UUID-keyed sidecar, so a
    /// file that repeats one — hand-edited, or merged from two installs — must
    /// not be taken at face value.
    func test_aRepeatedIdentityIsNotHandedToTwoWorkspaces() {
        let tabs = manager()
        let shared = UUID()

        tabs.restoreSessionForTests(session([
            savedWorkspace(id: shared),
            savedWorkspace(id: shared, title: "Terminal 2"),
        ]))

        XCTAssertEqual(tabs.tabs.count, 2)
        XCTAssertEqual(tabs.tabs[0].id, shared, "the first claim keeps the saved ID")
        XCTAssertNotEqual(tabs.tabs[1].id, shared, "the second gets a fresh one")
    }

    /// A session written before this field existed still has to load. `id` is an
    /// additive optional rather than a version bump for the same reason:
    /// `loadSavedSession` accepts only versions it knows, so bumping would make
    /// a downgrade drop every workspace instead of just the IDs.
    func test_aSessionWrittenWithoutIdentitiesStillLoads() throws {
        let legacy = Data("""
        {
          "version": 2,
          "selectedIndex": 0,
          "workspaces": [
            {"title": "Terminal 1", "directory": "/tmp", "isPinned": false}
          ]
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(SavedSessionState.self, from: legacy)
        XCTAssertNil(decoded.workspaces.first?.id)
        XCTAssertEqual(decoded.version, 2, "the added field must not require a new version")

        let tabs = manager()
        tabs.restoreSessionForTests(decoded)
        XCTAssertEqual(tabs.tabs.count, 1, "an ID-less session restores as it always did")
    }

    /// `loadSavedSession` decodes before it version-gates and turns any thrown
    /// error into "no session", so a malformed `id` must not be allowed to
    /// throw — one bad string would drop every saved workspace.
    func test_aMalformedIdentityCostsOnlyTheIdentity() throws {
        let corrupt = Data("""
        {
          "version": 2,
          "selectedIndex": 0,
          "workspaces": [
            {"id": "", "title": "Terminal 1", "directory": "/tmp", "isPinned": false},
            {"id": "not-a-uuid", "title": "Terminal 2", "directory": "/tmp", "isPinned": false}
          ]
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(SavedSessionState.self, from: corrupt)
        XCTAssertEqual(decoded.workspaces.count, 2, "the session survives a bad ID")
        XCTAssertNil(decoded.workspaces[0].id)
        XCTAssertNil(decoded.workspaces[1].id)
        XCTAssertEqual(decoded.workspaces[1].title, "Terminal 2", "the rest still decodes")
    }

    // MARK: - Order and selection

    /// `addWorkspace` honors the new-workspace placement preference, which
    /// describes where a *new* workspace goes and has no business rebuilding an
    /// order the user already arranged. Under `.top` it returns `pinnedCount` —
    /// 0 for an unpinned session — so every restored workspace landed at index 0
    /// and the sidebar came back reversed on every launch.
    func test_theRestoreKeepsTheSavedOrderUnderEveryPlacement() {
        let defaults = UserDefaults.standard
        let previous = defaults.string(forKey: WorkspacePlacementSettings.placementKey)
        defer {
            if let previous {
                defaults.set(previous, forKey: WorkspacePlacementSettings.placementKey)
            } else {
                defaults.removeObject(forKey: WorkspacePlacementSettings.placementKey)
            }
        }

        for placement in NewWorkspacePlacement.allCases {
            defaults.set(placement.rawValue, forKey: WorkspacePlacementSettings.placementKey)
            let ids = [UUID(), UUID(), UUID()]
            let tabs = manager()
            tabs.restoreSessionForTests(session(ids.enumerated().map { index, id in
                savedWorkspace(id: id, title: "Terminal \(index + 1)")
            }))

            XCTAssertEqual(
                tabs.tabs.map(\.id), ids,
                "placement \(placement.rawValue) reordered a restored session"
            )
        }
    }

    /// The selection is saved as an offset into the saved array, so it names the
    /// wrong workspace as soon as a restore produces a different order.
    func test_theSelectionFollowsTheWorkspaceNotItsPosition() {
        let first = UUID()
        let second = UUID()
        let tabs = manager()

        tabs.restoreSessionForTests(SavedSessionState(
            version: 2,
            workspaces: [
                savedWorkspace(id: first),
                savedWorkspace(id: second, title: "Terminal 2"),
            ],
            // A stale index pointing at the wrong workspace: the ID has to win.
            selectedIndex: 0,
            windowFrame: nil,
            selectedWorkspaceID: second
        ))

        XCTAssertEqual(tabs.selectedTabId, second)
    }

    // MARK: - Several windows, one session file

    /// Each window saved only its own workspaces, so the window that saved
    /// last erased every other window's panes from the file.
    func test_theSessionHoldsEveryWindowsWorkspaces() {
        let front = manager()
        let back = manager()
        let combined = TabManager.combinedSessionState(of: [front, back], selectingFrom: front)
        XCTAssertEqual(
            combined.workspaces.compactMap(\.id),
            front.tabs.map(\.id) + back.tabs.map(\.id)
        )
    }

    func test_theSessionSelectsTheActiveWindowsWorkspace() {
        let front = manager()
        let back = manager()
        let combined = TabManager.combinedSessionState(of: [front, back], selectingFrom: back)
        XCTAssertEqual(combined.selectedWorkspaceID, back.selectedTabId)
        XCTAssertEqual(
            combined.selectedIndex.flatMap { combined.workspaces[$0].id },
            back.selectedTabId
        )
    }

    func test_eachWorkspaceRemembersItsWindow() {
        let front = manager()
        let back = manager()
        let frame = SavedWindowFrame(x: 10, y: 20, width: 900, height: 700)
        let combined = TabManager.combinedSessionState(
            of: [front, back],
            selectingFrom: front,
            windowFrame: { $0 === back ? frame : nil }
        )
        XCTAssertEqual(
            combined.workspaces.map(\.windowIndex),
            front.tabs.map { _ in 0 } + back.tabs.map { _ in 1 }
        )
        XCTAssertEqual(combined.windows?.count, 2)
        XCTAssertEqual(combined.windows?[1].selectedWorkspaceID, back.selectedTabId)
        XCTAssertEqual(combined.windows?[1].frame?.width, 900)
        XCTAssertNil(combined.windows?[0].frame)
    }

    func test_eachWindowRestoresOnlyItsOwnWorkspaces() throws {
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let saved = SavedSessionState(
            version: 2,
            workspaces: [
                savedWorkspace(id: first).placed(inWindow: 0),
                savedWorkspace(id: second, title: "Terminal 2").placed(inWindow: 1),
                savedWorkspace(id: third, title: "Terminal 3").placed(inWindow: 1),
            ],
            selectedIndex: 0,
            windowFrame: nil,
            selectedWorkspaceID: first,
            windows: [
                SavedWindowState(frame: nil, selectedWorkspaceID: first),
                SavedWindowState(frame: nil, selectedWorkspaceID: third),
            ]
        )
        let encoded = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(SavedSessionState.self, from: encoded)
        XCTAssertEqual(TabManager.windowIndexes(restoredFrom: decoded), [0, 1])

        let launch = manager()
        launch.restoreSessionForTests(decoded)
        XCTAssertEqual(launch.tabs.map(\.id), [first])

        let other = TabManager(restoringWindow: (decoded, 1), persistsSessionState: false)
        XCTAssertEqual(other.tabs.map(\.id), [second, third])
        XCTAssertEqual(other.selectedTabId, third, "each window keeps its own selection")
    }

    /// A window that saved no workspace is not a window to restore: the
    /// launch window takes the first one that has any, rather than opening
    /// empty beside it.
    func test_theLaunchWindowTakesTheFirstWindowWithWorkspaces() {
        let only = UUID()
        let other = UUID()
        let saved = SavedSessionState(
            version: 2,
            workspaces: [
                savedWorkspace(id: only).placed(inWindow: 1),
                savedWorkspace(id: other, title: "Terminal 2").placed(inWindow: 3),
            ],
            selectedIndex: 0,
            windowFrame: nil
        )
        let launch = manager()
        let pending = launch.restoreLaunchSessionForTests(saved)
        XCTAssertEqual(launch.tabs.map(\.id), [only])
        XCTAssertEqual(pending?.launchIndex, 1)
        XCTAssertEqual(pending?.windows, [3])
    }

    func test_oneWindowLeavesNothingToReopen() {
        let saved = session([savedWorkspace(id: UUID())])
        XCTAssertNil(manager().restoreLaunchSessionForTests(saved))
    }

    /// A session written before windows were saved puts everything in the
    /// launch window, as it always did.
    func test_aSessionWithoutWindowsRestoresIntoOneWindow() {
        let first = UUID()
        let second = UUID()
        let saved = session([savedWorkspace(id: first), savedWorkspace(id: second, title: "Terminal 2")])
        XCTAssertEqual(TabManager.windowIndexes(restoredFrom: saved), [0])
        let tabs = manager()
        tabs.restoreSessionForTests(saved)
        XCTAssertEqual(tabs.tabs.map(\.id), [first, second])
    }

    func test_malformedWindowFieldsCostOnlyThePlacement() throws {
        let corrupt = Data("""
        {
          "version": 2,
          "selectedIndex": 0,
          "windows": "nope",
          "workspaces": [
            {"title": "Terminal 1", "directory": "/tmp", "isPinned": false, "windowIndex": "x"}
          ]
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(SavedSessionState.self, from: corrupt)
        XCTAssertNil(decoded.windows)
        XCTAssertEqual(decoded.workspaces.count, 1)
        XCTAssertNil(decoded.workspaces[0].windowIndex)
    }

    /// A `windowIndex` that decodes as an `Int` but names no saved window,
    /// negative or past the end, still restores its workspaces in a window of
    /// their own; only the saved frame is lost, and nothing reads past
    /// `windows`.
    func test_aWindowIndexOutsideTheSavedWindowsCostsOnlyTheFrame() {
        let negative = UUID()
        let first = UUID()
        let far = UUID()
        let saved = SavedSessionState(
            version: 2,
            workspaces: [
                savedWorkspace(id: negative).placed(inWindow: -1),
                savedWorkspace(id: first, title: "Terminal 2").placed(inWindow: 0),
                savedWorkspace(id: far, title: "Terminal 3").placed(inWindow: 99),
            ],
            selectedIndex: 0,
            windowFrame: nil,
            selectedWorkspaceID: first,
            windows: [SavedWindowState(frame: SavedWindowFrame(x: 10, y: 20, width: 800, height: 600), selectedWorkspaceID: first)]
        )
        XCTAssertEqual(TabManager.windowIndexes(restoredFrom: saved), [-1, 0, 99])

        let launch = manager()
        let pending = launch.restoreLaunchSessionForTests(saved)
        XCTAssertEqual(launch.tabs.map(\.id), [negative])
        XCTAssertNil(launch.takeLaunchWindowFrame(), "index -1 names no saved window, so it has no frame")
        XCTAssertEqual(pending?.launchIndex, -1)
        XCTAssertEqual(pending?.windows, [0, 99])

        let farWindow = TabManager(restoringWindow: (saved, 99), persistsSessionState: false)
        XCTAssertEqual(farWindow.tabs.map(\.id), [far])
    }

    /// The same out-of-range indexes, read back from a session file: an
    /// `Int` that names no saved window decodes as written rather than being
    /// dropped, restores its workspaces in a window of their own, and finds
    /// no saved frame instead of reading outside `windows`.
    func test_aDecodedWindowIndexOutsideTheSavedWindowsCostsOnlyTheFrame() throws {
        let negative = UUID()
        let first = UUID()
        let far = UUID()
        let json = Data("""
        {
          "version": 2,
          "selectedIndex": 1,
          "selectedWorkspaceID": "\(first.uuidString)",
          "writerBundleID": "\(Bundle.main.bundleIdentifier ?? "")",
          "windows": [
            {"frame": {"x": 10, "y": 20, "width": 800, "height": 600}, "selectedWorkspaceID": "\(first.uuidString)"}
          ],
          "workspaces": [
            {"id": "\(negative.uuidString)", "title": "Terminal 1", "directory": "/tmp", "isPinned": false, "windowIndex": -1},
            {"id": "\(first.uuidString)", "title": "Terminal 2", "directory": "/tmp", "isPinned": false, "windowIndex": 0},
            {"id": "\(far.uuidString)", "title": "Terminal 3", "directory": "/tmp", "isPinned": false, "windowIndex": 99}
          ]
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(SavedSessionState.self, from: json)
        XCTAssertEqual(decoded.workspaces.map(\.windowIndex), [-1, 0, 99])
        XCTAssertEqual(decoded.windows?.count, 1)
        XCTAssertEqual(TabManager.windowIndexes(restoredFrom: decoded), [-1, 0, 99])

        XCTAssertNil(AppDelegate.savedFrame(in: decoded, window: -1))
        XCTAssertNil(AppDelegate.savedFrame(in: decoded, window: 99))

        let launch = manager()
        let pending = launch.restoreLaunchSessionForTests(decoded)
        XCTAssertEqual(launch.tabs.map(\.id), [negative])
        XCTAssertNil(launch.takeLaunchWindowFrame())
        XCTAssertEqual(pending?.launchIndex, -1)
        XCTAssertEqual(pending?.windows, [0, 99])

        let farWindow = TabManager(restoringWindow: (decoded, 99), persistsSessionState: false)
        XCTAssertEqual(farWindow.tabs.map(\.id), [far])
    }

    func test_theSavedStateNamesTheSelectedWorkspace() {
        let tabs = manager()
        let selected = tabs.tabs.first { $0.id == tabs.selectedTabId }
        let saved = tabs.savedSessionState()
        XCTAssertEqual(saved.selectedWorkspaceID, selected?.id)
    }

    // MARK: - Whose identities these are

    /// `sessionFilePath` is shared across Debug and Release on purpose, so a
    /// tagged Debug app running beside the release one restores the same file.
    /// Adopting the other build's IDs would give two live processes workspaces
    /// under identical UUIDs, and that UUID is how a socket command addresses a
    /// workspace.
    func test_anotherBuildsIdentitiesAreNotAdopted() {
        let foreign = UUID()
        let written = SavedSessionState(
            version: 2,
            workspaces: [savedWorkspace(id: foreign, customTitle: "[term-mesh]")],
            selectedIndex: 0,
            windowFrame: nil,
            writerBundleID: "com.termmesh.app.some-other-build"
        )
        XCTAssertFalse(written.identitiesBelongToThisBuild)

        let tabs = manager()
        tabs.restoreSessionForTests(written)

        XCTAssertEqual(tabs.tabs.count, 1, "the layout still restores")
        XCTAssertNotEqual(tabs.tabs[0].id, foreign)
        XCTAssertEqual(
            tabs.tabs[0].customTitle, "[term-mesh]",
            "the title carries the project, so routing still recognizes it"
        )
    }

    func test_aSessionWithNoWriterKeepsItsIdentitiesToItself() {
        let orphan = SavedSessionState(
            version: 2,
            workspaces: [savedWorkspace(id: UUID())],
            selectedIndex: 0,
            windowFrame: nil,
            writerBundleID: nil
        )
        XCTAssertFalse(
            orphan.identitiesBelongToThisBuild,
            "a session written before the field existed names no owner"
        )
    }

    func test_thisBuildAdoptsWhatItWrote() {
        let tabs = manager()
        let saved = tabs.savedSessionState()
        XCTAssertEqual(saved.writerBundleID, Bundle.main.bundleIdentifier)
        XCTAssertTrue(saved.identitiesBelongToThisBuild)
    }

    // MARK: - Forgetting

    func test_closingAWorkspaceForgetsItsProjectDeclaration() {
        let tabs = manager()
        let workspace = tabs.addWorkspace(select: false)
        WorkspaceProjectNames.shared.declare(
            workspaceId: workspace.id, projectName: "term-mesh"
        )
        defer { WorkspaceProjectNames.shared.forget(workspaceId: workspace.id) }

        tabs.closeWorkspace(workspace)

        XCTAssertNil(
            WorkspaceProjectNames.shared.projectName(for: workspace.id),
            "a declaration the workspace can no longer own is never revoked otherwise"
        )
    }

    func test_durablePeerProjectWorkspaceIsNotSerializedAsLocalShells() {
        let tabs = manager()
        let local = tabs.tabs[0]
        let remote = tabs.addWorkspace(select: false)
        WorkspaceProjectNames.shared.declare(
            workspaceId: remote.id,
            projectName: "term-mesh",
            projectID: "team:durable"
        )
        defer { WorkspaceProjectNames.shared.forget(workspaceId: remote.id) }

        let saved = tabs.savedSessionState()

        XCTAssertEqual(saved.workspaces.map(\.id), [local.id])
        XCTAssertFalse(saved.workspaces.contains { $0.id == remote.id })
    }

    func test_remoteProjectViewerIsNotSerializedAsLocalShells() {
        let tabs = manager()
        let local = tabs.tabs[0]
        let viewer = tabs.addWorkspace(select: false)
        viewer.setCustomTitle("[term-mesh] · studio")
        let host = HostEntry(
            id: "/tmp/viewer-test.sock", displayName: "studio",
            connectionState: .connected, workspaces: [], activeSockPath: "/tmp/viewer-test.sock"
        )
        let project = RemoteTeamSummary(
            name: "term-mesh", teamUUID: "uuid", workingDirectory: "/tmp",
            projectRootPath: nil, agentNames: [], projectID: "team:uuid"
        )
        RemoteLiveProject.adoptForTesting(
            host: host, project: project, workspace: viewer, tabManager: tabs
        )
        defer { RemoteLiveProject.detach(workspaceID: viewer.id) }

        let saved = tabs.savedSessionState()

        XCTAssertEqual(saved.workspaces.map(\.id), [local.id])
    }

    func test_restoreSkipsPreviouslySavedPeerProjectsAndHostSessions() {
        let project = UUID()
        let hostSessions = UUID()
        let local = UUID()
        WorkspaceProjectNames.shared.declare(
            workspaceId: project,
            projectName: "term-mesh",
            projectID: "team:durable"
        )
        defer { WorkspaceProjectNames.shared.forget(workspaceId: project) }

        let tabs = manager()
        tabs.restoreSessionForTests(session([
            savedWorkspace(id: project, customTitle: "[term-mesh]"),
            savedWorkspace(id: hostSessions, customTitle: "Host Sessions"),
            savedWorkspace(id: local, title: "Terminal 3"),
        ]))

        XCTAssertEqual(tabs.tabs.map(\.id), [local])
    }

    func test_restoreSkipsLegacyBracketedPeerDeclarationWithoutDurableID() {
        let legacyPeer = UUID()
        let local = UUID()
        WorkspaceProjectNames.shared.declare(
            workspaceId: legacyPeer, projectName: "legacy-peer"
        )
        defer { WorkspaceProjectNames.shared.forget(workspaceId: legacyPeer) }

        let tabs = manager()
        tabs.restoreSessionForTests(session([
            savedWorkspace(id: legacyPeer, customTitle: "[legacy-peer]"),
            savedWorkspace(id: local, title: "Terminal 2"),
        ]))

        XCTAssertEqual(tabs.tabs.map(\.id), [local])
    }

    func test_saveOmitsLegacyBracketedPeerDeclarationBeforeRestore() {
        let tabs = manager()
        let local = tabs.tabs[0]
        let legacyPeer = tabs.addWorkspace(select: false)
        legacyPeer.customTitle = "[legacy-peer]"
        WorkspaceProjectNames.shared.declare(
            workspaceId: legacyPeer.id, projectName: "legacy-peer"
        )
        defer { WorkspaceProjectNames.shared.forget(workspaceId: legacyPeer.id) }

        let saved = tabs.savedSessionState()

        XCTAssertEqual(saved.workspaces.map(\.id), [local.id])
        XCTAssertFalse(saved.workspaces.contains { $0.id == legacyPeer.id })
    }

    func test_restoreSelectionRemainsAttachedAfterSkippedPeerWorkspace() {
        let project = UUID()
        let local = UUID()
        WorkspaceProjectNames.shared.declare(
            workspaceId: project, projectName: "term-mesh"
        )
        defer { WorkspaceProjectNames.shared.forget(workspaceId: project) }

        let tabs = manager()
        tabs.restoreSessionForTests(SavedSessionState(
            version: 2,
            workspaces: [
                savedWorkspace(id: project, customTitle: "[term-mesh]"),
                savedWorkspace(id: local, title: "Terminal 2"),
            ],
            selectedIndex: 1,
            windowFrame: nil,
            selectedWorkspaceID: local
        ))

        XCTAssertEqual(tabs.selectedTabId, local)
    }

    /// Team and peer-mirror workspaces are excluded from the saved session and
    /// end with the process rather than through a close, so `forget` never sees
    /// them. Their declarations named an ID no launch can produce again.
    func test_theRestoreDropsDeclarationsNoWorkspaceCanClaim() {
        let dead = UUID()
        WorkspaceProjectNames.shared.declare(workspaceId: dead, projectName: "gone")
        defer { WorkspaceProjectNames.shared.forget(workspaceId: dead) }

        let survivor = UUID()
        WorkspaceProjectNames.shared.declare(workspaceId: survivor, projectName: "term-mesh")
        defer { WorkspaceProjectNames.shared.forget(workspaceId: survivor) }

        let tabs = manager()
        tabs.restoreSessionForTests(session([savedWorkspace(id: survivor)]))

        XCTAssertNil(WorkspaceProjectNames.shared.projectName(for: dead))
        XCTAssertEqual(
            WorkspaceProjectNames.shared.projectName(for: survivor), "term-mesh",
            "a restored workspace keeps the declaration it is about to need"
        )
    }
}
