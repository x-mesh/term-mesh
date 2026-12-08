import Bonsplit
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

    func test_theSettingIsOffUntilSomeoneTurnsItOn() {
        XCTAssertFalse(DaemonOwnedPaneSettings.defaultEnabled)
    }
}
