import AppKit
import SwiftUI
import Foundation
import Bonsplit
import CoreVideo
import Combine
import os

// MARK: - Tab Type Alias for Backwards Compatibility
// The old Tab class is replaced by Workspace
typealias Tab = Workspace

// MARK: - Session Restore

enum SessionRestoreMode: String, CaseIterable, Identifiable {
    case off
    case always

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return "Start fresh"
        case .always: return "Restore previous session"
        }
    }
}

enum SessionRestoreSettings {
    static let modeKey = "sessionRestoreMode"
    static let defaultMode: SessionRestoreMode = .always

    static func mode(defaults: UserDefaults = .standard) -> SessionRestoreMode {
        guard let raw = defaults.string(forKey: modeKey) else { return defaultMode }
        return SessionRestoreMode(rawValue: raw) ?? defaultMode
    }

    /// Where an e2e run keeps the state it is allowed to destroy.
    ///
    /// The defect this exists for is only visible across a relaunch, and the
    /// session path below is deliberately shared by every build on the machine —
    /// so a test that saved for real would overwrite the developer's own
    /// session. One opt-in directory redirects both this file and the project
    /// declarations; unset, nothing about either changes.
    static let stateDirectoryOverrideKey = "TERMMESH_E2E_STATE_DIR"

    static func stateDirectoryOverride(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard let dir = environment[stateDirectoryOverrideKey],
              !dir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return dir
    }

    /// Fixed path shared across Debug and Release builds so session state persists
    /// regardless of bundle identifier (com.termmesh.app vs com.termmesh.app.debug).
    static var sessionFilePath: String {
        if let override = stateDirectoryOverride() {
            let dir = URL(fileURLWithPath: override)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("session.json").path
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("com.termmesh.app")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("session.json").path
    }
}

struct SavedWorkspaceState: Codable {
    /// Stable workspace identity. Without it a restore mints a fresh UUID for
    /// every workspace, which puts every UUID-keyed sidecar — the project
    /// declaration that decides where a hosted session's pane belongs, first
    /// among them — permanently out of reach.
    ///
    /// Additive and optional rather than a version bump, because `loadSavedSession`
    /// accepts only the versions it knows: bumping would make a downgrade drop
    /// the whole session instead of just the IDs. `nil` for sessions written
    /// before this field existed.
    let id: UUID?
    let title: String
    let customTitle: String?
    /// Optional for sessions written before agents could name a workspace.
    let agentTitle: String?
    let claudeAutoNameEnabled: Bool?
    let claudeAutoNameAttempted: Bool?
    let directory: String
    let isPinned: Bool
    let customColor: String?
    /// v2: Per-pane working directories keyed by bonsplit tab UUID string.
    let paneDirectories: [String: String]?
    /// Shells the daemon owns, keyed like `paneDirectories`. A restore
    /// attaches to these instead of starting a shell. Optional for the same
    /// reason `id` is, and decoded as leniently.
    let daemonPanes: [String: PeerRunnerSurfaceSpec]?
    /// Remote panes adopted into this workspace, keyed like `daemonPanes` and decoded as leniently.
    let remotePanes: [String: SavedRemotePane]?
    /// The Claude session each daemon shell ran, keyed by the shell's key,
    /// so a restore that has to start the shell anew reopens it. Decoded as
    /// leniently as `daemonPanes`.
    let claudeResume: [String: ClaudeResume.Record]?
    /// Tab ids of the terminals whose shell ran in the app, the ones a restore
    /// may start in the daemon instead. The split tree does not say which tab
    /// is a terminal. `nil` for sessions written before this field existed.
    let appShellTabs: [String]?
    /// v2: Serialized bonsplit split tree (ExternalTreeNode JSON).
    let splitTree: Data?
    /// v2: Focused pane UUID string.
    let focusedPaneId: String?
    /// Position of the main window this workspace was in, indexing
    /// `SavedSessionState.windows`. `nil` reads as the first window, which is
    /// where every workspace went before windows were saved.
    let windowIndex: Int?

