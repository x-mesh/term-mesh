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

    /// Where new terminals run in the daemon, a shell the app runs itself is
    /// the one that ends with the app, and its tab says so.
    func test_onlyAnAppShellWhereNewTerminalsRunInTheDaemonIsMarked() {
        XCTAssertTrue(Workspace.showsEndsWithAppBadge(daemonOwned: false, remoteOrigin: false, newTerminalsRunInDaemon: true))
        XCTAssertFalse(Workspace.showsEndsWithAppBadge(daemonOwned: true, remoteOrigin: false, newTerminalsRunInDaemon: true))
        XCTAssertFalse(Workspace.showsEndsWithAppBadge(daemonOwned: false, remoteOrigin: true, newTerminalsRunInDaemon: true))
        XCTAssertFalse(
            Workspace.showsEndsWithAppBadge(daemonOwned: false, remoteOrigin: false, newTerminalsRunInDaemon: false),
            "with the setting off every shell ends with the app; a chip on each says nothing"
        )
        XCTAssertFalse(Workspace.endsWithAppBadge().tintsTab)
    }

    /// Turning a workspace's team switch on registers a `ws-…` team for it.
    /// The workspace is still the user's, so its new terminals follow the
    /// setting; a workspace a team built for its agents does not.
    func test_aWorkspaceWithItsTeamSwitchOnStillOpensDaemonShells() {
        let switched = UUID()
        let built = UUID()
        XCTAssertEqual(
            DaemonOwnedPanes.workspacesBuiltForTeams([
                (id: "ws-0a1b2c3d", workspaceID: switched),
                (id: "review-team", workspaceID: built),
            ]),
            [built]
        )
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

    func test_onlyThisMacsOwnDaemonPaneGetsANewShellWhenItsShellEndedWithTheDaemon() {
        func replaces(owned: Bool = true, mirror: Bool = false, quitting: Bool = false, replacing: Bool = false) -> Bool {
            DaemonOwnedPanes.replacesShellEndedWithDaemon(
                isDaemonOwned: owned, isMirror: mirror, appIsQuitting: quitting, alreadyReplacing: replacing
            )
        }
        XCTAssertTrue(replaces())
        // A pane showing another machine's shell keeps its banner.
        XCTAssertFalse(replaces(owned: false))
        // A mirror follows the layout its host serves.
        XCTAssertFalse(replaces(mirror: true))
        // A pane the app is leaving keeps its spec for the saved session.
        XCTAssertFalse(replaces(quitting: true))
        // One new shell per pane.
        XCTAssertFalse(replaces(replacing: true))
    }

    private struct ReplacementRecorder {
        var replaced: [Int] = []
        var discarded: [Int] = []
        var ended: [Int] = []
        var failures: [String] = []
    }

    private struct StartFailed: Error {}

    private func finishReplacement(
        attach: () async throws -> Int,
        quitting: Bool = false,
        paneThere: Bool = true
    ) async -> (DaemonOwnedPanes.ShellReplacementOutcome, ReplacementRecorder) {
        var recorder = ReplacementRecorder()
        let outcome = await DaemonOwnedPanes.finishShellReplacement(
            attach: attach,
            appIsQuitting: { quitting },
            replace: { shell in
                guard paneThere else { return false }
                recorder.replaced.append(shell)
                return true
            },
            discard: { recorder.discarded.append($0) },
            end: { recorder.ended.append($0) },
            onFailure: { recorder.failures.append(String(describing: $0)) }
        )
        return (outcome, recorder)
    }

    func test_aNewShellTakesThePaneWhoseShellEndedWithTheDaemon() async {
        let (outcome, recorder) = await finishReplacement(attach: { 7 })
        XCTAssertEqual(outcome, .replaced)
        XCTAssertEqual(recorder.replaced, [7])
        XCTAssertEqual(recorder.discarded + recorder.ended, [])
        XCTAssertEqual(recorder.failures, [])
    }

    func test_aPaneWhoseNewShellDoesNotComeGoesBackToItsBanner() async {
        let (outcome, recorder) = await finishReplacement(attach: { throw StartFailed() })
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(recorder.failures.count, 1)
        XCTAssertEqual(recorder.replaced + recorder.discarded + recorder.ended, [])
    }

    func test_aNewShellThatComesAfterTheAppStartedToQuitIsEndedAndThePaneKept() async {
        let (outcome, recorder) = await finishReplacement(attach: { 7 }, quitting: true)
        XCTAssertEqual(outcome, .appQuit)
        XCTAssertEqual(recorder.ended, [7])
        XCTAssertEqual(recorder.replaced + recorder.discarded, [])
    }

    func test_aNewShellForAPaneClosedMeanwhileIsDiscarded() async {
        let (outcome, recorder) = await finishReplacement(attach: { 7 }, paneThere: false)
        XCTAssertEqual(outcome, .paneGone)
        XCTAssertEqual(recorder.discarded, [7])
        XCTAssertEqual(recorder.replaced + recorder.ended, [])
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

    private func twoPaneTree() -> ExternalTreeNode {
        .split(ExternalSplitNode(
            id: "s",
            orientation: "horizontal",
            dividerPosition: 0.5,
            first: .pane(pane("left", tabs: ["a", "b", "web"], selected: "b")),
            second: .pane(pane("right", tabs: ["c"], selected: "c"))
        ))
    }

    func test_aRestoreLeavesAppShellsAloneWhileTheSettingIsOff() {
        let restore = DaemonOwnedPanes.restoreSpecs(
            savedTree: twoPaneTree(),
            daemonSpecs: ["c": spec("kc")],
            remoteTabIDs: [],
            appShellTabIDs: ["a", "b"],
            paneDirectories: [:],
            fallbackDirectory: "/tmp",
            convertsAppShells: false
        )
        XCTAssertEqual(restore.specs, ["c": spec("kc")])
        XCTAssertTrue(restore.fresh.isEmpty)
    }

    func test_aRestoreStartsEveryAppShellInTheDaemonOnceTheSettingIsOn() throws {
        let restore = DaemonOwnedPanes.restoreSpecs(
            savedTree: twoPaneTree(),
            daemonSpecs: ["c": spec("kc")],
            remoteTabIDs: [],
            appShellTabIDs: ["a", "b"],
            paneDirectories: ["a": "/work/a", "b": "/gone"],
            fallbackDirectory: "/tmp",
            convertsAppShells: true,
            directoryExists: { $0 != "/gone" }
        )
        // A tab that was not a terminal of the app, a browser here, gets no shell.
        XCTAssertEqual(Set(restore.specs.keys), ["a", "b", "c"])
        // The shell the daemon kept is reattached, not replaced.
        XCTAssertEqual(restore.specs["c"], spec("kc"))
        let a = try XCTUnwrap(restore.specs["a"])
        let b = try XCTUnwrap(restore.specs["b"])
        XCTAssertEqual(restore.fresh, [a.key, b.key])
        XCTAssertNotEqual(a.key, b.key)
        XCTAssertTrue(a.key.hasPrefix(DaemonOwnedPanes.keyPrefix))
        XCTAssertEqual(a.cwd, "/work/a")
        XCTAssertEqual(b.cwd, "/tmp", "a directory that no longer exists falls back")
    }

    func test_anOlderSessionMovesOnlyTheShellItsPaneAlwaysRestored() throws {
        let restore = DaemonOwnedPanes.restoreSpecs(
            savedTree: twoPaneTree(),
            daemonSpecs: ["c": spec("kc")],
            remoteTabIDs: [],
            appShellTabIDs: nil,
            paneDirectories: [:],
            fallbackDirectory: "/tmp",
            convertsAppShells: true
        )
        XCTAssertEqual(Set(restore.specs.keys), ["b", "c"])
        XCTAssertEqual(restore.fresh, [try XCTUnwrap(restore.specs["b"]).key])
    }

    func test_aRestoreLeavesAPaneThatShowedAnotherMachineAsItWas() throws {
        let restore = DaemonOwnedPanes.restoreSpecs(
            savedTree: twoPaneTree(),
            daemonSpecs: [:],
            remoteTabIDs: ["a"],
            appShellTabIDs: ["b", "c"],
            paneDirectories: [:],
            fallbackDirectory: "/tmp",
            convertsAppShells: true
        )
        XCTAssertEqual(Set(restore.specs.keys), ["c"])
        XCTAssertEqual(restore.fresh, [try XCTUnwrap(restore.specs["c"]).key])
    }

    func test_theSavedSessionNamesItsAppShellsAndAnOlderOneDoesNot() throws {
        let state = SavedWorkspaceState(
            id: UUID(), title: "Terminal 1", customTitle: nil, directory: "/tmp",
            isPinned: false, customColor: nil, paneDirectories: nil,
            appShellTabs: ["tab-1"], splitTree: nil, focusedPaneId: nil
        )
        let decoded = try JSONDecoder().decode(SavedWorkspaceState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded.appShellTabs, ["tab-1"])
        let older = #"{"title":"Terminal 1","directory":"/tmp","isPinned":false}"#
        XCTAssertNil(try JSONDecoder().decode(SavedWorkspaceState.self, from: Data(older.utf8)).appShellTabs)
    }

    func test_quittingAsksAboutWorkThatWouldEndEvenWithTheWarningOff() {
        XCTAssertEqual(DaemonOwnedPanes.quitPrompt(warnsBeforeQuit: false, appShellsRunningWork: 0), .none)
        XCTAssertEqual(DaemonOwnedPanes.quitPrompt(warnsBeforeQuit: true, appShellsRunningWork: 0), .general)
        XCTAssertEqual(DaemonOwnedPanes.quitPrompt(warnsBeforeQuit: false, appShellsRunningWork: 2), .endsWork(count: 2))
        XCTAssertEqual(DaemonOwnedPanes.quitPrompt(warnsBeforeQuit: true, appShellsRunningWork: 1), .endsWork(count: 1))
    }

    func test_theQuitWarningAboutEndingWorkIsTranslated() {
        let ko = String(localized: String.LocalizationValue(DaemonOwnedPanes.endsWorkFormat), bundle: .main, locale: Locale(identifier: "ko"))
        XCTAssertNotEqual(ko, DaemonOwnedPanes.endsWorkFormat)
        XCTAssertTrue(ko.contains("%lld"), ko)
    }

    func test_aKeptShellsTabSaysItOutlivesTheAppNotTheSocketName() {
        let key = PeerPaneHostKey.direct(sockPath: "/tmp/term-meshd-peer.sock")
        XCTAssertEqual(
            Workspace.tabHostBadge(for: key, keepsRunningAfterQuit: true).label,
            LanguageSettings.localized(Workspace.keepsRunningAfterQuitLabel)
        )
        XCTAssertEqual(Workspace.tabHostBadge(for: key).label, key.shortLabel)
        XCTAssertFalse(Workspace.tabHostBadge(for: key, keepsRunningAfterQuit: true).tintsTab)
        XCTAssertTrue(Workspace.tabHostBadge(for: key).tintsTab)
        let ko = String(localized: String.LocalizationValue(Workspace.keepsRunningAfterQuitLabel), bundle: .main, locale: Locale(identifier: "ko"))
        XCTAssertNotEqual(ko, Workspace.keepsRunningAfterQuitLabel)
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

    func test_aNewPaneUsesManualIOOnlyWhileTheDaemonCanTakeItsShell() {
        typealias Wait = DaemonOwnedPanes.PaneWait
        XCTAssertTrue(Wait.usesManualIO(enabled: true, daemonIsListening: true, daemonIsBeingReplaced: false))
        // These panes may fall back to an app shell, which only a pane with
        // a PTY becomes in place, under the same id.
        XCTAssertFalse(Wait.usesManualIO(enabled: true, daemonIsListening: false, daemonIsBeingReplaced: false))
        XCTAssertFalse(Wait.usesManualIO(enabled: true, daemonIsListening: true, daemonIsBeingReplaced: true))
        XCTAssertFalse(Wait.usesManualIO(enabled: false, daemonIsListening: true, daemonIsBeingReplaced: false))
    }

    func test_aPaneWaitingWithManualIORunsNoScript() {
        let manual = DaemonOwnedPanes.PaneWait.manual(RelayManualIO())
        XCTAssertNil(manual.command)
        XCTAssertEqual(manual.environment, [:])
        XCTAssertNotNil(manual.manualIO)
        let script = DaemonOwnedPanes.PaneWait.script(DaemonOwnedPanes.InputHold())
        XCTAssertNotNil(script.command)
        XCTAssertNotNil(script.environment["TERMMESH_HOLD_FILE"])
        XCTAssertNil(script.manualIO)
    }

    /// A manual-IO pane waiting in workspace `b`, with "ab" typed into it.
    private func waitingPane(in workspace: Workspace) throws -> (TerminalPanel, RelayManualIO) {
        let io = RelayManualIO(process: { _, _ in })
        let paneID = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        let waiting = try XCTUnwrap(
            workspace.newRemoteTerminalTab(inPane: paneID, command: nil, environment: [:], manualIO: io)
        )
        io.receiveInput(Data("ab".utf8))
        return (waiting, io)
    }

    func test_aWaitingPaneDraggedToAnotherWorkspaceFallsBackThere() throws {
        let tabs = TabManager(persistsSessionState: false)
        let a = tabs.addWorkspace(select: false)
        let b = tabs.addWorkspace(select: false)
        defer { tabs.closeWorkspace(a); tabs.closeWorkspace(b) }
        let (waiting, io) = try waitingPane(in: b)
        let panelsOfA = Set(a.panels.keys)
        waiting.awaitsDaemonShell = true
        let announced = expectation(forNotification: .peerWorkspaceLayoutDidChange, object: nil) {
            $0.userInfo?["workspaceID"] as? UUID == b.id
        }
        announced.assertForOverFulfill = false

        let replacement = try XCTUnwrap(DaemonOwnedPanes.fallBackToAppShell(
            waiting, io: io, directory: NSHomeDirectory(), reason: .noAnswer, in: a, locate: { _ in b }
        ))

        XCTAssertNil(b.panels[waiting.id])
        XCTAssertTrue(b.panels[replacement.id] === replacement)
        XCTAssertEqual(Set(a.panels.keys), panelsOfA)
        XCTAssertFalse(replacement.awaitsDaemonShell)
        wait(for: [announced], timeout: 1)
        XCTAssertEqual(io.handOverTypedInput { _ in }, Data(), "the keys went to the new pane")
    }

    func test_aFailedWaitingPaneClosesOnReturnWhereverItIsNow() async throws {
        let tabs = TabManager(persistsSessionState: false)
        let a = tabs.addWorkspace(select: false)
        let b = tabs.addWorkspace(select: false)
        defer { tabs.closeWorkspace(a); tabs.closeWorkspace(b) }
        let (waiting, io) = try waitingPane(in: b)
        try await Task.sleep(nanoseconds: 50_000_000)
        let locate: (UUID) -> Workspace? = { id in [a, b].first { $0.panels[id] != nil } }

        DaemonOwnedPanes.showFailure("gone", in: waiting, io: io, workspace: b, locate: locate)
        let moved = try XCTUnwrap(b.detachSurface(panelId: waiting.id))
        let paneOfA = try XCTUnwrap(a.bonsplitController.allPaneIds.first)
        XCTAssertNotNil(a.attachDetachedSurface(moved, inPane: paneOfA, focus: false))
        XCTAssertNil(b.panels[waiting.id])
        XCTAssertTrue(a.panels[waiting.id] === waiting, "the waiting pane is in workspace a now")

        io.receiveInput(Data("q".utf8))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(a.panels[waiting.id] === waiting, "only Return closes it")

        io.receiveInput(Data("\r".utf8))
        let deadline = Date().addingTimeInterval(2)
        while a.panels[waiting.id] != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(a.panels[waiting.id], "Return closes it in the workspace it was moved to")
    }

    func test_onlyReturnAnswersAFailureNotice() {
        XCTAssertTrue(DaemonOwnedPanes.isReturn(Data("\r".utf8)))
        XCTAssertTrue(DaemonOwnedPanes.isReturn(Data("\n".utf8)))
        XCTAssertFalse(DaemonOwnedPanes.isReturn(Data("q".utf8)))
        XCTAssertFalse(DaemonOwnedPanes.isReturn(Data()))
    }

    func test_aRestoreWaitsForEachReattachedShellInAManualIOPane() throws {
        try XCTSkipUnless(RelayManualIO.isEnabled, "manual IO is turned off in this environment")
        let tabs = TabManager(persistsSessionState: false)
        let workspace = tabs.addWorkspace(select: false)
        defer { tabs.closeWorkspace(workspace) }
        let saved = ExternalTreeNode.pane(pane("p", tabs: ["a", "b", "c"], selected: "a"))
        let specs = ["a": spec("ka"), "b": spec("kb"), "c": spec("kc")]

        let restoring = DaemonOwnedPanes.layOutRestore(savedTree: saved, specs: specs, in: workspace)

        let waiting = try XCTUnwrap(restoring.first).waiting
        XCTAssertEqual(waiting.map(\.spec.key), ["kb", "kc"])
        XCTAssertTrue(waiting.allSatisfy(\.panel.awaitsDaemonShell), "a viewer is not offered them yet")
        XCTAssertTrue(
            waiting.allSatisfy { $0.wait.manualIO != nil && $0.wait.command == nil },
            "a reattach never becomes an app shell, so it needs no PTY even before the daemon is up"
        )
    }

    func test_aWaitingPaneThatIsGoneKeepsItsKeys() throws {
        let tabs = TabManager(persistsSessionState: false)
        let a = tabs.addWorkspace(select: false)
        let b = tabs.addWorkspace(select: false)
        defer { tabs.closeWorkspace(a); tabs.closeWorkspace(b) }
        let (waiting, io) = try waitingPane(in: b)

        XCTAssertNil(DaemonOwnedPanes.fallBackToAppShell(
            waiting, io: io, directory: NSHomeDirectory(), reason: .noAnswer, in: a, locate: { _ in nil }
        ))

        XCTAssertTrue(b.panels[waiting.id] === waiting)
        XCTAssertEqual(io.handOverTypedInput { _ in }, Data("ab".utf8), "nothing took the keys")
    }

    func test_aWorkspaceHandsOverNoKeysForAPaneItCannotReplace() throws {
        let tabs = TabManager(persistsSessionState: false)
        let workspace = tabs.addWorkspace(select: false)
        defer { tabs.closeWorkspace(workspace) }
        var handedOver = false
        let replacement = workspace.replaceWaitingPaneWithAppShell(
            panelId: UUID(), directory: NSHomeDirectory(), handOver: { handedOver = true; return Data() }
        )
        XCTAssertNil(replacement)
        XCTAssertFalse(handedOver)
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

    func test_aShellTheDaemonRunsGetsTheAppsCLIsFirstAndTheShellIntegration() throws {
        let inherited = [
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "ZDOTDIR": "/Users/me/.config/zsh",
            "GHOSTTY_RESOURCES_DIR": "/App/Resources/ghostty",
        ]
        let env = DaemonOwnedPanes.shellEnvironment(
            workspaceID: UUID(),
            appSocketPath: "/tmp/app.sock",
            daemonSocketPath: "/tmp/daemon.sock",
            bundleIdentifier: "com.example",
            resourceURL: URL(fileURLWithPath: "/App/Resources"),
            claudeHooksEnabled: true,
            inheritedPluginDirs: nil,
            shell: "/bin/zsh",
            shellIntegrationEnabled: true,
            inherited: { inherited[$0] }
        )
        XCTAssertEqual(env["PATH"], "/App/Resources/bin:/opt/homebrew/bin:/usr/bin")
        XCTAssertEqual(env["TERMMESH_SHELL_INTEGRATION"], "1")
        XCTAssertEqual(env["TERMMESH_SHELL_INTEGRATION_DIR"], "/App/Resources/shell-integration")
        XCTAssertEqual(env["ZDOTDIR"], "/App/Resources/shell-integration", "the zsh wrapper loads the integration")
        XCTAssertEqual(env["TERMMESH_ZSH_ZDOTDIR"], "/Users/me/.config/zsh", "the wrapper still reads the user's files")
        XCTAssertEqual(env["GHOSTTY_RESOURCES_DIR"], "/App/Resources/ghostty", "the wrapper loads Ghostty's integration, which reports the directory")
        XCTAssertNoThrow(try PeerEnsureEnvironment.validate(env))
    }

    func test_aDaemonShellThatIsNotZshGetsNoZdotdirAndAPathTooLongIsLeftOut() throws {
        let longPath = (0..<400).map { "/opt/tool\($0)/bin" }.joined(separator: ":")
        let env = DaemonOwnedPanes.shellEnvironment(
            workspaceID: UUID(),
            appSocketPath: "/tmp/app.sock",
            daemonSocketPath: "/tmp/daemon.sock",
            bundleIdentifier: "com.example",
            resourceURL: URL(fileURLWithPath: "/App/Resources"),
            claudeHooksEnabled: true,
            inheritedPluginDirs: nil,
            shell: "/bin/bash",
            shellIntegrationEnabled: true,
            inherited: { $0 == "PATH" ? longPath : nil }
        )
        XCTAssertNil(env["ZDOTDIR"])
        XCTAssertEqual(env["TERMMESH_SHELL_INTEGRATION"], "1")
        XCTAssertNil(env["PATH"], "the daemon would refuse it and start no shell")
        XCTAssertNoThrow(try PeerEnsureEnvironment.validate(env))
    }

    func test_aGhosttyResourcesPathTooLongForTheDaemonIsLeftOut() throws {
        let longPath = "/" + String(repeating: "r", count: PeerEnsureEnvironment.maximumValueUTF8Bytes)
        let env = DaemonOwnedPanes.shellEnvironment(
            workspaceID: UUID(),
            appSocketPath: "/tmp/app.sock",
            daemonSocketPath: "/tmp/daemon.sock",
            bundleIdentifier: "com.example",
            resourceURL: URL(fileURLWithPath: "/App/Resources"),
            claudeHooksEnabled: true,
            inheritedPluginDirs: nil,
            shell: "/bin/zsh",
            shellIntegrationEnabled: true,
            inherited: { $0 == "GHOSTTY_RESOURCES_DIR" ? longPath : nil }
        )
        XCTAssertNil(env["GHOSTTY_RESOURCES_DIR"], "the daemon would refuse it and start no shell")
        XCTAssertEqual(env["TERMMESH_SHELL_INTEGRATION"], "1")
        XCTAssertNoThrow(try PeerEnsureEnvironment.validate(env))
    }

    func test_aGhosttyResourcesPathOfExactlyTheDaemonsLimitIsKept() throws {
        func environment(resources: String) -> [String: String] {
            DaemonOwnedPanes.shellEnvironment(
                workspaceID: UUID(),
                appSocketPath: "/tmp/app.sock",
                daemonSocketPath: "/tmp/daemon.sock",
                bundleIdentifier: "com.example",
                resourceURL: URL(fileURLWithPath: "/App/Resources"),
                claudeHooksEnabled: true,
                inheritedPluginDirs: nil,
                shell: "/bin/zsh",
                shellIntegrationEnabled: true,
                inherited: { $0 == "GHOSTTY_RESOURCES_DIR" ? resources : nil }
            )
        }
        func path(from prefix: String, bytes: Int) -> String {
            prefix + String(repeating: "r", count: bytes - prefix.utf8.count)
        }
        let limit = PeerEnsureEnvironment.maximumValueUTF8Bytes
        // The limit counts UTF-8 bytes: each of these Hangul letters is three.
        let hangul = "/Users/사용자/앱 자원/"
        for prefix in ["/", hangul] {
            let exact = path(from: prefix, bytes: limit)
            XCTAssertEqual(exact.utf8.count, limit)
            let kept = environment(resources: exact)
            XCTAssertEqual(kept["GHOSTTY_RESOURCES_DIR"], exact, "a value of exactly \(limit) bytes is one the daemon accepts")
            XCTAssertNoThrow(try PeerEnsureEnvironment.validate(kept))
            XCTAssertNil(environment(resources: path(from: prefix, bytes: limit + 1))["GHOSTTY_RESOURCES_DIR"])
        }
    }

    func test_aDaemonShellWithTheIntegrationOffIsNotHandedGhosttysResources() {
        let env = DaemonOwnedPanes.shellEnvironment(
            workspaceID: UUID(),
            appSocketPath: "/tmp/app.sock",
            daemonSocketPath: "/tmp/daemon.sock",
            bundleIdentifier: "com.example",
            resourceURL: URL(fileURLWithPath: "/App/Resources"),
            claudeHooksEnabled: true,
            inheritedPluginDirs: nil,
            shell: "/bin/zsh",
            shellIntegrationEnabled: false,
            inherited: { $0 == "GHOSTTY_RESOURCES_DIR" ? "/App/Resources/ghostty" : nil }
        )
        XCTAssertNil(env["GHOSTTY_RESOURCES_DIR"])
    }

    func test_turningTheShellIntegrationOffLeavesOnlyThePath() {
        let env = TerminalSurface.shellIntegrationEnvironment(
            resourceURL: URL(fileURLWithPath: "/App/Resources"),
            shell: "/bin/zsh",
            integrationEnabled: false,
            lookup: { $0 == "PATH" ? "/App/Resources/bin:/usr/bin" : nil }
        )
        XCTAssertEqual(env, [:], "the app's bin is already first")
    }

    func test_theAppsBinGoesFirstOnlyWhenPathLacksIt() {
        func path(inherited: String) -> String? {
            TerminalSurface.shellIntegrationEnvironment(
                resourceURL: URL(fileURLWithPath: "/App/Resources"),
                shell: "/bin/zsh",
                integrationEnabled: false,
                lookup: { $0 == "PATH" ? inherited : nil }
            )["PATH"]
        }
        XCTAssertEqual(path(inherited: "/opt/homebrew/bin:/usr/bin"),
                       "/App/Resources/bin:/opt/homebrew/bin:/usr/bin")
        XCTAssertNil(path(inherited: "/opt/homebrew/bin:/App/Resources/bin:/usr/bin"),
                     "a PATH that already has the app's bin keeps its order")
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

    /// An attach to the daemon that is on its way out is cut a second later.
    func test_aRestoreLetsAReplacementFinishFirstButNotForever() async {
        var polls = 0
        await DaemonOwnedPanes.letReplacementFinish(limit: .seconds(60), pollInterval: .zero) {
            polls += 1
            return polls < 5
        }
        XCTAssertEqual(polls, 5)

        let start = ContinuousClock.now
        await DaemonOwnedPanes.letReplacementFinish(limit: .milliseconds(50), pollInterval: .milliseconds(10)) { true }
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(50))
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

    /// What a 0.316.0-preview.9 daemon answered an app restoring its panes
    /// while that daemon was replacing itself: every pane showed a failure
    /// although the next daemon still ran each shell.
    private let legacyClosingRefusal = RelayError.ensureRejected(
        code: "INTERNAL", stage: "internal", safeContext: "surface ensure failed"
    )
    private let closingRefusal = RelayError.ensureRejected(
        code: "INTERNAL",
        stage: DaemonOwnedPanes.closingStage,
        safeContext: DaemonOwnedPanes.closingContext
    )

    func test_aRestoreRetriesALeavingDaemonsRefusalDuringAReplacement() async throws {
        for refusal in [legacyClosingRefusal, closingRefusal] {
            var calls = 0
            let (attached, spec) = try await DaemonOwnedPanes.retryingUntilDaemonIsUp(
                spec("local-pane-a"),
                attempts: 3,
                retryDelay: .zero,
                daemonIsBeingReplaced: { true }
            ) { spec -> String in
                calls += 1
                if calls < 6 { throw refusal }
                return spec.key
            }
            XCTAssertEqual(attached, "local-pane-a", "\(refusal)")
            XCTAssertEqual(spec.key, "local-pane-a", "the same shell, not a new one")
            XCTAssertEqual(calls, 6, "refusals during the replacement use up no attempt")
        }
    }

    /// The app can learn of the replacement only after the refusal arrives,
    /// so the refusal is retried even with no replacement in view.
    func test_aRestoreRetriesALeavingDaemonsRefusalWithoutAReplacementInView() async throws {
        var calls = 0
        let (attached, _) = try await DaemonOwnedPanes.retryingUntilDaemonIsUp(
            spec("local-pane-a"),
            attempts: 3,
            retryDelay: .zero,
            daemonIsBeingReplaced: { false }
        ) { spec -> String in
            calls += 1
            if calls < 3 { throw legacyClosingRefusal }
            return spec.key
        }
        XCTAssertEqual(attached, "local-pane-a")
        XCTAssertEqual(calls, 3)
    }

    func test_aLeavingDaemonsRefusalStillEndsAfterTheAttempts() async {
        var calls = 0
        do {
            _ = try await DaemonOwnedPanes.retryingUntilDaemonIsUp(
                spec("local-pane-a"),
                attempts: 3,
                retryDelay: .zero,
                daemonIsBeingReplaced: { false }
            ) { _ -> String in
                calls += 1
                throw legacyClosingRefusal
            }
            XCTFail("an internal error that never clears is given up on")
        } catch {
            guard case RelayError.ensureRejected(_, let stage, _) = error else {
                return XCTFail("unexpected \(error)")
            }
            XCTAssertEqual(stage, "internal")
        }
        XCTAssertEqual(calls, 3)
    }

    // MARK: - Where a new terminal starts

    func test_aNewShellStartsWhereTheDaemonSaysItsNeighbourIs() async {
        let directory = await DaemonOwnedPanes.currentDirectory(recorded: "/old") { "/now" }
        XCTAssertEqual(directory, "/now")
    }

    func test_aNewShellKeepsTheRecordedDirectoryWithoutAnAnswer() async {
        let unknownShell = await DaemonOwnedPanes.currentDirectory(recorded: "/old") { nil }
        XCTAssertEqual(unknownShell, "/old")
        let empty = await DaemonOwnedPanes.currentDirectory(recorded: "/old") { "" }
        XCTAssertEqual(empty, "/old")
        let failed = await DaemonOwnedPanes.currentDirectory(recorded: "/old") { throw NoDaemon() }
        XCTAssertEqual(failed, "/old")
    }

    func test_aNewShellDoesNotWaitForASlowAnswer() async {
        let clock = ContinuousClock()
        let start = clock.now
        let directory = await DaemonOwnedPanes.currentDirectory(recorded: "/old", deadline: .milliseconds(30)) {
            try await Task.sleep(for: .seconds(5))
            return "/late"
        }
        XCTAssertEqual(directory, "/old")
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(3))
    }

    // MARK: - A new terminal when the daemon cannot take it

    private struct NoDaemon: Error {}

    func test_aNewShellGivesUpOnAReplacementThatOutlastsTheWait() async {
        var calls = 0
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await DaemonOwnedPanes.attachNewShell(
            replacementWait: .milliseconds(50),
            pollInterval: .milliseconds(5),
            isListening: { true },
            daemonIsBeingReplaced: { true },
            daemonIsWanted: { true },
            attach: { () -> String in calls += 1; return "shell" },
            lateSuccess: { _ in XCTFail("nothing was attached") }
        )
        guard case .fallBack(.beingUpdated) = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertEqual(calls, 0)
        XCTAssertGreaterThanOrEqual(start.duration(to: clock.now), .milliseconds(50))
    }

    func test_aNewShellWaitsOutAReplacementThatEndsInTime() async {
        var checks = 0
        let outcome = await DaemonOwnedPanes.attachNewShell(
            replacementWait: .seconds(5),
            pollInterval: .milliseconds(1),
            isListening: { true },
            daemonIsBeingReplaced: { checks += 1; return checks <= 3 },
            daemonIsWanted: { true },
            attach: { () -> String in "shell" },
            lateSuccess: { _ in XCTFail("attached in time") }
        )
        guard case .attached("shell") = outcome else { return XCTFail("got \(outcome)") }
    }

    func test_theDeadlineStartsWhenAReplacementEnds() async {
        // The replacement outlasts the deadline, and the new daemon is not
        // listening yet when it ends.
        let clock = ContinuousClock()
        let start = clock.now
        var replacedAt: ContinuousClock.Instant?
        let outcome = await DaemonOwnedPanes.attachNewShell(
            deadline: .milliseconds(150),
            replacementWait: .seconds(5),
            pollInterval: .milliseconds(5),
            isListening: {
                guard let replacedAt else { return true }
                return replacedAt.duration(to: clock.now) >= .milliseconds(40)
            },
            daemonIsBeingReplaced: {
                if start.duration(to: clock.now) < .milliseconds(250) { return true }
                if replacedAt == nil { replacedAt = clock.now }
                return false
            },
            daemonIsWanted: { true },
            attach: { () -> String in "shell" },
            lateSuccess: { _ in XCTFail("attached in time") }
        )
        guard case .attached("shell") = outcome else { return XCTFail("got \(outcome)") }
    }

    func test_aSocketThatOpensAfterTheDeadlineIsNotAsked() async {
        var calls = 0
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await DaemonOwnedPanes.attachNewShell(
            deadline: .milliseconds(30),
            pollInterval: .milliseconds(60),
            isListening: { start.duration(to: clock.now) >= .milliseconds(40) },
            daemonIsBeingReplaced: { false },
            daemonIsWanted: { true },
            attach: { () -> String in calls += 1; return "shell" },
            lateSuccess: { _ in XCTFail("nothing should be attached") }
        )
        guard case .fallBack(.notRunning) = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertEqual(calls, 0, "a daemon that came up after the deadline was still asked for a shell")
    }

    func test_aNewShellRunsInTheAppAtOnceWhenNoDaemonIsWanted() async {
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await DaemonOwnedPanes.attachNewShell(
            deadline: .seconds(5),
            isListening: { false },
            daemonIsBeingReplaced: { false },
            daemonIsWanted: { false },
            attach: { () -> String in XCTFail("no daemon to ask"); return "" },
            lateSuccess: { _ in }
        )
        guard case .fallBack(.notRunning) = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(1))
    }

    func test_aNewShellWaitsForADaemonTheAppIsStarting() async {
        var polls = 0
        let outcome = await DaemonOwnedPanes.attachNewShell(
            deadline: .seconds(5),
            pollInterval: .milliseconds(1),
            isListening: { polls += 1; return polls > 3 },
            daemonIsBeingReplaced: { false },
            daemonIsWanted: { true },
            attach: { () -> String in "shell" },
            lateSuccess: { _ in XCTFail("attached in time") }
        )
        guard case .attached("shell") = outcome else { return XCTFail("got \(outcome)") }
    }

    func test_aDaemonThatNeverComesUpGivesUpAtTheDeadline() async {
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await DaemonOwnedPanes.attachNewShell(
            deadline: .milliseconds(50),
            pollInterval: .milliseconds(5),
            isListening: { false },
            daemonIsBeingReplaced: { false },
            daemonIsWanted: { true },
            attach: { () -> String in XCTFail("never listened"); return "" },
            lateSuccess: { _ in }
        )
        guard case .fallBack(.notRunning) = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertGreaterThanOrEqual(start.duration(to: clock.now), .milliseconds(50))
    }

    func test_aRefusalAndAFailedConnectionAreToldApart() async {
        let refused = await DaemonOwnedPanes.attachNewShell(
            isListening: { true },
            daemonIsBeingReplaced: { false },
            daemonIsWanted: { true },
            attach: { () -> String in
                throw RelayError.ensureRejected(code: "denied", stage: "ensure", safeContext: "no")
            },
            lateSuccess: { _ in }
        )
        guard case .fallBack(.refused) = refused else { return XCTFail("got \(refused)") }

        let unreachable = await DaemonOwnedPanes.attachNewShell(
            isListening: { true },
            daemonIsBeingReplaced: { false },
            daemonIsWanted: { true },
            attach: { () -> String in throw NoDaemon() },
            lateSuccess: { _ in }
        )
        guard case .fallBack(.unreachable) = unreachable else { return XCTFail("got \(unreachable)") }
    }

    func test_aShellThatArrivesAfterTheDeadlineIsHandedBackNotShown() async {
        let late = expectation(description: "late shell handed back")
        let outcome = await DaemonOwnedPanes.attachNewShell(
            deadline: .milliseconds(30),
            isListening: { true },
            daemonIsBeingReplaced: { false },
            daemonIsWanted: { true },
            attach: { () -> String in
                try await Task.sleep(for: .milliseconds(200))
                return "slow shell"
            },
            lateSuccess: { shell in
                XCTAssertEqual(shell, "slow shell")
                late.fulfill()
            }
        )
        guard case .fallBack(.noAnswer) = outcome else { return XCTFail("got \(outcome)") }
        await fulfillment(of: [late], timeout: 5)
    }

    func test_aWaitingPaneCanBecomeAShellOfTheApp() throws {
        let hold = DaemonOwnedPanes.InputHold()
        let file = try XCTUnwrap(hold.environment["TERMMESH_HOLD_FILE"])
        hold.runAppShell(in: "/tmp/it's here", shell: "/bin/zsh")
        let next = try String(contentsOfFile: file + ".ready", encoding: .utf8)
        try FileManager.default.removeItem(atPath: file + ".ready")
        let lines = next.components(separatedBy: "\n")
        // The script left the terminal raw for the relay helper.
        XCTAssertEqual(lines.first, "stty sane 2>/dev/null")
        XCTAssertTrue(lines.contains("unset TERMMESH_HOLD_FILE"))
        XCTAssertTrue(lines.contains("cd '/tmp/it'\\''s here' 2>/dev/null"), next)
        XCTAssertEqual(lines.last, "exec '/bin/zsh' -l")
    }

    func test_everyFallbackReasonIsTranslated() {
        let ko = Locale(identifier: "ko")
        func localized(_ key: String) -> String {
            String(localized: String.LocalizationValue(key), bundle: .main, locale: ko)
        }
        let format = localized(DaemonOwnedPanes.FallbackReason.bannerFormat)
        XCTAssertNotEqual(format, DaemonOwnedPanes.FallbackReason.bannerFormat)
        XCTAssertTrue(format.contains("%@"), "lost its %@ specifier: \(format)")
        for reason in DaemonOwnedPanes.FallbackReason.allCases {
            XCTAssertNotEqual(localized(reason.sourceText), reason.sourceText, "no ko entry for \(reason)")
        }
    }

    // MARK: - A workspace that became a team

    private func teamWorkspace(holdingDaemonShell: Bool) throws -> (TabManager, Workspace, String) {
        let tabs = TabManager(persistsSessionState: false)
        let workspace = tabs.addWorkspace(select: false)
        let panel = try XCTUnwrap(workspace.panels.values.compactMap { $0 as? TerminalPanel }.first)
        if holdingDaemonShell {
            panel.daemonOwnedSurfaceSpec = spec("local-pane-team-leader")
        }
        let name = TeamOrchestrator.workspaceTeamName(for: workspace.id)
        TeamOrchestrator.shared.teams[name] = TeamOrchestrator.Team(
            id: name, leaderSessionId: "leader", leaderMode: "adopted",
            leaderModel: "sonnet", leaderCli: "claude",
            leaderPanelId: panel.id, leaderEndpoint: .local,
            workingDirectory: "/tmp", workspaceId: workspace.id,
            agents: [], createdAt: Date(), worktreeMode: "off", teamUuid: UUID().uuidString,
            ownsRemotePresentation: false
        )
        return (tabs, workspace, name)
    }

    /// The 2026-12-17 loss: every workspace had been switched into a team, so
    /// the saved session held none of them and the next launch opened an empty
    /// window while the daemon still ran every shell those workspaces showed.
    func test_aTeamWorkspaceWhoseShellsOutliveTheAppIsStillSaved() throws {
        let (tabs, workspace, name) = try teamWorkspace(holdingDaemonShell: true)
        defer {
            TeamOrchestrator.shared.teams[name] = nil
            tabs.closeWorkspace(workspace)
        }

        let saved = tabs.savedSessionState().workspaces.first { $0.id == workspace.id }

        XCTAssertEqual(
            saved?.daemonPanes?.values.map(\.key), ["local-pane-team-leader"],
            "the team's panes are daemon shells the next launch must lead back to"
        )
    }

    func test_aTeamWorkspaceWithOnlyAppShellsIsStillLeftToTheTeam() throws {
        let (tabs, workspace, name) = try teamWorkspace(holdingDaemonShell: false)
        defer {
            TeamOrchestrator.shared.teams[name] = nil
            tabs.closeWorkspace(workspace)
        }

        XCTAssertFalse(
            tabs.savedSessionState().workspaces.contains { $0.id == workspace.id },
            "its panes end with the app, so a saved copy would come back as empty shells"
        )
    }
}
