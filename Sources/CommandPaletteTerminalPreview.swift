import Foundation

@MainActor
final class CommandPaletteTerminalPreviewLoader: ObservableObject {
    static let shared = CommandPaletteTerminalPreviewLoader()

    static let maxTailLines = 8
    static let maxFollowedPanes = 12
    static let refreshInterval: Duration = .seconds(1)
    static let settleDelay: Duration = .milliseconds(90)

    @Published private(set) var screens: [UUID: CommandPaletteTerminalScreen] = [:]

    private let readQueue = DispatchQueue(label: "term-mesh.command-palette.preview-read", qos: .userInitiated)

    func tail(for panelId: UUID) -> [String]? {
        screens[panelId].map { screen in
            CommandPaletteSwitcherModel.previewTail(screen.lines.map(\.text).joined(separator: "\n"), maxLines: Self.maxTailLines)
        }
    }

    func follow(panelIds: [UUID]) async {
        let followed = Array(panelIds.prefix(Self.maxFollowedPanes))
        guard !followed.isEmpty else { return }
        if followed.contains(where: { screens[$0] == nil }) {
            try? await Task.sleep(for: Self.settleDelay)
        }
        while !Task.isCancelled {
            await load(panelIds: followed)
            try? await Task.sleep(for: Self.refreshInterval)
        }
    }

    func reset() {
        screens.removeAll()
    }

    /// Show text read elsewhere (a daemon's shell no pane shows) under
    /// `panelId`, which no local surface answers to.
    func show(text: String, for panelId: UUID) {
        let lines = text.components(separatedBy: "\n")
        let screen = CommandPaletteVTScreenParser.parse(
            text.replacingOccurrences(of: "\n", with: "\r\n"),
            columns: max(1, lines.map { line in
                line.reduce(0) { $0 + CommandPaletteVTScreenParser.displayWidth(of: $1) }
            }.max() ?? 1),
            rows: max(1, lines.count)
        )
        if screens[panelId] != screen { screens[panelId] = screen }
    }

    private struct LeasedRead: @unchecked Sendable {
        let panelId: UUID
        let lease: SurfaceReadLease
    }

    private func load(panelIds: [UUID]) async {
        guard let appDelegate = AppDelegate.shared else { return }
        let reads: [LeasedRead] = panelIds.compactMap { panelId in
            guard let located = appDelegate.locateSurface(surfaceId: panelId),
                  let workspace = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
                  let panel = workspace.panels[panelId] as? TerminalPanel,
                  let lease = panel.surface.beginReadLease() else { return nil }
            return LeasedRead(panelId: panelId, lease: lease)
        }
        guard !reads.isEmpty else { return }
        let queue = readQueue
        let results: [(UUID, CommandPaletteTerminalScreen)] = await withCheckedContinuation { continuation in
            queue.async {
                var results: [(UUID, CommandPaletteTerminalScreen)] = []
                for read in reads {
                    defer { read.lease.release() }
                    let size = ghostty_surface_size(read.lease.surface)
                    let columns = Int(size.columns)
                    let rows = Int(size.rows)
                    guard let vt = Self.readStyledViewport(read.lease.surface, rows: rows) else { continue }
                    results.append((read.panelId, CommandPaletteVTScreenParser.parse(vt, columns: columns, rows: rows)))
                }
                continuation.resume(returning: results)
            }
        }
        guard !Task.isCancelled else { return }
        for (panelId, screen) in results where screens[panelId] != screen {
            screens[panelId] = screen
        }
    }

    // Bounded so a screen full of wide styled cells cannot make one preview
    // read allocate without limit; Ghostty drops oldest rows to fit.
    nonisolated static let maxStyledBytes = 256 * 1_024

    nonisolated private static func readStyledViewport(_ surface: ghostty_surface_t, rows: Int) -> String? {
        guard rows > 0 else { return nil }
        var text = ghostty_text_s()
        guard ghostty_surface_read_screen_tail_vt(surface, UInt(rows), UInt(maxStyledBytes), &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let ptr = text.text, text.text_len > 0 else { return "" }
        return String(data: Data(bytes: ptr, count: Int(text.text_len)), encoding: .utf8)
    }
}
