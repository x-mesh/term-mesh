import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

import Bonsplit

/// Divider positions that a plain split (Cmd+D, the menu, the socket) applies
/// to the whole workspace. Team layouts set their own and are not covered here.
final class WorkspaceSplitEqualizationTests: XCTestCase {

    private func pane(_ name: String) -> ExternalTreeNode {
        .pane(ExternalPaneNode(
            id: name,
            frame: PixelRect(x: 0, y: 0, width: 0, height: 0),
            tabs: [ExternalTab(id: name, title: name)],
            selectedTabId: name
        ))
    }

    private func h(_ first: ExternalTreeNode, _ second: ExternalTreeNode) -> ExternalTreeNode {
        .split(ExternalSplitNode(id: UUID().uuidString, orientation: "horizontal",
                                 dividerPosition: 0.5, first: first, second: second))
    }

    private func v(_ first: ExternalTreeNode, _ second: ExternalTreeNode) -> ExternalTreeNode {
        .split(ExternalSplitNode(id: UUID().uuidString, orientation: "vertical",
                                 dividerPosition: 0.5, first: first, second: second))
    }

    /// Each pane's share of the workspace width and height after equalizing.
    private func shares(_ tree: ExternalTreeNode) -> [String: (width: Double, height: Double)] {
        let positions = Dictionary(
            Workspace.equalizedDividerPositions(tree).map { ($0.0.uuidString, Double($0.1)) },
            uniquingKeysWith: { _, last in last }
        )
        var result: [String: (width: Double, height: Double)] = [:]
        func walk(_ node: ExternalTreeNode, width: Double, height: Double) {
            switch node {
            case .pane(let pane):
                result[pane.id] = (width, height)
            case .split(let split):
                let position = positions[split.id] ?? split.dividerPosition
                if split.orientation == "horizontal" {
                    walk(split.first, width: width * position, height: height)
                    walk(split.second, width: width * (1 - position), height: height)
                } else {
                    walk(split.first, width: width, height: height * position)
                    walk(split.second, width: width, height: height * (1 - position))
                }
            }
        }
        walk(tree, width: 1, height: 1)
        return result
    }

    func testPanesInOneDirectionShareEqually() {
        let s = shares(h(pane("A"), h(pane("B"), pane("C"))))
        for name in ["A", "B", "C"] {
            XCTAssertEqual(s[name]!.width, 1.0 / 3, accuracy: 1e-9, name)
        }
    }

    /// A | (B C over D E): the right side lines up two panes in a row, so the
    /// three panes of the top row get a third each instead of 50/25/25.
    func testColumnsNextToARowSplitShareEqually() {
        let s = shares(h(pane("A"), v(h(pane("B"), pane("C")), h(pane("D"), pane("E")))))
        for name in ["A", "B", "C", "D", "E"] {
            XCTAssertEqual(s[name]!.width, 1.0 / 3, accuracy: 1e-9, name)
        }
        XCTAssertEqual(s["A"]!.height, 1, accuracy: 1e-9)
        XCTAssertEqual(s["B"]!.height, 0.5, accuracy: 1e-9)
    }

    func testRowsNextToAColumnSplitShareEqually() {
        let s = shares(v(pane("A"), h(v(pane("B"), pane("C")), v(pane("D"), pane("E")))))
        for name in ["A", "B", "C", "D", "E"] {
            XCTAssertEqual(s[name]!.height, 1.0 / 3, accuracy: 1e-9, name)
        }
    }

    /// A pane next to a stack keeps half: the stack is one column wide.
    func testAPaneNextToAStackKeepsHalf() {
        let s = shares(h(pane("A"), v(pane("B"), pane("C"))))
        XCTAssertEqual(s["A"]!.width, 0.5, accuracy: 1e-9)
        XCTAssertEqual(s["B"]!.width, 0.5, accuracy: 1e-9)
        XCTAssertEqual(s["B"]!.height, 0.5, accuracy: 1e-9)
    }

    /// The shape of a real workspace: a top area of A beside a 3-wide row over
    /// a 2-wide row, stacked over two full-width panes.
    func testNestedRowsAndColumns() {
        let top = h(pane("A"), v(h(pane("B"), h(pane("C"), pane("X"))), h(pane("D"), pane("E"))))
        let s = shares(v(top, v(pane("F"), pane("G"))))
        for name in ["A", "B", "C", "X"] {
            XCTAssertEqual(s[name]!.width, 0.25, accuracy: 1e-9, name)
        }
        XCTAssertEqual(s["D"]!.width, 0.375, accuracy: 1e-9)
        XCTAssertEqual(s["E"]!.width, 0.375, accuracy: 1e-9)
        XCTAssertEqual(s["A"]!.height, 0.5, accuracy: 1e-9)
        for name in ["B", "D", "F", "G"] {
            XCTAssertEqual(s[name]!.height, 0.25, accuracy: 1e-9, name)
        }
    }
}

