import SwiftUI
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// Theme colours, the contrast check and the catalog the theme picker reads.
final class TerminalThemeCatalogTests: XCTestCase {
    private var bundledThemes: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/ghostty/themes")
    }

    func testEveryBundledThemeParsesExceptNamesGhosttyReadsAsPairs() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: bundledThemes.path)
            .filter { !$0.hasPrefix(".") }
        let unassignable = names.filter { !TerminalThemeCatalog.isAssignable($0) }
        let entries = TerminalThemeCatalog.loadEntries(in: bundledThemes)

        XCTAssertGreaterThan(names.count, 1000)
        XCTAssertEqual(entries.count, names.count - unassignable.count)
        XCTAssertEqual(entries.map(\.name), entries.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        XCTAssertTrue(entries.allSatisfy { $0.colors.palette.count == 16 })
    }

    func testThemesWithPairSeparatorsAreNotAssignable() {
        XCTAssertFalse(TerminalThemeCatalog.isAssignable("Analog Heartbeat: Phosphor"))
        XCTAssertFalse(TerminalThemeCatalog.isAssignable("a,b"))
        XCTAssertFalse(TerminalThemeCatalog.isAssignable("a=b"))
        XCTAssertTrue(TerminalThemeCatalog.isAssignable("Catppuccin Mocha"))
    }

    func testLightClassificationUsesTheBackgroundBrightness() throws {
        let entries = TerminalThemeCatalog.loadEntries(in: bundledThemes)
        let latte = try XCTUnwrap(entries.first { $0.name == "Catppuccin Latte" })
        let mocha = try XCTUnwrap(entries.first { $0.name == "Catppuccin Mocha" })

        XCTAssertTrue(latte.colors.isLight)
        XCTAssertFalse(mocha.colors.isLight)
        XCTAssertEqual(ThemeRGB(r: 128, g: 128, b: 128).perceivedBrightness, 128.0 / 255, accuracy: 0.0001)
        XCTAssertTrue(entries.allSatisfy { $0.colors.isLight == ($0.colors.background.perceivedBrightness > 0.5) })
    }

    func testParsesPaletteBackgroundAndForeground() throws {
        let contents = """
        palette = 0=#21222c
        palette = 1=#ff5555
        palette = 2=#50fa7b
        palette = 3=#f1fa8c
        palette = 4=#bd93f9
        palette = 5=#ff79c6
        palette = 6=#8be9fd
        palette = 7=#f8f8f2
        palette = 8=#6272a4
        palette = 9=#ff6e6e
        palette = 10=#69ff94
        palette = 11=#ffffa5
        palette = 12=#d6acff
        palette = 13=#ff92df
        palette = 14=#a4ffff
        palette = 15=#ffffff
        background = #282a36
        foreground = #f8f8f2
        cursor-color = #f8f8f2
        """
        let colors = try XCTUnwrap(TerminalThemeColors(contents: contents))

        XCTAssertEqual(colors.background.hex, "#282a36")
        XCTAssertEqual(colors.foreground.hex, "#f8f8f2")
        XCTAssertEqual(colors.palette[8].hex, "#6272a4")
        XCTAssertFalse(colors.isLight)
    }

    func testRejectsAThemeWithoutAFullPalette() {
        XCTAssertNil(TerminalThemeColors(contents: "palette = 0=#000000\nbackground = #ffffff\n"))
    }

    func testTheDefaultPalettesParse() {
        XCTAssertNotNil(TerminalThemeColors(contents: TerminalThemeOverride.darkConfig))
        XCTAssertNotNil(TerminalThemeColors(contents: TerminalThemeOverride.lightConfig))
        XCTAssertFalse(TerminalThemeColors(contents: TerminalThemeOverride.darkConfig)?.isLight ?? true)
        XCTAssertTrue(TerminalThemeColors(contents: TerminalThemeOverride.lightConfig)?.isLight ?? false)
    }

    func testContrastRatioEndpoints() {
        let black = ThemeRGB(r: 0, g: 0, b: 0)
        let white = ThemeRGB(r: 255, g: 255, b: 255)

        XCTAssertEqual(ThemeRGB.contrastRatio(black, white), 21, accuracy: 0.001)
        XCTAssertEqual(ThemeRGB.contrastRatio(white, white), 1, accuracy: 0.001)
        XCTAssertEqual(ThemeRGB.contrastRatio(white, black), ThemeRGB.contrastRatio(black, white))
    }

    func testDiffSampleChecksMatchTheDesignValues() throws {
        let url = bundledThemes.appendingPathComponent("Solarized Dark Higher Contrast")
        let colors = try XCTUnwrap(TerminalThemeColors(contents: String(contentsOf: url, encoding: .utf8)))
        let checks = colors.contrastChecks(for: .diff)

        XCTAssertEqual(checks.map(\.slot), [.palette(8), .palette(1), .palette(3), .palette(6), .palette(2), .foreground])
        let expected = [2.62, 3.21, 4.31, 4.56, 7.59, 8.99]
        for (check, ratio) in zip(checks, expected) {
            XCTAssertEqual(check.ratio, ratio, accuracy: 0.01)
        }
        XCTAssertEqual(colors.hardToReadCount(for: .diff), 1)
    }

    func testGradeBoundaries() {
        XCTAssertEqual(ThemeContrastGrade(ratio: 2.99), .poor)
        XCTAssertEqual(ThemeContrastGrade(ratio: 3.0), .fair)
        XCTAssertEqual(ThemeContrastGrade(ratio: 4.49), .fair)
        XCTAssertEqual(ThemeContrastGrade(ratio: 4.5), .good)
    }

    func testEverySampleUsesOnlyTheSlotsItChecks() {
        for sample in TerminalThemeSample.allCases {
            var drawn = Set<ThemeColorSlot>()
            for span in sample.lines.joined() {
                if case .text(let slot) = span.ink {
                    drawn.insert(slot)
                }
            }
            XCTAssertEqual(drawn, Set(sample.usedSlots), "\(sample)")
        }
    }

    func testAnEmptySlotUsesTheOtherSlotsTheme() {
        XCTAssertEqual(TerminalThemePickerRows.effectiveTheme("", companion: "Nord"), "Nord")
        XCTAssertEqual(TerminalThemePickerRows.effectiveTheme("Dracula", companion: "Nord"), "Dracula")
        XCTAssertEqual(TerminalThemePickerRows.effectiveTheme("", companion: ""), "")
    }

    func testAnAssignedThemeMissingFromTheCatalogKeepsARow() {
        let entries = TerminalThemeCatalog.loadEntries(in: bundledThemes)
        let rows = TerminalThemePickerRows.rows(
            entries: entries, query: "", brightness: .all, hideHardToRead: false, sample: .shell,
            defaultIsLight: false, pinned: ["Analog Heartbeat: Phosphor", "Nord", ""]
        )

        XCTAssertEqual(Array(rows.prefix(2)), ["", "Analog Heartbeat: Phosphor"])
        XCTAssertEqual(rows.filter { $0 == "Nord" }.count, 1)
        XCTAssertFalse(TerminalThemePickerRows.rows(
            entries: entries, query: "nord", brightness: .all, hideHardToRead: false, sample: .shell,
            defaultIsLight: false, pinned: ["Analog Heartbeat: Phosphor"]
        ).contains("Analog Heartbeat: Phosphor"))
    }

    func testPickerRowsFilterByBrightnessQueryAndReadability() {
        let entries = TerminalThemeCatalog.loadEntries(in: bundledThemes)
        func rows(_ query: String = "", _ brightness: TerminalThemePickerRows.Brightness = .all, hide: Bool = false, defaultIsLight: Bool = false) -> [String] {
            TerminalThemePickerRows.rows(entries: entries, query: query, brightness: brightness, hideHardToRead: hide, sample: .diff, defaultIsLight: defaultIsLight)
        }

        XCTAssertEqual(rows().first, "")
        XCTAssertEqual(rows().count, entries.count + 1)
        XCTAssertFalse(rows("nord").contains(""))
        XCTAssertTrue(rows("nord").allSatisfy { $0.localizedCaseInsensitiveContains("nord") })
        XCTAssertFalse(rows("", .light).contains(""), "the dark default palette is not a light row")
        XCTAssertEqual(rows("", .light, defaultIsLight: true).first, "")

        let light = Set(rows("", .light).filter { !$0.isEmpty })
        let dark = Set(rows("", .dark).filter { !$0.isEmpty })
        XCTAssertTrue(light.isDisjoint(with: dark))
        XCTAssertEqual(light.count + dark.count, entries.count)

        let readable = rows(hide: true).filter { !$0.isEmpty }
        XCTAssertFalse(readable.contains("Solarized Dark Higher Contrast"))
        XCTAssertTrue(readable.allSatisfy { name in entries.first { $0.name == name }!.colors.hardToReadCount(for: .diff) == 0 })
    }
}

