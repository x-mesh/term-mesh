import Bonsplit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// When a layout is lost the daemon still runs every shell. The recovery list
/// has to offer them back the way they were used: a team's shells under the
/// workspace its saved switch names, so restoring it re-forms the team.
@MainActor
final class DetachedShellRecoveryTests: XCTestCase {
    private let home = "/Users/me"

    private func shell(_ key: String, cwd: String = "/Users/me", busy: Bool = false, foreground: String? = nil) -> TermMeshDaemon.UserShell {
        TermMeshDaemon.UserShell(key: key, surfaceID: "00", cwd: cwd, foregroundBusy: busy, foreground: foreground)
    }

    private func groups(_ shells: [TermMeshDaemon.UserShell], teamKeys: [UUID: [String]] = [:]) -> [DetachedShellGroup] {
        DetachedShellRecovery.groups(
            shells,
            teamKeys: teamKeys,
            projectRoot: { cwd in cwd.hasPrefix("/Users/me/work/app") ? "/Users/me/work/app" : cwd },
            homeDirectory: home,
            idleTitle: "Idle shells"
        )
    }

    func test_aTeamsShellsComeBackUnderTheWorkspaceItsSwitchNames() {
        let workspace = UUID()
        let result = groups(
            [
                shell("local-pane-leader", busy: true, foreground: "claude"),
                shell("local-pane-member", cwd: "/Users/me/work/app", busy: true, foreground: "claude"),
                shell("local-pane-other", cwd: "/Users/me/work/app/src", busy: true, foreground: "codex"),
            ],
            teamKeys: [workspace: ["local-pane-leader", "local-pane-member"]]
        )
        let team = result.first { $0.restoreWorkspaceID == workspace }
        XCTAssertEqual(team?.shells.map(\.key), ["local-pane-leader", "local-pane-member"])
        XCTAssertEqual(team?.directory, "/Users/me")
        let project = result.first { $0.kind == .project("/Users/me/work/app") }
        XCTAssertEqual(project?.shells.map(\.key), ["local-pane-other"])
        XCTAssertEqual(project?.title, "app")
        XCTAssertNil(project?.restoreWorkspaceID)
    }

    func test_busyShellsGoByProjectAndIdlePromptsGoLastTogether() {
        let result = groups([
            shell("local-pane-idle-1"),
            shell("local-pane-app", cwd: "/Users/me/work/app/sub", busy: true, foreground: "claude"),
            shell("local-pane-idle-2", cwd: "/tmp"),
            shell("local-pane-other", cwd: "/Users/me/elsewhere", busy: true, foreground: "vim"),
        ])
        XCTAssertEqual(result.map(\.title), ["app", "elsewhere", "Idle shells"])
        XCTAssertEqual(result.last?.kind, .idle)
        XCTAssertEqual(result.last?.shells.map(\.key), ["local-pane-idle-1", "local-pane-idle-2"])
    }

    func test_aTeamGroupWithAnAgentRanksAboveOneOfIdleShells() {
        let busyTeam = UUID()
        let idleTeam = UUID()
        let result = groups(
            [
                shell("local-pane-a", cwd: "/Users/me/zzz"),
                shell("local-pane-b", cwd: "/Users/me/aaa", busy: true, foreground: "claude"),
            ],
            teamKeys: [idleTeam: ["local-pane-a"], busyTeam: ["local-pane-b"]]
        )
        XCTAssertEqual(result.map(\.restoreWorkspaceID), [busyTeam, idleTeam])
    }

    func test_eachShellGetsOnePaneShowingItAndTheGridAlternatesDirection() throws {
        var next = 0
        let shells = (1...3).map { shell("local-pane-\($0)", cwd: "/tmp/\($0)", foreground: "zsh") }
        let layout = try XCTUnwrap(DetachedShellRecovery.layout(shells, homeDirectory: home) {
            next += 1
            return "id-\(next)"
        })
        func leaves(_ node: ExternalTreeNode) -> [ExternalPaneNode] {
            switch node {
            case .pane(let pane): return [pane]
            case .split(let split): return leaves(split.first) + leaves(split.second)
            }
        }
        let panes = leaves(layout.tree)
        XCTAssertEqual(panes.count, 3)
        let shown = panes.compactMap { $0.selectedTabId.flatMap { layout.specs[$0] } }
        XCTAssertEqual(shown.map(\.key), ["local-pane-1", "local-pane-2", "local-pane-3"])
        XCTAssertEqual(shown.map(\.cwd), ["/tmp/1", "/tmp/2", "/tmp/3"])
        guard case .split(let root) = layout.tree, case .split(let inner) = root.second else {
            return XCTFail("three panes split twice")
        }
        XCTAssertEqual(root.orientation, "horizontal")
        XCTAssertEqual(inner.orientation, "vertical")
        XCTAssertEqual(root.dividerPosition, 1.0 / 3.0, accuracy: 0.0001)
    }

