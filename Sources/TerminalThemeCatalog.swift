import AppKit
import SwiftUI

/// An 8-bit sRGB colour read from a Ghostty theme file.
struct ThemeRGB: Hashable {
    let r: UInt8
    let g: UInt8
    let b: UInt8

    init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    init?(hex: String) {
        guard let color = NSColor(hex: hex) else { return nil }
        self.init(color)
    }

    init?(_ color: NSColor) {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        func byte(_ component: CGFloat) -> UInt8 {
            UInt8(max(0, min(255, (component * 255).rounded())))
        }
        self.init(r: byte(srgb.redComponent), g: byte(srgb.greenComponent), b: byte(srgb.blueComponent))
    }

    var hex: String { String(format: "#%02x%02x%02x", r, g, b) }

    var color: Color {
        Color(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
    }

    /// Perceived brightness from 0 to 1; a background above 0.5 makes a light theme.
    var perceivedBrightness: Double {
        (0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)) / 255
    }

    /// WCAG 2 relative luminance.
    var relativeLuminance: Double {
        func linear(_ value: UInt8) -> Double {
            let c = Double(value) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// WCAG 2 contrast ratio, from 1 to 21.
    static func contrastRatio(_ a: ThemeRGB, _ b: ThemeRGB) -> Double {
        let x = a.relativeLuminance
        let y = b.relativeLuminance
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}

/// A text colour a terminal sample can use: the default foreground or one of the 16 palette slots.
enum ThemeColorSlot: Hashable {
    case foreground
    case palette(Int)
    case cursor
}

/// The colours of one Ghostty theme.
struct TerminalThemeColors: Equatable {
    let background: ThemeRGB
    let foreground: ThemeRGB
    let cursor: ThemeRGB
    let palette: [ThemeRGB]

    /// Parses the theme with `GhosttyConfig.parse`. Fails when any of the 16 palette slots is missing.
    init?(contents: String) {
        var config = GhosttyConfig()
        config.parse(contents)
        var palette: [ThemeRGB] = []
        for index in 0..<16 {
            guard let color = config.palette[index].flatMap(ThemeRGB.init) else { return nil }
            palette.append(color)
        }
        guard let background = ThemeRGB(config.backgroundColor),
              let foreground = ThemeRGB(config.foregroundColor),
              let cursor = ThemeRGB(config.cursorColor) else { return nil }
        self.background = background
        self.foreground = foreground
        self.cursor = cursor
        self.palette = palette
    }

    var isLight: Bool { background.perceivedBrightness > 0.5 }

    func color(for slot: ThemeColorSlot) -> ThemeRGB {
        switch slot {
        case .foreground: return foreground
        case .palette(let index): return palette[index]
        case .cursor: return cursor
        }
    }

    /// The colours a sample uses, least readable first.
    func contrastChecks(for sample: TerminalThemeSample) -> [ThemeContrastCheck] {
        sample.usedSlots
            .map { slot in
                let color = color(for: slot)
                return ThemeContrastCheck(slot: slot, color: color, ratio: ThemeRGB.contrastRatio(color, background))
            }
            .sorted { $0.ratio < $1.ratio }
    }

    /// The number of colours in a sample that fall below `ThemeContrastGrade.poorLimit`.
    func hardToReadCount(for sample: TerminalThemeSample) -> Int {
        contrastChecks(for: sample).filter { ThemeContrastGrade(ratio: $0.ratio) == .poor }.count
    }
}

struct ThemeContrastCheck: Equatable {
    let slot: ThemeColorSlot
    let color: ThemeRGB
    let ratio: Double
}

enum ThemeContrastGrade: Equatable {
    case poor
    case fair
    case good

    /// Below 3:1 even large text is hard to read; 4.5:1 is the WCAG AA limit for body text.
    static let poorLimit = 3.0
    static let goodLimit = 4.5

    init(ratio: Double) {
        if ratio < Self.poorLimit {
            self = .poor
        } else if ratio < Self.goodLimit {
            self = .fair
        } else {
            self = .good
        }
    }
}

/// One run of text in a preview line.
struct ThemeSampleSpan: Equatable {
    enum Ink: Equatable {
        case text(ThemeColorSlot)
        /// Text in the theme background on a block of the given palette slot (a status bar).
        case inverse(Int)
        case cursor
    }

    let ink: Ink
    let text: String
    let bold: Bool

    init(_ ink: Ink, _ text: String, bold: Bool = false) {
        self.ink = ink
        self.text = text
        self.bold = bold
    }
}

/// The terminal output the theme preview shows, one tab per kind of output.
enum TerminalThemeSample: String, CaseIterable, Identifiable {
    case shell
    case diff
    case code
    case claude
    case htop

    var id: String { rawValue }

    /// The colours the sample relies on; the contrast check covers exactly these.
    var usedSlots: [ThemeColorSlot] {
        switch self {
        case .shell: return [.palette(1), .palette(2), .palette(3), .palette(4), .palette(5), .palette(6), .palette(8), .foreground, .cursor]
        case .diff: return [.palette(1), .palette(2), .palette(3), .palette(6), .palette(8), .foreground, .cursor]
        case .code: return [.palette(2), .palette(3), .palette(4), .palette(5), .palette(6), .palette(8), .foreground]
        case .claude: return [.palette(1), .palette(2), .palette(3), .palette(4), .palette(5), .palette(8), .foreground, .cursor]
        case .htop: return [.palette(1), .palette(2), .palette(3), .palette(4), .palette(6), .palette(8), .foreground]
        }
    }

    var lines: [[ThemeSampleSpan]] {
        typealias S = ThemeSampleSpan
        let fg = S.Ink.text(.foreground)
        func p(_ index: Int) -> S.Ink { .text(.palette(index)) }
        switch self {
        case .shell:
            return [
                [S(p(4), "~/work/term-mesh"), S(fg, " on "), S(p(5), " develop", bold: true), S(p(2), " ✓")],
                [S(p(6), "❯ ", bold: true), S(fg, "git status -sb")],
                [S(p(2), "## develop"), S(fg, "...origin/develop")],
                [S(p(3), " M "), S(fg, "Sources/SettingsView.swift")],
                [S(p(1), "?? "), S(fg, ".build/")],
                [S(p(6), "❯ ", bold: true), S(fg, "cargo test -p term-meshd")],
                [S(p(8), "   Compiling term-meshd v0.316.0")],
                [S(fg, "test result: "), S(p(2), "ok", bold: true), S(fg, ". 3560 passed; 0 failed")],
                [S(p(3), "warning", bold: true), S(fg, ": unused import `std::io`")],
                [S(p(1), "error", bold: true), S(fg, ": theme \"Nord\" not found")],
                [S(p(6), "❯ ", bold: true), S(.cursor, " ")],
            ]
        case .diff:
            return [
                [S(p(1), "diff --git a/Sources/TerminalSettings.swift", bold: true)],
                [S(p(6), "@@ -434,7 +434,9 @@"), S(p(8), " findThemesDirectory()")],
                [S(fg, "     if let url = bundle.resourceURL {")],
                [S(p(1), "-        return nil")],
                [S(p(2), "+        let themes = url.appendingPathComponent(\"themes\")")],
                [S(p(2), "+        candidates.append(themes)")],
                [S(fg, "     }")],
                [S(p(8), "  # 2 files changed, 9 insertions(+)")],
                [S(p(3), "warning:", bold: true), S(fg, " LF will be replaced by CRLF")],
                [S(p(6), "❯ ", bold: true), S(.cursor, " ")],
            ]
        case .code:
            return [
                [S(p(8), "// Settings > Terminal > Theme")],
                [S(p(5), "struct", bold: true), S(fg, " "), S(p(3), "ThemeRow"), S(fg, ": "), S(p(3), "View"), S(fg, " {")],
                [S(fg, "    "), S(p(5), "let", bold: true), S(fg, " name: "), S(p(3), "String")],
                [S(fg, "    "), S(p(5), "let", bold: true), S(fg, " limit = "), S(p(6), "1_243")],
                [S(fg, "    "), S(p(5), "var", bold: true), S(fg, " body: "), S(p(5), "some", bold: true), S(fg, " "), S(p(3), "View"), S(fg, " {")],
                [S(fg, "        "), S(p(4), "Text"), S(fg, "("), S(p(2), "name"), S(fg, ")")],
                [S(fg, "            ."), S(p(4), "foregroundStyle"), S(fg, "(.secondary)")],
                [S(fg, "    }")],
                [S(fg, "}")],
            ]
        case .claude:
            return [
                [S(p(5), "● ", bold: true), S(fg, "Claude", bold: true), S(p(8), "  term-mesh")],
                [],
                [S(fg, "I will bundle the theme folder with the app.")],
                [S(p(8), "  ⎿ "), S(p(4), "Edit", bold: true), S(fg, " project.pbxproj")],
                [S(p(8), "  ⎿ "), S(p(2), "+3", bold: true), S(p(1), " -1", bold: true)],
                [],
                [S(p(3), "⚠ ", bold: true), S(fg, "zig-out may be missing in release builds")],
                [S(p(8), "  Esc to interrupt")],
                [],
                [S(p(8), "> "), S(.cursor, " ")],
            ]
        case .htop:
            return [
                [S(p(6), "  0"), S(fg, "["), S(p(2), "||||||||"), S(p(1), "||"), S(fg, "        31.2%]"), S(p(6), "  Tasks: "), S(fg, "412", bold: true)],
                [S(p(6), "  1"), S(fg, "["), S(p(2), "||||"), S(p(4), "|"), S(fg, "            12.0%]"), S(p(6), "  Load: "), S(fg, "2.14 1.88", bold: true)],
                [S(p(6), "Mem"), S(fg, "["), S(p(2), "||||||||"), S(p(4), "|||"), S(p(3), "||"), S(fg, " 21.4G/64G]")],
                [],
                [S(.inverse(2), "  PID USER     CPU% MEM%  Command          ", bold: true)],
                [S(fg, " 8812 jinwoo   "), S(p(1), "48.0"), S(fg, "  3.1  "), S(p(4), "term-meshd")],
                [S(fg, " 9150 jinwoo   "), S(p(3), "12.4"), S(fg, "  1.9  "), S(p(4), "claude")],
                [S(fg, " 1022 jinwoo    2.0  0.4  "), S(p(8), "zsh -l")],
                [S(.inverse(6), "F1Help F2Setup F3Search F9Kill F10Quit  ")],
            ]
        }
    }
}

/// The bundled Ghostty themes with their colours, parsed once off the main thread.
@MainActor
final class TerminalThemeCatalog: ObservableObject {
    struct Entry: Identifiable, Equatable {
        let name: String
        let colors: TerminalThemeColors
        var id: String { name }
    }

    static let shared = TerminalThemeCatalog()

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var families: [TerminalThemeFamily] = []
    @Published private(set) var isLoaded = false
    private var isLoading = false

    func loadIfNeeded() {
        guard !isLoaded, !isLoading else { return }
        isLoading = true
        let directory = TerminalThemeList.findThemesDirectory()
        Task.detached(priority: .userInitiated) {
            let entries = directory.map(Self.loadEntries(in:)) ?? []
            let families = TerminalThemeFamily.families(from: entries)
            await MainActor.run {
                self.entries = entries
                self.families = families
                self.isLoaded = true
                self.isLoading = false
            }
        }
    }

    func entry(named name: String) -> Entry? {
        entries.first { $0.name == name }
    }

    func family(containingLight light: String, dark: String) -> TerminalThemeFamily? {
        families.first { $0.lights.contains(light) && $0.darks.contains(dark) }
    }

    func family(containing name: String) -> TerminalThemeFamily? {
        families.first { $0.lights.contains(name) || $0.darks.contains(name) }
    }

    nonisolated static func loadEntries(in directory: URL) -> [Entry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names
            .filter { !$0.hasPrefix(".") && isAssignable($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .compactMap { name in
                let url = directory.appendingPathComponent(name)
                guard let contents = try? String(contentsOf: url, encoding: .utf8),
                      let colors = TerminalThemeColors(contents: contents) else { return nil }
                return Entry(name: name, colors: colors)
            }
    }

    /// Ghostty reads a `theme` value that contains `,`, `:` or `=` as a light/dark pair,
    /// so a theme whose name contains one cannot be selected by name.
    nonisolated static func isAssignable(_ name: String) -> Bool {
        !name.contains(",") && !name.contains(":") && !name.contains("=")
    }
}

/// Themes published as light and dark variants of one design, such as Catppuccin Latte and Mocha.
/// The bundle has no family data, so families come from the names: what is left once the variant
/// words are taken out must match, and the family needs at least one light and one dark member.
struct TerminalThemeFamily: Identifiable, Equatable {
    let name: String
    let lights: [String]
    let darks: [String]
    let light: String
    let dark: String
    var id: String { name }

    static let variantWords: Set<String> = [
        "light", "dark", "day", "night", "dawn", "dusk", "latte", "mocha", "frappe", "frappé", "macchiato",
        "lotus", "wave", "dragon", "moon", "storm", "mirage", "default", "dimmed", "hard", "medium", "med",
        "soft", "high", "higher", "contrast", "colorblind", "bright", "dim", "black", "white",
    ]

    static func familyKey(_ name: String) -> String {
        words(name, separators: " -_()")
            .map { $0.lowercased() }
            .filter { !variantWords.contains($0) }
            .joined(separator: " ")
    }

    static func families(from entries: [TerminalThemeCatalog.Entry]) -> [TerminalThemeFamily] {
        var groups: [String: (lights: [String], darks: [String])] = [:]
        for entry in entries {
            let key = familyKey(entry.name)
            guard !key.isEmpty else { continue }
            if entry.colors.isLight {
                groups[key, default: ([], [])].lights.append(entry.name)
            } else {
                groups[key, default: ([], [])].darks.append(entry.name)
            }
        }
        return groups.values
            .compactMap { group -> TerminalThemeFamily? in
                guard let light = representative(group.lights), let dark = representative(group.darks) else { return nil }
                return TerminalThemeFamily(
                    name: displayName(light: light, dark: dark),
                    lights: group.lights,
                    darks: group.darks,
                    light: light,
                    dark: dark
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The plainest variant stands for its side: the shortest name, so GitHub Dark over GitHub
    /// Dark High Contrast.
    static func representative(_ names: [String]) -> String? {
        names.min { lhs, rhs in
            lhs.count != rhs.count ? lhs.count < rhs.count : lhs.localizedStandardCompare(rhs) == .orderedAscending
        }
    }

    /// The words both names share, in order, less trailing variant words such as Everforest's
    /// "Med". Taking every variant word out instead would cut "Dark" from One Dark Classic, where
    /// it is part of the design's name.
    static func displayName(light: String, dark: String) -> String {
        let lightWords = words(light, separators: " ")
        let darkWords = words(dark, separators: " ").map { $0.lowercased() }
        var lengths = Array(repeating: Array(repeating: 0, count: darkWords.count + 1), count: lightWords.count + 1)
        for i in stride(from: lightWords.count - 1, through: 0, by: -1) {
            for j in stride(from: darkWords.count - 1, through: 0, by: -1) {
                lengths[i][j] = lightWords[i].lowercased() == darkWords[j]
                    ? lengths[i + 1][j + 1] + 1
                    : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }
        var shared: [String] = []
        var i = 0
        var j = 0
        while i < lightWords.count, j < darkWords.count {
            if lightWords[i].lowercased() == darkWords[j] {
                shared.append(lightWords[i])
                i += 1
                j += 1
            } else if lengths[i + 1][j] >= lengths[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        while shared.count > 1, let last = shared.last, variantWords.contains(last.lowercased()) {
            shared.removeLast()
        }
        let name = shared.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " -–"))
        return name.isEmpty ? light : name
    }

    private static func words(_ name: String, separators: String) -> [String] {
        name.split { separators.contains($0) }.map(String.init)
    }
}
