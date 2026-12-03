import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// The override files are generated FROM UserDefaults, which macOS separates
/// per bundle — but the files used to sit at one shared path every build wrote
/// to. A Debug build with empty defaults regenerated that file from nothing and
/// handed the installed app a terminal configuration nobody chose.
///
/// Two independent faults produced the same symptom, and both are covered here:
/// the shared location, and `double(forKey:)` answering `0` for a key that was
/// never written.
final class TerminalOverrideIsolationTests: XCTestCase {

    func test_settingsValueSources_preserveUnsetAndExplicitOverrideBoundaries() {
        XCTAssertEqual(ghosttySettingSource(isSet: false), .ghosttyConfig)
        XCTAssertEqual(ghosttySettingSource(isSet: true), .appOverride)
        XCTAssertEqual(appSettingSource(isCustom: false), .automatic)
        XCTAssertEqual(appSettingSource(isCustom: true), .appOverride)
        XCTAssertEqual(terminalThemeSettingSource(theme: "", companion: ""), .ghosttyConfig)
        XCTAssertEqual(terminalThemeSettingSource(theme: "Light", companion: ""), .appOverride)
        XCTAssertEqual(terminalThemeSettingSource(theme: "", companion: "Dark"), .automatic)
        XCTAssertEqual(terminalFallbackFontSettingSource(primary: "Primary", fallback: ""), .appOverride)
        XCTAssertEqual(terminalFallbackFontSettingSource(primary: "Primary", fallback: "Fallback"), .appOverride)
        XCTAssertEqual(fontSmoothingStrengthSettingSource(isEnabled: false), .ghosttyConfig)
        XCTAssertEqual(fontSmoothingStrengthSettingSource(isEnabled: true), .appOverride)
    }

    func test_settingsVisibility_requiresTheOwningToggle() {
        XCTAssertFalse(showsFontSmoothingStrength(isEnabled: false))
        XCTAssertTrue(showsFontSmoothingStrength(isEnabled: true))
        XCTAssertFalse(showsPaneTransitionDuration(isEnabled: false))
        XCTAssertTrue(showsPaneTransitionDuration(isEnabled: true))
    }

    func test_scrollbackSummary_usesTerminalMegabytesAndUnlimitedSentinel() {
        XCTAssertEqual(scrollbackSummary(for: -1), .ghosttyConfig)
        XCTAssertEqual(scrollbackSummary(for: 0), .ghosttyConfig)
        XCTAssertEqual(scrollbackSummary(for: 1_000_000), .megabytes(1))
        XCTAssertEqual(scrollbackSummary(for: 10_000_000), .megabytes(10))
        XCTAssertEqual(scrollbackSummary(for: Int.max), .unlimited)
        XCTAssertTrue(scrollbackSummaryDetail(for: Int.max).contains(LanguageSettings.localized("Unlimited")))
        XCTAssertFalse(scrollbackSummaryDetail(for: Int.max).contains(String(Int.max)))
    }

    func test_smoothingAndTransitionPresentationUseQualitativeLabels() {
        XCTAssertEqual(fontSmoothingStrength(for: 0), .light)
        XCTAssertEqual(fontSmoothingStrength(for: 128), .balanced)
        XCTAssertEqual(fontSmoothingStrength(for: 255), .strong)
        XCTAssertEqual(paneTransitionSpeed(for: 0.2), .fast)
        XCTAssertEqual(paneTransitionSpeed(for: 0.32), .standard)
        XCTAssertEqual(paneTransitionSpeed(for: 0.6), .slow)
    }

    func test_paneTransitionDurationDefaultsTo150ms() {
        XCTAssertEqual(PaneTransitionAnimationSettings.defaultDuration, 0.15)
        XCTAssertEqual(paneTransitionSpeedDetail(for: PaneTransitionAnimationSettings.defaultDuration), "\(LanguageSettings.localized("Fast")) · 150 ms")
    }