    /// Decoded by hand for `id` alone, so a malformed one costs an identity
    /// rather than the session.
    ///
    /// `loadSavedSession` decodes before it version-gates and turns any thrown
    /// error into "no session", so a synthesized `decodeIfPresent(UUID.self)`
    /// would let one bad string — a hand edit, a truncated write — drop every
    /// saved workspace and open an empty terminal. That whole-session loss is
    /// the outcome this field was made additive and optional to avoid.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try? container.decodeIfPresent(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        customTitle = try container.decodeIfPresent(String.self, forKey: .customTitle)
        agentTitle = try? container.decodeIfPresent(String.self, forKey: .agentTitle)
        claudeAutoNameEnabled = try? container.decodeIfPresent(Bool.self, forKey: .claudeAutoNameEnabled)
        claudeAutoNameAttempted = try? container.decodeIfPresent(Bool.self, forKey: .claudeAutoNameAttempted)
        directory = try container.decode(String.self, forKey: .directory)
        isPinned = try container.decode(Bool.self, forKey: .isPinned)
        customColor = try container.decodeIfPresent(String.self, forKey: .customColor)
        paneDirectories = try container.decodeIfPresent(
            [String: String].self, forKey: .paneDirectories
        )
        daemonPanes = try? container.decodeIfPresent(
            [String: PeerRunnerSurfaceSpec].self, forKey: .daemonPanes
        )
        remotePanes = try? container.decodeIfPresent(
            [String: SavedRemotePane].self, forKey: .remotePanes
        )
        claudeResume = try? container.decodeIfPresent(
            [String: ClaudeResume.Record].self, forKey: .claudeResume
        )
        appShellTabs = try? container.decodeIfPresent([String].self, forKey: .appShellTabs)
        splitTree = try container.decodeIfPresent(Data.self, forKey: .splitTree)
        focusedPaneId = try container.decodeIfPresent(String.self, forKey: .focusedPaneId)
        windowIndex = try? container.decodeIfPresent(Int.self, forKey: .windowIndex)
    }

    init(
        id: UUID?,
        title: String,
        customTitle: String?,
        agentTitle: String? = nil,
        claudeAutoNameEnabled: Bool? = nil,
        claudeAutoNameAttempted: Bool? = nil,
        directory: String,
        isPinned: Bool,
        customColor: String?,
        paneDirectories: [String: String]?,
        daemonPanes: [String: PeerRunnerSurfaceSpec]? = nil,
        remotePanes: [String: SavedRemotePane]? = nil,
        claudeResume: [String: ClaudeResume.Record]? = nil,
        appShellTabs: [String]? = nil,
        splitTree: Data?,
        focusedPaneId: String?,
        windowIndex: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.customTitle = customTitle
        self.agentTitle = agentTitle
        self.claudeAutoNameEnabled = claudeAutoNameEnabled
        self.claudeAutoNameAttempted = claudeAutoNameAttempted
        self.directory = directory
        self.isPinned = isPinned
        self.customColor = customColor
        self.paneDirectories = paneDirectories
        self.daemonPanes = daemonPanes
        self.remotePanes = remotePanes
        self.claudeResume = claudeResume
        self.appShellTabs = appShellTabs
        self.splitTree = splitTree
        self.focusedPaneId = focusedPaneId
        self.windowIndex = windowIndex
    }

    func placed(inWindow index: Int) -> SavedWorkspaceState {
        SavedWorkspaceState(
            id: id,
            title: title,
            customTitle: customTitle,
            agentTitle: agentTitle,
            claudeAutoNameEnabled: claudeAutoNameEnabled,
            claudeAutoNameAttempted: claudeAutoNameAttempted,
            directory: directory,
            isPinned: isPinned,
            customColor: customColor,
            paneDirectories: paneDirectories,
            daemonPanes: daemonPanes,
            remotePanes: remotePanes,
            claudeResume: claudeResume,
            appShellTabs: appShellTabs,
            splitTree: splitTree,
            focusedPaneId: focusedPaneId,
            windowIndex: index
        )
    }
}

/// One main window of a saved session, in window order.
struct SavedWindowState: Codable {
    let frame: SavedWindowFrame?
    let selectedWorkspaceID: UUID?

