import AppKit
import CoreText
import Foundation

// MARK: - Override File Location

/// Where this build keeps its ghostty config override files.
///
/// **Scoped to the bundle identifier, and that is the entire point.** These
/// files are generated FROM UserDefaults, which macOS already separates per
/// bundle — but the files themselves used to sit at one fixed path that every
/// build wrote to. So a Debug build, whose own defaults are empty, would
/// regenerate the shared file from nothing and hand the installed app a
/// terminal configuration the user never chose. Launching the Debug app was
/// enough; `TermMeshApp.init()` writes on every start.
///
/// Observed: `unfocused-split-opacity = 0.00` in the shared file while
/// `com.termmesh.app`'s defaults still held the user's `1`. The setting was
/// never lost — the app was reading a file a different build had written.
///
/// A `--tag` build, a STAGING build and the installed app now each own their
/// copy, so running one can no longer reconfigure another.
enum TerminalOverrideLocation {
    /// The pre-isolation shared directory. Still read once, by the migration
    /// below, and otherwise dead.
    static func legacyDirectory(
        appSupport: URL? = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first
    ) -> URL? {
        appSupport?.appendingPathComponent("term-mesh", isDirectory: true)
    }

    /// This build's own directory.
    ///
    /// Falls back to the legacy shared path when there is no bundle
    /// identifier — an XCTest host or a bare binary. Behaviour there is
    /// then exactly what it was before, which is the safe direction for a
    /// context that has no identity to isolate by.
    static func directory(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        appSupport: URL? = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first
    ) -> URL? {
        guard let legacy = legacyDirectory(appSupport: appSupport) else { return nil }
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return legacy }
        return legacy.appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    static func url(forFileName fileName: String) -> URL? {
        directory()?.appendingPathComponent(fileName)
    }

    /// Every override file this module owns. Migration copies exactly these.
    static let managedFileNames = [
        TerminalSettingsOverride.fileName,
        TerminalThemeOverride.overrideFileName,
    ]

    /// Seeds a build's directory from the old shared one, once.
    ///
    /// Copy, not move, and only when the destination does not exist: the
    /// installed app and a Debug build migrate independently, and whichever
    /// runs first must not take the settings away from the other. The legacy
    /// file is deliberately left in place — an older build rolled back onto
    /// this machine still reads it, and nothing current does.
    ///
    /// A file that fails to copy is skipped rather than reported: the caller
    /// (`TermMeshApp.init()`) rewrites both files from UserDefaults moments
    /// later anyway, so a failed migration costs at most one appearance of
    /// the defaults, never a broken launch.
    static func migrateLegacyFilesIfNeeded(
        fileManager: FileManager = .default,
        legacy: URL? = legacyDirectory(),
        destination: URL? = directory()
    ) {
        guard let legacy, let destination, legacy != destination else { return }
        for name in managedFileNames {
            let source = legacy.appendingPathComponent(name)
            let target = destination.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: source.path),
                  !fileManager.fileExists(atPath: target.path) else { continue }
            try? fileManager.createDirectory(
                at: destination, withIntermediateDirectories: true
            )
            try? fileManager.copyItem(at: source, to: target)
        }
    }
}

// MARK: - Terminal Settings Override

/// Manages a ghostty config override file for GUI-configured terminal settings
/// (font family, font size, theme). This file takes highest priority in the config chain:
///   terminal-settings.config (GUI) > terminal-theme.config (appearance) > ghostty config > defaults
enum TerminalSettingsOverride {
    static let fileName = "terminal-settings.config"

