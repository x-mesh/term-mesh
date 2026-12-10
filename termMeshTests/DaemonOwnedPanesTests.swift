import Bonsplit
import PeerProto
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// A shell the daemon owns outlives the app. What the app has to get right is
/// the bookkeeping around it: which shell a saved pane stands for, and that a
/// session file it cannot fully read still restores everything else.
@MainActor
final class DaemonOwnedPanesTests: XCTestCase {
    private func pane(_ id: String, tabs: [String], selected: String?) -> ExternalPaneNode {
        ExternalPaneNode(
            id: id,
            frame: PixelRect(x: 0, y: 0, width: 1, height: 1),
            tabs: tabs.map { ExternalTab(id: $0, title: "Terminal") },
            selectedTabId: selected
        )
    }

    private func spec(_ key: String) -> PeerRunnerSurfaceSpec {
        PeerRunnerSurfaceSpec(key: key, cwd: "/tmp", executable: "/bin/zsh", args: ["-l"], restartPolicy: .never)
    }

    func test_aNewShellHasItsOwnKeyAndIsNotBroughtBackByTheDaemon() {
        let first = DaemonOwnedPanes.newSurfaceSpec(startingIn: "/tmp")
        let second = DaemonOwnedPanes.newSurfaceSpec(startingIn: "/tmp")
        XCTAssertNotEqual(first.key, second.key)
        XCTAssertTrue(first.key.hasPrefix(DaemonOwnedPanes.keyPrefix))
        XCTAssertEqual(first.cwd, "/tmp")
        XCTAssertEqual(first.restartPolicy, .never)
        XCTAssertEqual(first.kind, "")
    }

    func test_theLoginShellIsAPath() {
        XCTAssertEqual(DaemonOwnedPanes.loginShell(environment: ["SHELL": "/opt/bin/fish"]), "/opt/bin/fish")
        // A name the daemon would have to search for is not what it is given.
        XCTAssertTrue(DaemonOwnedPanes.loginShell(environment: ["SHELL": "zsh"]).hasPrefix("/"))
        XCTAssertTrue(DaemonOwnedPanes.loginShell(environment: [:]).hasPrefix("/"))
    }

    func test_aPaneRestoresTheTabTheUserWasLookingAtFirst() {
        let saved = pane("p", tabs: ["a", "b", "c", "d"], selected: "c")
        let specs = ["a": spec("ka"), "c": spec("kc"), "d": spec("kd")]
        XCTAssertEqual(
            DaemonOwnedPanes.specsToRestore(for: saved, from: specs).map(\.key),
            ["kc", "ka", "kd"]
        )
    }

    func test_aPaneOfAppOwnedShellsRestoresNothingFromTheDaemon() {
        let saved = pane("p", tabs: ["a", "b"], selected: "a")
        XCTAssertTrue(DaemonOwnedPanes.specsToRestore(for: saved, from: ["z": spec("kz")]).isEmpty)
    }

    func test_aSessionSavedWhileARestoreWaitsStillNamesEveryShellOfThePane() throws {
        let tabs = TabManager(persistsSessionState: false)
        let workspace = tabs.addWorkspace(select: false)
        defer { tabs.closeWorkspace(workspace) }
        let saved = ExternalTreeNode.pane(pane("p", tabs: ["a", "b", "c"], selected: "b"))
        let specs = ["a": spec("ka"), "b": spec("kb"), "c": spec("kc")]

        let restoring = DaemonOwnedPanes.layOutRestore(savedTree: saved, specs: specs, in: workspace)

        XCTAssertEqual(restoring.map(\.keys), [["kb", "ka", "kc"]])
        XCTAssertEqual(
            Set(DaemonOwnedPanes.savedSpecs(in: workspace).values.map(\.key)),
            ["ka", "kb", "kc"],
            "nothing is attached yet, and a save now must still lead back to all three shells"
        )
        let placeholder = workspace.panels[restoring[0].placeholderID] as? TerminalPanel
        XCTAssertEqual(placeholder?.daemonOwnedSurfaceSpec?.key, "kb")
        let paneID = try XCTUnwrap(workspace.paneId(forPanelId: restoring[0].placeholderID))
        XCTAssertEqual(
            workspace.bonsplitController.selectedTab(inPane: paneID).flatMap { workspace.panelIdFromSurfaceId($0.id) },
            restoring[0].placeholderID,
            "the tab the user was looking at stays selected"
        )
    }

