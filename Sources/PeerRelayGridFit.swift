import Foundation

/// Fits a relay pane's local grid to the host PTY grid by shrinking the pane's
/// font, so a full-screen program drawn for another viewer's grid appears whole.
///
/// **The problem.** Several viewers can share one host PTY, and the viewer that
/// typed last sets its size. A smaller viewer then receives output positioned for
/// a larger grid, and vim's screen arrives wrapped and overwritten. Clipping to
/// the PTY grid would keep the layout but hide the right and bottom edges, and
/// it would also clip plain shell output that today wraps and stays readable.
/// Shrinking the font keeps everything visible.
///
/// **The echo this must not create.** The relay helper reports the pane's local
/// grid to the host as this viewer's size request. A shrunken font makes that
/// grid larger, and reporting it would make this viewer ask for the grid it is
/// only displaying. When it types, the PTY would take that size, the other
/// viewer would shrink in turn, and the two would walk each other's fonts down.
/// So the size sent to the host is always the pane's natural grid at the
/// user's own font, and a resize the font change itself causes is not sent.
struct PeerRelayGridFit: Equatable {
    struct Grid: Equatable {
        var cols: UInt32
        var rows: UInt32
    }

    struct Pixels: Equatable {
        var width: UInt32
        var height: UInt32
    }

    /// Below this the text stops being readable; past it the pane clips instead.
    static let minimumFontPoints: Float = 6
    /// Font steps, in points. Ghostty rounds cells to whole pixels, so a finer
    /// step buys nothing.
    static let fontStep: Float = 0.25

    /// The user's own font. The pane returns to it whenever the host grid fits.
    private(set) var baseFont: Float?
    /// The font this fit applied, or nil while the pane shows the user's font.
    private(set) var appliedFont: Float?
    /// The pane's grid at `baseFont`, and the pixel area it was measured on.
    private(set) var naturalGrid: Grid?
    private var naturalPixels: Pixels?
    private(set) var hostGrid: Grid?

    var isAdjusted: Bool { appliedFont != nil }

    /// Record what the pane shows now and return its natural grid, the size to
    /// report to the host.
    ///
    /// The natural grid is measured, not estimated, whenever the pane shows the
    /// user's font. While shrunken it stays as measured for the same pixel area,
    /// so the resize the shrink itself causes reports the same size again and
    /// can be dropped. Only a real pane resize while shrunken falls back to an
    /// estimate scaled from the shrunken grid.
    mutating func observe(grid: Grid, pixels: Pixels, currentFont: Float) -> Grid {
        if let applied = appliedFont, abs(currentFont - applied) < 0.05, let base = baseFont {
            if let naturalGrid, let naturalPixels,
               Self.sameArea(pixels, naturalPixels, measuredAs: naturalGrid) {
                return naturalGrid
            }
            let scale = applied / base
            let estimate = Grid(
                cols: max(1, UInt32((Float(grid.cols) * scale).rounded(.down))),
                rows: max(1, UInt32((Float(grid.rows) * scale).rounded(.down)))
            )
            naturalGrid = estimate
            naturalPixels = pixels
            return estimate
        }
        // Not shrunken, or the user changed the font (zoom) since: what the
        // pane shows is the user's choice and the measured natural grid.
        baseFont = currentFont
        appliedFont = nil
        naturalGrid = grid
        naturalPixels = pixels
        return grid
    }

    /// The pane hands Ghostty a height rounded to whole rows of the current
    /// font, so the same pane reports a slightly different pixel area at each
    /// font size (measured: 1350, 1360 and 1334 px for one pane). A difference
    /// under one cell of the user's font is that rounding, not a resize.
    private static func sameArea(_ a: Pixels, _ b: Pixels, measuredAs grid: Grid) -> Bool {
        let cellWidth = b.width / max(grid.cols, 1)
        let cellHeight = b.height / max(grid.rows, 1)
        let dw = a.width > b.width ? a.width - b.width : b.width - a.width
        let dh = a.height > b.height ? a.height - b.height : b.height - a.height
        return dw < max(cellWidth, 1) && dh < max(cellHeight, 1)
    }

    mutating func setHostGrid(_ grid: Grid?) {
        hostGrid = grid
    }

    /// The font the pane should show, or nil when it already shows it.
    func desiredFont() -> Float? {
        guard let base = baseFont, let natural = naturalGrid else { return nil }
        let current = appliedFont ?? base
        guard let host = hostGrid, host.cols > 0, host.rows > 0,
              host.cols > natural.cols || host.rows > natural.rows
        else {
            return abs(current - base) < 0.05 ? nil : base
        }
        let ratio = min(
            Float(natural.cols) / Float(host.cols),
            Float(natural.rows) / Float(host.rows)
        )
        let stepped = (base * ratio / Self.fontStep).rounded(.down) * Self.fontStep
        let target = max(Self.minimumFontPoints, min(base, stepped))
        return abs(current - target) < 0.05 ? nil : target
    }

    /// Ghostty measures cells from font metrics and rounds them, so the grid
    /// at a computed font can still fall a column short. Called with the grid
    /// the pane actually got; returns a smaller font to try, or nil when the
    /// host grid fits or the floor was reached.
    func nextFontIfShort(of actual: Grid) -> Float? {
        guard let applied = appliedFont, let host = hostGrid,
              actual.cols < host.cols || actual.rows < host.rows
        else { return nil }
        let next = applied - Self.fontStep
        return next >= Self.minimumFontPoints ? next : nil
    }

    mutating func noteApplied(font: Float) {
        if let base = baseFont, abs(font - base) < 0.05 {
            appliedFont = nil
        } else {
            appliedFont = font
        }
    }
}

/// Pairs a relay session with the local pane that runs its helper. Every spawn
/// site gives the pane the same `TERMMESH_PEER_RELAY_SOCKET`, so the socket path
/// identifies the pane without threading a reference through each site. The
/// host grid can arrive before the pane's Ghostty surface exists; it is kept
/// here and applied when the pane registers.
@MainActor
enum PeerRelayGridFitRegistry {
    private final class WeakSurface {
        weak var surface: TerminalSurface?
        init(_ surface: TerminalSurface) { self.surface = surface }
    }

    private static var surfaces: [String: WeakSurface] = [:]
    private static var hostGrids: [String: PeerRelayGridFit.Grid] = [:]

    static func register(_ surface: TerminalSurface, relaySocket: String) {
        surfaces[relaySocket] = WeakSurface(surface)
        if let grid = hostGrids[relaySocket] {
            surface.relayHostGridChanged(grid)
        }
    }

    static func hostGridChanged(relaySocket: String, cols: UInt32, rows: UInt32) {
        let grid = PeerRelayGridFit.Grid(cols: cols, rows: rows)
        hostGrids[relaySocket] = grid
        guard let surface = surfaces[relaySocket]?.surface else { return }
        surface.relayHostGridChanged(grid)
    }

    /// The size to report to the host for a grid the helper observed.
    static func naturalGrid(relaySocket: String, cols: UInt32, rows: UInt32) -> PeerRelayGridFit.Grid {
        let reported = PeerRelayGridFit.Grid(cols: cols, rows: rows)
        guard let surface = surfaces[relaySocket]?.surface else { return reported }
        return surface.relayNaturalGrid(reported: reported)
    }

    static func sessionEnded(relaySocket: String) {
        hostGrids.removeValue(forKey: relaySocket)
        surfaces.removeValue(forKey: relaySocket)
    }
}