    static let fontFamilyKey = "terminalFontFamily"
    static let fallbackFontFamilyKey = "terminalFallbackFontFamily"
    static let fontSizeKey = "terminalFontSize"
    static let fontSmoothingKey = "terminalFontSmoothing"
    static let fontSmoothingStrengthKey = "terminalFontSmoothingStrength"
    /// The strength Settings shows before the slider is moved. Written with
    /// smoothing turned on even when unset, so the file matches what the UI
    /// shows instead of falling back to a value in the user's Ghostty config.
    static let defaultFontSmoothingStrength = 255
    static let themeLightKey = "terminalThemeLight"
    static let themeDarkKey = "terminalThemeDark"
    static let backgroundOpacityKey = "terminalBackgroundOpacity"
    static let cursorColorKey = "terminalCursorColor"
    static let cursorStyleKey = "terminalCursorStyle"
    static let cursorEffectKey = "terminalCursorEffect"
    static let scrollbackLimitKey = "terminalScrollbackLimit"
    static let unfocusedSplitOpacityKey = "terminalUnfocusedSplitOpacity"
    static let splitDividerColorKey = "terminalSplitDividerColor"

    static func overrideURL() -> URL? {
        TerminalOverrideLocation.url(forFileName: fileName)
    }

    /// Reads a key that uses a negative sentinel for "not set".
    ///
    /// `defaults.double(forKey:)` cannot express absence — it answers `0` for
    /// a key that was never written, which for an opacity is a legitimate
    /// value (fully transparent) rather than an obvious error. That collision
    /// is what let an empty Debug build write `unfocused-split-opacity = 0.00`
    /// into the shared override file and blank out the installed app's splits.
    /// Asking for the object first keeps "absent" and "zero" distinct.
    static func storedDouble(_ defaults: UserDefaults, forKey key: String) -> Double? {
        (defaults.object(forKey: key) as? NSNumber)?.doubleValue
    }

    static func storedBool(_ defaults: UserDefaults, forKey key: String) -> Bool? {
        (defaults.object(forKey: key) as? NSNumber)?.boolValue
    }

    /// The file's contents for a given defaults + appearance mode, or nil when
    /// nothing is overridden. Pure — no filesystem — so the "an unset key must
    /// not produce a line" rule is directly testable.
    static func configLines(
        defaults: UserDefaults,
        mode: AppearanceMode,
        cursorShaderDirectory: URL? = CursorEffect.bundledDirectory
    ) -> [String]? {
        let fontFamily = defaults.string(forKey: fontFamilyKey) ?? ""
        let fallbackFontFamily = defaults.string(forKey: fallbackFontFamilyKey) ?? ""
        let fontSize = defaults.double(forKey: fontSizeKey)
        let fontSmoothing = storedBool(defaults, forKey: fontSmoothingKey)
        let fontSmoothingStrength = defaults.object(forKey: fontSmoothingStrengthKey) as? NSNumber
        let themeLight = defaults.string(forKey: themeLightKey) ?? ""
        let themeDark = defaults.string(forKey: themeDarkKey) ?? ""
        let cursorColor = defaults.string(forKey: cursorColorKey) ?? ""
        let cursorStyle = defaults.string(forKey: cursorStyleKey) ?? ""
        let cursorEffect = CursorEffect(rawValue: defaults.string(forKey: cursorEffectKey) ?? "")
        let scrollback = defaults.integer(forKey: scrollbackLimitKey)
        let unfocusedOpacity = storedDouble(defaults, forKey: unfocusedSplitOpacityKey)
        let splitDividerColor = defaults.string(forKey: splitDividerColorKey) ?? ""

        var lines: [String] = ["# Term-Mesh terminal settings override (auto-generated)"]

        if !fontFamily.isEmpty {
            // font-family is a RepeatableString in ghostty — must clear first, then set
            lines.append("font-family = ")
            lines.append("font-family = \(fontFamily)")
        }
        // Without a primary font the first font-family entry would become ghostty's primary, so a
        // lone fallback (e.g. a Hangul font) would draw Latin text too. The saved value is kept.
        if !fontFamily.isEmpty, !fallbackFontFamily.isEmpty {
            lines.append("font-family = \(fallbackFontFamily)")
        }
        if fontSize > 0 {
            lines.append("font-size = \(Int(fontSize))")
        }
        if let fontSmoothing {
            lines.append("font-thicken = \(fontSmoothing)")
            if fontSmoothing {
                let strength = fontSmoothingStrength?.intValue ?? defaultFontSmoothingStrength
                lines.append("font-thicken-strength = \(min(255, max(0, strength)))")
            }
        }
        if let theme = themeLine(light: themeLight, dark: themeDark, mode: mode) {
            lines.append(theme)
        }
        // background-opacity: requires CAMetalLayer.isOpaque=false in ghostty — not supported yet
        if !cursorColor.isEmpty {
            lines.append("cursor-color = \(cursorColor)")
        }
        if !cursorStyle.isEmpty {
            lines.append("cursor-style = \(cursorStyle)")
        }
        if scrollback > 0 {
            lines.append("scrollback-limit = \(scrollback)")
        }
        if let cursorEffect, let cursorShaderDirectory {
            let shader = cursorEffect.shaderURL(in: cursorShaderDirectory)
            lines.append("custom-shader = \"\(shader.path)\"")
            // The effects fade over time, so frames must keep coming while the
            // pane is focused; `true` stops animating when it is not.
            lines.append("custom-shader-animation = true")
        }
        // unfocused-split-opacity is handled by GhosttyConfig (Swift-side).
        // Write to override file so GhosttyConfig.load() can read it.
        //
        // `storedDouble` returning nil means the user never set this, which is
        // NOT the same as setting it to zero — see its doc comment. The
        // negative check keeps honouring the `-1` sentinel that @AppStorage
        // declares as its default, for defaults that already carry it.
        if let unfocusedOpacity, unfocusedOpacity >= 0 {
            lines.append("unfocused-split-opacity = \(String(format: "%.2f", unfocusedOpacity))")
        }
        if !splitDividerColor.isEmpty {
            lines.append("split-divider-color = \(splitDividerColor)")
        }

        // Only the header means nothing is overridden.
        return lines.count <= 1 ? nil : lines
    }