    func test_leavesAreReadLeftToRight() {
        let tree = ExternalTreeNode.split(ExternalSplitNode(
            id: "s1",
            orientation: "horizontal",
            dividerPosition: 0.5,
            first: .pane(pane("left", tabs: ["a"], selected: "a")),
            second: .split(ExternalSplitNode(
                id: "s2",
                orientation: "vertical",
                dividerPosition: 0.5,
                first: .pane(pane("top", tabs: ["b"], selected: "b")),
                second: .pane(pane("bottom", tabs: ["c"], selected: "c"))
            ))
        ))
        XCTAssertEqual(DaemonOwnedPanes.leaves(of: tree).map(\.id), ["left", "top", "bottom"])
    }

    func test_theSavedSessionCarriesTheShellsAndReadsThemBack() throws {
        let state = SavedWorkspaceState(
            id: UUID(),
            title: "Terminal 1",
            customTitle: nil,
            directory: "/tmp",
            isPinned: false,
            customColor: nil,
            paneDirectories: nil,
            daemonPanes: ["tab-1": spec("local-pane-1")],
            splitTree: nil,
            focusedPaneId: nil
        )
        let decoded = try JSONDecoder().decode(
            SavedWorkspaceState.self, from: JSONEncoder().encode(state)
        )
        XCTAssertEqual(decoded.daemonPanes, ["tab-1": spec("local-pane-1")])
    }

    func test_aSessionWrittenBeforeTheFieldStillLoads() throws {
        let json = #"{"title":"Terminal 1","directory":"/tmp","isPinned":false}"#
        let decoded = try JSONDecoder().decode(SavedWorkspaceState.self, from: Data(json.utf8))
        XCTAssertNil(decoded.daemonPanes)
        XCTAssertEqual(decoded.title, "Terminal 1")
    }

    func test_shellsItCannotReadCostOnlyThemselves() throws {
        let json = #"{"title":"Terminal 1","directory":"/tmp","isPinned":true,"daemonPanes":{"tab-1":7}}"#
        let decoded = try JSONDecoder().decode(SavedWorkspaceState.self, from: Data(json.utf8))
        XCTAssertNil(decoded.daemonPanes)
        XCTAssertTrue(decoded.isPinned)
    }

    func test_aShellsOwnIdLeadsToThePaneShowingIt() {
        let surfaceID = Data((0..<16).map { UInt8($0 + 0xa0) })
        let handle = "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf"
        let panelID = UUID()
        XCTAssertNil(DaemonOwnedPanes.panelID(forSurfaceHandle: handle))
        DaemonOwnedPanes.remember(surfaceID: surfaceID, shownBy: panelID)
        XCTAssertEqual(DaemonOwnedPanes.panelID(forSurfaceHandle: handle), panelID)
        XCTAssertEqual(DaemonOwnedPanes.panelID(forSurfaceHandle: handle.uppercased()), panelID)
        DaemonOwnedPanes.remember(surfaceID: surfaceID, shownBy: nil)
        XCTAssertNil(DaemonOwnedPanes.panelID(forSurfaceHandle: handle))
    }

    func test_onlyADaemonSurfaceIdIsReadAsOne() {
        XCTAssertTrue(DaemonOwnedPanes.isSurfaceHandle("a0a1a2a3a4a5a6a7a8a9aaabacadaeaf"))
        XCTAssertFalse(DaemonOwnedPanes.isSurfaceHandle("surface:1"))
        XCTAssertFalse(DaemonOwnedPanes.isSurfaceHandle(UUID().uuidString))
        XCTAssertFalse(DaemonOwnedPanes.isSurfaceHandle("a0a1a2a3a4a5a6a7a8a9aaabacadaeag"))
        XCTAssertFalse(DaemonOwnedPanes.isSurfaceHandle(""))
    }