    init(frame: SavedWindowFrame?, selectedWorkspaceID: UUID?) {
        self.frame = frame
        self.selectedWorkspaceID = selectedWorkspaceID
    }

    /// Lenient for the reason `SavedWorkspaceState` is: a bad frame costs the
    /// window its position, not the session.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        frame = try? container.decodeIfPresent(SavedWindowFrame.self, forKey: .frame)
        selectedWorkspaceID = try? container.decodeIfPresent(UUID.self, forKey: .selectedWorkspaceID)
    }
}

struct SavedSessionState: Codable {
    let version: Int
    let workspaces: [SavedWorkspaceState]
    let selectedIndex: Int?
    /// v2: Window frame for restoring size/position.
    let windowFrame: SavedWindowFrame?
    /// Which build wrote this, so restored identities are only adopted by the
    /// build that minted them.
    ///
    /// `sessionFilePath` is shared across Debug and Release on purpose, and
    /// this repo's workflow runs a tagged Debug app beside the release one. Two
    /// live processes restoring the same file would otherwise hold workspaces
    /// under identical UUIDs — and that UUID addresses a workspace everywhere
    /// else: `tab=<uuid>` socket arguments, `workspace_id` in replies, and
    /// `TERMMESH_WORKSPACE_ID` in every shell. A command that reached the wrong
    /// socket would find a match and act on it instead of failing.
    ///
    /// `nil` for sessions written before this field existed.
    let writerBundleID: String?
    /// Which workspace was selected, by identity rather than position.
    ///
    /// `selectedIndex` is an offset into the saved array, so it names the wrong
    /// workspace the moment a restore produces a different order. It stays as
    /// the fallback for sessions written before this field existed.
    let selectedWorkspaceID: UUID?
    /// The main windows the workspaces were spread over. Additive and optional
    /// like `SavedWorkspaceState.id`: a build that does not know it restores
    /// every workspace into one window. `nil` for sessions written before it.
    let windows: [SavedWindowState]?

    init(
        version: Int,
        workspaces: [SavedWorkspaceState],
        selectedIndex: Int?,
        windowFrame: SavedWindowFrame?,
        writerBundleID: String? = Bundle.main.bundleIdentifier,
        selectedWorkspaceID: UUID? = nil,
        windows: [SavedWindowState]? = nil
    ) {
        self.version = version
        self.workspaces = workspaces
        self.selectedIndex = selectedIndex
        self.windowFrame = windowFrame
        self.writerBundleID = writerBundleID
        self.selectedWorkspaceID = selectedWorkspaceID
        self.windows = windows
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        workspaces = try container.decode([SavedWorkspaceState].self, forKey: .workspaces)
        selectedIndex = try container.decodeIfPresent(Int.self, forKey: .selectedIndex)
        windowFrame = try container.decodeIfPresent(SavedWindowFrame.self, forKey: .windowFrame)
        writerBundleID = try container.decodeIfPresent(String.self, forKey: .writerBundleID)
        selectedWorkspaceID = try container.decodeIfPresent(UUID.self, forKey: .selectedWorkspaceID)
        windows = try? container.decodeIfPresent([SavedWindowState].self, forKey: .windows)
    }

    /// Whether this session's saved workspace identities belong to the running
    /// build. A session from another bundle restores its layout as before; only
    /// the identities are re-minted.
    var identitiesBelongToThisBuild: Bool {
        guard let writerBundleID else { return false }
        return writerBundleID == Bundle.main.bundleIdentifier
    }
}

struct SavedWindowFrame: Codable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

enum NewWorkspacePlacement: String, CaseIterable, Identifiable {
    case top
    case afterCurrent
    case end

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .top:
            return "Top"
        case .afterCurrent:
            return "After current"
        case .end:
            return "End"
        }
    }

    /// Localized: this is UI wording, not data.
    var description: LocalizedStringKey {
        switch self {
        case .top:
            return "Insert new workspaces at the top of the list."
        case .afterCurrent:
            return "Insert new workspaces directly after the active workspace."
        case .end:
            return "Append new workspaces to the bottom of the list."
        }
    }
}