    private func restored(id: UUID?, in tabs: TabManager, shells: [TermMeshDaemon.UserShell]) throws -> Workspace {
        let layout = try XCTUnwrap(DetachedShellRecovery.layout(shells, homeDirectory: home))
        return tabs.restoreDetachedWorkspace(
            id: id, title: "app", directory: "/tmp", tree: layout.tree, specs: layout.specs,
            attach: { tree, specs, workspace in
                _ = DaemonOwnedPanes.layOutRestore(savedTree: tree, specs: specs, in: workspace)
            }
        )
    }

    func test_aRestoredGroupShowsEachShellUnderTheWorkspaceItCameFrom() throws {
        let tabs = TabManager(persistsSessionState: false)
        let original = UUID()
        let keys = ["local-pane-x", "local-pane-y", "local-pane-z"]
        let workspace = try restored(id: original, in: tabs, shells: keys.map { shell($0, cwd: "/tmp") })
        XCTAssertEqual(workspace.id, original)
        XCTAssertEqual(workspace.customTitle, "app")
        XCTAssertEqual(tabs.selectedTabId, original)
        let shown = Set(workspace.panels.values.compactMap { ($0 as? TerminalPanel)?.daemonOwnedSurfaceSpec?.key })
        XCTAssertEqual(shown, Set(keys))
        XCTAssertEqual(workspace.bonsplitController.allPaneIds.count, 3)
    }

    func test_aWorkspaceIdAlreadyInUseIsNotTakenTwice() throws {
        let tabs = TabManager(persistsSessionState: false)
        let live = tabs.addWorkspace(select: false)
        let workspace = try restored(id: live.id, in: tabs, shells: [shell("local-pane-dup", cwd: "/tmp")])
        XCTAssertNotEqual(workspace.id, live.id)
        XCTAssertEqual(tabs.tabs.filter { $0.id == live.id }.count, 1)
    }

    func test_choosingAnIdleShellRestoresItAloneAndAnyOtherBringsItsGroup() throws {
        let idle = DetachedShellGroup(kind: .idle, title: "Idle shells", directory: home, shells: [
            shell("local-pane-1", cwd: "/Users/me/notes"), shell("local-pane-2"),
        ])
        let alone = try XCTUnwrap(DetachedShellRecovery.restoreTarget(key: "local-pane-1", in: idle, homeDirectory: home))
        XCTAssertEqual(alone.shells.map(\.key), ["local-pane-1"])
        XCTAssertEqual(alone.title, "notes")
        XCTAssertNil(alone.restoreWorkspaceID)
        XCTAssertNil(DetachedShellRecovery.restoreTarget(key: "gone", in: idle, homeDirectory: home))
        let team = DetachedShellGroup(kind: .workspace(UUID()), title: "~", directory: home, shells: idle.shells)
        XCTAssertEqual(DetachedShellRecovery.restoreTarget(key: "local-pane-1", in: team, homeDirectory: home), team)
    }