    func test_fontFamilySearch_matchesCaseInsensitively() {
        let fonts = ["JetBrains Mono", "Menlo", "SF Mono"]

        XCTAssertEqual(FontFamilySearch.filtered(fonts, query: "MONO"), ["JetBrains Mono", "SF Mono"])
    }

    func test_fontFamilySearch_trimsQueryAndKeepsAllFontsWhenEmpty() {
        let fonts = ["JetBrains Mono", "Menlo", "SF Mono"]

        XCTAssertEqual(FontFamilySearch.filtered(fonts, query: "  men  "), ["Menlo"])
        XCTAssertEqual(FontFamilySearch.filtered(fonts, query: "  \n"), fonts)
    }

    func test_fontFamilyGroups_listTheClearingRowFirstAndKeepSectionsApart() {
        let groups = FontFamilySearch.groups(
            sections: [["Menlo", "SF Mono"], ["Helvetica"]], selection: "Menlo", query: ""
        )

        XCTAssertEqual(groups, [[""], ["Menlo", "SF Mono"], ["Helvetica"]])
    }

    func test_fontFamilyGroups_whileSearchingDropTheClearingRowAndEmptySections() {
        let groups = FontFamilySearch.groups(
            sections: [["Menlo", "SF Mono"], ["Helvetica"]], selection: "", query: "mono"
        )

        XCTAssertEqual(groups, [["SF Mono"]])
    }

    func test_fontFamilyGroups_keepASelectionThatIsNotInstalled() {
        let sections = [["Menlo"], ["Helvetica"]]

        XCTAssertEqual(
            FontFamilySearch.groups(sections: sections, selection: "Gone Mono", query: ""),
            [["", "Gone Mono"], ["Menlo"], ["Helvetica"]]
        )
        XCTAssertEqual(
            FontFamilySearch.groups(sections: sections, selection: "Gone Mono", query: "hel"),
            [["Helvetica"]]
        )
    }

    func test_fontFamilyMove_stopsAtTheEndsAndStartsFromTheNearEnd() {
        let rows = ["", "Menlo", "SF Mono"]

        XCTAssertEqual(FontFamilySearch.moved(from: "Menlo", by: 1, in: rows), "SF Mono")
        XCTAssertEqual(FontFamilySearch.moved(from: "SF Mono", by: 1, in: rows), "SF Mono")
        XCTAssertEqual(FontFamilySearch.moved(from: "", by: -1, in: rows), "")
        XCTAssertEqual(FontFamilySearch.moved(from: nil, by: 1, in: rows), "")
        XCTAssertEqual(FontFamilySearch.moved(from: "Not Listed", by: -1, in: rows), "SF Mono")
        XCTAssertNil(FontFamilySearch.moved(from: "Menlo", by: 1, in: []))
    }

    private var scratch: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        scratch = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("term-mesh-override-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defaultsSuite = "term-mesh.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
        defaults.removePersistentDomain(forName: defaultsSuite)
        try super.tearDownWithError()
    }

    // MARK: - Directory scoping

    func test_directory_isScopedByBundleIdentifier() {
        let dir = TerminalOverrideLocation.directory(
            bundleIdentifier: "com.termmesh.app", appSupport: scratch
        )
        XCTAssertEqual(dir?.path, scratch.appendingPathComponent("term-mesh/com.termmesh.app").path)
    }

    /// The whole point: two builds must not resolve to the same file.
    func test_directory_differsBetweenBuilds() {
        let release = TerminalOverrideLocation.directory(
            bundleIdentifier: "com.termmesh.app", appSupport: scratch
        )
        let debug = TerminalOverrideLocation.directory(
            bundleIdentifier: "com.termmesh.app.debug", appSupport: scratch
        )
        XCTAssertNotNil(release)
        XCTAssertNotEqual(release, debug)
    }