enum WorkspaceAutoReorderSettings {
    static let key = "workspaceAutoReorderOnNotification"
    static let defaultValue = true

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: key) == nil {
            return defaultValue
        }
        return defaults.bool(forKey: key)
    }
}

enum SidebarBranchLayoutSettings {
    static let key = "sidebarBranchVerticalLayout"
    static let defaultVerticalLayout = true

    static func usesVerticalLayout(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: key) == nil {
            return defaultVerticalLayout
        }
        return defaults.bool(forKey: key)
    }
}

enum SidebarPresentationSettings {
    static let separatedSectionsEnabledKey = "sidebar.presentation.separatedSections.enabled"
    static let defaultSeparatedSectionsEnabled = true

    static func usesSeparatedSections(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: separatedSectionsEnabledKey) != nil else {
            return defaultSeparatedSectionsEnabled
        }
        return defaults.bool(forKey: separatedSectionsEnabledKey)
    }

    /// The experimental presentation treats a live peer mirror as a remote
    /// action owned by Peer Hosts, even though its backing Workspace remains
    /// in TabManager for selection and lifecycle management.
    static func includesInLocalWorkspaces(
        isPeerMirror: Bool,
        separatedSectionsEnabled: Bool
    ) -> Bool {
        !separatedSectionsEnabled || !isPeerMirror
    }

    static func visibleLocalWorkspaceIDs(
        from workspaces: [(id: UUID, isPeerMirror: Bool)],
        separatedSectionsEnabled: Bool
    ) -> [UUID] {
        workspaces.compactMap { workspace in
            includesInLocalWorkspaces(
                isPeerMirror: workspace.isPeerMirror,
                separatedSectionsEnabled: separatedSectionsEnabled
            ) ? workspace.id : nil
        }
    }

    /// Returns a contiguous range in presentation order. A hidden or stale
    /// anchor produces no range rather than reaching through a peer mirror.
    static func rangeSelectionIDs(
        anchorID: UUID,
        targetID: UUID,
        visibleWorkspaceIDs: [UUID]
    ) -> [UUID] {
        guard let anchorIndex = visibleWorkspaceIDs.firstIndex(of: anchorID),
              let targetIndex = visibleWorkspaceIDs.firstIndex(of: targetID)
        else { return [] }
        let lower = min(anchorIndex, targetIndex)
        let upper = max(anchorIndex, targetIndex)
        return Array(visibleWorkspaceIDs[lower...upper])
    }

    static func contextTargetIDs(
        clickedID: UUID,
        selectedIDs: Set<UUID>,
        visibleWorkspaceIDs: [UUID]
    ) -> [UUID] {
        let baseIDs = selectedIDs.contains(clickedID) ? selectedIDs : [clickedID]
        return visibleWorkspaceIDs.filter { baseIDs.contains($0) }
    }
}

enum SidebarActiveTabIndicatorStyle: String, CaseIterable, Identifiable {
    case leftRail
    case solidFill

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .leftRail:
            return "Left Rail"
        case .solidFill:
            return "Solid Fill"
        }
    }
}

enum SidebarActiveTabIndicatorSettings {
    static let styleKey = "sidebarActiveTabIndicatorStyle"
    static let defaultStyle: SidebarActiveTabIndicatorStyle = .leftRail

    static func resolvedStyle(rawValue: String?) -> SidebarActiveTabIndicatorStyle {
        guard let rawValue else { return defaultStyle }
        if let style = SidebarActiveTabIndicatorStyle(rawValue: rawValue) {
            return style
        }

        // Legacy values from earlier iterations map to the closest modern option.
        switch rawValue {
        case "rail":
            return .leftRail
        case "border", "wash", "lift", "typography", "washRail", "blueWashColorRail":
            return .solidFill
        default:
            return defaultStyle
        }
    }

    static func current(defaults: UserDefaults = .standard) -> SidebarActiveTabIndicatorStyle {
        resolvedStyle(rawValue: defaults.string(forKey: styleKey))
    }
}