/// Draws the picker sheet into an off-screen window so it can be looked at without
/// showing a window. Runs only when `THEME_PICKER_SNAPSHOT_DIR` names an output folder
/// (pass it as `TEST_RUNNER_THEME_PICKER_SNAPSHOT_DIR` to xcodebuild).
@MainActor
final class TerminalThemePickerSnapshotTests: XCTestCase {
    func testRenderPickerSheet() throws {
        guard let dir = ProcessInfo.processInfo.environment["THEME_PICKER_SNAPSHOT_DIR"] else {
            throw XCTSkip("THEME_PICKER_SNAPSHOT_DIR is not set")
        }
        let catalog = TerminalThemeCatalog.shared
        catalog.loadIfNeeded()
        let deadline = Date().addingTimeInterval(10)
        while !catalog.isLoaded && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(catalog.isLoaded)

        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            let sheet = TerminalThemePickerSheet(initialSlot: name == "light" ? .light : .dark)
            try render(sheet, size: TerminalThemePickerSheet.size, appearance: appearance, to: dir, name: "theme-picker-\(name)")
        }
        try render(
            TerminalThemeChooseButton(theme: "Builtin Solarized Dark Higher Contrast") {}.padding(4),
            size: NSSize(width: 204, height: 32), appearance: .darkAqua, to: dir, name: "choose-button"
        )
        let mocha = try XCTUnwrap(catalog.entry(named: "Catppuccin Mocha")?.colors)
        let latte = try XCTUnwrap(catalog.entry(named: "Catppuccin Latte")?.colors)
        try render(ThemeWorkspacePreview(colors: mocha, sample: .shell), size: NSSize(width: 600, height: 262), appearance: .darkAqua, to: dir, name: "workspace-mocha")
        try render(ThemeWorkspacePreview(colors: latte, sample: .diff), size: NSSize(width: 600, height: 262), appearance: .darkAqua, to: dir, name: "workspace-latte")
        try render(ThemeContrastTable(colors: mocha, sample: .htop).padding(12), size: NSSize(width: 600, height: 140), appearance: .darkAqua, to: dir, name: "checks-mocha-htop")
    }

    private func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name, to dir: String, name: String) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }
}

