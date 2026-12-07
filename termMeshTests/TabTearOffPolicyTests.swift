import AppKit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class TabTearOffPolicyTests: XCTestCase {
    private func decide(
        mirror: Bool = false,
        relay: Bool = false,
        surfaces: Int,
        workspaces: Int
    ) -> TabTearOffDecision {
        TabTearOffPolicy.decide(
            isMirrorWorkspace: mirror,
            isRelayViewer: relay,
            surfaceCountInWorkspace: surfaces,
            workspaceCountInWindow: workspaces
        )
    }

    func testMirrorWorkspaceIsRefusedEvenForARelayViewer() {
        guard case .refuse = decide(mirror: true, relay: true, surfaces: 3, workspaces: 2) else {
            return XCTFail("a mirror workspace tab must be refused")
        }
    }

    func testRelayViewerIsCopiedEvenWhenItIsTheOnlySurface() {
        XCTAssertEqual(decide(relay: true, surfaces: 1, workspaces: 1), .copyViewer)
        XCTAssertEqual(decide(relay: true, surfaces: 2, workspaces: 1), .copyViewer)
    }

    func testOnlySurfaceOfOnlyWorkspaceIsNoop() {
        XCTAssertEqual(decide(surfaces: 1, workspaces: 1), .noop)
    }

    func testOnlySurfaceWithOtherWorkspacesMovesTheWorkspace() {
        XCTAssertEqual(decide(surfaces: 1, workspaces: 2), .moveWorkspace)
    }

    func testSurfaceWithSiblingsMovesTheSurface() {
        XCTAssertEqual(decide(surfaces: 2, workspaces: 1), .moveSurface)
        XCTAssertEqual(decide(surfaces: 3, workspaces: 4), .moveSurface)
    }

    private let main = NSRect(x: 0, y: 0, width: 1000, height: 800)
    private let right = NSRect(x: 1200, y: 0, width: 600, height: 800)

    func testPointInsideAWindowIsNotOutside() {
        XCTAssertFalse(TabTearOffPolicy.isOutsideAllWindows(point: NSPoint(x: 500, y: 400), windowFrames: [main]))
    }

    func testPointOnAWindowEdgeIsNotOutside() {
        XCTAssertFalse(TabTearOffPolicy.isOutsideAllWindows(point: NSPoint(x: 1000, y: 800), windowFrames: [main]))
        XCTAssertFalse(TabTearOffPolicy.isOutsideAllWindows(point: NSPoint(x: 0, y: 0), windowFrames: [main]))
    }

    func testPointBetweenTwoWindowsIsOutside() {
        XCTAssertTrue(TabTearOffPolicy.isOutsideAllWindows(point: NSPoint(x: 1100, y: 400), windowFrames: [main, right]))
        XCTAssertFalse(TabTearOffPolicy.isOutsideAllWindows(point: NSPoint(x: 1300, y: 400), windowFrames: [main, right]))
    }

    func testAnyPointIsOutsideWhenThereAreNoWindows() {
        XCTAssertTrue(TabTearOffPolicy.isOutsideAllWindows(point: NSPoint(x: 10, y: 10), windowFrames: []))
    }

    func testSecondDisplayWithNegativeOrigin() {
        let leftDisplayWindow = NSRect(x: -1890, y: 100, width: 800, height: 600)
        XCTAssertFalse(TabTearOffPolicy.isOutsideAllWindows(point: NSPoint(x: -1500, y: 300), windowFrames: [main, leftDisplayWindow]))
        XCTAssertTrue(TabTearOffPolicy.isOutsideAllWindows(point: NSPoint(x: -500, y: 300), windowFrames: [main, leftDisplayWindow]))
    }

    func testWindowFramePutsTopLeftAtThePoint() {
        let visible = NSRect(x: 0, y: 0, width: 2000, height: 1200)
        let frame = TabTearOffPolicy.windowFrame(size: NSSize(width: 800, height: 600), topLeft: NSPoint(x: 300, y: 900), visibleFrame: visible)
        XCTAssertEqual(frame, NSRect(x: 300, y: 300, width: 800, height: 600))
    }

    func testWindowFrameIsClampedToTheVisibleFrame() {
        let visible = NSRect(x: -1890, y: 0, width: 1890, height: 1000)
        let frame = TabTearOffPolicy.windowFrame(size: NSSize(width: 800, height: 600), topLeft: NSPoint(x: -100, y: 200), visibleFrame: visible)
        XCTAssertEqual(frame, NSRect(x: -800, y: 0, width: 800, height: 600))
    }

    func testWindowFrameShrinksToAScreenSmallerThanTheWindow() {
        let visible = NSRect(x: 0, y: 0, width: 500, height: 400)
        let frame = TabTearOffPolicy.windowFrame(size: NSSize(width: 800, height: 600), topLeft: NSPoint(x: 100, y: 100), visibleFrame: visible)
        XCTAssertEqual(frame, NSRect(x: 0, y: 0, width: 500, height: 400))
    }

    func testDragBadgeSaysWhatADropOutsideWillDo() {
        XCTAssertEqual(TabTearOffPolicy.dragBadge(for: .noop).systemImage, "nosign")
        XCTAssertEqual(TabTearOffPolicy.dragBadge(for: .refuse(reason: "x")).systemImage, "nosign")
        for decision in [TabTearOffDecision.copyViewer, .moveWorkspace, .moveSurface] {
            XCTAssertEqual(TabTearOffPolicy.dragBadge(for: decision).systemImage, "macwindow.badge.plus")
        }
        XCTAssertNotEqual(
            TabTearOffPolicy.dragBadge(for: .noop).text,
            TabTearOffPolicy.dragBadge(for: .moveSurface).text
        )
    }

    // MARK: - Drop on another window

    private final class FakeWindow {
        let parent: FakeWindow?
        let isMain: Bool
        init(parent: FakeWindow? = nil, isMain: Bool = false) {
            self.parent = parent
            self.isMain = isMain
        }
    }

    private func dropTarget(_ topmost: FakeWindow?) -> FakeWindow? {
        TabTearOffPolicy.dropTargetMainWindow(
            topmost: topmost,
            parent: { $0.parent },
            isMainWindow: { $0.isMain }
        )
    }

    func testDropOnAMainWindowTargetsThatWindow() {
        let main = FakeWindow(isMain: true)
        XCTAssertTrue(dropTarget(main) === main)
    }

    func testDropOnASheetOrNestedChildTargetsItsMainWindow() {
        let main = FakeWindow(isMain: true)
        let sheet = FakeWindow(parent: main)
        XCTAssertTrue(dropTarget(sheet) === main)
        XCTAssertTrue(dropTarget(FakeWindow(parent: sheet)) === main)
    }

    func testDropOnAnotherAppOrANonMainWindowTargetsNothing() {
        XCTAssertNil(dropTarget(nil))
        XCTAssertNil(dropTarget(FakeWindow()))
        XCTAssertNil(dropTarget(FakeWindow(parent: FakeWindow())))
    }

    @MainActor
    func testDropOnAnotherWindowMovesTheWorkspaceThere() {
        let source = TabManager()
        let destination = TabManager()
        let workspace = source.addWorkspace(select: true)
        let windowId = UUID()

        let result = AppDelegate.moveWorkspace(workspace.id, from: source, toWindow: (windowId, destination))

        XCTAssertEqual(result, TabTearOffResult(outcome: .movedWorkspace, windowId: windowId, workspaceId: workspace.id))
        XCTAssertFalse(source.tabs.contains { $0 === workspace })
        XCTAssertTrue(destination.tabs.contains { $0 === workspace })
        XCTAssertEqual(destination.selectedTabId, workspace.id)
    }

    @MainActor
    func testDropOnTheSourceWindowLeavesTheWorkspaceInPlace() {
        let source = TabManager()
        let workspace = source.addWorkspace(select: true)
        let tabIds = source.tabs.map(\.id)

        let result = AppDelegate.moveWorkspace(workspace.id, from: source, toWindow: (UUID(), source))

        XCTAssertEqual(result.outcome, .noop)
        XCTAssertEqual(source.tabs.map(\.id), tabIds)
    }

    @MainActor
    func testDropWithNoTargetWindowOrSourceIsRefused() {
        let source = TabManager()
        let workspace = source.addWorkspace(select: true)

        XCTAssertEqual(AppDelegate.moveWorkspace(workspace.id, from: source, toWindow: nil).outcome, .refused)
        XCTAssertEqual(AppDelegate.moveWorkspace(workspace.id, from: nil, toWindow: (UUID(), TabManager())).outcome, .refused)
        XCTAssertTrue(source.tabs.contains { $0 === workspace })
    }
}