enum WorkspacePlacementSettings {
    static let placementKey = "newWorkspacePlacement"
    static let defaultPlacement: NewWorkspacePlacement = .afterCurrent

    static func current(defaults: UserDefaults = .standard) -> NewWorkspacePlacement {
        guard let raw = defaults.string(forKey: placementKey),
              let placement = NewWorkspacePlacement(rawValue: raw) else {
            return defaultPlacement
        }
        return placement
    }

    static func insertionIndex(
        placement: NewWorkspacePlacement,
        selectedIndex: Int?,
        selectedIsPinned: Bool,
        pinnedCount: Int,
        totalCount: Int
    ) -> Int {
        let clampedTotalCount = max(0, totalCount)
        let clampedPinnedCount = max(0, min(pinnedCount, clampedTotalCount))

        switch placement {
        case .top:
            // Keep pinned workspaces grouped at the top by inserting ahead of unpinned items.
            return clampedPinnedCount
        case .end:
            return clampedTotalCount
        case .afterCurrent:
            guard let selectedIndex, clampedTotalCount > 0 else {
                return clampedTotalCount
            }
            let clampedSelectedIndex = max(0, min(selectedIndex, clampedTotalCount - 1))
            if selectedIsPinned {
                return clampedPinnedCount
            }
            return min(clampedSelectedIndex + 1, clampedTotalCount)
        }
    }
}

struct WorkspaceTabColorEntry: Equatable, Identifiable {
    let name: String
    let hex: String

    var id: String { "\(name)-\(hex)" }
}

enum WorkspaceTabColorSettings {
    static let defaultOverridesKey = "workspaceTabColor.defaultOverrides"
    static let customColorsKey = "workspaceTabColor.customColors"
    static let maxCustomColors = 24
    private static var standardPaletteCache: [WorkspaceTabColorEntry]?
    private(set) static var standardPaletteComputationCount = 0

    private static let originalPRPalette: [WorkspaceTabColorEntry] = [
        WorkspaceTabColorEntry(name: "Red", hex: "#C0392B"),
        WorkspaceTabColorEntry(name: "Crimson", hex: "#922B21"),
        WorkspaceTabColorEntry(name: "Orange", hex: "#A04000"),
        WorkspaceTabColorEntry(name: "Amber", hex: "#7D6608"),
        WorkspaceTabColorEntry(name: "Olive", hex: "#4A5C18"),
        WorkspaceTabColorEntry(name: "Green", hex: "#196F3D"),
        WorkspaceTabColorEntry(name: "Teal", hex: "#006B6B"),
        WorkspaceTabColorEntry(name: "Aqua", hex: "#0E6B8C"),
        WorkspaceTabColorEntry(name: "Blue", hex: "#1565C0"),
        WorkspaceTabColorEntry(name: "Navy", hex: "#1A5276"),
        WorkspaceTabColorEntry(name: "Indigo", hex: "#283593"),
        WorkspaceTabColorEntry(name: "Purple", hex: "#6A1B9A"),
        WorkspaceTabColorEntry(name: "Magenta", hex: "#AD1457"),
        WorkspaceTabColorEntry(name: "Rose", hex: "#880E4F"),
        WorkspaceTabColorEntry(name: "Brown", hex: "#7B3F00"),
        WorkspaceTabColorEntry(name: "Charcoal", hex: "#3E4B5E"),
    ]

    static var defaultPalette: [WorkspaceTabColorEntry] {
        originalPRPalette
    }

    static func palette(defaults: UserDefaults = .standard) -> [WorkspaceTabColorEntry] {
        if defaults === UserDefaults.standard, let standardPaletteCache {
            return standardPaletteCache
        }

        let palette = defaultPaletteWithOverrides(defaults: defaults) + customColorEntries(defaults: defaults)
        if defaults === UserDefaults.standard {
            standardPaletteCache = palette
            standardPaletteComputationCount += 1
        }
        return palette
    }

    static func defaultPaletteWithOverrides(defaults: UserDefaults = .standard) -> [WorkspaceTabColorEntry] {
        let palette = defaultPalette
        let overrides = defaultOverrideMap(defaults: defaults)
        return palette.map { entry in
            WorkspaceTabColorEntry(name: entry.name, hex: overrides[entry.name] ?? entry.hex)
        }
    }