    /// Write the override file from UserDefaults. Only non-empty values are written.
    static func write(defaults: UserDefaults = .standard) {
        guard let url = overrideURL() else { return }
        let fm = FileManager.default

        guard let lines = configLines(
            defaults: defaults,
            mode: AppearanceSettings.resolvedMode(defaults: defaults)
        ) else {
            try? fm.removeItem(at: url)
            return
        }

        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// The `theme` line for a pair of named themes under an appearance mode.
    ///
    /// A `light:…,dark:…` pair hands ghostty both halves and lets it choose,
    /// and it chooses by the *system* appearance — not by the app's. So while
    /// the two disagree, which is the whole point of the Light/Dark setting,
    /// the terminal drew the wrong half: chrome dark, terminal light, on a Mac
    /// set to Light. `TerminalThemeOverride`, the one thing that could have
    /// forced it, deletes itself whenever a named theme exists, on the premise
    /// that the named theme "already provides colors" — true of the colors,
    /// false of the choice between them.
    ///
    /// So an explicit mode pins a single theme and leaves ghostty nothing to
    /// decide. Only `system` still hands over the pair, which is exactly when
    /// following the system appearance is what was asked for.
    static func themeLine(light: String, dark: String, mode: AppearanceMode) -> String? {
        guard !light.isEmpty || !dark.isEmpty else { return nil }
        let resolvedLight = light.isEmpty ? dark : light
        let resolvedDark = dark.isEmpty ? light : dark
        switch mode {
        case .light:
            return "theme = \(resolvedLight)"
        case .dark:
            return "theme = \(resolvedDark)"
        case .system, .auto:
            return "theme = light:\(resolvedLight),dark:\(resolvedDark)"
        }
    }

    /// Remove the override file entirely (reset to config defaults).
    static func remove() {
        guard let url = overrideURL() else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Whether a GUI theme override is currently set.
    static func hasThemeOverride(defaults: UserDefaults = .standard) -> Bool {
        let light = defaults.string(forKey: themeLightKey) ?? ""
        let dark = defaults.string(forKey: themeDarkKey) ?? ""
        return !light.isEmpty || !dark.isEmpty
    }
}

/// A cursor animation drawn by a bundled Ghostty custom shader.
/// The cases from `warp` on are sahaj-b/cursor-shaders (MIT, see
/// THIRD_PARTY_LICENSES.md). Sweep and tail are changed to stop drawing once
/// their animation ends: upstream they keep a 1px halo around the cursor that
/// a cell's edge clips on the last row. Warp, sweep and tail draw in the cursor
/// color as Ghostty passes it, without upstream's sRGB-to-linear conversion,
/// which darkened the trail under the macOS default `alpha-blending = native`.
enum CursorEffect: String, CaseIterable {
    case trail
    case pulse
    case warp
    case sweep
    case tail
    case ripple
    case rippleRectangle
    case sonicBoom
    case rectangleBoom

    static var bundledDirectory: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("cursor-shaders", isDirectory: true)
    }

    /// Effects that fire when the cursor changes shape (for example block to
    /// bar in vim), not when it moves.
    var firesOnShapeChange: Bool {
        switch self {
        case .ripple, .rippleRectangle, .sonicBoom, .rectangleBoom: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .trail: "Trail"
        case .pulse: "Pulse"
        case .warp: "Warp"
        case .sweep: "Sweep"
        case .tail: "Tail"
        case .ripple: "Ripple"
        case .rippleRectangle: "Ripple Rectangle"
        case .sonicBoom: "Sonic Boom"
        case .rectangleBoom: "Rectangle Boom"
        }
    }

    private var fileName: String {
        switch self {
        case .trail, .pulse: rawValue
        case .warp: "cursor_warp"
        case .sweep: "cursor_sweep"
        case .tail: "cursor_tail"
        case .ripple: "ripple_cursor"
        case .rippleRectangle: "ripple_rectangle_cursor"
        case .sonicBoom: "sonic_boom_cursor"
        case .rectangleBoom: "rectangle_boom_cursor"
        }
    }

    func shaderURL(in directory: URL) -> URL {
        directory.appendingPathComponent("\(fileName).glsl")
    }
}

// MARK: - Bundled Theme List

enum ThemeBrightness {
    case light
    case dark
}

enum TerminalThemeList {
    private static var cachedNames: [String]?
    private static var cachedLight: [String]?
    private static var cachedDark: [String]?

