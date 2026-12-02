import AppKit
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class PeerConnectionsControllerTests: XCTestCase {
    private func makeTable(
        columnWidth: CGFloat,
        style: NSScroller.Style
    ) -> (scroll: NSScrollView, table: NSTableView) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let table = NSTableView()
        table.rowHeight = 28
        table.headerView = NSTableHeaderView()
        table.columnAutoresizingStyle = .noColumnAutoresizing
        for index in 0..<3 {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c\(index)"))
            column.width = columnWidth
            table.addTableColumn(column)
        }
        scroll.documentView = table
        scroll.scrollerStyle = style
        table.tile()
        scroll.tile()
        return (scroll, table)
    }

    func test_legacyHorizontalScrollerAddsItsHeightWhenColumnsOverflow() {
        let overlay = makeTable(columnWidth: 200, style: .overlay)
        let legacy = makeTable(columnWidth: 200, style: .legacy)
        let scrollerHeight = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)

        XCTAssertGreaterThan(scrollerHeight, 0)
        XCTAssertEqual(
            PeerConnectionsController.fittingHeight(of: legacy.table, in: legacy.scroll),
            PeerConnectionsController.fittingHeight(of: overlay.table, in: overlay.scroll) + ceil(scrollerHeight),
            "a legacy scroller takes its own row of space under the last table row"
        )
    }

    func test_legacyScrollerAddsNothingWhenColumnsFit() {
        let overlay = makeTable(columnWidth: 60, style: .overlay)
        let legacy = makeTable(columnWidth: 60, style: .legacy)

        XCTAssertEqual(
            PeerConnectionsController.fittingHeight(of: legacy.table, in: legacy.scroll),
            PeerConnectionsController.fittingHeight(of: overlay.table, in: overlay.scroll),
            "an autohidden scroller is not shown when the columns fit"
        )
    }
}