    static func defaultColorHex(named name: String, defaults: UserDefaults = .standard) -> String {
        let palette = defaultPalette
        guard let entry = palette.first(where: { $0.name == name }) else {
            return palette.first?.hex ?? "#1565C0"
        }
        return defaultOverrideMap(defaults: defaults)[name] ?? entry.hex
    }

    static func setDefaultColor(named name: String, hex: String, defaults: UserDefaults = .standard) {
        let palette = defaultPalette
        guard let entry = palette.first(where: { $0.name == name }),
              let normalized = normalizedHex(hex) else { return }

        var overrides = defaultOverrideMap(defaults: defaults)
        if normalized == entry.hex {
            overrides.removeValue(forKey: name)
        } else {
            overrides[name] = normalized
        }
        saveDefaultOverrideMap(overrides, defaults: defaults)
    }

    static func customColors(defaults: UserDefaults = .standard) -> [String] {
        guard let raw = defaults.array(forKey: customColorsKey) as? [String] else { return [] }
        var result: [String] = []
        var seen: Set<String> = []
        for value in raw {
            guard let normalized = normalizedHex(value), seen.insert(normalized).inserted else { continue }
            result.append(normalized)
            if result.count >= maxCustomColors { break }
        }
        return result
    }

    static func customColorEntries(defaults: UserDefaults = .standard) -> [WorkspaceTabColorEntry] {
        customColors(defaults: defaults).enumerated().map { index, hex in
            WorkspaceTabColorEntry(name: "Custom \(index + 1)", hex: hex)
        }
    }

    @discardableResult
    static func addCustomColor(_ hex: String, defaults: UserDefaults = .standard) -> String? {
        guard let normalized = normalizedHex(hex) else { return nil }
        var colors = customColors(defaults: defaults)
        colors.removeAll { $0 == normalized }
        colors.insert(normalized, at: 0)
        setCustomColors(colors, defaults: defaults)
        return normalized
    }

    static func removeCustomColor(_ hex: String, defaults: UserDefaults = .standard) {
        guard let normalized = normalizedHex(hex) else { return }
        var colors = customColors(defaults: defaults)
        colors.removeAll { $0 == normalized }
        setCustomColors(colors, defaults: defaults)
    }

    static func setCustomColors(_ hexes: [String], defaults: UserDefaults = .standard) {
        var normalizedColors: [String] = []
        var seen: Set<String> = []
        for value in hexes {
            guard let normalized = normalizedHex(value), seen.insert(normalized).inserted else { continue }
            normalizedColors.append(normalized)
            if normalizedColors.count >= maxCustomColors { break }
        }

        if normalizedColors.isEmpty {
            defaults.removeObject(forKey: customColorsKey)
        } else {
            defaults.set(normalizedColors, forKey: customColorsKey)
        }
        invalidatePaletteCacheIfNeeded(defaults: defaults)
    }