    /// Returns sorted list of bundled ghostty theme names.
    static func bundledThemeNames() -> [String] {
        if let cached = cachedNames { return cached }

        let names = loadThemeNames()
        cachedNames = names
        return names
    }

    /// Returns bundled theme names filtered by brightness.
    static func bundledThemeNames(for brightness: ThemeBrightness) -> [String] {
        switch brightness {
        case .light:
            if let cached = cachedLight { return cached }
        case .dark:
            if let cached = cachedDark { return cached }
        }

        classifyThemes()

        switch brightness {
        case .light: return cachedLight ?? []
        case .dark: return cachedDark ?? []
        }
    }

    private static func classifyThemes() {
        guard let dir = findThemesDirectory() else {
            cachedLight = []
            cachedDark = []
            return
        }

        var light: [String] = []
        var dark: [String] = []

        for name in bundledThemeNames() {
            let fileURL = dir.appendingPathComponent(name)
            let isLight = isLightTheme(at: fileURL)
            if isLight {
                light.append(name)
            } else {
                dark.append(name)
            }
        }

        cachedLight = light
        cachedDark = dark
    }

    /// Parses the theme file's background color and returns true if luminance > 0.5.
    private static func isLightTheme(at url: URL) -> Bool {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return false }

        for line in contents.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("background") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            guard key == "background" else { continue }
            let hex = parts[1].trimmingCharacters(in: .whitespaces)
            return hexLuminance(hex) > 0.5
        }

