import XCTest
import AppKit
import Observation

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class GhosttyConfigTests: XCTestCase {
    private struct RGB: Equatable {
        let red: Int
        let green: Int
        let blue: Int
    }

    func testCodexWrapperKeepsPaneIdentityOutOfTheSharedDaemon() async throws {
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let wrapper = sourceRoot.appendingPathComponent("Resources/bin/codex")
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-codex-wrapper-\(UUID().uuidString)")
        let realDir = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let real = realDir.appendingPathComponent("codex")
        try "#!/bin/sh\nprintf '%s\\n' \"$@\"\n".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: real.path)

        let output = try await ProcessRun.capture(
            executable: wrapper.path,
            arguments: ["exec", "task"],
            environment: [
                "PATH": realDir.path + ":/usr/bin:/bin",
                "TERMMESH_SURFACE_ID": "surface-1",
            ],
            timeout: 10
        )

        XCTAssertEqual(output.status, 0, output.stderrText)
        XCTAssertEqual(output.stdoutText.split(separator: "\n").map(String.init), [
            "--no-daemon", "exec", "task"
        ])
    }

    func testPeerRelayTerminalLinkRoutesEmbeddedBrowserTargetExternally() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/relay-link"))

        XCTAssertEqual(
            routeTerminalOpenURLTarget(.embeddedBrowser(url), context: .peerRelay),
            .external(url)
        )
    }

    func testStandardTerminalLinkPreservesEmbeddedBrowserTarget() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/local-link"))
        let target = TerminalOpenURLTarget.embeddedBrowser(url)

        XCTAssertEqual(
            routeTerminalOpenURLTarget(target, context: .standard),
            target
        )
    }

    func testPeerRelayTerminalLinkKeepsExternalTargetExternal() throws {
        let url = try XCTUnwrap(URL(string: "mailto:support@example.com"))

        XCTAssertEqual(
            routeTerminalOpenURLTarget(.external(url), context: .peerRelay),
            .external(url)
        )
    }

    func testGhosttyOpenURLDecodingHonorsExplicitLengthWithoutNullTerminator() {
        let expected = "https://example.com/relay-link"
        let bytes = Array((expected + "-trailing-memory").utf8)

        let decoded = bytes.withUnsafeBytes { rawBuffer -> String? in
            guard let baseAddress = rawBuffer.baseAddress else { return nil }
            return decodeGhosttyOpenURL(
                baseAddress.assumingMemoryBound(to: CChar.self),
                length: UInt(expected.utf8.count)
            )
        }

        XCTAssertEqual(decoded, expected)
    }

    func testResolveThemeNamePrefersLightEntryForPairedTheme() {
        let resolved = GhosttyConfig.resolveThemeName(
            from: "light:Builtin Solarized Light,dark:Builtin Solarized Dark",
            preferredColorScheme: .light
        )

        XCTAssertEqual(resolved, "Builtin Solarized Light")
    }

    func testResolveThemeNamePrefersDarkEntryForPairedTheme() {
        let resolved = GhosttyConfig.resolveThemeName(
            from: "light:Builtin Solarized Light,dark:Builtin Solarized Dark",
            preferredColorScheme: .dark
        )

        XCTAssertEqual(resolved, "Builtin Solarized Dark")
    }

    func testThemeNameCandidatesIncludeBuiltinAliasForms() {
        let candidates = GhosttyConfig.themeNameCandidates(from: "Builtin Solarized Light")
        XCTAssertEqual(candidates.first, "Builtin Solarized Light")
        XCTAssertTrue(candidates.contains("Solarized Light"))
        XCTAssertTrue(candidates.contains("iTerm2 Solarized Light"))
    }

    func testThemeNameCandidatesMapSolarizedDarkToITerm2Alias() {
        let candidates = GhosttyConfig.themeNameCandidates(from: "Builtin Solarized Dark")
        XCTAssertTrue(candidates.contains("Solarized Dark"))
        XCTAssertTrue(candidates.contains("iTerm2 Solarized Dark"))
    }

    func testThemeSearchPathsIncludeXDGDataDirsThemes() {
        let pathA = "/tmp/term-mesh-theme-a"
        let pathB = "/tmp/term-mesh-theme-b"
        let paths = GhosttyConfig.themeSearchPaths(
            forThemeName: "Solarized Light",
            environment: ["XDG_DATA_DIRS": "\(pathA):\(pathB)"],
            bundleResourceURL: nil
        )

        XCTAssertTrue(paths.contains("\(pathA)/ghostty/themes/Solarized Light"))
        XCTAssertTrue(paths.contains("\(pathB)/ghostty/themes/Solarized Light"))
    }

    func testLoadThemeResolvesPairedThemeValueByColorScheme() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-ghostty-theme-pair-\(UUID().uuidString)")
        let themesDir = root.appendingPathComponent("themes")
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        background = #fdf6e3
        foreground = #657b83
        """.write(
            to: themesDir.appendingPathComponent("Light Theme"),
            atomically: true,
            encoding: .utf8
        )

        try """
        background = #002b36
        foreground = #93a1a1
        """.write(
            to: themesDir.appendingPathComponent("Dark Theme"),
            atomically: true,
            encoding: .utf8
        )

        var lightConfig = GhosttyConfig()
        lightConfig.loadTheme(
            "light:Light Theme,dark:Dark Theme",
            environment: ["GHOSTTY_RESOURCES_DIR": root.path],
            bundleResourceURL: nil,
            preferredColorScheme: .light
        )
        XCTAssertEqual(rgb255(lightConfig.backgroundColor), RGB(red: 253, green: 246, blue: 227))

        var darkConfig = GhosttyConfig()
        darkConfig.loadTheme(
            "light:Light Theme,dark:Dark Theme",
            environment: ["GHOSTTY_RESOURCES_DIR": root.path],
            bundleResourceURL: nil,
            preferredColorScheme: .dark
        )
        XCTAssertEqual(rgb255(darkConfig.backgroundColor), RGB(red: 0, green: 43, blue: 54))
    }

    func testLoadThemeResolvesBuiltinAliasFromGhosttyResourcesDir() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-ghostty-themes-\(UUID().uuidString)")
        let themesDir = root.appendingPathComponent("themes")
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let themePath = themesDir.appendingPathComponent("Solarized Light")
        let themeContents = """
        background = #fdf6e3
        foreground = #657b83
        """
        try themeContents.write(to: themePath, atomically: true, encoding: .utf8)

        var config = GhosttyConfig()
        config.loadTheme(
            "Builtin Solarized Light",
            environment: ["GHOSTTY_RESOURCES_DIR": root.path],
            bundleResourceURL: nil
        )

        XCTAssertEqual(rgb255(config.backgroundColor), RGB(red: 253, green: 246, blue: 227))
    }

    func testResolvedLoadsThemeNamedByTheLastLayer() {
        var appliedThemes: [String] = []
        let config = GhosttyConfig.resolved(fromLayers: [
            "theme = User Theme",
            "theme = Settings Theme",
        ]) { config, themeName in
            appliedThemes.append(themeName)
            config.parse("background = #0d1117")
        }

        XCTAssertEqual(appliedThemes, ["Settings Theme"])
        XCTAssertEqual(config.theme, "Settings Theme")
        XCTAssertEqual(rgb255(config.backgroundColor), RGB(red: 13, green: 17, blue: 23))
    }

    func testResolvedLetsALayerColorWinOverTheTheme() {
        let config = GhosttyConfig.resolved(fromLayers: [
            "background = #123456",
            "theme = Some Theme",
        ]) { config, _ in
            config.parse("background = #0d1117\nforeground = #e6edf3")
        }

        XCTAssertEqual(rgb255(config.backgroundColor), RGB(red: 18, green: 52, blue: 86))
        XCTAssertEqual(rgb255(config.foregroundColor), RGB(red: 230, green: 237, blue: 243))
    }

    func testResourcesDirectoryPrefersBundledThemesOverInheritedDirectory() {
        let bundled = "/App.app/Contents/Resources/ghostty"
        let existing: Set<String> = [bundled, bundled + "/themes", GhosttyEnvironment.ghosttyAppResourcesDirectory]

        XCTAssertEqual(
            GhosttyEnvironment.resourcesDirectory(
                inherited: GhosttyEnvironment.ghosttyAppResourcesDirectory,
                bundled: bundled,
                fileExists: existing.contains
            ),
            bundled
        )
    }

    func testResourcesDirectoryFallsBackWhenBundleHasNoThemes() {
        let bundled = "/App.app/Contents/Resources/ghostty"
        let inherited = "/custom/ghostty"

        XCTAssertEqual(
            GhosttyEnvironment.resourcesDirectory(inherited: inherited, bundled: bundled, fileExists: { _ in false }),
            inherited
        )
        XCTAssertEqual(
            GhosttyEnvironment.resourcesDirectory(
                inherited: nil,
                bundled: bundled,
                fileExists: { $0 == GhosttyEnvironment.ghosttyAppResourcesDirectory || $0 == bundled }
            ),
            GhosttyEnvironment.ghosttyAppResourcesDirectory
        )
        XCTAssertEqual(
            GhosttyEnvironment.resourcesDirectory(inherited: "", bundled: bundled, fileExists: { $0 == bundled }),
            bundled
        )
        XCTAssertNil(
            GhosttyEnvironment.resourcesDirectory(inherited: nil, bundled: nil, fileExists: { _ in false })
        )
    }

    func testLegacyConfigFallbackUsesLegacyFileWhenConfigGhosttyIsEmpty() {
        XCTAssertTrue(
            GhosttyApp.shouldLoadLegacyGhosttyConfig(
                newConfigFileSize: 0,
                legacyConfigFileSize: 42
            )
        )
    }

    func testLegacyConfigFallbackSkipsWhenNewFileMissingOrLegacyEmpty() {
        XCTAssertFalse(
            GhosttyApp.shouldLoadLegacyGhosttyConfig(
                newConfigFileSize: nil,
                legacyConfigFileSize: 42
            )
        )
        XCTAssertFalse(
            GhosttyApp.shouldLoadLegacyGhosttyConfig(
                newConfigFileSize: 10,
                legacyConfigFileSize: 42
            )
        )
        XCTAssertFalse(
            GhosttyApp.shouldLoadLegacyGhosttyConfig(
                newConfigFileSize: 0,
                legacyConfigFileSize: 0
            )
        )
        XCTAssertFalse(
            GhosttyApp.shouldLoadLegacyGhosttyConfig(
                newConfigFileSize: 0,
                legacyConfigFileSize: nil
            )
        )
    }

    func testDefaultBackgroundUpdateScopePrioritizesSurfaceOverAppAndUnscoped() {
        XCTAssertTrue(
            GhosttyApp.shouldApplyDefaultBackgroundUpdate(
                currentScope: .unscoped,
                incomingScope: .app
            )
        )
        XCTAssertTrue(
            GhosttyApp.shouldApplyDefaultBackgroundUpdate(
                currentScope: .app,
                incomingScope: .surface
            )
        )
        XCTAssertTrue(
            GhosttyApp.shouldApplyDefaultBackgroundUpdate(
                currentScope: .surface,
                incomingScope: .surface
            )
        )
        XCTAssertFalse(
            GhosttyApp.shouldApplyDefaultBackgroundUpdate(
                currentScope: .surface,
                incomingScope: .app
            )
        )
        XCTAssertFalse(
            GhosttyApp.shouldApplyDefaultBackgroundUpdate(
                currentScope: .surface,
                incomingScope: .unscoped
            )
        )
    }

    func testClaudeCodeIntegrationDefaultsToEnabledWhenUnset() {
        let suiteName = "term-mesh.tests.claude-hooks.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated user defaults suite")
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        defaults.removeObject(forKey: ClaudeCodeIntegrationSettings.hooksEnabledKey)
        XCTAssertTrue(ClaudeCodeIntegrationSettings.hooksEnabled(defaults: defaults))
    }

    func testClaudeCodeIntegrationRespectsStoredPreference() {
        let suiteName = "term-mesh.tests.claude-hooks.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Failed to create isolated user defaults suite")
            return
        }
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        defaults.set(true, forKey: ClaudeCodeIntegrationSettings.hooksEnabledKey)
        XCTAssertTrue(ClaudeCodeIntegrationSettings.hooksEnabled(defaults: defaults))

        defaults.set(false, forKey: ClaudeCodeIntegrationSettings.hooksEnabledKey)
        XCTAssertFalse(ClaudeCodeIntegrationSettings.hooksEnabled(defaults: defaults))
    }

    func testClaudePluginDirsAddsThisBundlePlugin() {
        let bundle = "/Applications/term-mesh DEV.app/Contents/Resources/claude-plugin"
        XCTAssertEqual(
            TerminalSurface.claudePluginDirs(inherited: nil, bundlePluginPath: bundle, hooksEnabled: true),
            bundle
        )
        XCTAssertEqual(
            TerminalSurface.claudePluginDirs(inherited: "/u/plugins", bundlePluginPath: bundle, hooksEnabled: true),
            "/u/plugins:\(bundle)"
        )
        XCTAssertEqual(
            TerminalSurface.claudePluginDirs(inherited: bundle, bundlePluginPath: bundle, hooksEnabled: true),
            bundle
        )
    }

    func testClaudePluginDirsDropsAnotherTermMeshBundlePlugin() {
        let bundle = "/tmp/tagged/term-mesh DEV x.app/Contents/Resources/claude-plugin"
        let prod = "/Applications/term-mesh.app/Contents/Resources/claude-plugin"
        let isTermMesh: (String) -> Bool = { $0 == prod }
        XCTAssertEqual(
            TerminalSurface.claudePluginDirs(
                inherited: "\(prod)::/u/p", bundlePluginPath: bundle, hooksEnabled: true,
                isTermMeshPlugin: isTermMesh
            ),
            "/u/p:\(bundle)"
        )
        XCTAssertEqual(
            TerminalSurface.claudePluginDirs(
                inherited: prod, bundlePluginPath: bundle, hooksEnabled: false,
                isTermMeshPlugin: isTermMesh
            ),
            ""
        )
    }

    func testClaudePluginDirsKeepsAnotherAppsPluginAtTheSameBundlePath() {
        let bundle = "/Applications/term-mesh.app/Contents/Resources/claude-plugin"
        let other = "/Applications/OtherTool.app/Contents/Resources/claude-plugin"
        XCTAssertEqual(
            TerminalSurface.claudePluginDirs(
                inherited: other, bundlePluginPath: bundle, hooksEnabled: true,
                isTermMeshPlugin: { _ in false }
            ),
            "\(other):\(bundle)"
        )
    }

    func testIsTermMeshClaudePluginReadsTheManifestName() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-plugin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func plugin(_ name: String, manifest: String?) throws -> String {
            let dir = root.appendingPathComponent(name)
            let meta = dir.appendingPathComponent(".claude-plugin")
            try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
            if let manifest {
                try manifest.write(to: meta.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
            }
            return dir.path
        }
        XCTAssertTrue(TerminalSurface.isTermMeshClaudePlugin(at: try plugin("a", manifest: #"{"name":"term-mesh"}"#)))
        XCTAssertFalse(TerminalSurface.isTermMeshClaudePlugin(at: try plugin("b", manifest: #"{"name":"other"}"#)))
        XCTAssertFalse(TerminalSurface.isTermMeshClaudePlugin(at: try plugin("c", manifest: "not json")))
        XCTAssertFalse(TerminalSurface.isTermMeshClaudePlugin(at: try plugin("d", manifest: nil)))
        XCTAssertFalse(TerminalSurface.isTermMeshClaudePlugin(at: root.appendingPathComponent("missing").path))
        let big = try plugin("e", manifest: #"{"name":"term-mesh","pad":""#
            + String(repeating: "x", count: 70 * 1024) + #""}"#)
        XCTAssertFalse(TerminalSurface.isTermMeshClaudePlugin(at: big))
        let fifoDir = root.appendingPathComponent("f/.claude-plugin")
        try FileManager.default.createDirectory(at: fifoDir, withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(fifoDir.appendingPathComponent("plugin.json").path, 0o600), 0)
        XCTAssertFalse(TerminalSurface.isTermMeshClaudePlugin(at: root.appendingPathComponent("f").path))
    }

    func testClaudePluginDirsWhenIntegrationIsOff() {
        let bundle = "/Applications/term-mesh.app/Contents/Resources/claude-plugin"
        XCTAssertNil(
            TerminalSurface.claudePluginDirs(inherited: nil, bundlePluginPath: bundle, hooksEnabled: false)
        )
        XCTAssertEqual(
            TerminalSurface.claudePluginDirs(inherited: "/u/p", bundlePluginPath: bundle, hooksEnabled: false),
            "/u/p"
        )
        XCTAssertNil(
            TerminalSurface.claudePluginDirs(inherited: nil, bundlePluginPath: nil, hooksEnabled: true)
        )
    }

    private func rgb255(_ color: NSColor) -> RGB {
        let srgb = color.usingColorSpace(.sRGB)!
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        srgb.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return RGB(
            red: Int(round(red * 255)),
            green: Int(round(green * 255)),
            blue: Int(round(blue * 255))
        )
    }
}

final class WorkspaceChromeThemeTests: XCTestCase {
    func testResolvedChromeColorsUsesLightGhosttyBackground() {
        guard let backgroundColor = NSColor(hex: "#FDF6E3") else {
            XCTFail("Expected valid test color")
            return
        }

        let colors = Workspace.resolvedChromeColors(from: backgroundColor)
        XCTAssertEqual(colors.backgroundHex, "#FDF6E3")
        XCTAssertNil(colors.borderHex)
    }

    func testResolvedChromeColorsUsesDarkGhosttyBackground() {
        guard let backgroundColor = NSColor(hex: "#272822") else {
            XCTFail("Expected valid test color")
            return
        }

        let colors = Workspace.resolvedChromeColors(from: backgroundColor)
        XCTAssertEqual(colors.backgroundHex, "#272822")
        XCTAssertNil(colors.borderHex)
    }

    func testResolvedChromeColorsUsesExplicitSplitDividerColor() {
        var config = GhosttyConfig()
        config.backgroundColor = NSColor(hex: "#272822")!
        config.splitDividerColor = NSColor(hex: "#5A6370")!

        let colors = Workspace.resolvedChromeColors(from: config)
        XCTAssertEqual(colors.backgroundHex, "#272822")
        XCTAssertEqual(colors.borderHex, "#5A6370")
    }
}

final class WorkspaceAppearanceConfigResolutionTests: XCTestCase {
    func testAppearanceConfigCacheLoadsOnceAndUsesStoredRefresh() {
        let cache = WorkspaceAppearanceConfigCache()
        var loadCount = 0
        var initial = GhosttyConfig()
        initial.fontSize = 13

        XCTAssertEqual(cache.snapshot {
            loadCount += 1
            return initial
        }.fontSize, 13)
        XCTAssertEqual(cache.snapshot {
            loadCount += 1
            var unexpected = GhosttyConfig()
            unexpected.fontSize = 99
            return unexpected
        }.fontSize, 13)
        XCTAssertEqual(loadCount, 1)

        var refreshed = GhosttyConfig()
        refreshed.fontSize = 17
        cache.store(refreshed)

        XCTAssertEqual(cache.snapshot {
            XCTFail("Stored refresh should satisfy future state initializers")
            return GhosttyConfig()
        }.fontSize, 17)
    }

    func testResolvedAppearanceConfigPrefersGhosttyRuntimeBackgroundOverLoadedConfig() {
        guard let loadedBackground = NSColor(hex: "#112233"),
              let runtimeBackground = NSColor(hex: "#FDF6E3"),
              let loadedForeground = NSColor(hex: "#ABCDEF") else {
            XCTFail("Expected valid test colors")
            return
        }

        var loaded = GhosttyConfig()
        loaded.backgroundColor = loadedBackground
        loaded.foregroundColor = loadedForeground
        loaded.unfocusedSplitOpacity = 0.42

        let resolved = WorkspaceContentView.resolveGhosttyAppearanceConfig(
            loadConfig: { loaded },
            defaultBackground: { runtimeBackground }
        )

        XCTAssertEqual(resolved.backgroundColor.hexString(), "#FDF6E3")
        XCTAssertEqual(resolved.foregroundColor.hexString(), "#ABCDEF")
        XCTAssertEqual(resolved.unfocusedSplitOpacity, 0.42, accuracy: 0.0001)
    }

    func testResolvedAppearanceConfigPrefersExplicitBackgroundOverride() {
        guard let loadedBackground = NSColor(hex: "#112233"),
              let runtimeBackground = NSColor(hex: "#FDF6E3"),
              let explicitOverride = NSColor(hex: "#272822") else {
            XCTFail("Expected valid test colors")
            return
        }

        var loaded = GhosttyConfig()
        loaded.backgroundColor = loadedBackground

        let resolved = WorkspaceContentView.resolveGhosttyAppearanceConfig(
            backgroundOverride: explicitOverride,
            loadConfig: { loaded },
            defaultBackground: { runtimeBackground }
        )

        XCTAssertEqual(resolved.backgroundColor.hexString(), "#272822")
    }
}

final class TitlebarGitSnapshotCacheTests: XCTestCase {
    private var cleanMain: TitlebarGitSnapshot {
        TitlebarGitSnapshot(branch: "main", isDirty: false, dirtyCount: 0, isWorktree: false)
    }

    func testRecentSnapshotIsReusedUntilTTLExpires() {
        let cache = TitlebarGitSnapshotCache(ttl: 2, negativeTTL: 10)
        var loadCount = 0
        var results: [TitlebarGitSnapshot] = []

        cache.resolve(directory: "/tmp/repo", now: 10, load: {
            loadCount += 1
            return cleanMain
        }, completion: { results.append($0) })
        cache.resolve(directory: "/tmp/repo/", now: 11.9, load: {
            loadCount += 1
            return TitlebarGitSnapshot(branch: "unexpected", isDirty: true, dirtyCount: 1, isWorktree: false)
        }, completion: { results.append($0) })

        XCTAssertEqual(loadCount, 1)
        XCTAssertEqual(results, [cleanMain, cleanMain])

        let refreshed = TitlebarGitSnapshot(branch: "develop", isDirty: true, dirtyCount: 2, isWorktree: false)
        cache.resolve(directory: "/tmp/repo", now: 12.1, load: {
            loadCount += 1
            return refreshed
        }, completion: { results.append($0) })

        XCTAssertEqual(loadCount, 2)
        XCTAssertEqual(results.last, refreshed)
    }

    func testNegativeSnapshotUsesLongerTTL() {
        let cache = TitlebarGitSnapshotCache(ttl: 2, negativeTTL: 10)
        let missing = TitlebarGitSnapshot(branch: "", isDirty: false, dirtyCount: 0, isWorktree: false)
        var loadCount = 0
        var results: [TitlebarGitSnapshot] = []

        cache.resolve(directory: "/tmp/not-a-repo", now: 10, load: {
            loadCount += 1
            return missing
        }, completion: { results.append($0) })
        cache.resolve(directory: "/tmp/not-a-repo", now: 19.9, load: {
            loadCount += 1
            return cleanMain
        }, completion: { results.append($0) })

        XCTAssertEqual(loadCount, 1)
        XCTAssertEqual(results, [missing, missing])

        cache.resolve(directory: "/tmp/not-a-repo", now: 20.1, load: {
            loadCount += 1
            return cleanMain
        }, completion: { results.append($0) })

        XCTAssertEqual(loadCount, 2)
        XCTAssertEqual(results.last, cleanMain)
    }

    func testConcurrentRequestsForSameDirectoryJoinInFlightLoad() {
        let cache = TitlebarGitSnapshotCache(ttl: 2, negativeTTL: 10)
        let firstLoadStarted = expectation(description: "first load started")
        let bothCompleted = expectation(description: "both requests completed")
        bothCompleted.expectedFulfillmentCount = 2
        let allowFirstLoadToFinish = DispatchSemaphore(value: 0)
        let lock = NSLock()
        let expected = cleanMain
        var loadCount = 0
        var results: [TitlebarGitSnapshot] = []

        DispatchQueue.global().async {
            cache.resolve(directory: "/tmp/repo", now: 10, load: {
                lock.lock()
                loadCount += 1
                lock.unlock()
                firstLoadStarted.fulfill()
                allowFirstLoadToFinish.wait()
                return expected
            }, completion: {
                lock.lock()
                results.append($0)
                lock.unlock()
                bothCompleted.fulfill()
            })
        }
        wait(for: [firstLoadStarted], timeout: 1)

        DispatchQueue.global().async {
            cache.resolve(directory: "/tmp/repo/", now: 10.1, load: {
                XCTFail("Joined request must not start a second load")
                return expected
            }, completion: {
                lock.lock()
                results.append($0)
                lock.unlock()
                bothCompleted.fulfill()
            })
        }
        allowFirstLoadToFinish.signal()
        wait(for: [bothCompleted], timeout: 1)

        lock.lock()
        let finalLoadCount = loadCount
        let finalResults = results
        lock.unlock()
        XCTAssertEqual(finalLoadCount, 1)
        XCTAssertEqual(finalResults, [expected, expected])
    }

    func testExpiredInFlightClaimIsReplacedAndLateResultIsDiscarded() {
        let cache = TitlebarGitSnapshotCache(ttl: 2, negativeTTL: 10, inFlightTimeout: 5)
        let firstLoadStarted = expectation(description: "first load started")
        let firstLoadFinished = expectation(description: "first load finished")
        let bothCompleted = expectation(description: "both callers completed from replacement")
        bothCompleted.expectedFulfillmentCount = 2
        let releaseFirstLoad = DispatchSemaphore(value: 0)
        let replacement = TitlebarGitSnapshot(
            branch: "replacement", isDirty: true, dirtyCount: 1, isWorktree: false
        )
        let stale = TitlebarGitSnapshot(
            branch: "stale", isDirty: false, dirtyCount: 0, isWorktree: false
        )
        let lock = NSLock()
        var results: [TitlebarGitSnapshot] = []

        DispatchQueue.global().async {
            cache.resolve(directory: "/tmp/repo", now: 10, load: {
                firstLoadStarted.fulfill()
                releaseFirstLoad.wait()
                firstLoadFinished.fulfill()
                return stale
            }, completion: { snapshot in
                lock.lock()
                results.append(snapshot)
                lock.unlock()
                bothCompleted.fulfill()
            })
        }

        wait(for: [firstLoadStarted], timeout: 1)
        DispatchQueue.global().async {
            cache.resolve(directory: "/tmp/repo", now: 16, load: { replacement }) { snapshot in
                lock.lock()
                results.append(snapshot)
                lock.unlock()
                bothCompleted.fulfill()
            }
        }

        wait(for: [bothCompleted], timeout: 1)
        releaseFirstLoad.signal()
        wait(for: [firstLoadFinished], timeout: 1)
        lock.lock()
        let finalResults = results
        lock.unlock()
        XCTAssertEqual(finalResults, [replacement, replacement])
    }
}

final class TitlebarGitStatusParserTests: XCTestCase {
    func testParsesBranchAndCountsTrackedUnmergedAndUntrackedRecords() {
        let output = """
        # branch.oid abcdef
        # branch.head feature/parser
        1 .M N... 100644 100644 100644 abcdef abcdef Sources/A.swift
        2 R. N... 100644 100644 100644 abcdef abcdef R100 Sources/B.swift\tSources/C.swift
        u UU N... 100644 100644 100644 100644 abcdef abcdef abcdef Sources/D.swift
        ? Sources/New.swift
        """

        XCTAssertEqual(
            parseTitlebarGitStatusPorcelainV2(output),
            TitlebarGitStatusSnapshot(branch: "feature/parser", dirtyCount: 4)
        )
    }

    func testIgnoresHeadersAndReturnsNilForDetachedHead() {
        let output = """
        # branch.oid abcdef
        # branch.head (detached)
        # branch.upstream origin/main
        # branch.ab +1 -2
        """

        XCTAssertNil(parseTitlebarGitStatusPorcelainV2(output))
    }
}

final class TitlebarWorktreeCountCacheTests: XCTestCase {
    func testRecentCountIsReusedUntilTTLExpires() {
        let cache = TitlebarWorktreeCountCache(ttl: 2)
        var loadCount = 0
        var results: [Int] = []

        cache.resolve(directory: "/tmp/repo", now: 10, load: {
            loadCount += 1
            return 3
        }, completion: { results.append($0) })
        cache.resolve(directory: "/tmp/repo/.", now: 11, load: {
            loadCount += 1
            return 4
        }, completion: { results.append($0) })
        cache.resolve(directory: "/tmp/repo", now: 12.1, load: {
            loadCount += 1
            return 4
        }, completion: { results.append($0) })

        XCTAssertEqual(loadCount, 2)
        XCTAssertEqual(results, [3, 3, 4])
    }

    func testConcurrentRequestsForSameDirectoryJoinInFlightLoad() {
        let cache = TitlebarWorktreeCountCache(ttl: 2)
        let firstLoadStarted = expectation(description: "first load started")
        let bothCompleted = expectation(description: "both requests completed")
        bothCompleted.expectedFulfillmentCount = 2
        let allowFirstLoadToFinish = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var loadCount = 0
        var results: [Int] = []

        DispatchQueue.global().async {
            cache.resolve(directory: "/tmp/repo", now: 10, load: {
                lock.lock()
                loadCount += 1
                lock.unlock()
                firstLoadStarted.fulfill()
                allowFirstLoadToFinish.wait()
                return 5
            }, completion: { count in
                lock.lock()
                results.append(count)
                lock.unlock()
                bothCompleted.fulfill()
            })
        }

        wait(for: [firstLoadStarted], timeout: 1)
        DispatchQueue.global().async {
            cache.resolve(directory: "/tmp/repo/.", now: 10.1, load: {
                lock.lock()
                loadCount += 1
                lock.unlock()
                return 6
            }, completion: { count in
                lock.lock()
                results.append(count)
                lock.unlock()
                bothCompleted.fulfill()
            })
        }
        allowFirstLoadToFinish.signal()

        wait(for: [bothCompleted], timeout: 1)
        lock.lock()
        let finalLoadCount = loadCount
        let finalResults = results
        lock.unlock()
        XCTAssertEqual(finalLoadCount, 1)
        XCTAssertEqual(finalResults.sorted(), [5, 5])
    }
}

final class NotificationBurstCoalescerTests: XCTestCase {
    func testSignalsInSameBurstFlushOnce() {
        let coalescer = NotificationBurstCoalescer(delay: 0.01)
        let expectation = expectation(description: "flush once")
        expectation.expectedFulfillmentCount = 1
        var flushCount = 0

        DispatchQueue.main.async {
            for _ in 0..<8 {
                coalescer.signal {
                    flushCount += 1
                    expectation.fulfill()
                }
            }
        }

        wait(for: [expectation], timeout: 1.0)
        XCTAssertEqual(flushCount, 1)
    }

    func testLatestActionWinsWithinBurst() {
        let coalescer = NotificationBurstCoalescer(delay: 0.01)
        let expectation = expectation(description: "latest action flushed")
        var value = 0

        DispatchQueue.main.async {
            coalescer.signal {
                value = 1
            }
            coalescer.signal {
                value = 2
                expectation.fulfill()
            }
        }

        wait(for: [expectation], timeout: 1.0)
        XCTAssertEqual(value, 2)
    }

    func testSignalsAcrossBurstsFlushMultipleTimes() {
        let coalescer = NotificationBurstCoalescer(delay: 0.01)
        let expectation = expectation(description: "flush twice")
        expectation.expectedFulfillmentCount = 2
        var flushCount = 0

        DispatchQueue.main.async {
            coalescer.signal {
                flushCount += 1
                expectation.fulfill()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                coalescer.signal {
                    flushCount += 1
                    expectation.fulfill()
                }
            }
        }

        wait(for: [expectation], timeout: 1.0)
        XCTAssertEqual(flushCount, 2)
    }
}

final class GhosttyDefaultBackgroundNotificationDispatcherTests: XCTestCase {
    func testSignalCoalescesBurstToLatestBackground() {
        guard let dark = NSColor(hex: "#272822"),
              let light = NSColor(hex: "#FDF6E3") else {
            XCTFail("Expected valid test colors")
            return
        }

        let expectation = expectation(description: "coalesced notification")
        expectation.expectedFulfillmentCount = 1
        var postedUserInfos: [[AnyHashable: Any]] = []

        let dispatcher = GhosttyDefaultBackgroundNotificationDispatcher(
            delay: 0.01,
            postNotification: { userInfo in
                postedUserInfos.append(userInfo)
                expectation.fulfill()
            }
        )

        DispatchQueue.main.async {
            dispatcher.signal(backgroundColor: dark, opacity: 0.95, eventId: 1, source: "test.dark")
            dispatcher.signal(backgroundColor: light, opacity: 0.75, eventId: 2, source: "test.light")
        }

        wait(for: [expectation], timeout: 1.0)
        XCTAssertEqual(postedUserInfos.count, 1)
        XCTAssertEqual(
            (postedUserInfos[0][GhosttyNotificationKey.backgroundColor] as? NSColor)?.hexString(),
            "#FDF6E3"
        )
        XCTAssertEqual(
            postedOpacity(from: postedUserInfos[0][GhosttyNotificationKey.backgroundOpacity]),
            0.75,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            (postedUserInfos[0][GhosttyNotificationKey.backgroundEventId] as? NSNumber)?.uint64Value,
            2
        )
        XCTAssertEqual(
            postedUserInfos[0][GhosttyNotificationKey.backgroundSource] as? String,
            "test.light"
        )
    }

    func testSignalAcrossSeparateBurstsPostsMultipleNotifications() {
        guard let dark = NSColor(hex: "#272822"),
              let light = NSColor(hex: "#FDF6E3") else {
            XCTFail("Expected valid test colors")
            return
        }

        let expectation = expectation(description: "two notifications")
        expectation.expectedFulfillmentCount = 2
        var postedHexes: [String] = []

        let dispatcher = GhosttyDefaultBackgroundNotificationDispatcher(
            delay: 0.01,
            postNotification: { userInfo in
                let hex = (userInfo[GhosttyNotificationKey.backgroundColor] as? NSColor)?.hexString() ?? "nil"
                postedHexes.append(hex)
                expectation.fulfill()
            }
        )

        DispatchQueue.main.async {
            dispatcher.signal(backgroundColor: dark, opacity: 1.0, eventId: 1, source: "test.dark")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                dispatcher.signal(backgroundColor: light, opacity: 1.0, eventId: 2, source: "test.light")
            }
        }

        wait(for: [expectation], timeout: 1.0)
        XCTAssertEqual(postedHexes, ["#272822", "#FDF6E3"])
    }

    private func postedOpacity(from value: Any?) -> Double {
        if let value = value as? Double {
            return value
        }
        if let value = value as? NSNumber {
            return value.doubleValue
        }
        XCTFail("Expected background opacity payload")
        return -1
    }
}

final class RecentlyClosedBrowserStackTests: XCTestCase {
    func testPopReturnsEntriesInLIFOOrder() {
        var stack = RecentlyClosedBrowserStack(capacity: 20)
        stack.push(makeSnapshot(index: 1))
        stack.push(makeSnapshot(index: 2))
        stack.push(makeSnapshot(index: 3))

        XCTAssertEqual(stack.pop()?.originalTabIndex, 3)
        XCTAssertEqual(stack.pop()?.originalTabIndex, 2)
        XCTAssertEqual(stack.pop()?.originalTabIndex, 1)
        XCTAssertNil(stack.pop())
    }

    func testPushDropsOldestEntriesWhenCapacityExceeded() {
        var stack = RecentlyClosedBrowserStack(capacity: 3)
        for index in 1...5 {
            stack.push(makeSnapshot(index: index))
        }

        XCTAssertEqual(stack.pop()?.originalTabIndex, 5)
        XCTAssertEqual(stack.pop()?.originalTabIndex, 4)
        XCTAssertEqual(stack.pop()?.originalTabIndex, 3)
        XCTAssertNil(stack.pop())
    }

    private func makeSnapshot(index: Int) -> ClosedBrowserPanelRestoreSnapshot {
        ClosedBrowserPanelRestoreSnapshot(
            workspaceId: UUID(),
            url: URL(string: "https://example.com/\(index)"),
            originalPaneId: UUID(),
            originalTabIndex: index,
            fallbackSplitOrientation: .horizontal,
            fallbackSplitInsertFirst: false,
            fallbackAnchorPaneId: UUID()
        )
    }
}

final class TabManagerNotificationOrderingSourceTests: XCTestCase {
    func testGhosttyDidSetTitleObserverDoesNotHopThroughTask() throws {
        let projectRoot = findProjectRoot()
        let tabManagerURL = projectRoot.appendingPathComponent("Sources/TabManager.swift")
        let source = try String(contentsOf: tabManagerURL, encoding: .utf8)

        guard let titleObserverStart = source.range(of: "forName: .ghosttyDidSetTitle"),
              let focusObserverStart = source.range(
                of: "forName: .ghosttyDidFocusSurface",
                range: titleObserverStart.upperBound..<source.endIndex
              ) else {
            XCTFail("Failed to locate TabManager notification observer block in Sources/TabManager.swift")
            return
        }

        let block = String(source[titleObserverStart.lowerBound..<focusObserverStart.lowerBound])
        XCTAssertFalse(
            block.contains("Task {"),
            """
            The .ghosttyDidSetTitle observer must update model state in the notification callback.
            Using Task can reorder updates and leave titlebar/toolbar one event behind.
            """
        )
        XCTAssertTrue(
            block.contains("MainActor.assumeIsolated"),
            "Expected .ghosttyDidSetTitle observer to run synchronously on MainActor."
        )
        XCTAssertTrue(
            block.contains("enqueuePanelTitleUpdate"),
            "Expected .ghosttyDidSetTitle observer to enqueue panel title updates."
        )
    }

    private func findProjectRoot() -> URL {
        var dir = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent()
        for _ in 0..<10 {
            let marker = dir.appendingPathComponent("GhosttyTabs.xcodeproj")
            if FileManager.default.fileExists(atPath: marker.path) {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }
}

@MainActor
final class TabManagerInactiveTitlePublicationTests: XCTestCase {
    override func tearDown() {
        AppFocusState.overrideIsFocused = nil
        super.tearDown()
    }

    func testInactiveTitleBurstPublishesOnlyLatestValueOnActivation() async throws {
        let manager = TabManager(
            initialWorkingDirectory: "/tmp",
            persistsSessionState: false
        )
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let originalTitle = workspace.panelTitles[panelId]

        AppFocusState.overrideIsFocused = false
        postTitle("background-1", workspaceId: workspace.id, panelId: panelId)
        postTitle("background-2", workspaceId: workspace.id, panelId: panelId)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(workspace.panelTitles[panelId], originalTitle)

        AppFocusState.overrideIsFocused = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(workspace.panelTitles[panelId], "background-2")
    }

    func testScheduledActiveFlushDoesNotPublishAfterAppBecomesInactive() async throws {
        let manager = TabManager(
            initialWorkingDirectory: "/tmp",
            persistsSessionState: false
        )
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let originalTitle = workspace.panelTitles[panelId]

        AppFocusState.overrideIsFocused = true
        postTitle("queued-while-active", workspaceId: workspace.id, panelId: panelId)
        AppFocusState.overrideIsFocused = false
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(workspace.panelTitles[panelId], originalTitle)

        AppFocusState.overrideIsFocused = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(workspace.panelTitles[panelId], "queued-while-active")
    }

    private func postTitle(_ title: String, workspaceId: UUID, panelId: UUID) {
        NotificationCenter.default.post(
            name: .ghosttyDidSetTitle,
            object: nil,
            userInfo: [
                GhosttyNotificationKey.tabId: workspaceId,
                GhosttyNotificationKey.surfaceId: panelId,
                GhosttyNotificationKey.title: title,
            ]
        )
    }
}

@MainActor
final class TabManagerPanelTitleDeduplicationTests: XCTestCase {
    override func tearDown() {
        AppFocusState.overrideIsFocused = nil
        super.tearDown()
    }

    func testDropsTitleMatchingLastReceivedValue() {
        XCTAssertFalse(TabManager.shouldEnqueuePanelTitleUpdate(
            lastReceivedTitle: "new",
            newTitle: "new"
        ))
    }

    func testKeepsLatestTitleWhenItDiffersFromLastReceivedValue() {
        XCTAssertTrue(TabManager.shouldEnqueuePanelTitleUpdate(
            lastReceivedTitle: "intermediate",
            newTitle: "latest"
        ))
    }

    func testAlwaysEnqueuesFirstReceivedTitle() {
        XCTAssertTrue(TabManager.shouldEnqueuePanelTitleUpdate(
            lastReceivedTitle: nil,
            newTitle: "new"
        ))
    }

    func testActiveTitleBurstPublishesLatestValueAtDisplayRate() async throws {
        let manager = TabManager(initialWorkingDirectory: "/tmp", persistsSessionState: false)
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let originalTitle = workspace.panelTitles[panelId]
        AppFocusState.overrideIsFocused = true

        for index in 0..<5 {
            NotificationCenter.default.post(
                name: .ghosttyDidSetTitle,
                object: nil,
                userInfo: [
                    GhosttyNotificationKey.tabId: workspace.id,
                    GhosttyNotificationKey.surfaceId: panelId,
                    GhosttyNotificationKey.title: "rate-limited-\(index)",
                ]
            )
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(workspace.panelTitles[panelId], originalTitle)

        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(workspace.panelTitles[panelId], "rate-limited-4")
    }
}

final class SocketControlSettingsTests: XCTestCase {
    func testMigrateModeSupportsExpandedSocketModes() {
        XCTAssertEqual(SocketControlSettings.migrateMode("off"), .off)
        XCTAssertEqual(SocketControlSettings.migrateMode("term-meshOnly"), .termMeshOnly)
        XCTAssertEqual(SocketControlSettings.migrateMode("automation"), .automation)
        XCTAssertEqual(SocketControlSettings.migrateMode("password"), .password)
        XCTAssertEqual(SocketControlSettings.migrateMode("allow-all"), .allowAll)

        // Legacy aliases
        XCTAssertEqual(SocketControlSettings.migrateMode("notifications"), .automation)
        XCTAssertEqual(SocketControlSettings.migrateMode("full"), .allowAll)
    }

    func testSocketModePermissions() {
        XCTAssertEqual(SocketControlMode.off.socketFilePermissions, 0o600)
        XCTAssertEqual(SocketControlMode.termMeshOnly.socketFilePermissions, 0o600)
        XCTAssertEqual(SocketControlMode.automation.socketFilePermissions, 0o600)
        XCTAssertEqual(SocketControlMode.password.socketFilePermissions, 0o600)
        // 0o600, not 0o666: group-write was removed so a same-group,
        // different-UID process cannot inject PTY commands through the socket.
        // The mode name is about who may CONNECT, not about file permissions.
        XCTAssertEqual(SocketControlMode.allowAll.socketFilePermissions, 0o600)
    }

    func testInvalidEnvSocketModeDoesNotOverrideUserMode() {
        XCTAssertNil(
            SocketControlSettings.envOverrideMode(
                environment: ["CMUX_SOCKET_MODE": "definitely-not-a-mode"]
            )
        )
        XCTAssertEqual(
            SocketControlSettings.effectiveMode(
                userMode: .password,
                environment: ["CMUX_SOCKET_MODE": "definitely-not-a-mode"]
            ),
            .password
        )
    }

    func testStableReleaseIgnoresAmbientSocketOverrideByDefault() {
        let path = SocketControlSettings.socketPath(
            environment: [
                "CMUX_SOCKET_PATH": "/tmp/term-mesh-debug-issue-153-tmux-compat.sock",
            ],
            bundleIdentifier: "com.termmesh.app",
            isDebugBuild: false
        )

        XCTAssertEqual(path, "/tmp/term-mesh.sock")
    }

    func testNightlyReleaseUsesDedicatedDefaultAndIgnoresAmbientSocketOverride() {
        let path = SocketControlSettings.socketPath(
            environment: [
                "CMUX_SOCKET_PATH": "/tmp/term-mesh-debug-issue-153-tmux-compat.sock",
            ],
            bundleIdentifier: "com.termmesh.app.nightly",
            isDebugBuild: false
        )

        XCTAssertEqual(path, "/tmp/term-mesh-nightly.sock")
    }

    func testDebugBundleHonorsSocketOverrideWithoutOptInFlag() {
        let path = SocketControlSettings.socketPath(
            environment: [
                "CMUX_SOCKET_PATH": "/tmp/term-mesh-debug-my-tag.sock",
            ],
            bundleIdentifier: "com.termmesh.app.debug.my-tag",
            isDebugBuild: false
        )

        XCTAssertEqual(path, "/tmp/term-mesh-debug-my-tag.sock")
    }

    func testStagingBundleHonorsSocketOverrideWithoutOptInFlag() {
        let path = SocketControlSettings.socketPath(
            environment: [
                "CMUX_SOCKET_PATH": "/tmp/term-mesh-staging-my-tag.sock",
            ],
            bundleIdentifier: "com.termmesh.app.staging.my-tag",
            isDebugBuild: false
        )

        XCTAssertEqual(path, "/tmp/term-mesh-staging-my-tag.sock")
    }

    func testStableReleaseCanOptInToSocketOverride() {
        let path = SocketControlSettings.socketPath(
            environment: [
                "CMUX_SOCKET_PATH": "/tmp/term-mesh-debug-forced.sock",
                "CMUX_ALLOW_SOCKET_OVERRIDE": "1",
            ],
            bundleIdentifier: "com.termmesh.app",
            isDebugBuild: false
        )

        XCTAssertEqual(path, "/tmp/term-mesh-debug-forced.sock")
    }

    func testDefaultSocketPathByChannel() {
        XCTAssertEqual(
            SocketControlSettings.defaultSocketPath(bundleIdentifier: "com.termmesh.app", isDebugBuild: false),
            "/tmp/term-mesh.sock"
        )
        XCTAssertEqual(
            SocketControlSettings.defaultSocketPath(bundleIdentifier: "com.termmesh.app.nightly", isDebugBuild: false),
            "/tmp/term-mesh-nightly.sock"
        )
        // A tagged bundle gets its OWN socket. This asserted the untagged path
        // until tagged isolation was added to stop a tagged build from seizing
        // production's socket, and was never updated — it has been failing ever
        // since, unnoticed because a duplicate class name kept the other file's
        // (correct) expectations from running at all.
        XCTAssertEqual(
            SocketControlSettings.defaultSocketPath(bundleIdentifier: "com.termmesh.app.debug.tag", isDebugBuild: false),
            "/tmp/term-mesh-debug-tag.sock"
        )
        XCTAssertEqual(
            SocketControlSettings.defaultSocketPath(bundleIdentifier: "com.termmesh.app.staging.tag", isDebugBuild: false),
            "/tmp/term-mesh-staging-tag.sock"
        )
    }

    /// The identifiers reload.sh actually builds.
    ///
    /// `--tag remote-work-log` becomes `com.termmesh.app.debug.remote.work.log`:
    /// a bundle identifier is dot-delimited, so `sanitize_bundle` turns every
    /// non-alphanumeric run into ".". The socket name reload.sh advertises in
    /// TERMMESH_SOCKET_PATH comes from `sanitize_path`, which uses "-" instead.
    /// These have to agree — a tagged bundle ignores that env override on
    /// purpose, so when they diverged the advertised socket simply did not
    /// exist and every CLI attaching by env failed. Only single-word tags
    /// happened to match, which is why it went unnoticed.
    func testTaggedSocketPathMatchesTheNameReloadAdvertises() {
        XCTAssertEqual(
            SocketControlSettings.defaultSocketPath(
                bundleIdentifier: "com.termmesh.app.debug.remote.work.log", isDebugBuild: false),
            "/tmp/term-mesh-debug-remote-work-log.sock"
        )
        XCTAssertEqual(
            SocketControlSettings.defaultSocketPath(
                bundleIdentifier: "com.termmesh.app.staging.fix.blur.effect", isDebugBuild: false),
            "/tmp/term-mesh-staging-fix-blur-effect.sock"
        )
        // `--tag my_tag`: sanitize_bundle gives `my.tag`, sanitize_path gives
        // `my-tag`. Underscores never survive into an identifier, so both
        // sides still have to land on the same name.
        XCTAssertEqual(
            SocketControlSettings.defaultSocketPath(
                bundleIdentifier: "com.termmesh.app.debug.my.tag", isDebugBuild: false),
            "/tmp/term-mesh-debug-my-tag.sock"
        )
        // A hand-written identifier keeps its hyphens as written.
        XCTAssertEqual(
            SocketControlSettings.defaultSocketPath(
                bundleIdentifier: "com.termmesh.app.debug.fix-blur-effect", isDebugBuild: false),
            "/tmp/term-mesh-debug-fix-blur-effect.sock"
        )
        // An untagged debug bundle must still land on the untagged socket.
        XCTAssertEqual(
            SocketControlSettings.defaultSocketPath(
                bundleIdentifier: "com.termmesh.app.debug", isDebugBuild: false),
            "/tmp/term-mesh-debug.sock"
        )
    }
}

final class PostHogAnalyticsPropertiesTests: XCTestCase {
    func testDailyActivePropertiesIncludeVersionAndBuild() {
        let properties = PostHogAnalytics.dailyActiveProperties(
            dayUTC: "2026-02-21",
            reason: "didBecomeActive",
            infoDictionary: [
                "CFBundleShortVersionString": "0.31.0",
                "CFBundleVersion": "230",
            ]
        )

        XCTAssertEqual(properties["day_utc"] as? String, "2026-02-21")
        XCTAssertEqual(properties["reason"] as? String, "didBecomeActive")
        XCTAssertEqual(properties["app_version"] as? String, "0.31.0")
        XCTAssertEqual(properties["app_build"] as? String, "230")
    }

    func testSuperPropertiesIncludePlatformVersionAndBuild() {
        let properties = PostHogAnalytics.superProperties(
            infoDictionary: [
                "CFBundleShortVersionString": "0.31.0",
                "CFBundleVersion": "230",
            ]
        )

        // "termmesh" is what PostHogAnalytics actually sends and has been
        // sending; "term-meshterm" is a rename pass that rewrote the test
        // and not the source. The dashboard dimension is the authority.
        XCTAssertEqual(properties["platform"] as? String, "termmesh")
        XCTAssertEqual(properties["app_version"] as? String, "0.31.0")
        XCTAssertEqual(properties["app_build"] as? String, "230")
    }

    func testPropertiesOmitVersionFieldsWhenUnavailable() {
        let superProperties = PostHogAnalytics.superProperties(infoDictionary: [:])
        XCTAssertEqual(superProperties["platform"] as? String, "termmesh")
        XCTAssertNil(superProperties["app_version"])
        XCTAssertNil(superProperties["app_build"])

        let dailyProperties = PostHogAnalytics.dailyActiveProperties(
            dayUTC: "2026-02-21",
            reason: "activeTimer",
            infoDictionary: [:]
        )
        XCTAssertEqual(dailyProperties["day_utc"] as? String, "2026-02-21")
        XCTAssertEqual(dailyProperties["reason"] as? String, "activeTimer")
        XCTAssertNil(dailyProperties["app_version"])
        XCTAssertNil(dailyProperties["app_build"])
    }

}

/// The environment must be settled before `ghostty_init` records where it
/// lives. See `GhosttyEnvironment`.
final class GhosttyEnvironmentOrderingTests: XCTestCase {
    func testNewPaneDropsInheritedAgentConversationIdentity() {
        let cleaned = TerminalSurface.removingInheritedCLISessionIdentity(from: [
            "CODEX_SESSION_ID": "parent-codex",
            "CODEX_THREAD_ID": "parent-thread",
            "CLAUDE_CODE_SESSION_ID": "parent-claude",
            "PATH": "/usr/bin",
        ])
        XCTAssertEqual(cleaned["CODEX_SESSION_ID"], "")
        XCTAssertEqual(cleaned["CODEX_THREAD_ID"], "")
        XCTAssertEqual(cleaned["CLAUDE_CODE_SESSION_ID"], "")
        XCTAssertEqual(cleaned["PATH"], "/usr/bin")
    }

    func testPeerHostPaneGetsRemoteMarkerOnlyWhenNoneIsInherited() {
        let marker = TerminalSurface.remotePaneMarker(peerHostConfigured: true, inheritedValue: nil)
        XCTAssertEqual(marker?.name, "SSH_CONNECTION")
        XCTAssertEqual(marker?.value, "127.0.0.1 0 127.0.0.1 0")
        XCTAssertNotNil(TerminalSurface.remotePaneMarker(peerHostConfigured: true, inheritedValue: ""))
        XCTAssertNil(TerminalSurface.remotePaneMarker(peerHostConfigured: true, inheritedValue: "10.0.0.1 1 10.0.0.2 22"))
        XCTAssertNil(TerminalSurface.remotePaneMarker(peerHostConfigured: false, inheritedValue: nil))
    }

    /// The one combination that cost a release: adding a name after
    /// `ghostty_init` recorded the environment block. libc grows the array and
    /// moves it, and ghostty keeps reading the old address — which in 0.174.0
    /// left "Ghostty Settings…" doing nothing and made Reload Configuration
    /// drop the user's config file.
    func testAddingAnEnvironmentNameAfterGhosttyInitIsUnsafe() {
        XCTAssertFalse(
            GhosttyEnvironment.writeIsSafe(
                isAddition: true,
                ghosttyRecordedEnvironment: true
            )
        )
    }

    /// Overwriting is safe whenever: libc replaces that entry in place, so the
    /// block never moves. This is why launching from a shell — where TERM and
    /// TERM_PROGRAM already exist — hid the bug entirely.
    func testOverwritingAnExistingNameIsSafeEvenAfterGhosttyInit() {
        XCTAssertTrue(
            GhosttyEnvironment.writeIsSafe(
                isAddition: false,
                ghosttyRecordedEnvironment: true
            )
        )
    }

    /// Before ghostty has recorded anything, either kind of write is fine —
    /// which is the whole point of running the environment setup first.
    func testAnyWriteBeforeGhosttyInitIsSafe() {
        XCTAssertTrue(
            GhosttyEnvironment.writeIsSafe(
                isAddition: true,
                ghosttyRecordedEnvironment: false
            )
        )
        XCTAssertTrue(
            GhosttyEnvironment.writeIsSafe(
                isAddition: false,
                ghosttyRecordedEnvironment: false
            )
        )
    }
}

/// What `TabManager` announces after the move to `@Observable`, and the one
/// assumption `ContentView`'s `onChange` rests on.
///
/// Under `@Observable` every stored property becomes an invalidation source
/// unless it is annotated otherwise, so the interesting cases are the two the
/// diff cannot show: churn that must stay silent, and the key expression that
/// decides whether the workspace-list closure runs at all.
@MainActor
final class TabManagerObservationTests: XCTestCase {
    override func tearDown() {
        AppFocusState.overrideIsFocused = nil
        super.tearDown()
    }

    private func makeManager() -> TabManager {
        TabManager(initialWorkingDirectory: "/tmp", persistsSessionState: false)
    }

    private func postTitle(_ title: String, workspaceId: UUID, panelId: UUID) {
        NotificationCenter.default.post(
            name: .ghosttyDidSetTitle,
            object: nil,
            userInfo: [
                GhosttyNotificationKey.tabId: workspaceId,
                GhosttyNotificationKey.surfaceId: panelId,
                GhosttyNotificationKey.title: title,
            ]
        )
    }

    // MARK: - Silence

    /// Terminal titles arrive on every prompt and are rate-limited before publication. The
    /// coalescer's buffer is `@ObservationIgnored` precisely so that stream
    /// never reaches a reader of the workspace list. Drop the annotation and
    /// this fails.
    func testTitleChurnDoesNotWakeWorkspaceListReaders() async throws {
        let manager = makeManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)

        let woke = expectation(description: "workspace-list readers must stay asleep")
        woke.isInverted = true
        withObservationTracking {
            _ = manager.tabs
            _ = manager.selectedTabId
        } onChange: { woke.fulfill() }

        AppFocusState.overrideIsFocused = true
        for i in 0..<20 {
            postTitle("title-\(i)", workspaceId: workspace.id, panelId: panelId)
        }
        try await Task.sleep(nanoseconds: 200_000_000)

        await fulfillment(of: [woke], timeout: 0.2)
    }

    // MARK: - Wake-ups that must survive

    func testOpeningAWorkspaceWakesListReaders() {
        let manager = makeManager()
        let woke = expectation(description: "workspace list must be invalidated")
        withObservationTracking {
            _ = manager.tabs
        } onChange: { woke.fulfill() }

        _ = manager.addWorkspace(workingDirectory: "/tmp", select: false)

        wait(for: [woke], timeout: 1.0)
    }

    // MARK: - The key `ContentView.onChange` rests on

    /// `ContentView` keys its workspace-list `onChange` on `tabs.map(\.id)`
    /// rather than on `tabs`, because `Workspace` is not `Equatable`. That is
    /// only sound if the id list moves for exactly the mutations the closure
    /// has to answer — membership and order — and stays put for the one it
    /// never answered even under the old `$tabs` publisher: renaming a
    /// workspace mutates the object, not the array.
    func testIdListTracksMembershipAndOrderButNotRename() throws {
        let manager = makeManager()
        let first = try XCTUnwrap(manager.tabs.first)

        let beforeOpen = manager.tabs.map(\.id)
        let second = manager.addWorkspace(workingDirectory: "/tmp", select: false)
        XCTAssertNotEqual(beforeOpen, manager.tabs.map(\.id), "opening a workspace must move the key")

        let beforeMove = manager.tabs.map(\.id)
        manager.moveTabToTop(second.id)
        XCTAssertNotEqual(beforeMove, manager.tabs.map(\.id), "reordering must move the key")

        let beforeRename = manager.tabs.map(\.id)
        manager.setCustomTitle(tabId: first.id, title: "renamed")
        XCTAssertEqual(beforeRename, manager.tabs.map(\.id), "a rename must not move the key")
    }
}

final class SoftReloadCoalescerTests: XCTestCase {
    func testRequestsMadeWhileOneWaitsJoinIt() {
        var coalescer = SoftReloadCoalescer()
        let first = coalescer.request()
        XCTAssertNotNil(first)
        XCTAssertNil(coalescer.request(), "a second request joins the waiting one")
        XCTAssertNil(coalescer.request())
        XCTAssertTrue(coalescer.takePending(requestedAt: first!))
        XCTAssertNotNil(coalescer.request(), "once it ran, the next request waits on its own")
    }

    func testAFullReloadAfterTheRequestReplacesIt() {
        var coalescer = SoftReloadCoalescer()
        let generation = coalescer.request()!
        coalescer.noteFullReload()
        XCTAssertFalse(coalescer.takePending(requestedAt: generation))
        XCTAssertFalse(coalescer.pending)
    }

    func testAFullReloadBeforeTheRequestDoesNotReplaceIt() {
        var coalescer = SoftReloadCoalescer()
        coalescer.noteFullReload()
        let generation = coalescer.request()!
        XCTAssertTrue(coalescer.takePending(requestedAt: generation))
    }
}