    /// No bundle identifier (XCTest host, bare binary) has no identity to
    /// isolate by, so it keeps the pre-isolation path — behaviour unchanged
    /// is the safe direction there.
    func test_directory_withoutBundleIdentifier_fallsBackToLegacyPath() {
        let legacy = TerminalOverrideLocation.legacyDirectory(appSupport: scratch)
        XCTAssertEqual(
            TerminalOverrideLocation.directory(bundleIdentifier: nil, appSupport: scratch),
            legacy
        )
        XCTAssertEqual(
            TerminalOverrideLocation.directory(bundleIdentifier: "", appSupport: scratch),
            legacy
        )
    }

    // MARK: - Migration

    func test_migrate_seedsBuildDirectoryFromLegacy() throws {
        let legacy = scratch.appendingPathComponent("legacy")
        let destination = scratch.appendingPathComponent("build")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let name = TerminalSettingsOverride.fileName
        try "unfocused-split-opacity = 1.00\n"
            .write(to: legacy.appendingPathComponent(name), atomically: true, encoding: .utf8)

        TerminalOverrideLocation.migrateLegacyFilesIfNeeded(
            legacy: legacy, destination: destination
        )

        let migrated = try String(contentsOf: destination.appendingPathComponent(name), encoding: .utf8)
        XCTAssertEqual(migrated, "unfocused-split-opacity = 1.00\n")
    }

    /// Copy, not move — whichever build runs first must not take the settings
    /// away from the other, so the source has to survive.
    func test_migrate_leavesLegacyFileInPlace() throws {
        let legacy = scratch.appendingPathComponent("legacy")
        let destination = scratch.appendingPathComponent("build")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let source = legacy.appendingPathComponent(TerminalThemeOverride.overrideFileName)
        try "background = #ffffff\n".write(to: source, atomically: true, encoding: .utf8)

        TerminalOverrideLocation.migrateLegacyFilesIfNeeded(
            legacy: legacy, destination: destination
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    /// A build that already has its own file has already diverged on purpose;
    /// migration must never reach back and overwrite that.
    func test_migrate_doesNotOverwriteExistingDestination() throws {
        let legacy = scratch.appendingPathComponent("legacy")
        let destination = scratch.appendingPathComponent("build")
        let fm = FileManager.default
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let name = TerminalSettingsOverride.fileName
        try "from-legacy\n".write(to: legacy.appendingPathComponent(name), atomically: true, encoding: .utf8)
        try "mine\n".write(to: destination.appendingPathComponent(name), atomically: true, encoding: .utf8)

        TerminalOverrideLocation.migrateLegacyFilesIfNeeded(
            legacy: legacy, destination: destination
        )

        let kept = try String(contentsOf: destination.appendingPathComponent(name), encoding: .utf8)
        XCTAssertEqual(kept, "mine\n")
    }

    /// The no-bundle-identifier fallback makes these two the same directory.
    /// Copying a file onto itself would throw; the guard must skip instead.
    func test_migrate_isNoOpWhenLegacyAndDestinationMatch() throws {
        let shared = scratch.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let url = shared.appendingPathComponent(TerminalSettingsOverride.fileName)
        try "kept\n".write(to: url, atomically: true, encoding: .utf8)

        TerminalOverrideLocation.migrateLegacyFilesIfNeeded(legacy: shared, destination: shared)

        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "kept\n")
    }

    // MARK: - Unset vs zero

    /// The regression itself. An empty defaults domain — which is exactly what
    /// a freshly built Debug app has — must produce no opacity line at all.
    /// It used to emit `unfocused-split-opacity = 0.00`, because
    /// `double(forKey:)` answers 0 for an absent key and 0 passed the `>= 0`
    /// check as a legitimate value.
    func test_configLines_unsetOpacityProducesNoLine() {
        let lines = TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark)
        XCTAssertNil(
            lines,
            "empty defaults must override nothing; got \(lines ?? [])"
        )
    }