        return false // no background line → assume dark
    }

    /// Computes perceived luminance (0–1) from a hex color string like "#0d1117".
    private static func hexLuminance(_ hex: String) -> Double {
        var h = hex
        if h.hasPrefix("#") { h = String(h.dropFirst()) }
        guard h.count == 6, let rgb = UInt32(h, radix: 16) else { return 0 }
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        return 0.299 * r + 0.587 * g + 0.114 * b
    }

    private static func findThemesDirectory() -> URL? {
        let bundle = Bundle.main
        let fm = FileManager.default

        // 1. App bundle: Contents/Resources/ghostty/themes (both Debug and Release)
        if let resourceURL = bundle.resourceURL {
            let bundledThemes = resourceURL.appendingPathComponent("ghostty/themes")
            if fm.fileExists(atPath: bundledThemes.path) {
                return bundledThemes
            }
        }

        // 2. XDG / system ghostty theme directories
        let homeDir = fm.homeDirectoryForCurrentUser
        let candidates = [
            homeDir.appendingPathComponent(".local/share/ghostty/themes"),
            homeDir.appendingPathComponent(".config/ghostty/themes"),
            URL(fileURLWithPath: "/usr/local/share/ghostty/themes"),
            URL(fileURLWithPath: "/usr/share/ghostty/themes"),
        ]
        for candidate in candidates {
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        return nil
    }

    private static func loadThemeNames() -> [String] {
        guard let dir = findThemesDirectory() else { return [] }

        do {
            let contents = try FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            return contents
                .map { $0.lastPathComponent }
                .filter { !$0.hasPrefix(".") }
                .sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
        } catch {
            return []
        }
    }
}

// MARK: - Font Family Search

enum FontFamilySearch {
    static func filtered(_ families: [String], query: String) -> [String] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return families }

        return families.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    /// The rows a font list shows, one array per divider-separated group.
    /// `""` is the row that clears the selection; it is listed only while the
    /// query is empty. A selection that is not installed gets a row of its own
    /// so the list never hides the current value.
    static func groups(sections: [[String]], selection: String, query: String) -> [[String]] {
        let isSearching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var head = isSearching ? [] : [""]
        if !selection.isEmpty, !sections.contains(where: { $0.contains(selection) }) {
            head += filtered([selection], query: query)
        }
        return ([head] + sections.map { filtered($0, query: query) }).filter { !$0.isEmpty }
    }

    /// The row an arrow key lands on. It stops at the ends, and with nothing
    /// highlighted it starts from the end the key points away from.
    static func moved(from current: String?, by delta: Int, in rows: [String]) -> String? {
        guard !rows.isEmpty else { return nil }
        guard let current, let index = rows.firstIndex(of: current) else {
            return delta >= 0 ? rows.first : rows.last
        }
        return rows[min(max(index + delta, 0), rows.count - 1)]
    }
}

// MARK: - Monospace Font List

enum MonospaceFontList {
    private static var cachedFonts: (mono: [String], all: [String])?

    /// Returns monospace fonts first, then all other fonts. Ghostty accepts any font-family.
    static func list() -> [String] {
        if let cached = cachedFonts { return cached.mono + cached.all }

        let result = loadFonts()
        cachedFonts = result
        return result.mono + result.all
    }

    /// Returns just the monospace font count (for section divider placement).
    static var monospaceFontCount: Int {
        if let cached = cachedFonts { return cached.mono.count }
        let result = loadFonts()
        cachedFonts = result
        return result.mono.count
    }