/// Which workspaces even out their panes again after one closes.
final class WorkspaceEqualizeAfterPaneCloseTests: XCTestCase {

    func testPlainWorkspaceEqualizes() {
        XCTAssertTrue(Workspace.equalizesAfterPaneClose(isPeerMirror: false, teamNames: []))
    }

    /// Turning the workspace team switch on keeps the panes where the person
    /// put them, so that team does not stop the evening out.
    func testWorkspaceSwitchTeamStillEqualizes() {
        XCTAssertTrue(Workspace.equalizesAfterPaneClose(isPeerMirror: false, teamNames: ["ws-1a2b3c4d"]))
    }

    /// An agent team or a Project keeps its leader at half the width.
    func testAgentTeamKeepsItsLayout() {
        XCTAssertFalse(Workspace.equalizesAfterPaneClose(isPeerMirror: false, teamNames: ["live-team"]))
        XCTAssertFalse(Workspace.equalizesAfterPaneClose(isPeerMirror: false, teamNames: ["ws-1a2b3c4d", "live-team"]))
    }

    /// A mirror shows the host's dividers.
    func testMirrorKeepsTheHostsDividers() {
        XCTAssertFalse(Workspace.equalizesAfterPaneClose(isPeerMirror: true, teamNames: []))
    }
}

/// Closing a pane in a real workspace evens out the panes left behind. These
/// go through Bonsplit itself: closing a pane's last tab removes the pane but
/// reports only `didCloseTab`, while `closePane` reports `didClosePane`.
@MainActor
final class WorkspaceEqualizeAfterPaneCloseIntegrationTests: XCTestCase {

    /// Each pane's share of the workspace width, keyed by panel id.
    private func widths(_ workspace: Workspace, _ panels: [UUID]) -> [UUID: Double] {
        var byPane: [String: Double] = [:]
        func walk(_ node: ExternalTreeNode, width: Double) {
            switch node {
            case .pane(let pane):
                byPane[pane.id] = width
            case .split(let split):
                let first = split.orientation == "horizontal" ? width * split.dividerPosition : width
                let second = split.orientation == "horizontal" ? width * (1 - split.dividerPosition) : width
                walk(split.first, width: first)
                walk(split.second, width: second)
            }
        }
        walk(workspace.bonsplitController.treeSnapshot(), width: 1)
        var result: [UUID: Double] = [:]
        for panel in panels {
            if let pane = workspace.paneId(forPanelId: panel) {
                result[panel] = byPane[pane.id.uuidString]
            }
        }
        return result
    }

    /// A | B | C, then the middle pane goes away.
    private func threeColumns() throws -> (Workspace, UUID, UUID, UUID) {
        _ = NSApplication.shared
        let workspace = Workspace()
        let a = try XCTUnwrap(workspace.panels.keys.first)
        let b = try XCTUnwrap(workspace.newTerminalSplit(from: a, orientation: .horizontal)).id
        let c = try XCTUnwrap(workspace.newTerminalSplit(from: b, orientation: .horizontal)).id
        let before = widths(workspace, [a, b, c])
        for panel in [a, b, c] {
            XCTAssertEqual(before[panel] ?? 0, 1.0 / 3, accuracy: 1e-6)
        }
        return (workspace, a, b, c)
    }

    func testClosingAPanesLastTabEvensOutTheRow() throws {
        let (workspace, a, b, c) = try threeColumns()
        XCTAssertTrue(workspace.closePanel(b, force: true))
        XCTAssertNil(workspace.paneId(forPanelId: b))
        let after = widths(workspace, [a, c])
        XCTAssertEqual(after[a] ?? 0, 0.5, accuracy: 1e-6)
        XCTAssertEqual(after[c] ?? 0, 0.5, accuracy: 1e-6)
    }

    func testClosingThePaneEvensOutTheRow() throws {
        let (workspace, a, b, c) = try threeColumns()
        let pane = try XCTUnwrap(workspace.paneId(forPanelId: b))
        XCTAssertTrue(workspace.bonsplitController.closePane(pane))
        XCTAssertFalse(workspace.bonsplitController.allPaneIds.contains(pane))
        XCTAssertEqual(workspace.bonsplitController.allPaneIds.count, 2)
        XCTAssertNil(workspace.paneId(forPanelId: b))
        let after = widths(workspace, [a, c])
        XCTAssertEqual(after[a] ?? 0, 0.5, accuracy: 1e-6)
        XCTAssertEqual(after[c] ?? 0, 0.5, accuracy: 1e-6)
    }
}