    func test_detachedShellsAreListedLastUnderTheirOwnHost() {
        let group = DetachedShellGroup(kind: .idle, title: "Idle shells", directory: home, shells: [shell("local-pane-1")])
        let local = CommandPaletteSwitcherWorkspaceInput(
            workspaceId: UUID(), commandId: "switcher.workspace.x", name: "Terminal 1", isCurrent: true,
            windowLabel: nil, mirrorHost: nil,
            panes: [CommandPaletteSwitcherPaneInput(
                panelId: UUID(), commandId: "switcher.surface.x", title: "zsh", directory: nil, branch: nil,
                ports: [], host: .local, isBrowser: false
            )],
            layout: nil
        )
        let remote = CommandPaletteSwitcherHost(key: "zzz", label: "zzz")
        let far = CommandPaletteSwitcherWorkspaceInput(
            workspaceId: UUID(), commandId: "switcher.remote.y", name: "far", isCurrent: false,
            windowLabel: nil, mirrorHost: remote, panes: [], layout: nil
        )
        let inputs = CommandPaletteSwitcherModel.detachedInputs([group], homeDirectory: home) + [local, far]
        XCTAssertEqual(CommandPaletteSwitcherModel.hosts(in: inputs).map(\.key), ["local", "zzz", "detached"])
        XCTAssertEqual(CommandPaletteSwitcherModel.workspaceHost(of: inputs[0]).key, "detached")
    }

    func test_aDaemonThatStopsAnsweringLeavesNothingToRestore() async {
        let store = DetachedShellStore()
        let answer = AnswerBox([shell("local-pane-lost-to-test", busy: true, foreground: "claude")])
        store.readShells = { answer.value }
        await store.refresh()
        XCTAssertEqual(store.shellKeys, ["local-pane-lost-to-test"])
        answer.value = nil
        await store.refresh()
        XCTAssertTrue(store.groups.isEmpty)
        XCTAssertEqual(store.shellCount, 0)
    }

    func test_screensTooLargeForOneAnswerStillLeaveTheListAndEachPreview() async {
        let store = DetachedShellStore()
        let keys = (0..<32).map { "local-pane-many-\($0)" }
        let shells = keys.map { shell($0, busy: true, foreground: "claude") }
        store.readShells = { shells }
        // Each screen comes on its own, so a daemon whose screens together
        // pass the response cap still lists every shell.
        store.readScreens = { asked in
            Dictionary(uniqueKeysWithValues: asked.filter { !$0.hasSuffix("-7") }.map { ($0, "screen of \($0)") })
        }
        await store.refresh(withScreen: true)
        XCTAssertEqual(store.shellKeys, Set(keys))
        XCTAssertEqual(store.screens.count, 31)
        XCTAssertEqual(store.screens["local-pane-many-3"], "screen of local-pane-many-3")
        XCTAssertNil(store.screens["local-pane-many-7"])
    }

    func test_aDaemonWithoutTheKeysFilterIsAskedForScreensOnce() {
        let keys = ["local-pane-a", "local-pane-b"]
        var asked: [[String]] = []
        // Over the response cap: the older daemon fails whatever is named.
        let failing = DetachedShellRecovery.screens(of: keys) { names in asked.append(names); return nil }
        XCTAssertEqual(failing, [:])
        XCTAssertEqual(asked, [[]])

        asked = []
        // Under the cap: it sends every shell's screen, named or not.
        let all = ["local-pane-a": "A", "local-pane-b": "B", "local-pane-shown": "S"]
        let fitting = DetachedShellRecovery.screens(of: keys) { names in asked.append(names); return all }
        XCTAssertEqual(fitting, ["local-pane-a": "A", "local-pane-b": "B"])
        XCTAssertEqual(asked, [[]])

        asked = []
        // A daemon with the filter answers the empty filter with no shells,
        // then one request per shell.
        let filtered = DetachedShellRecovery.screens(of: keys) { names in
            asked.append(names)
            return Dictionary(uniqueKeysWithValues: names.map { ($0, "screen \($0)") })
        }
        XCTAssertEqual(filtered, ["local-pane-a": "screen local-pane-a", "local-pane-b": "screen local-pane-b"])
        XCTAssertEqual(asked, [[], ["local-pane-a"], ["local-pane-b"]])
    }

    func test_aDismissedBannerComesBackForAShellLostSince() {
        XCTAssertFalse(SidebarDetachedShellsBanner.isShown(shellKeys: [], dismissedKeys: nil))
        XCTAssertTrue(SidebarDetachedShellsBanner.isShown(shellKeys: ["a", "b"], dismissedKeys: nil))
        XCTAssertFalse(SidebarDetachedShellsBanner.isShown(shellKeys: ["a", "b"], dismissedKeys: ["a", "b"]))
        XCTAssertFalse(SidebarDetachedShellsBanner.isShown(shellKeys: ["a"], dismissedKeys: ["a", "b"]))
        // The same number of shells, but other ones: a layout lost since.
        XCTAssertTrue(SidebarDetachedShellsBanner.isShown(shellKeys: ["c", "d"], dismissedKeys: ["a", "b"]))
    }

