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

        XCTAssertEqual(checks.map(\.slot), [.palette(8), .palette(1), .palette(3), .palette(6), .cursor, .palette(2), .foreground])
        let expected = [2.62, 3.21, 4.31, 4.56, 4.79, 7.59, 8.99]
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

    func testEverySampleChecksEveryColourItDraws() {
        for sample in TerminalThemeSample.allCases {
            var drawn = Set<ThemeColorSlot>()
            for span in sample.lines.joined() {
                switch span.ink {
                case .text(let slot): drawn.insert(slot)
                // Background-coloured text on a palette colour has that colour's contrast with the background.
                case .inverse(let index): drawn.insert(.palette(index))
                case .cursor: drawn.insert(.cursor)
                }
            }
            XCTAssertEqual(drawn, Set(sample.usedSlots), "\(sample)")
        }
    }

    func testTheContrastCheckCoversTheCursor() throws {
        let colors = try XCTUnwrap(TerminalThemeColors(contents: """
            background = #000000
            foreground = #ffffff
            cursor-color = #111111
            \((0..<16).map { "palette = \($0)=#ffffff" }.joined(separator: "\n"))
            """))
        let cursor = try XCTUnwrap(colors.contrastChecks(for: .shell).first { $0.slot == .cursor })
        XCTAssertLessThan(cursor.ratio, ThemeContrastGrade.poorLimit)
        XCTAssertEqual(colors.hardToReadCount(for: .shell), 1, "a cursor lost in the background counts as hard to read")
    }

    func testTheSelectionStaysInsideTheVisibleRows() {
        XCTAssertEqual(TerminalThemePickerRows.visibleSelection("Nord", in: ["Dracula", "Dracula+"]), "Dracula", "a search that hides the selection moves it to the first result")
        XCTAssertEqual(TerminalThemePickerRows.visibleSelection("Dracula+", in: ["Dracula", "Dracula+"]), "Dracula+")
        XCTAssertEqual(TerminalThemePickerRows.visibleSelection(nil, in: ["Dracula"]), "Dracula")
        XCTAssertNil(TerminalThemePickerRows.visibleSelection("Nord", in: []))
    }

    func testOnlyAssignableNamesCanBeApplied() {
        XCTAssertTrue(TerminalThemePickerRows.canApply("Nord"))
        XCTAssertTrue(TerminalThemePickerRows.canApply(""), "clearing a slot is always allowed")
        XCTAssertFalse(TerminalThemePickerRows.canApply("Analog Heartbeat: Phosphor"))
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

    func testPickerRowsSortByNameReadabilityBrightnessAndRecentUse() {
        let entries = TerminalThemeCatalog.loadEntries(in: bundledThemes)
        let colors = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.colors) })
        func rows(_ sort: TerminalThemePickerRows.Sort, query: String = "", recent: [String] = []) -> [String] {
            TerminalThemePickerRows.rows(
                entries: entries, query: query, brightness: .all, hideHardToRead: false, sample: .diff,
                defaultIsLight: false, sort: sort, recent: recent
            )
        }

        XCTAssertEqual(rows(.name), [""] + entries.map(\.name))
        for sort in TerminalThemePickerRows.Sort.allCases {
            XCTAssertEqual(rows(sort).first, "", "the default row stays on top for \(sort)")
            XCTAssertEqual(Set(rows(sort)), Set(rows(.name)), "\(sort) only reorders")
        }

        let weakest = rows(.readability).dropFirst().map { colors[$0]!.contrastChecks(for: .diff).first!.ratio }
        XCTAssertEqual(weakest, weakest.sorted(by: >), "the theme whose weakest colour reads best comes first")

        let brightness = rows(.brightness).dropFirst().map { colors[$0]!.background.perceivedBrightness }
        XCTAssertEqual(brightness, brightness.sorted(), "darkest background first")

        let recent = rows(.recent, recent: ["Nord", "Dracula", "No Such Theme"])
        XCTAssertEqual(Array(recent.prefix(3)), ["", "Nord", "Dracula"])
        XCTAssertEqual(Array(recent.dropFirst(3)), entries.map(\.name).filter { $0 != "Nord" && $0 != "Dracula" })
        XCTAssertEqual(rows(.recent, query: "dra", recent: ["Nord", "Dracula"]).first, "Dracula", "sorting keeps the search filter")
    }

    func testRecordingARecentThemeMovesItToTheFrontAndCapsTheList() {
        XCTAssertEqual(TerminalThemePickerRows.recordingRecent("Nord", in: ["Dracula", "Nord"]), ["Nord", "Dracula"])
        XCTAssertEqual(TerminalThemePickerRows.recordingRecent("", in: ["Dracula"]), ["Dracula"], "clearing a slot is not a theme")
        let full = (0..<TerminalThemePickerRows.recentLimit).map { "Theme \($0)" }
        let next = TerminalThemePickerRows.recordingRecent("Nord", in: full)
        XCTAssertEqual(next.count, TerminalThemePickerRows.recentLimit)
        XCTAssertEqual(next.first, "Nord")
        XCTAssertFalse(next.contains(full.last!))
    }

    func testFamilyKeyDropsVariantWordsOnly() {
        XCTAssertEqual(TerminalThemeFamily.familyKey("Catppuccin Latte"), "catppuccin")
        XCTAssertEqual(TerminalThemeFamily.familyKey("Catppuccin Mocha"), "catppuccin")
        XCTAssertEqual(TerminalThemeFamily.familyKey("GitHub Dark High Contrast"), "github")
        XCTAssertEqual(TerminalThemeFamily.familyKey("datum (light)"), "datum")
        XCTAssertEqual(TerminalThemeFamily.familyKey("Sequoia Moonlight Dark"), "sequoia moonlight")
    }

    func testDisplayNameKeepsWordsBothVariantsShare() {
        XCTAssertEqual(TerminalThemeFamily.displayName(light: "Catppuccin Latte", dark: "Catppuccin Mocha"), "Catppuccin")
        XCTAssertEqual(TerminalThemeFamily.displayName(light: "One Dark Classic - Light", dark: "One Dark Classic - Dark"), "One Dark Classic")
        XCTAssertEqual(TerminalThemeFamily.displayName(light: "Penumbra Light (Semantic 6)", dark: "Penumbra Dark (Semantic 6)"), "Penumbra (Semantic 6)")
        XCTAssertEqual(TerminalThemeFamily.displayName(light: "Light Owl", dark: "owl"), "Owl")
        XCTAssertEqual(TerminalThemeFamily.displayName(light: "Dayfox", dark: "Nightfox"), "Dayfox")
        XCTAssertEqual(TerminalThemeFamily.displayName(light: "Everforest Light Med", dark: "Everforest Dark Med"), "Everforest")
    }

    func testFamiliesNeedALightAndADarkMember() throws {
        let latte = try XCTUnwrap(TerminalThemeColors(contents: Self.palette(background: "#eff1f5")))
        let mocha = try XCTUnwrap(TerminalThemeColors(contents: Self.palette(background: "#1e1e2e")))
        let families = TerminalThemeFamily.families(from: [
            .init(name: "Catppuccin Latte", colors: latte),
            .init(name: "Catppuccin Mocha", colors: mocha),
            .init(name: "Catppuccin Mocha High Contrast", colors: mocha),
            .init(name: "Dracula", colors: mocha),
            .init(name: "Nord Dark", colors: mocha),
            .init(name: "Nord", colors: mocha),
        ])

        XCTAssertEqual(families.map(\.name), ["Catppuccin"])
        XCTAssertEqual(families.first?.light, "Catppuccin Latte")
        XCTAssertEqual(families.first?.dark, "Catppuccin Mocha")
        XCTAssertEqual(families.first?.darks.sorted(), ["Catppuccin Mocha", "Catppuccin Mocha High Contrast"])
    }

    func testBundledFamiliesAreSortedByNameAndSplitByBrightness() throws {
        let entries = TerminalThemeCatalog.loadEntries(in: bundledThemes)
        let isLight = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.colors.isLight) })
        let families = TerminalThemeFamily.families(from: entries)

        XCTAssertGreaterThan(families.count, 50)
        XCTAssertEqual(families.map(\.name), families.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        XCTAssertNotEqual(families.first?.name, "Merino")
        for family in families {
            XCTAssertTrue(family.lights.allSatisfy { isLight[$0] == true }, family.name)
            XCTAssertTrue(family.darks.allSatisfy { isLight[$0] == false }, family.name)
        }
        let github = try XCTUnwrap(families.first { $0.name == "GitHub" })
        XCTAssertEqual(github.dark, "GitHub Dark")
    }

    private static func palette(background: String) -> String {
        (["background = \(background)", "foreground = #888888"] + (0..<16).map { "palette = \($0)=#808080" })
            .joined(separator: "\n")
    }
}

/// Draws the picker sheet into an off-screen window so it can be looked at without
/// showing a window. Runs only when `THEME_PICKER_SNAPSHOT_DIR` names an output folder
/// (pass it as `TEST_RUNNER_THEME_PICKER_SNAPSHOT_DIR` to xcodebuild).
@MainActor
final class TerminalThemePickerSnapshotTests: XCTestCase {
    func testRenderThemeSettingsPage() throws {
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

        // The real Settings window at its default and minimum content sizes, so the page is
        // checked inside the sidebar, top bar and padding it actually gets.
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            for height in [600, 560] {
                SettingsNavigationRequests.shared.pendingSection = .terminalThemes
                try render(SettingsView(), size: NSSize(width: 820, height: height), appearance: appearance, to: dir, name: "settings-themes-\(name)-\(height)")
            }
        }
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