    func test_aWaitingPaneRunsAScriptThatReadsNothingUntilToldWhatToBecome() throws {
        let hold = DaemonOwnedPanes.InputHold()
        let other = DaemonOwnedPanes.InputHold()
        XCTAssertTrue(hold.command.hasPrefix("/bin/sh '"))
        let file = try XCTUnwrap(hold.environment["TERMMESH_HOLD_FILE"])
        XCTAssertNotEqual(file, other.environment["TERMMESH_HOLD_FILE"])

        hold.fail("no daemon")
        let shown = try String(contentsOfFile: file + ".failed", encoding: .utf8)
        XCTAssertTrue(shown.hasPrefix("no daemon"))
        try FileManager.default.removeItem(atPath: file + ".failed")
    }

    func test_aShellTheDaemonRunsIsToldHowToReachThisApp() throws {
        let workspace = UUID()
        let env = DaemonOwnedPanes.shellEnvironment(
            workspaceID: workspace,
            appSocketPath: "/tmp/app.sock",
            daemonSocketPath: "/tmp/daemon.sock",
            bundleIdentifier: "com.example",
            resourceURL: URL(fileURLWithPath: "/App/Resources"),
            claudeHooksEnabled: false,
            inheritedPluginDirs: nil
        )
        XCTAssertEqual(env["TERMMESH_SOCKET_PATH"], "/tmp/app.sock")
        XCTAssertEqual(env["TERMMESH_WORKSPACE_ID"], workspace.uuidString)
        XCTAssertEqual(env["TERMMESH_DAEMON_UNIX_PATH"], "/tmp/daemon.sock")
        XCTAssertEqual(env["TERMMESH_APP_BIN"], "/App/Resources/bin")
        XCTAssertEqual(env["TERMMESH_CLAUDE_HOOKS_DISABLED"], "1")
        // The daemon names the pane; the daemon socket must not shadow the app's.
        XCTAssertNil(env["TERMMESH_SURFACE_ID"])
        XCTAssertNil(env["TERMMESH_SOCKET"])
        XCTAssertNoThrow(try PeerEnsureEnvironment.validate(env))
    }

    func test_aRestartIsAskedAboutWhileTheDaemonRunsShells() {
        func status(connected: Bool, liveSurfaces: Int?) -> TermMeshDaemon.DaemonStatus {
            var status = TermMeshDaemon.DaemonStatus(
                connected: connected, pid: 42, uptimeSecs: 10,
                binaryPath: "/bin/term-meshd", binaryExists: true,
                socketPath: "/tmp/d.sock", socketExists: true,
                logPath: "/tmp/d.log", logExists: true,
                appVariant: "Debug", bundleIdentifier: "com.example",
                subsystems: []
            )
            status.liveSurfaces = liveSurfaces
            return status
        }
        XCTAssertTrue(TermMeshDaemon.restartNeedsConfirmation(status(connected: true, liveSurfaces: 2)))
        XCTAssertFalse(TermMeshDaemon.restartNeedsConfirmation(status(connected: true, liveSurfaces: 0)))
        // A daemon that did not say may still run some.
        XCTAssertTrue(TermMeshDaemon.restartNeedsConfirmation(status(connected: true, liveSurfaces: nil)))
        XCTAssertFalse(TermMeshDaemon.restartNeedsConfirmation(status(connected: false, liveSurfaces: nil)))
    }

    func test_aShellNoPaneShowsIsOfferedAndItsIdReadBack() {
        func shell(_ key: String) -> TermMeshDaemon.UserShell {
            TermMeshDaemon.UserShell(key: key, surfaceID: String(repeating: "ab", count: 16), cwd: "/tmp", foregroundBusy: false)
        }
        let unshown = DaemonOwnedPanes.unshown([shell("local-pane-a"), shell("local-pane-b")], shown: ["local-pane-a"])
        XCTAssertEqual(unshown.map(\.key), ["local-pane-b"])
        XCTAssertEqual(DaemonOwnedPanes.surfaceID(hex: String(repeating: "ab", count: 16)), Data(repeating: 0xab, count: 16))
        XCTAssertNil(DaemonOwnedPanes.surfaceID(hex: "abc"))
    }

