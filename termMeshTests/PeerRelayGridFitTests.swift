import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class PeerRelayGridFitTests: XCTestCase {
    private typealias Grid = PeerRelayGridFit.Grid
    private let pixels = PeerRelayGridFit.Pixels(width: 1600, height: 1000)

    private func fit(natural: Grid, font: Float = 14) -> PeerRelayGridFit {
        var fit = PeerRelayGridFit()
        _ = fit.observe(grid: natural, pixels: pixels, currentFont: font)
        return fit
    }

    func testAHostGridThatFitsLeavesTheFontAlone() {
        var fit = fit(natural: Grid(cols: 100, rows: 34))
        fit.setHostGrid(Grid(cols: 80, rows: 24))
        XCTAssertNil(fit.desiredFont())
        XCTAssertNil(PeerRelayGridFit().desiredFont(), "nothing observed yet")
    }

    func testALargerHostGridShrinksTheFontByTheTighterAxis() {
        var fit = fit(natural: Grid(cols: 100, rows: 34))
        fit.setHostGrid(Grid(cols: 160, rows: 50))
        // cols 100/160 = 0.625 is tighter than rows 34/50 = 0.68.
        XCTAssertEqual(fit.desiredFont(), 8.75)
    }

    func testTheFontNeverGoesBelowTheFloor() {
        var fit = fit(natural: Grid(cols: 40, rows: 10))
        fit.setHostGrid(Grid(cols: 400, rows: 100))
        XCTAssertEqual(fit.desiredFont(), PeerRelayGridFit.minimumFontPoints)
    }

    /// The echo guard. The shrunken font gives the helper a larger grid; the
    /// size reported to the host must stay the pane's own grid, or this viewer
    /// would ask for the grid it is only displaying.
    func testTheGridTheShrinkCausesIsReportedAsTheNaturalGrid() {
        var fit = fit(natural: Grid(cols: 100, rows: 34))
        fit.setHostGrid(Grid(cols: 160, rows: 50))
        fit.noteApplied(font: 8.75)
        XCTAssertTrue(fit.isAdjusted)

        let reported = fit.observe(grid: Grid(cols: 162, rows: 54), pixels: pixels, currentFont: 8.75)
        XCTAssertEqual(reported, Grid(cols: 100, rows: 34))
        XCTAssertNil(fit.desiredFont(), "the applied font is already the target")
    }

    /// The pane rounds its height to whole rows of the current font, so the
    /// shrink alone moves the pixel area by less than a cell. Reading that as
    /// a resize sent an estimate to the host and took the PTY back.
    func testRowRoundingOfThePixelAreaIsNotAResize() {
        var fit = PeerRelayGridFit()
        _ = fit.observe(
            grid: Grid(cols: 121, rows: 45),
            pixels: .init(width: 1972, height: 1350),
            currentFont: 13
        )
        fit.setHostGrid(Grid(cols: 181, rows: 60))
        fit.noteApplied(font: 8.5)

        let reported = fit.observe(
            grid: Grid(cols: 194, rows: 68),
            pixels: .init(width: 1972, height: 1360),
            currentFont: 8.5
        )
        XCTAssertEqual(reported, Grid(cols: 121, rows: 45))
    }

    func testTheFontReturnsWhenTheHostGridFitsAgain() {
        var fit = fit(natural: Grid(cols: 100, rows: 34))
        fit.setHostGrid(Grid(cols: 160, rows: 50))
        fit.noteApplied(font: 8.75)

        fit.setHostGrid(Grid(cols: 100, rows: 34))
        XCTAssertEqual(fit.desiredFont(), 14)
        fit.noteApplied(font: 14)
        XCTAssertFalse(fit.isAdjusted)
    }

    func testAZoomWhileShrunkenBecomesTheNewBase() {
        var fit = fit(natural: Grid(cols: 100, rows: 34))
        fit.setHostGrid(Grid(cols: 160, rows: 50))
        fit.noteApplied(font: 8.75)

        let reported = fit.observe(grid: Grid(cols: 120, rows: 40), pixels: pixels, currentFont: 12)
        XCTAssertEqual(reported, Grid(cols: 120, rows: 40))
        XCTAssertEqual(fit.baseFont, 12)
        XCTAssertFalse(fit.isAdjusted)
    }

    func testAPaneResizeWhileShrunkenEstimatesTheNaturalGrid() {
        var fit = fit(natural: Grid(cols: 100, rows: 34))
        fit.setHostGrid(Grid(cols: 160, rows: 50))
        fit.noteApplied(font: 7)

        let wider = PeerRelayGridFit.Pixels(width: 2000, height: 1000)
        let reported = fit.observe(grid: Grid(cols: 250, rows: 68), pixels: wider, currentFont: 7)
        XCTAssertEqual(reported, Grid(cols: 125, rows: 34))
    }

    func testAShortGridStepsTheFontDownUntilTheFloor() {
        var fit = fit(natural: Grid(cols: 100, rows: 34))
        fit.setHostGrid(Grid(cols: 160, rows: 50))
        fit.noteApplied(font: 8.75)
        XCTAssertEqual(fit.nextFontIfShort(of: Grid(cols: 159, rows: 52)), 8.5)
        XCTAssertNil(fit.nextFontIfShort(of: Grid(cols: 160, rows: 50)))

        fit.noteApplied(font: PeerRelayGridFit.minimumFontPoints)
        XCTAssertNil(fit.nextFontIfShort(of: Grid(cols: 150, rows: 50)), "floor reached: clip")
    }
}