    static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultOverridesKey)
        defaults.removeObject(forKey: customColorsKey)
        invalidatePaletteCacheIfNeeded(defaults: defaults)
    }

    static func normalizedHex(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let body = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard body.count == 6 else { return nil }
        guard UInt64(body, radix: 16) != nil else { return nil }
        return "#" + body.uppercased()
    }

    static func displayColor(
        hex: String,
        colorScheme: ColorScheme,
        forceBright: Bool = false
    ) -> Color? {
        guard let color = displayNSColor(hex: hex, colorScheme: colorScheme, forceBright: forceBright) else {
            return nil
        }
        return Color(nsColor: color)
    }

    static func displayNSColor(
        hex: String,
        colorScheme: ColorScheme,
        forceBright: Bool = false
    ) -> NSColor? {
        guard let normalized = normalizedHex(hex),
              let baseColor = NSColor(hex: normalized) else {
            return nil
        }

        if forceBright || colorScheme == .dark {
            return brightenedForDarkAppearance(baseColor)
        }
        return baseColor
    }

    private static func defaultOverrideMap(defaults: UserDefaults) -> [String: String] {
        guard let raw = defaults.dictionary(forKey: defaultOverridesKey) as? [String: String] else { return [:] }
        let validNames = Set(defaultPalette.map(\.name))
        var normalized: [String: String] = [:]
        for (name, hex) in raw {
            guard validNames.contains(name),
                  let normalizedHex = normalizedHex(hex) else { continue }
            normalized[name] = normalizedHex
        }
        return normalized
    }

    private static func saveDefaultOverrideMap(_ map: [String: String], defaults: UserDefaults) {
        if map.isEmpty {
            defaults.removeObject(forKey: defaultOverridesKey)
        } else {
            defaults.set(map, forKey: defaultOverridesKey)
        }
        invalidatePaletteCacheIfNeeded(defaults: defaults)
    }

    static func invalidateStandardPaletteCache() {
        standardPaletteCache = nil
    }

    private static func invalidatePaletteCacheIfNeeded(defaults: UserDefaults) {
        guard defaults === UserDefaults.standard else { return }
        invalidateStandardPaletteCache()
    }

    private static func brightenedForDarkAppearance(_ color: NSColor) -> NSColor {
        let rgbColor = color.usingColorSpace(.sRGB) ?? color
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        rgbColor.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        let boostedBrightness = min(1, max(brightness, 0.62) + ((1 - brightness) * 0.28))
        // Preserve neutral grays when brightening to avoid introducing hue shifts.
        let boostedSaturation: CGFloat
        if saturation <= 0.08 {
            boostedSaturation = saturation
        } else {
            boostedSaturation = min(1, saturation + ((1 - saturation) * 0.12))
        }

        return NSColor(
            hue: hue,
            saturation: boostedSaturation,
            brightness: boostedBrightness,
            alpha: alpha
        )
    }
}

/// Coalesces repeated main-thread signals into one callback after a short delay.
/// Useful for notification storms where only the latest update matters.
final class NotificationBurstCoalescer {
    private let delay: TimeInterval
    private var isFlushScheduled = false
    private var pendingAction: (() -> Void)?

    init(delay: TimeInterval = 1.0 / 30.0) {
        self.delay = max(0, delay)
    }

    func signal(_ action: @escaping () -> Void) {
        precondition(Thread.isMainThread, "NotificationBurstCoalescer must be used on the main thread")
        pendingAction = action
        scheduleFlushIfNeeded()
    }

    private func scheduleFlushIfNeeded() {
        guard !isFlushScheduled else { return }
        isFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.flush()
        }
    }

    private func flush() {
        precondition(Thread.isMainThread, "NotificationBurstCoalescer must be used on the main thread")
        isFlushScheduled = false
        guard let action = pendingAction else { return }
        pendingAction = nil
        action()
        if pendingAction != nil {
            scheduleFlushIfNeeded()
        }
    }
}

struct RecentlyClosedBrowserStack {
    private(set) var entries: [ClosedBrowserPanelRestoreSnapshot] = []
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var isEmpty: Bool {
        entries.isEmpty
    }

    mutating func push(_ snapshot: ClosedBrowserPanelRestoreSnapshot) {
        entries.append(snapshot)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
    }

    mutating func pop() -> ClosedBrowserPanelRestoreSnapshot? {
        entries.popLast()
    }
}

#if DEBUG
// Sample the actual IOSurface-backed terminal layer at vsync cadence so UI tests can reliably
// catch a single compositor-frame blank flash and any transient compositor scaling (stretched text).
//
// This is DEBUG-only and used only for UI tests; no polling or display-link loops exist in normal app runtime.
final class VsyncIOSurfaceTimelineState {
    struct Target {
        let label: String
        let sample: @MainActor () -> GhosttySurfaceScrollView.DebugFrameSample?
    }

    let frameCount: Int
    let closeFrame: Int
    let lock = NSLock()

    var framesWritten = 0
    var inFlight = false
    var finished = false

    var scheduledActions: [(frame: Int, action: () -> Void)] = []
    var nextActionIndex: Int = 0

    var targets: [Target] = []

