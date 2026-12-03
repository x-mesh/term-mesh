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

    func test_paneCursorJumpStyleDefaultsToOff() {
        XCTAssertEqual(PaneCursorJumpSettings.style(defaults: defaults), .off)
        defaults.set("trail", forKey: PaneCursorJumpSettings.styleKey)
        XCTAssertEqual(PaneCursorJumpSettings.style(defaults: defaults), .trail)
        defaults.set("sparkle", forKey: PaneCursorJumpSettings.styleKey)
        XCTAssertEqual(PaneCursorJumpSettings.style(defaults: defaults), .off)
        // UserDefaults stores the raw value; renaming a case must not reset a choice.
        XCTAssertEqual(
            PaneCursorJumpStyle.allCases.map(\.rawValue),
            ["off", "trail", "lightning", "light", "rainbow", "comet", "elastic", "sparks", "cardEdge", "cardRelay"]
        )
    }

    func test_paneCursorJumpCometArcsLeftOfTravelAndEndsOnBothCursors() {
        let start = CGPoint(x: 0, y: 0)
        let end = CGPoint(x: 400, y: 0)
        let arc = PaneCursorJumpGeometry.cometArc(from: start, to: end)
        XCTAssertEqual(arc.first, start)
        XCTAssertEqual(arc.last, end)
        // AppKit's y grows upward, so a jump to the right arcs up.
        let control = PaneCursorJumpGeometry.cometControlPoint(from: start, to: end)
        XCTAssertEqual(control.y, 400 * PaneCursorJumpGeometry.Comet.bend, accuracy: 0.001)
        XCTAssertEqual(PaneCursorJumpGeometry.cometControlPoint(from: end, to: start).y, -control.y, accuracy: 0.001)
        // Long jumps stop bending more.
        XCTAssertEqual(
            PaneCursorJumpGeometry.cometControlPoint(from: start, to: CGPoint(x: 4000, y: 0)).y,
            PaneCursorJumpGeometry.Comet.maxBend,
            accuracy: 0.001
        )
        let mid = PaneCursorJumpGeometry.point(along: [start, end], fraction: 0.25)
        XCTAssertEqual(mid.x, 100, accuracy: 0.001)
    }

    func test_paneCursorJumpCometTailFollowsTheHeadThenDrains() {
        typealias Comet = PaneCursorJumpGeometry.Comet
        let length: CGFloat = 0.38
        XCTAssertEqual(PaneCursorJumpGeometry.cometStroke(time: 0, length: length).end, 0, accuracy: 0.0001)
        let landed = PaneCursorJumpGeometry.cometStroke(time: Comet.duration, length: length)
        XCTAssertEqual(landed.end, 1, accuracy: 0.0001)
        XCTAssertEqual(landed.start, 1 - length, accuracy: 0.0001)
        let drained = PaneCursorJumpGeometry.cometStroke(time: Comet.duration + Comet.tailDrain, length: length)
        XCTAssertEqual(drained.start, 1, accuracy: 0.0001)
        for step in 0...40 {
            let stroke = PaneCursorJumpGeometry.cometStroke(time: Double(step) / 40 * 0.5, length: length)
            XCTAssertLessThanOrEqual(stroke.start, stroke.end)
            XCTAssertLessThanOrEqual(stroke.end - stroke.start, length + 0.0001)
        }
    }

    func test_paneCursorJumpElasticLeadsWithItsFrontAndSettlesOnTheCell() {
        let from = CGRect(x: 0, y: 0, width: 8, height: 16)
        let to = CGRect(x: 400, y: -200, width: 8, height: 16)
        let begin = PaneCursorJumpGeometry.elasticEnds(from: from, to: to, progress: 0)
        XCTAssertEqual(begin.head, from)
        XCTAssertEqual(begin.tail, from)
        let middle = PaneCursorJumpGeometry.elasticEnds(from: from, to: to, progress: 0.4)
        XCTAssertGreaterThan(middle.head.minX, middle.tail.minX)
        let end = PaneCursorJumpGeometry.elasticEnds(from: from, to: to, progress: 1)
        XCTAssertEqual(end.head, to)
        XCTAssertEqual(end.tail, to)
        XCTAssertEqual(PaneCursorJumpGeometry.elasticSettleRect(to, progress: 0), to)
        XCTAssertEqual(PaneCursorJumpGeometry.elasticSettleRect(to, progress: 1), to)
        let bulge = PaneCursorJumpGeometry.elasticSettleRect(to, progress: 0.3)
        XCTAssertGreaterThan(bulge.width, to.width)
        XCTAssertEqual(bulge.midX, to.midX, accuracy: 0.001)
        XCTAssertEqual(bulge.width * bulge.height, to.width * to.height * sqrt(bulge.width / to.width), accuracy: 0.01)
    }

    func test_paneCursorJumpSparksLandingWaitsForTheLastSpark() {
        let landing = PaneCursorJumpGeometry.landingTime(.sparks)
        for seed: UInt64 in [0, 3, 4, 99, .max] {
            for spark in PaneCursorJumpGeometry.sparks(seed: seed) {
                XCTAssertLessThanOrEqual(spark.delay + spark.duration, landing + 0.000_001)
            }
        }
    }

    func test_paneCursorJumpSparksAreSeededAndLandOnTheCursor() {
        let sparks = PaneCursorJumpGeometry.sparks(seed: 3)
        XCTAssertEqual(sparks.count, PaneCursorJumpGeometry.Sparks.count)
        XCTAssertEqual(sparks, PaneCursorJumpGeometry.sparks(seed: 3))
        XCTAssertNotEqual(sparks, PaneCursorJumpGeometry.sparks(seed: 4))
        let start = CGPoint(x: 10, y: 20)
        let end = CGPoint(x: 300, y: 220)
        for spark in sparks {
            let first = PaneCursorJumpGeometry.sparkPosition(spark, from: start, to: end, progress: 0)
            let last = PaneCursorJumpGeometry.sparkPosition(spark, from: start, to: end, progress: 1)
            XCTAssertEqual(first.x, start.x, accuracy: 0.001)
            XCTAssertEqual(first.y, start.y, accuracy: 0.001)
            XCTAssertEqual(last.x, end.x, accuracy: 0.001)
            XCTAssertEqual(last.y, end.y, accuracy: 0.001)
        }
        XCTAssertTrue(sparks.contains { $0.amplitude > 0 } && sparks.contains { $0.amplitude < 0 })
    }

    func test_paneCursorJumpCardRelayRunsRoundTheOldCardAndCrossesWhereTheyFace() {
        let gap: CGFloat = 6
        let source = CGRect(x: 0, y: 0, width: 400, height: 300)
        let destination = CGRect(x: 400 + gap, y: 0, width: 300, height: 300)
        let (first, second) = PaneCursorJumpGeometry.cardRelayRoutes(from: source, to: destination, cornerRadius: 10)
        // Both start on the old card's far (left) side.
        XCTAssertEqual(first.first, second.first)
        XCTAssertEqual(first.first?.x ?? 0, source.minX + 0.5, accuracy: 1)
        // Both end on the new card's far (right) side, at the same point.
        XCTAssertEqual(first.last?.x ?? 0, destination.maxX - 0.5, accuracy: 1)
        XCTAssertEqual(second.last?.x ?? 0, destination.maxX - 0.5, accuracy: 1)
        for route in [first, second] {
            // Each crosses the gap once, between the facing edges.
            let crossings = zip(route, route.dropFirst()).filter { ($0.x < 400) != ($1.x < 400) }
            XCTAssertEqual(crossings.count, 1, "\(route)")
            XCTAssertTrue(crossings.allSatisfy { abs($0.0.x - $0.1.x) <= gap + 1 })
        }
        // Each keeps its screen direction: the one rising on the old card's
        // right edge keeps rising on the new card's left edge.
        for route in [first, second] {
            guard let cross = route.indices.dropLast().first(where: { (route[$0].x < 400) != (route[$0 + 1].x < 400) }) else { continue }
            let before = route[cross].y - route[cross - 1].y
            let after = route[cross + 2].y - route[cross + 1].y
            XCTAssertGreaterThan(before * after, 0, "\(route[cross - 1]) \(route[cross]) \(route[cross + 1]) \(route[cross + 2])")
        }
        XCTAssertEqual(PaneCursorJumpGeometry.playableStyle(.cardRelay, hasSourceCard: false, hasCard: true), .cardEdge)
        XCTAssertEqual(PaneCursorJumpGeometry.playableStyle(.cardRelay, hasSourceCard: true, hasCard: false), .trail)
        XCTAssertEqual(PaneCursorJumpGeometry.playableStyle(.cardRelay, hasSourceCard: true, hasCard: true), .cardRelay)
    }

    func test_paneCursorJumpCardEdgeStartsFacingTheOldCursorAndMeetsOpposite() {
        let card = CGRect(x: 500, y: 0, width: 400, height: 300)
        let source = CGPoint(x: 100, y: 150)
        let (forward, backward) = PaneCursorJumpGeometry.cardEdgeHalves(card: card, cornerRadius: 10, toward: source)
        XCTAssertEqual(forward.first, backward.first)
        XCTAssertEqual(forward.last, backward.last)
        // The light starts on the left edge, the one facing the old cursor,
        // and the halves meet on the right edge.
        XCTAssertEqual(forward.first?.x ?? 0, card.minX + 0.5, accuracy: 0.001)
        XCTAssertEqual(forward.last?.x ?? 0, card.maxX - 0.5, accuracy: 1)
        let outline = PaneCursorJumpGeometry.cardOutline(card, cornerRadius: 10)
        XCTAssertEqual(forward.count + backward.count, outline.count + 2)
        XCTAssertTrue(outline.allSatisfy { card.insetBy(dx: -0.01, dy: -0.01).contains($0) })
    }

    func test_paneCursorJumpLightningKeepsItsEndsAndStaysNearTheLine() {
        let start = CGPoint(x: 0, y: 0)
        let end = CGPoint(x: 400, y: 0)
        let bolt = PaneCursorJumpGeometry.lightningBolt(from: start, to: end, seed: 7)
        XCTAssertEqual(bolt.count, 33)
        XCTAssertEqual(bolt.first, start)
        XCTAssertEqual(bolt.last, end)
        // Each pass halves the reach, so the sum bounds how far a point strays.
        let bound = 400 * PaneCursorJumpGeometry.lightningJaggedness * 2
        XCTAssertTrue(bolt.allSatisfy { abs($0.y) <= bound }, "\(bolt)")
        XCTAssertTrue(bolt.contains { $0.y != 0 })
        XCTAssertEqual(bolt, PaneCursorJumpGeometry.lightningBolt(from: start, to: end, seed: 7))
        XCTAssertNotEqual(bolt, PaneCursorJumpGeometry.lightningBolt(from: start, to: end, seed: 8))
    }

    func test_paneCursorJumpRainbowRunsFromOldCursorToNew() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        let axis = PaneCursorJumpGeometry.gradientAxis(from: CGPoint(x: 20, y: 90), to: CGPoint(x: 180, y: 10), in: bounds)
        XCTAssertEqual(axis.0.x, 0.1, accuracy: 0.0001)
        XCTAssertEqual(axis.0.y, 0.9, accuracy: 0.0001)
        XCTAssertEqual(axis.1.x, 0.9, accuracy: 0.0001)
        XCTAssertEqual(axis.1.y, 0.1, accuracy: 0.0001)
    }

    func test_paneCursorJumpTrailStartsThinAndLandsCursorSized() {
        let from = CGRect(x: 10, y: 10, width: 8, height: 16)
        let to = CGRect(x: 400, y: 10, width: 8, height: 16)
        let hull = PaneCursorJumpGeometry.trailHull(from: from, to: to)
        for corner in [CGPoint(x: 400, y: 10), CGPoint(x: 408, y: 10), CGPoint(x: 408, y: 26), CGPoint(x: 400, y: 26)] {
            XCTAssertTrue(hull.contains(corner), "\(corner)")
        }
        // At the old cursor the trail is a single point.
        XCTAssertEqual(hull.filter { $0.x < 20 }, [CGPoint(x: 14, y: 18)])
        XCTAssertEqual(hull.count, 5)
        XCTAssertEqual(PaneCursorJumpGeometry.startRect(from: from, to: to).midX, from.midX, accuracy: 0.001)
    }

    func test_paneCursorJumpLandsAsWideAsTheCursorCell() {
        let from = CGRect(x: 0, y: 0, width: 8, height: 16)
        // Sideways: the cursor's height. Straight down: its width.
        XCTAssertEqual(PaneCursorJumpGeometry.landingWidth(from: from, to: from.offsetBy(dx: 400, dy: 0)), 16, accuracy: 0.001)
        XCTAssertEqual(PaneCursorJumpGeometry.landingWidth(from: from, to: from.offsetBy(dx: 0, dy: -300)), 8, accuracy: 0.001)
        // Whatever the direction, the shape covers the whole cell, overlap included.
        for to in [from.offsetBy(dx: 400, dy: 0), from.offsetBy(dx: -400, dy: 0), from.offsetBy(dx: 300, dy: 400)] {
            let path = PaneCursorJumpGeometry.landingRibbon([CGPoint(x: from.midX, y: from.midY), CGPoint(x: to.midX, y: to.midY)], from: from, to: to)
            for point in [CGPoint(x: to.midX, y: to.midY), CGPoint(x: to.minX + 1, y: to.minY + 1), CGPoint(x: to.maxX - 1, y: to.maxY - 1)] {
                XCTAssertTrue(path.contains(point), "\(to) \(point)")
            }
        }
    }

    func test_paneCursorJumpRibbonWidensTowardTheCursor() {
        let ribbon = PaneCursorJumpGeometry.taperedRibbon(
            [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 200, y: 0)], startWidth: 2, endWidth: 8
        )
        XCTAssertEqual(ribbon.count, 6)
        XCTAssertEqual(ribbon[0].y - ribbon[5].y, 2, accuracy: 0.001)
        XCTAssertEqual(ribbon[1].y - ribbon[4].y, 5, accuracy: 0.001)
        XCTAssertEqual(ribbon[2].y - ribbon[3].y, 8, accuracy: 0.001)
    }

    func test_paneCursorJumpBeamGrowsFromOldCursorThenRetractsIntoNew() {
        let from = CGRect(x: 0, y: 0, width: 8, height: 16)
        let to = CGRect(x: 400, y: 0, width: 8, height: 16)
        func box(_ t: CGFloat) -> CGRect {
            PaneCursorJumpGeometry.beamRevealPath(from: from, to: to, progress: t, headShare: 0.5).boundingBoxOfPath
        }
        XCTAssertLessThan(box(0).width, 3)
        XCTAssertLessThan(box(0.1).maxX, box(0.4).maxX)
        XCTAssertTrue(box(0.5).contains(CGPoint(x: 4, y: 8)) && box(0.5).contains(CGPoint(x: 404, y: 8)))
        XCTAssertGreaterThan(box(0.75).minX, box(0.6).minX)
        XCTAssertTrue(box(1).isEmpty)
    }

    func test_paneCursorJumpTrailRetractsIntoNewCursor() {
        let from = CGRect(x: 0, y: 0, width: 8, height: 16)
        let to = CGRect(x: 300, y: 400, width: 8, height: 16)
        XCTAssertEqual(PaneCursorJumpGeometry.revealDistance(from: from, to: to, progress: 0), 500, accuracy: 0.001)
        XCTAssertEqual(PaneCursorJumpGeometry.revealDistance(from: from, to: to, progress: 1), 0, accuracy: 0.001)
        let samples = stride(from: 0.0, through: 1.0, by: 0.1).map {
            PaneCursorJumpGeometry.revealDistance(from: from, to: to, progress: CGFloat($0))
        }
        XCTAssertEqual(samples, samples.sorted(by: >))
        XCTAssertTrue(PaneCursorJumpGeometry.revealPath(from: from, to: to, progress: 1).boundingBoxOfPath.isEmpty)
    }

    func test_paneCursorJumpArrivalFollowsCursorEffect() {
        XCTAssertEqual(PaneCursorJumpArrival(effect: nil), .none)
        for effect in [CursorEffect.trail, .warp, .sweep, .tail] {
            XCTAssertEqual(PaneCursorJumpArrival(effect: effect), .none, "\(effect)")
        }
        for effect in [CursorEffect.pulse, .ripple, .sonicBoom] {
            XCTAssertEqual(PaneCursorJumpArrival(effect: effect), .ring, "\(effect)")
        }
        for effect in [CursorEffect.rippleRectangle, .rectangleBoom] {
            XCTAssertEqual(PaneCursorJumpArrival(effect: effect), .rectangle, "\(effect)")
        }
        defaults.set(CursorEffect.sonicBoom.rawValue, forKey: TerminalSettingsOverride.cursorEffectKey)
        XCTAssertEqual(PaneCursorJumpArrival.current(defaults: defaults), .ring)
    }

    func test_paneCursorJumpArrivalGrowsFromTheCursor() throws {
        let cell = CGRect(x: 100, y: 200, width: 10, height: 20)
        XCTAssertNil(PaneCursorJumpGeometry.arrivalPath(.none, at: cell, progress: 0))
        for kind in [PaneCursorJumpArrival.ring, .rectangle] {
            let start = try XCTUnwrap(PaneCursorJumpGeometry.arrivalPath(kind, at: cell, progress: 0)).boundingBoxOfPath
            let end = try XCTUnwrap(PaneCursorJumpGeometry.arrivalPath(kind, at: cell, progress: 1)).boundingBoxOfPath
            XCTAssertTrue(start.contains(CGPoint(x: cell.midX, y: cell.midY)), "\(kind)")
            XCTAssertGreaterThan(end.width, start.width, "\(kind)")
            XCTAssertEqual(end.midX, cell.midX, accuracy: 0.001)
        }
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