    func test_theSettingIsOffUntilSomeoneTurnsItOn() {
        XCTAssertFalse(DaemonOwnedPaneSettings.defaultEnabled)
    }

    // MARK: - Waiting for the daemon

    private struct DaemonNotUp: Error {}

    /// An in-place replacement can take longer than every attempt together.
    /// Failures during it must not use them up, or the restore gives up on a
    /// daemon that is about to answer with the same shell.
    func test_aRestoreKeepsWaitingWhileTheDaemonIsReplacedInPlace() async throws {
        var calls = 0
        var replacing = true
        let (attached, spec) = try await DaemonOwnedPanes.retryingUntilDaemonIsUp(
            spec("local-pane-a"),
            attempts: 3,
            retryDelay: .zero,
            daemonIsBeingReplaced: { replacing }
        ) { spec -> String in
            calls += 1
            if calls == 10 { replacing = false }
            if calls < 12 { throw DaemonNotUp() }
            return spec.key
        }
        XCTAssertEqual(attached, "local-pane-a")
        XCTAssertEqual(spec.key, "local-pane-a")
        XCTAssertEqual(calls, 12, "ten failures during the replacement, then two of the three attempts")
    }

    func test_aRestoreStillGivesUpOnADaemonThatIsNotBeingReplaced() async {
        var calls = 0
        do {
            _ = try await DaemonOwnedPanes.retryingUntilDaemonIsUp(
                spec("local-pane-a"),
                attempts: 3,
                retryDelay: .zero,
                daemonIsBeingReplaced: { false }
            ) { _ -> String in
                calls += 1
                throw DaemonNotUp()
            }
            XCTFail("a daemon that never answers is given up on")
        } catch {
            XCTAssertTrue(error is DaemonNotUp)
        }
        XCTAssertEqual(calls, 3)
    }

    func test_aCancelledRestoreStopsEvenDuringAReplacement() async {
        var calls = 0
        do {
            _ = try await DaemonOwnedPanes.retryingUntilDaemonIsUp(
                spec("local-pane-a"),
                attempts: 3,
                retryDelay: .zero,
                daemonIsBeingReplaced: { true }
            ) { _ -> String in
                calls += 1
                if calls == 5 { withUnsafeCurrentTask { $0?.cancel() } }
                throw DaemonNotUp()
            }
            XCTFail("a cancelled restore does not keep attaching")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(calls, 5)
    }

    /// A replacement that never finishes still ends the wait: past the
    /// limit, failures count again.
    func test_aReplacementThatOutlastsTheLimitNoLongerHoldsTheRestore() async {
        var calls = 0
        do {
            _ = try await DaemonOwnedPanes.retryingUntilDaemonIsUp(
                spec("local-pane-a"),
                attempts: 3,
                retryDelay: .zero,
                replacementWaitLimit: .zero,
                daemonIsBeingReplaced: { true }
            ) { _ -> String in
                calls += 1
                throw DaemonNotUp()
            }
            XCTFail("the wait is capped")
        } catch {
            XCTAssertTrue(error is DaemonNotUp)
        }
        XCTAssertEqual(calls, 3)
    }

    func test_aRefusalEndsTheWaitEvenDuringAReplacement() async {
        var calls = 0
        do {
            _ = try await DaemonOwnedPanes.retryingUntilDaemonIsUp(
                spec("local-pane-a"),
                attempts: 3,
                retryDelay: .zero,
                daemonIsBeingReplaced: { true }
            ) { _ -> String in
                calls += 1
                throw RelayError.ensureRejected(code: "denied", stage: "ensure", safeContext: "no")
            }
            XCTFail("the daemon's refusal is its answer")
        } catch {
            guard case RelayError.ensureRejected = error else {
                return XCTFail("unexpected \(error)")
            }
        }
        XCTAssertEqual(calls, 1)
    }
}
