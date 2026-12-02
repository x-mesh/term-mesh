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
        XCTAssertEqual(decide(surfaces: 1, workspaces: 1), .moveWindow)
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
        XCTAssertEqual(TabTearOffPolicy.dragBadge(for: .moveWindow).systemImage, "macwindow")
        XCTAssertEqual(TabTearOffPolicy.dragBadge(for: .refuse(reason: "x")).systemImage, "nosign")
        for decision in [TabTearOffDecision.copyViewer, .moveWorkspace, .moveSurface] {
            XCTAssertEqual(TabTearOffPolicy.dragBadge(for: decision).systemImage, "macwindow.badge.plus")
        }
        XCTAssertNotEqual(
            TabTearOffPolicy.dragBadge(for: .moveWindow).text,
            TabTearOffPolicy.dragBadge(for: .moveSurface).text
        )
    }
}