    func test_noShellsLayOutNothing() {
        XCTAssertNil(DetachedShellRecovery.layout([], homeDirectory: home))
    }

    func test_aCommandIdCarriesAKeyWithAnyCharacterBackIntact() {
        let key = "local-pane-a.b:c/d 한글"
        let id = CommandPaletteSwitcherModel.detachedShellCommandId(key: key)
        XCTAssertEqual(CommandPaletteSwitcherModel.detachedShellKey(commandId: id), key)
        XCTAssertNil(CommandPaletteSwitcherModel.detachedGroupID(commandId: id))
        let group = CommandPaletteSwitcherModel.detachedGroupCommandId(groupID: "project:/a.b")
        XCTAssertEqual(CommandPaletteSwitcherModel.detachedGroupID(commandId: group), "project:/a.b")
        XCTAssertNil(CommandPaletteSwitcherModel.detachedShellKey(commandId: group))
    }

    func test_thePaletteShowsAGroupAsOneDetachedWorkspaceWithAPanePerShell() {
        let group = DetachedShellGroup(
            kind: .project("/Users/me/work/app"),
            title: "app",
            directory: "/Users/me/work/app",
            shells: [
                shell("local-pane-1", cwd: "/Users/me/work/app", busy: true, foreground: "claude"),
                shell("local-pane-2", cwd: "/Users/me/work/app"),
            ]
        )
        let inputs = CommandPaletteSwitcherModel.detachedInputs([group], homeDirectory: home)
        XCTAssertEqual(inputs.count, 1)
        let input = inputs[0]
        XCTAssertTrue(input.isDetached)
        XCTAssertFalse(input.isCurrent)
        XCTAssertEqual(input.panes.map(\.title), ["claude", "Terminal"])
        XCTAssertEqual(input.panes.map(\.panelId), [
            CommandPaletteSwitcherModel.detachedShellPanelID(key: "local-pane-1"),
            CommandPaletteSwitcherModel.detachedShellPanelID(key: "local-pane-2"),
        ])
        let cells = input.layout.map(CommandPaletteSwitcherLayout.cells(for:)) ?? []
        XCTAssertEqual(cells.count, 2)
        let built = CommandPaletteSwitcherModel.groups(
            workspaces: inputs, rankedCommandIds: [], queryIsEmpty: true, homeDirectory: home
        )
        XCTAssertEqual(built.first?.isDetached, true)
    }

    func test_theGitRootIsTheNearestDirectoryHoldingGit() {
        let exists: (String) -> Bool = { $0 == "/w/app/.git" }
        XCTAssertEqual(DetachedShellRecovery.gitRoot(of: "/w/app/src/deep", fileExists: exists), "/w/app")
        XCTAssertEqual(DetachedShellRecovery.gitRoot(of: "/elsewhere", fileExists: exists), "/elsewhere")
    }

    func test_aSavedTeamSwitchNamesItsLeaderAndMembersKeys() {
        let workspace = UUID()
        let record = WorkspaceTeamSwitchRecord(
            leaderPanelId: UUID(),
            leaderRunnerKey: "local-pane-leader",
            members: [
                .init(name: "a", panelId: UUID(), runnerKey: "local-pane-a"),
                .init(name: "b", panelId: UUID(), runnerKey: nil),
            ]
        )
        XCTAssertEqual(DetachedShellRecovery.teamKeys([workspace: record])[workspace], ["local-pane-leader", "local-pane-a"])
    }
}

/// What a fake daemon answers; read off the main actor by the store.
private final class AnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var shells: [TermMeshDaemon.UserShell]?

    init(_ shells: [TermMeshDaemon.UserShell]?) { self.shells = shells }

    var value: [TermMeshDaemon.UserShell]? {
        get { lock.withLock { shells } }
        set { lock.withLock { shells = newValue } }
    }
}