    // Results
    var firstBlank: (label: String, frame: Int)?
    var firstSizeMismatch: (label: String, frame: Int, ios: String, expected: String)?
    var trace: [String] = []

    var link: CVDisplayLink?
    var continuation: CheckedContinuation<Void, Never>?

    init(frameCount: Int, closeFrame: Int) {
        self.frameCount = frameCount
        self.closeFrame = closeFrame
    }

    func tryBeginCapture() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finished { return false }
        if inFlight { return false }
        inFlight = true
        return true
    }

    func endCapture() {
        lock.lock()
        inFlight = false
        lock.unlock()
    }

    func finish() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }
}

func termMeshVsyncIOSurfaceTimelineCallback(
    _ displayLink: CVDisplayLink,
    _ inNow: UnsafePointer<CVTimeStamp>,
    _ inOutputTime: UnsafePointer<CVTimeStamp>,
    _ flagsIn: CVOptionFlags,
    _ flagsOut: UnsafeMutablePointer<CVOptionFlags>,
    _ ctx: UnsafeMutableRawPointer?
) -> CVReturn {
    guard let ctx else { return kCVReturnSuccess }
    let st = Unmanaged<VsyncIOSurfaceTimelineState>.fromOpaque(ctx).takeUnretainedValue()
    if !st.tryBeginCapture() { return kCVReturnSuccess }

    // Sample on the main thread. Using async (not sync) to avoid deadlock risk if the main
    // thread is ever blocked waiting on CVDisplayLink. The tryBeginCapture/endCapture gate
    // ensures at most one async block is in-flight at a time, so framesWritten stays consistent.
    // Note: async may skip a frame if the main thread is busy — acceptable for this debug utility.
    DispatchQueue.main.async {
        defer { st.endCapture() }
        guard st.framesWritten < st.frameCount else { return }

        while st.nextActionIndex < st.scheduledActions.count {
            let next = st.scheduledActions[st.nextActionIndex]
            if next.frame != st.framesWritten { break }
            st.nextActionIndex += 1
            next.action()
        }

        for t in st.targets {
            guard let s = t.sample() else { continue }

            let iosW = s.iosurfaceWidthPx
            let iosH = s.iosurfaceHeightPx
            let expW = s.expectedWidthPx
            let expH = s.expectedHeightPx
            let gravity = s.layerContentsGravity
            let hasDimensions = iosW > 0 && iosH > 0 && expW > 0 && expH > 0
            let dw = hasDimensions ? abs(iosW - expW) : 0
            let dh = hasDimensions ? abs(iosH - expH) : 0
            let hasSizeMismatch = hasDimensions && (dw > 2 || dh > 2)
            let stretchRisk = (gravity == CALayerContentsGravity.resize.rawValue)

            // Ignore setup/warmup frames before the close action. We only care about
            // regressions that happen at/after the close mutation.
            if st.firstBlank == nil, st.framesWritten >= st.closeFrame, s.isProbablyBlank {
                st.firstBlank = (label: t.label, frame: st.framesWritten)
            }

            if st.firstSizeMismatch == nil,
               st.framesWritten >= st.closeFrame,
               stretchRisk,
               hasSizeMismatch {
                st.firstSizeMismatch = (
                    label: t.label,
                    frame: st.framesWritten,
                    ios: "\(iosW)x\(iosH)",
                    expected: "\(expW)x\(expH)"
                )
            }

            if st.trace.count < 200 {
                st.trace.append("\(st.framesWritten):\(t.label):blank=\(s.isProbablyBlank ? 1 : 0):ios=\(iosW)x\(iosH):exp=\(expW)x\(expH):gravity=\(gravity):key=\(s.layerContentsKey)")
            }
        }

        st.framesWritten += 1

        // Stop/resume inside the async block so framesWritten is up to date.
        if st.framesWritten >= st.frameCount, let link = st.link {
            CVDisplayLinkStop(link)
            st.finish()
            Unmanaged<VsyncIOSurfaceTimelineState>.fromOpaque(ctx).release()
        }
    }

    return kCVReturnSuccess
}
#endif