    private static func loadFonts() -> (mono: [String], all: [String]) {
        let fontManager = NSFontManager.shared
        let allFamilies = fontManager.availableFontFamilies

        var mono: [String] = []
        var other: [String] = []

        for family in allFamilies {
            if isMonospace(family: family, fontManager: fontManager) {
                mono.append(family)
            } else {
                other.append(family)
            }
        }

        let sort: (String, String) -> Bool = { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return (mono: mono.sorted(by: sort), all: other.sorted(by: sort))
    }

    private static func isMonospace(family: String, fontManager: NSFontManager) -> Bool {
        guard let members = fontManager.availableMembers(ofFontFamily: family) else { return false }

        // Check any member (not just first) — some families have mixed members
        for member in members.prefix(3) {
            guard member.count >= 1, let fontName = member[0] as? String,
                  let font = NSFont(name: fontName, size: 12) else { continue }

            if font.isFixedPitch { return true }
            if font.fontDescriptor.symbolicTraits.contains(.monoSpace) { return true }

            // Heuristic: compare width of 'i' and 'M' — monospace fonts have equal advances
            let advances = font.advancement(forGlyph: font.glyph(withName: "i"))
            let advanceM = font.advancement(forGlyph: font.glyph(withName: "M"))
            if advances.width > 0 && advanceM.width > 0 && abs(advances.width - advanceM.width) < 0.1 {
                return true
            }
        }
        return false
    }
}

// MARK: - Fallback Font Language Sections

/// Groups fonts for the fallback-font picker by the user's preferred languages.
/// Support is decided by probing real glyphs: `CTFontCopySupportedLanguages` reports
/// declared languages and is unreliable for CJK faces, while a sample-character
/// glyph lookup answers "can this font draw it" directly.
enum FallbackFontLanguages {
    /// Representative characters per language; a font supports a language only if it has all of them.
    static let sampleText: [String: String] = [
        "ko": "한글",
        "ja": "あア",
        "zh-Hans": "简体",
        "zh-Hant": "繁體",
    ]

    /// Filled once per launch by the settings view; main thread only.
    @MainActor static var cachedSupport: [String: Set<String>]?

    /// Ordered, de-duplicated language ids for `Locale.preferredLanguages`. English and
    /// languages without a sample are dropped; Chinese maps to its script.
    static func languageIDs(preferredLanguages: [String]) -> [String] {
        var ids: [String] = []
        for tag in preferredLanguages {
            let parts = tag.split(separator: "-").map(String.init)
            guard let base = parts.first?.lowercased() else { continue }
            var id = base
            if base == "zh" {
                let hant = parts.contains("Hant") || parts.contains(where: { ["TW", "HK", "MO"].contains($0) })
                id = hant ? "zh-Hant" : "zh-Hans"
            }
            if sampleText[id] != nil, !ids.contains(id) { ids.append(id) }
        }
        return ids
    }

    /// Splits `fonts` into those supporting any of `languages` and the rest; both keep input order.
    static func partition(
        fonts: [String], supportedLanguages: [String: Set<String>], languages: [String]
    ) -> (preferred: [String], rest: [String]) {
        guard !languages.isEmpty else { return ([], fonts) }
        let wanted = Set(languages)
        var preferred: [String] = []
        var rest: [String] = []
        for font in fonts {
            if let supported = supportedLanguages[font], !supported.isDisjoint(with: wanted) {
                preferred.append(font)
            } else {
                rest.append(font)
            }
        }
        return (preferred, rest)
    }

    /// Which of `languages` each family can draw. CoreText only, so it is safe off the main thread.
    static func supportedLanguages(families: [String], languages: [String]) -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for family in families {
            let descriptor = CTFontDescriptorCreateWithAttributes(
                [kCTFontFamilyNameAttribute: family] as CFDictionary
            )
            let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
            var supported: Set<String> = []
            for language in languages {
                guard let sample = sampleText[language] else { continue }
                let units = Array(sample.utf16)
                var glyphs = [CGGlyph](repeating: 0, count: units.count)
                if CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count) {
                    supported.insert(language)
                }
            }
            if !supported.isEmpty { result[family] = supported }
        }
        return result
    }
}