    func test_configLines_setOpacityIsWritten() throws {
        defaults.set(1.0, forKey: TerminalSettingsOverride.unfocusedSplitOpacityKey)
        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))
        XCTAssertTrue(lines.contains("unfocused-split-opacity = 1.00"), "got \(lines)")
    }

    func test_configLines_cursorEffectWritesShaderAndAnimation() throws {
        defaults.set(CursorEffect.trail.rawValue, forKey: TerminalSettingsOverride.cursorEffectKey)
        let directory = URL(fileURLWithPath: "/tmp/term mesh/cursor-shaders", isDirectory: true)
        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(
            defaults: defaults, mode: .dark, cursorShaderDirectory: directory
        ))
        XCTAssertTrue(lines.contains("custom-shader = \"/tmp/term mesh/cursor-shaders/trail.glsl\""), "got \(lines)")
        XCTAssertTrue(lines.contains("custom-shader-animation = true"), "got \(lines)")
    }

    func test_configLines_cursorEffectOffOrUnknownWritesNoShader() {
        let directory = URL(fileURLWithPath: "/tmp/cursor-shaders", isDirectory: true)
        for value in ["", "sparkle"] {
            defaults.set(value, forKey: TerminalSettingsOverride.cursorEffectKey)
            let lines = TerminalSettingsOverride.configLines(
                defaults: defaults, mode: .dark, cursorShaderDirectory: directory
            )
            XCTAssertNil(lines, "value \(value.debugDescription) must override nothing; got \(lines ?? [])")
        }
    }

    /// The build script copies Resources/cursor-shaders into the app bundle;
    /// a missing file would make Ghostty draw no effect at all.
    func test_everyCursorEffectShaderIsBundled() throws {
        let directory = try XCTUnwrap(CursorEffect.bundledDirectory)
        for effect in CursorEffect.allCases {
            let url = effect.shaderURL(in: directory)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "missing \(url.path)")
        }
    }

    func test_cursorEffectRawValuesAreStable() {
        // The raw value is what UserDefaults stores; renaming a case must not
        // silently turn a saved choice off.
        XCTAssertEqual(CursorEffect.allCases.map(\.rawValue), [
            "trail", "pulse", "warp", "sweep", "tail",
            "ripple", "rippleRectangle", "sonicBoom", "rectangleBoom",
        ])
        let directory = URL(fileURLWithPath: "/x", isDirectory: true)
        XCTAssertEqual(CursorEffect.warp.shaderURL(in: directory).lastPathComponent, "cursor_warp.glsl")
        XCTAssertEqual(CursorEffect.sonicBoom.shaderURL(in: directory).lastPathComponent, "sonic_boom_cursor.glsl")
    }

    func test_configLines_setSplitDividerColorIsWritten() throws {
        defaults.set("#5A6370", forKey: TerminalSettingsOverride.splitDividerColorKey)
        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))
        XCTAssertTrue(lines.contains("split-divider-color = #5A6370"), "got \(lines)")
    }

    func test_configLines_fontSmoothingWritesEnabledStateAndStrength() throws {
        defaults.set(true, forKey: TerminalSettingsOverride.fontSmoothingKey)
        defaults.set(128, forKey: TerminalSettingsOverride.fontSmoothingStrengthKey)

        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))

        XCTAssertTrue(lines.contains("font-thicken = true"), "got \(lines)")
        XCTAssertTrue(lines.contains("font-thicken-strength = 128"), "got \(lines)")
    }

    func test_configLines_fontSmoothingWithoutAStoredStrengthWritesTheShownDefault() throws {
        defaults.set(true, forKey: TerminalSettingsOverride.fontSmoothingKey)
        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))
        XCTAssertTrue(lines.contains("font-thicken = true"), "got \(lines)")
        XCTAssertTrue(
            lines.contains("font-thicken-strength = \(TerminalSettingsOverride.defaultFontSmoothingStrength)"),
            "got \(lines)"
        )
    }

    func test_configLines_fontSmoothingDisabledOmitsStrength() throws {
        defaults.set(false, forKey: TerminalSettingsOverride.fontSmoothingKey)
        defaults.set(128, forKey: TerminalSettingsOverride.fontSmoothingStrengthKey)

        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))

        XCTAssertTrue(lines.contains("font-thicken = false"), "got \(lines)")
        XCTAssertFalse(lines.contains(where: { $0.hasPrefix("font-thicken-strength =") }), "got \(lines)")
    }

    /// `-1` is the sentinel @AppStorage declares as its default for this key,
    /// so a domain carrying it explicitly means "not set" just as absence does.
    func test_configLines_negativeSentinelProducesNoLine() {
        defaults.set(-1.0, forKey: TerminalSettingsOverride.unfocusedSplitOpacityKey)
        XCTAssertNil(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))
    }

    /// Absence is not zero, but a zero the user actually stored is still their
    /// choice — this is what distinguishes the fix from simply banning 0.
    func test_configLines_explicitZeroIsStillHonoured() throws {
        defaults.set(0.0, forKey: TerminalSettingsOverride.unfocusedSplitOpacityKey)
        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))
        XCTAssertTrue(lines.contains("unfocused-split-opacity = 0.00"), "got \(lines)")
    }

    func test_storedDouble_distinguishesAbsentFromZero() {
        let key = TerminalSettingsOverride.unfocusedSplitOpacityKey
        XCTAssertNil(TerminalSettingsOverride.storedDouble(defaults, forKey: key))
        defaults.set(0.0, forKey: key)
        XCTAssertEqual(TerminalSettingsOverride.storedDouble(defaults, forKey: key), 0.0)
    }

    /// A key set through the Int overload must still read back — @AppStorage
    /// writes a Double, but a value like 1 can round-trip through the plist as
    /// an integer, and an `as? Double` cast on the raw object would drop it.
    func test_storedDouble_readsIntegerBackedValue() {
        let key = TerminalSettingsOverride.unfocusedSplitOpacityKey
        defaults.set(1, forKey: key)
        XCTAssertEqual(TerminalSettingsOverride.storedDouble(defaults, forKey: key), 1.0)
    }

    /// Other keys keep their own emptiness rules; this guards against a future
    /// edit generalising the opacity fix into something that drops them.
    func test_configLines_unrelatedKeysStillWrite() throws {
        defaults.set(16.0, forKey: TerminalSettingsOverride.fontSizeKey)
        defaults.set(50_000, forKey: TerminalSettingsOverride.scrollbackLimitKey)
        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))
        XCTAssertTrue(lines.contains("font-size = 16"), "got \(lines)")
        XCTAssertTrue(lines.contains("scrollback-limit = 50000"), "got \(lines)")
    }

    // MARK: - Fallback font ordering

    func test_configLines_primaryFontOnlyClearsThenSets() throws {
        defaults.set("Hack Nerd Font Mono", forKey: TerminalSettingsOverride.fontFamilyKey)
        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))
        XCTAssertEqual(fontFamilyLines(lines), ["font-family = ", "font-family = Hack Nerd Font Mono"])
    }

    func test_configLines_primaryThenFallbackAfterClear() throws {
        defaults.set("Hack Nerd Font Mono", forKey: TerminalSettingsOverride.fontFamilyKey)
        defaults.set("Apple SD Gothic Neo", forKey: TerminalSettingsOverride.fallbackFontFamilyKey)
        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))
        XCTAssertEqual(fontFamilyLines(lines), [
            "font-family = ",
            "font-family = Hack Nerd Font Mono",
            "font-family = Apple SD Gothic Neo",
        ])
    }

    /// A lone fallback would become ghostty's primary font and draw Latin text; the saved value stays in defaults.
    func test_configLines_fallbackWithoutPrimaryWritesNoFontLine() throws {
        defaults.set("Apple SD Gothic Neo", forKey: TerminalSettingsOverride.fallbackFontFamilyKey)
        defaults.set(16.0, forKey: TerminalSettingsOverride.fontSizeKey)
        let lines = try XCTUnwrap(TerminalSettingsOverride.configLines(defaults: defaults, mode: .dark))
        XCTAssertEqual(fontFamilyLines(lines), [])
        XCTAssertEqual(defaults.string(forKey: TerminalSettingsOverride.fallbackFontFamilyKey), "Apple SD Gothic Neo")
    }

    // MARK: - Fallback font language sections

    func test_languageIDs_dropsEnglishAndMapsChinese() {
        XCTAssertEqual(FallbackFontLanguages.languageIDs(preferredLanguages: ["en-US", "ko-KR", "ja-JP"]), ["ko", "ja"])
        XCTAssertEqual(FallbackFontLanguages.languageIDs(preferredLanguages: ["zh-Hans-CN", "zh-TW", "zh-HK"]), ["zh-Hans", "zh-Hant"])
        XCTAssertEqual(FallbackFontLanguages.languageIDs(preferredLanguages: ["en-US", "en-GB"]), [])
        XCTAssertEqual(FallbackFontLanguages.languageIDs(preferredLanguages: ["ko-KR", "ko"]), ["ko"])
    }

    func test_partition_movesSupportingFontsFirstKeepingOrder() {
        let support: [String: Set<String>] = [
            "Apple SD Gothic Neo": ["ko"], "Hiragino Sans": ["ja"], "Noto Sans CJK": ["ko", "ja"],
        ]
        let fonts = ["Arial", "Apple SD Gothic Neo", "Hiragino Sans", "Noto Sans CJK"]
        let split = FallbackFontLanguages.partition(fonts: fonts, supportedLanguages: support, languages: ["ko"])
        XCTAssertEqual(split.preferred, ["Apple SD Gothic Neo", "Noto Sans CJK"])
        XCTAssertEqual(split.rest, ["Arial", "Hiragino Sans"])
    }

    func test_partition_noLanguagesLeavesEverythingInRest() {
        let split = FallbackFontLanguages.partition(fonts: ["A", "B"], supportedLanguages: ["A": ["ko"]], languages: [])
        XCTAssertEqual(split.preferred, [])
        XCTAssertEqual(split.rest, ["A", "B"])
    }

    func test_supportedLanguages_probesRealGlyphs() {
        let support = FallbackFontLanguages.supportedLanguages(
            families: ["Apple SD Gothic Neo", "Menlo"], languages: ["ko"]
        )
        XCTAssertEqual(support["Apple SD Gothic Neo"], ["ko"])
        XCTAssertNil(support["Menlo"])
    }

    private func fontFamilyLines(_ lines: [String]) -> [String] {
        lines.filter { $0.hasPrefix("font-family =") }
    }

    // MARK: - surface.font_resolve input validation

    func test_fontResolveInputError_textByteBounds() {
        let check = { (text: String) in
            TerminalController.fontResolveInputError(byteCount: text.utf8.count, width: 2)
        }
        XCTAssertNotNil(check(""))
        XCTAssertNil(check("한"))
        let atLimit = String(repeating: "한", count: 42) + "ab"
        XCTAssertEqual(atLimit.utf8.count, 128)
        XCTAssertNil(check(atLimit))
        XCTAssertEqual(check(atLimit + "c"), "text must be 1...128 UTF-8 bytes")
    }

    func test_fontResolveInputError_widthBounds() {
        XCTAssertNotNil(TerminalController.fontResolveInputError(byteCount: 3, width: 0))
        XCTAssertNil(TerminalController.fontResolveInputError(byteCount: 3, width: 1))
        XCTAssertNil(TerminalController.fontResolveInputError(byteCount: 3, width: 2))
        XCTAssertNotNil(TerminalController.fontResolveInputError(byteCount: 3, width: 3))
    }
}
