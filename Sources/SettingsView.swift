import AppKit
import SwiftUI
import PeerProto

enum SettingsValueSource: String, Equatable {
    case ghosttyConfig = "Ghostty config"
    case automatic = "Automatic"
    case appOverride = "App override"
}

func ghosttySettingSource(isSet: Bool) -> SettingsValueSource {
    isSet ? .appOverride : .ghosttyConfig
}

func appSettingSource(isCustom: Bool) -> SettingsValueSource {
    isCustom ? .appOverride : .automatic
}

func terminalThemeSettingSource(theme: String, companion: String) -> SettingsValueSource {
    guard theme.isEmpty else { return .appOverride }
    return companion.isEmpty ? .ghosttyConfig : .automatic
}

func terminalFallbackFontSettingSource(primary: String, fallback: String) -> SettingsValueSource {
    guard !primary.isEmpty else { return .ghosttyConfig }
    return .appOverride
}

func fontSmoothingStrengthSettingSource(isEnabled: Bool) -> SettingsValueSource {
    isEnabled ? .appOverride : .ghosttyConfig
}

func terminalThemeSettingDetail(theme: String, companion: String, companionLabel: String) -> String? {
    guard theme.isEmpty, !companion.isEmpty else { return nil }
    return String(
        format: LanguageSettings.localized("Uses %@"),
        locale: LanguageSettings.currentLocale(),
        LanguageSettings.localized(companionLabel)
    )
}

func showsFontSmoothingStrength(isEnabled: Bool) -> Bool {
    isEnabled
}

func showsPaneTransitionDuration(isEnabled: Bool) -> Bool {
    isEnabled
}

enum ScrollbackSummary: Equatable {
    case ghosttyConfig
    case megabytes(Int)
    case unlimited
}

func scrollbackSummary(for bytes: Int) -> ScrollbackSummary {
    switch bytes {
    case ...0: return .ghosttyConfig
    case Int.max: return .unlimited
    default: return .megabytes(bytes / 1_000_000)
    }
}

func scrollbackSummaryDetail(for bytes: Int) -> String {
    let scope = LanguageSettings.localized("New terminals only.")
    switch scrollbackSummary(for: bytes) {
    case .ghosttyConfig:
        return scope
    case .megabytes(let megabytes):
        let perTerminal = String(
            format: LanguageSettings.localized("%lld MB per terminal"),
            locale: LanguageSettings.currentLocale(),
            megabytes
        )
        return perTerminal + " · " + scope
    case .unlimited:
        return LanguageSettings.localized("Unlimited") + " · " + scope
    }
}

func settingsStatusSubtitle(_ source: SettingsValueSource, detail: String? = nil) -> String {
    let status = LanguageSettings.localized(source.rawValue)
    guard let detail else { return status }
    return "\(status) · \(detail)"
}

func scrollbackSubtitle(for bytes: Int) -> String {
    switch scrollbackSummary(for: bytes) {
    case .ghosttyConfig:
        return settingsStatusSubtitle(.ghosttyConfig, detail: scrollbackSummaryDetail(for: bytes))
    case .megabytes:
        return settingsStatusSubtitle(.appOverride, detail: scrollbackSummaryDetail(for: bytes))
    case .unlimited:
        return settingsStatusSubtitle(.appOverride, detail: scrollbackSummaryDetail(for: bytes))
    }
}

enum FontSmoothingStrength: String, Equatable {
    case light = "Light"
    case balanced = "Balanced"
    case strong = "Strong"
}

func fontSmoothingStrength(for value: Int) -> FontSmoothingStrength {
    switch value {
    case ..<85: return .light
    case ..<170: return .balanced
    default: return .strong
    }
}

func fontSmoothingStrengthDetail(for value: Int) -> String {
    "\(LanguageSettings.localized(fontSmoothingStrength(for: value).rawValue)) · \(value) / 255"
}

enum PaneTransitionSpeed: String, Equatable {
    case fast = "Fast"
    case standard = "Standard"
    case slow = "Slow"
}

func paneTransitionSpeed(for duration: Double) -> PaneTransitionSpeed {
    switch PaneTransitionAnimationSettings.clampedDuration(duration) {
    case ...0.2: return .fast
    case ...0.4: return .standard
    default: return .slow
    }
}

func paneTransitionSpeedDetail(for duration: Double) -> String {
    let milliseconds = Int((PaneTransitionAnimationSettings.clampedDuration(duration) * 1000).rounded())
    return "\(LanguageSettings.localized(paneTransitionSpeed(for: duration).rawValue)) · \(milliseconds) ms"
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case app = "app"
    case terminal = "terminal"
    case terminalThemes = "terminalThemes"
    case workspaceColors = "workspaceColors"
    case automation = "automation"
    case agentTeams = "agentTeams"
    case agentRunbooks = "agentRunbooks"
    case agentCLIPaths = "agentCLIPaths"
    case agentModels = "agentModels"
    case worktrees = "worktrees"
    case dashboard = "dashboard"
    case mobileRemoteControl = "mobileRemoteControl"
    case services = "services"
    case peerFederation = "peerFederation"
    case browser = "browser"
    case imeInputBar = "imeInputBar"
    case keyboardShortcuts = "keyboardShortcuts"
    case projectSync = "projectSync"
    case reset = "reset"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .app: return "App"
        case .terminal: return "Terminal"
        case .terminalThemes: return "Terminal Themes"
        case .workspaceColors: return "Workspace Colors"
        case .automation: return "Automation"
        case .agentTeams: return "Agent Teams"
        case .agentRunbooks: return "Agent Runbooks"
        case .agentCLIPaths: return "Agent CLI Paths"
        case .agentModels: return "Agent Models"
        case .worktrees: return "Worktrees"
        case .dashboard: return "Dashboard"
        case .mobileRemoteControl: return "Mobile Remote Control"
        case .services: return "Services"
        case .browser: return "Browser"
        case .imeInputBar: return "IME Input Bar"
        case .keyboardShortcuts: return "Keyboard Shortcuts"
        case .peerFederation: return "Peer Federation"
        case .projectSync: return "Project Sync"
        case .reset: return "Reset"
        }
    }

    var icon: String {
        switch self {
        case .app: return "gear"
        case .terminal: return "character.cursor.ibeam"
        case .terminalThemes: return "paintbrush"
        case .workspaceColors: return "paintpalette"
        case .automation: return "bolt.horizontal"
        case .agentTeams: return "person.3"
        case .agentRunbooks: return "book.closed"
        case .agentCLIPaths: return "terminal"
        case .agentModels: return "cpu"
        case .worktrees: return "arrow.triangle.branch"
        case .dashboard: return "gauge.with.dots.needle.33percent"
        case .mobileRemoteControl: return "iphone.radiowaves.left.and.right"
        case .services: return "stethoscope"
        case .browser: return "globe"
        case .imeInputBar: return "keyboard"
        case .keyboardShortcuts: return "command"
        case .peerFederation: return "antenna.radiowaves.left.and.right"
        case .projectSync: return "arrow.triangle.2.circlepath"
        case .reset: return "arrow.counterclockwise"
        }
    }

    var category: SettingsSectionCategory {
        switch self {
        case .app, .terminal, .terminalThemes, .workspaceColors: return .general
        case .automation, .agentTeams, .agentRunbooks, .agentCLIPaths, .agentModels, .worktrees: return .agents
        case .dashboard, .mobileRemoteControl, .services, .peerFederation, .projectSync: return .network
        case .browser: return .browser
        case .imeInputBar, .keyboardShortcuts: return .input
        case .reset: return .system
        }
    }

    var searchKeywords: [String] {
        switch self {
        case .app: return ["app", "update", "channel", "preview", "stable", "homebrew", "language", "system", "english", "korean", "theme", "appearance", "dark", "light", "workspace", "placement", "session", "restore", "dock", "badge", "quit", "warn", "rename", "sidebar", "branch", "reorder", "notification", "experimental", "mirror", "peer hosts", "distributed", "coordinator", "review board"]
        case .terminal: return ["terminal", "font", "fallback", "cjk", "size", "smoothing", "thicken", "cursor", "scrollback", "history", "buffer", "monospace", "family", "pane", "split", "divider", "opacity", "focus", "bold", "title", "highlight", "emphasis", "spacing", "gap", "padding", "inset", "animation", "transition", "motion", "duration", "speed", "memory", "swap", "guard"]
        case .terminalThemes: return ["theme", "terminal", "light", "dark", "color", "palette", "contrast", "preview", "ghostty"]
        case .workspaceColors: return ["workspace", "color", "indicator", "palette", "custom"]
        case .automation: return ["automation", "socket", "claude", "port", "integration", "password"]
        case .agentTeams: return ["agent", "team", "leader", "model", "directory", "rendering", "interval", "refresh", "recycle", "auto", "delegation", "distribution", "worker", "participation", "canary", "shadow", "overlap"]
        case .agentRunbooks: return ["agent", "runbook", "skill", "claude", "codex", "opencode", "install", "role"]
        case .agentCLIPaths: return ["cli", "path", "binary", "agent"] + AgentRolePreset.knownCLIs
        case .agentModels: return ["model", "custom", "version", "gemini", "codex", "kiro", "claude", "preview"]
        case .worktrees: return ["worktrees", "worktree", "base directory", "cleanup", "auto", "disk", "space", "build cache", "cargo", "target", "reclaim", "gc"]
        case .dashboard: return ["dashboard", "http", "localhost", "port", "remote"]
        case .mobileRemoteControl: return ["mobile", "remote control", "phone", "tailscale", "tailnet", "listener", "rc", "9877"]
        case .services: return ["services", "daemon", "doctor", "status", "restart", "subsystem", "log", "shell", "integration", "health"]
        case .browser: return ["browser", "search", "engine", "theme", "link", "history", "http", "insecure", "suggestion"]
        case .imeInputBar: return ["ime", "input", "bar", "font", "height", "cjk"]
        case .keyboardShortcuts: return ["keyboard", "shortcut", "keybinding", "hotkey"]
        case .peerFederation: return ["peer", "federation", "remote", "ssh", "relay", "share", "bonjour", "lan", "sleep", "awake"]
        case .projectSync: return ["project", "sync", "manifest", "device", "conflict", "recovery", "gc"]
        case .reset: return ["reset", "clear", "defaults"]
        }
    }
}

enum SettingsSectionCategory: String {
    case general = "General"
    case agents = "Agents"
    case network = "Network"
    case browser = "Browser"
    case input = "Input"
    case system = "System"
}

struct SettingsView: View {
    private let contentTopInset: CGFloat = 8
    private let pickerColumnWidth: CGFloat = 196

    @AppStorage(AppearanceSettings.appearanceModeKey) private var appearanceMode = AppearanceSettings.defaultMode.rawValue
    @AppStorage(LanguageSettings.languageModeKey) private var languageMode = LanguageSettings.defaultMode.rawValue
    @AppStorage(SocketControlSettings.appStorageKey) private var socketControlMode = SocketControlSettings.defaultMode.rawValue
    @AppStorage(ClaudeCodeIntegrationSettings.hooksEnabledKey)
    private var claudeCodeHooksEnabled = ClaudeCodeIntegrationSettings.defaultHooksEnabled
    @AppStorage("termMeshPortBase") private var termMeshPortBase = 9100
    @AppStorage("termMeshPortRange") private var termMeshPortRange = 10
    @AppStorage(BrowserSearchSettings.searchEngineKey) private var browserSearchEngine = BrowserSearchSettings.defaultSearchEngine.rawValue
    @AppStorage(BrowserSearchSettings.searchSuggestionsEnabledKey) private var browserSearchSuggestionsEnabled = BrowserSearchSettings.defaultSearchSuggestionsEnabled
    @AppStorage(BrowserThemeSettings.modeKey) private var browserThemeMode = BrowserThemeSettings.defaultMode.rawValue
    @AppStorage(BrowserLinkOpenSettings.openTerminalLinksInTermMeshBrowserKey) private var openTerminalLinksInTermMeshBrowser = BrowserLinkOpenSettings.defaultOpenTerminalLinksInTermMeshBrowser
    @AppStorage(BrowserLinkOpenSettings.interceptTerminalOpenCommandInTermMeshBrowserKey)
    private var interceptTerminalOpenCommandInTermMeshBrowser = BrowserLinkOpenSettings.initialInterceptTerminalOpenCommandInTermMeshBrowserValue()
    @AppStorage(BrowserLinkOpenSettings.browserHostWhitelistKey) private var browserHostWhitelist = BrowserLinkOpenSettings.defaultBrowserHostWhitelist
    @AppStorage(BrowserInsecureHTTPSettings.allowlistKey) private var browserInsecureHTTPAllowlist = BrowserInsecureHTTPSettings.defaultAllowlistText
    @AppStorage(NotificationBadgeSettings.dockBadgeEnabledKey) private var notificationDockBadgeEnabled = NotificationBadgeSettings.defaultDockBadgeEnabled
    @AppStorage(QuitWarningSettings.warnBeforeQuitKey) private var warnBeforeQuitShortcut = QuitWarningSettings.defaultWarnBeforeQuit
    @StableAppStorage(PasteShelfCaptureSettings.captureTextKey)
    private var pasteShelfCaptureText = PasteShelfCaptureSettings.defaultCaptureText
    @StableAppStorage(CommandPaletteRenameSelectionSettings.selectAllOnFocusKey)
    private var commandPaletteRenameSelectAllOnFocus = CommandPaletteRenameSelectionSettings.defaultSelectAllOnFocus
    @StableAppStorage(CommandPaletteSwitcherSettings.styleKey)
    private var commandPaletteSwitcherStyle = CommandPaletteSwitcherSettings.defaultStyle.rawValue
    @AppStorage(WorkspacePlacementSettings.placementKey) private var newWorkspacePlacement = WorkspacePlacementSettings.defaultPlacement.rawValue
    @AppStorage(WorkspaceAutoReorderSettings.key) private var workspaceAutoReorder = WorkspaceAutoReorderSettings.defaultValue
    @AppStorage(SessionRestoreSettings.modeKey) private var sessionRestoreMode = SessionRestoreSettings.defaultMode.rawValue
    @AppStorage(SidebarBranchLayoutSettings.key) private var sidebarBranchVerticalLayout = SidebarBranchLayoutSettings.defaultVerticalLayout
    @StableAppStorage(SidebarPresentationSettings.separatedSectionsEnabledKey)
    private var sidebarSeparatedSectionsEnabled = SidebarPresentationSettings.defaultSeparatedSectionsEnabled
    @AppStorage(SidebarActiveTabIndicatorSettings.styleKey)
    private var sidebarActiveTabIndicatorStyle = SidebarActiveTabIndicatorSettings.defaultStyle.rawValue
    // The two UserDefaults halves of the coordinator gate. The env half
    // (TERMMESH_COORDINATOR_ENABLED) is intentionally NOT here: a release
    // build never sets it, so flipping this toggle in a shipped app enables
    // the cross-host UI without ever launching a coordinator — safe until the
    // feature is ready to ship on by itself.
    @StableAppStorage(ReviewBoardCoordinatorSettings.distributedFeatureKey)
    private var distributedWorkspacesEnabled = ReviewBoardCoordinatorSettings.defaultDistributedWorkspacesEnabled
    @StableAppStorage(ReviewBoardSettings.enabledKey)
    private var reviewBoardEnabled = ReviewBoardSettings.defaultEnabled
    @AppStorage("teamDefaultLeaderMode") private var teamDefaultLeaderMode = "claude"
    @StableAppStorage(ProjectDelegationLevel.defaultLevelKey)
    private var teamDefaultDelegationLevel = ProjectDelegationLevel.leaderFirst.rawValue

    /// Whether agents get a pane the app draws instead of a terminal.
    ///
    /// Stored under the pane key; the transport key is written alongside it,
    /// because a native pane *is* the pipe transport with no terminal around
    /// it and turning on one without the other does nothing.
    @StableAppStorage(AgentPipeTransport.nativePanelKey)
    private var agentNativePanes = AgentPipeTransport.defaultNativePanel
    @AppStorage("teamDefaultModel") private var teamDefaultModel = "sonnet"
    @AppStorage("teamDefaultWorkingDirectory") private var teamDefaultWorkingDirectory = ""
    @StableAppStorage(ProjectLocationSettings.localProjectsRootKey)
    private var localProjectsRoot = ProjectLocationSettings.defaultLocalProjectsRoot
    @StableAppStorage(ProjectLocationSettings.repositorySearchRootsKey)
    private var repositorySearchRoots = ""
    @AppStorage("agentRenderingInterval") private var agentRenderingInterval = 3
    // Phase 2 headless: idle-park threshold (0 = disabled, max 1440 min/24h)
    @AppStorage("headlessIdleParkMinutes") private var headlessIdleParkMinutes = 60
    // Phase 2 headless: archive retention (days, 1–30)
    @AppStorage("headlessSessionRetentionDays") private var headlessSessionRetentionDays = 7
    @StableAppStorage("cliPath.claude") private var cliPathClaude = ""
    @StableAppStorage("cliPath.kiro") private var cliPathKiro = ""
    @StableAppStorage("cliPath.codex") private var cliPathCodex = ""
    @StableAppStorage("cliPath.gemini") private var cliPathGemini = ""
    @AppStorage("imeBarFontSize") private var imeBarFontSize = IMEInputBarSettings.defaultFontSize
    @AppStorage("imeBarHeight") private var imeBarHeight = IMEInputBarSettings.defaultHeight
    @StableAppStorage("termmesh.autoRecycle.globalDefault") private var autoRecycleGlobalDefault: Int = 0
    @AppStorage(TermMeshDaemon.dashboardEnabledKey) private var dashboardEnabled = true
    @AppStorage(TermMeshDaemon.dashboardLocalhostOnlyKey) private var dashboardLocalhostOnly = true
    @AppStorage(TermMeshDaemon.dashboardPortKey) private var dashboardPort = 9876
    @AppStorage(TermMeshDaemon.dashboardPasswordKey) private var dashboardPassword = ""
    // Mobile remote control (docs/mobile-remote-control.md §4.4). Same
    // auto-restart contract as the dashboard: the daemon reads these at start.
    @AppStorage(TermMeshDaemon.mobileEnabledKey) private var mobileEnabled = false
    @AppStorage(TermMeshDaemon.mobileAuthKey) private var mobileAuth = "tailscale"
    @AppStorage(TermMeshDaemon.mobileAllowedLoginsKey) private var mobileAllowedLogins = ""
    @AppStorage(TermMeshDaemon.mobilePortKey) private var mobilePort = TermMeshDaemon.defaultMobilePort
    @StableAppStorage(PaneMemoryGuardAction.defaultsKey) private var paneMemoryGuardAction = PaneMemoryGuardAction.default.rawValue
    @StableAppStorage(MobileRemoteControlSettings.showsAllPanesKey) private var mobileShowsAllPanes = false
    @AppStorage(TerminalSettingsOverride.fontFamilyKey) private var terminalFontFamily = ""
    @AppStorage(TerminalSettingsOverride.fallbackFontFamilyKey) private var terminalFallbackFontFamily = ""
    @State private var fallbackFontSupport: [String: Set<String>]?
    @AppStorage(TerminalSettingsOverride.fontSizeKey) private var terminalFontSize: Double = 0
    @AppStorage(TerminalSettingsOverride.fontSmoothingKey) private var terminalFontSmoothing = false
    @AppStorage(TerminalSettingsOverride.fontSmoothingStrengthKey) private var terminalFontSmoothingStrength = TerminalSettingsOverride.defaultFontSmoothingStrength
    @State private var terminalFontSmoothingStrengthDraft = TerminalSettingsOverride.defaultFontSmoothingStrength
    @AppStorage(TerminalSettingsOverride.themeLightKey) private var terminalThemeLight = ""
    @AppStorage(TerminalSettingsOverride.themeDarkKey) private var terminalThemeDark = ""
    @AppStorage(TerminalSettingsOverride.backgroundOpacityKey) private var terminalBgOpacity: Double = -1
    @AppStorage(TerminalSettingsOverride.cursorColorKey) private var terminalCursorColor = ""
    @AppStorage(TerminalSettingsOverride.cursorStyleKey) private var terminalCursorStyle = ""
    @AppStorage(TerminalSettingsOverride.cursorEffectKey) private var terminalCursorEffect = ""
    @AppStorage(PaneCursorJumpSettings.styleKey) private var paneCursorJumpStyle = PaneCursorJumpSettings.defaultStyle.rawValue
    @AppStorage(TerminalSettingsOverride.scrollbackLimitKey) private var terminalScrollback: Int = 0
    @AppStorage(TerminalSettingsOverride.unfocusedSplitOpacityKey) private var terminalUnfocusedOpacity: Double = -1
    @AppStorage(PaneGapSettings.key) private var paneCardGap = PaneGapSettings.defaultValue
    @AppStorage(PaneFocusEmphasisSettings.titleKey) private var paneFocusedTitleBold = PaneFocusEmphasisSettings.defaultTitle
    @StableAppStorage(DaemonOwnedPaneSettings.enabledKey)
    private var daemonOwnedPanes = DaemonOwnedPaneSettings.defaultEnabled
    @AppStorage(ClaudeResume.enabledKey) private var claudeResumeAfterRestart = ClaudeResume.defaultEnabled
    @AppStorage(PaneFocusEmphasisSettings.topHighlightKey)
    private var paneFocusedTopHighlight = PaneFocusEmphasisSettings.defaultTopHighlight
    @AppStorage(PaneTransitionAnimationSettings.key) private var paneTransitionAnimations = PaneTransitionAnimationSettings.defaultValue
    @AppStorage(PaneTransitionAnimationSettings.durationKey)
    private var paneTransitionAnimationDuration = PaneTransitionAnimationSettings.defaultDuration
    @AppStorage(PanePaddingSettings.horizontalKey) private var panePaddingX = PanePaddingSettings.defaultHorizontal
    @AppStorage(PanePaddingSettings.topKey) private var panePaddingTop = PanePaddingSettings.defaultTop
    @AppStorage(PanePaddingSettings.bottomKey) private var panePaddingBottom = PanePaddingSettings.defaultBottom
    @AppStorage(TerminalSettingsOverride.splitDividerColorKey) private var terminalDividerColor = ""

    @AppStorage(PeerFederationSettings.autoStartKey) private var peerFederationAutoStart = false
    @AppStorage(PeerFederationSettings.socketPathKey) private var peerFederationSocketPath = PeerFederationSettings.defaultSocketPath
    @AppStorage(PeerFederationSettings.displayNameKey) private var peerFederationDisplayName = ""
    @AppStorage(PeerFederationSettings.forceRedrawKey) private var peerFederationForceRedraw = false
    @AppStorage(PeerFederationSettings.exportPaneOriginsKey) private var peerFederationExportPaneOrigins = true
    @AppStorage(PeerFederationSettings.acceptAddedPanesKey) private var peerFederationAcceptAddedPanes = true
    @AppStorage(PeerFederationSettings.sharedSizeRuleKey)
    private var peerFederationSharedSizeRule = PeerFederationSettings.defaultSharedSizeRule.rawValue
    @AppStorage(PeerFederationSettings.keepAwakeKey) private var peerFederationKeepAwake = PeerFederationSettings.defaultKeepAwakeMode.rawValue
    @AppStorage(PeerFederationSettings.inputPathTelemetryKey) private var peerFederationInputPathTelemetry = false
    @AppStorage("peerFederationTailnetPortSharing") private var peerFederationTailnetPortSharing = false
    /// Mirrors `PeerHostCoordinator.shared.isRunning`. Refreshed on
    /// section appear and after every toggle change since the
    /// coordinator state is held outside SwiftUI.
    @State private var peerFederationServerRunning = false

    @Environment(\.daemonService) private var daemonService
    @Environment(\.browserHistoryService) private var browserHistory

    @State private var shortcutResetToken = UUID()
    @State private var settingsTitleLeadingInset: CGFloat = 92
    @State private var settingsSearchQuery = ""
    @State private var showClearBrowserHistoryConfirmation = false
    @State private var showOpenAccessConfirmation = false
    @State private var showPeerIDRegenerateConfirmation = false
    @State private var pendingOpenAccessMode: SocketControlMode?
    @State private var browserHistoryEntryCount: Int = 0
    @State private var browserInsecureHTTPAllowlistDraft = BrowserInsecureHTTPSettings.defaultAllowlistText
    @State private var socketPasswordDraft = ""
    @State private var socketPasswordStatusMessage: String?
    @State private var socketPasswordStatusIsError = false
    @State private var workspaceTabDefaultEntries = WorkspaceTabColorSettings.defaultPaletteWithOverrides()
    @State private var workspaceTabCustomColors = WorkspaceTabColorSettings.customColors()
    @State private var daemonStatusInfo: TermMeshDaemon.DaemonStatus?
    @State private var daemonUpdateState: TermMeshDaemon.InPlaceUpdateState = .idle
    @State private var isDaemonRestarting = false
    @State private var dashboardRestartWork: DispatchWorkItem?
    /// Shells the daemon keeps that no pane shows, read when Settings shows
    /// the Terminal section.
    @State private var unshownShells: [TermMeshDaemon.UserShell] = []
    @State private var showEndUnshownShellsConfirmation = false
    /// A restart or stop waiting for the user, because shells and agents run
    /// in the daemon, and how many it ends (nil: unknown).
    @State private var pendingDaemonAction: (action: DaemonAction, liveSurfaces: Int?)?
    /// Counts restart and stop requests, so the status read of an earlier
    /// one that finishes late does not act over a later one.
    @State private var daemonActionGeneration = 0
    @State private var daemonLogTail: AttributedString?
    @State private var shellHealthEntries: [ShellHealthEntry] = []
    @State private var shellFixCopied = false
    @State private var mobileSetupCopiedCommand: String?
    /// nil until the running daemon has been asked.
    @State private var mobileListenerReport: MobileListenerReport?
    @State private var mobileSettingsRefused = false
    @State private var mobileApplyWork: DispatchWorkItem?
    @State private var peerFederationPeerIDHex = "Loading..."
    @State private var peerFederationPeerIDStatusMessage: String?
    @State private var peerFederationPeerIDStatusIsError = false
    @State private var selectedSection: SettingsSection = .app

    private var selectedWorkspacePlacement: NewWorkspacePlacement {
        NewWorkspacePlacement(rawValue: newWorkspacePlacement) ?? WorkspacePlacementSettings.defaultPlacement
    }

    private var selectedSidebarActiveTabIndicatorStyle: SidebarActiveTabIndicatorStyle {
        SidebarActiveTabIndicatorSettings.resolvedStyle(rawValue: sidebarActiveTabIndicatorStyle)
    }

    private var sidebarIndicatorStyleSelection: Binding<String> {
        Binding(
            get: { selectedSidebarActiveTabIndicatorStyle.rawValue },
            set: { sidebarActiveTabIndicatorStyle = $0 }
        )
    }

    private var selectedSocketControlMode: SocketControlMode {
        SocketControlSettings.migrateMode(socketControlMode)
    }

    private var selectedBrowserThemeMode: BrowserThemeMode {
        BrowserThemeSettings.mode(for: browserThemeMode)
    }

    private var browserThemeModeSelection: Binding<String> {
        Binding(
            get: { browserThemeMode },
            set: { newValue in
                browserThemeMode = BrowserThemeSettings.mode(for: newValue).rawValue
            }
        )
    }

    private var socketModeSelection: Binding<String> {
        Binding(
            get: { socketControlMode },
            set: { newValue in
                let normalized = SocketControlSettings.migrateMode(newValue)
                if normalized == .allowAll && selectedSocketControlMode != .allowAll {
                    pendingOpenAccessMode = normalized
                    showOpenAccessConfirmation = true
                    return
                }
                socketControlMode = normalized.rawValue
                if normalized != .password {
                    socketPasswordStatusMessage = nil
                    socketPasswordStatusIsError = false
                }
            }
        )
    }

    private var hasSocketPasswordConfigured: Bool {
        SocketControlPasswordStore.hasConfiguredPassword()
    }

    private var browserHistorySubtitle: String {
        switch browserHistoryEntryCount {
        case 0:
            return LanguageSettings.localized("No saved pages yet.")
        case 1:
            return LanguageSettings.localized("1 saved page appears in omnibar suggestions.")
        default:
            return String(
                format: LanguageSettings.localized("%lld saved pages appear in omnibar suggestions."),
                locale: LanguageSettings.currentLocale(),
                browserHistoryEntryCount
            )
        }
    }

    private var browserInsecureHTTPAllowlistHasUnsavedChanges: Bool {
        browserInsecureHTTPAllowlistDraft != browserInsecureHTTPAllowlist
    }

    private func saveSocketPassword() {
        let trimmed = socketPasswordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            socketPasswordStatusMessage = LanguageSettings.localized("Enter a password first.")
            socketPasswordStatusIsError = true
            return
        }

        do {
            try SocketControlPasswordStore.savePassword(trimmed)
            socketPasswordDraft = ""
            socketPasswordStatusMessage = LanguageSettings.localized("Password saved to keychain.")
            socketPasswordStatusIsError = false
        } catch {
            socketPasswordStatusMessage = "Failed to save password (\(error.localizedDescription))."
            socketPasswordStatusIsError = true
        }
    }

    private func clearSocketPassword() {
        do {
            try SocketControlPasswordStore.clearPassword()
            socketPasswordDraft = ""
            socketPasswordStatusMessage = LanguageSettings.localized("Password cleared.")
            socketPasswordStatusIsError = false
        } catch {
            socketPasswordStatusMessage = "Failed to clear password (\(error.localizedDescription))."
            socketPasswordStatusIsError = true
        }
    }

    private var normalizedSearchQuery: String {
        settingsSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var isSearching: Bool {
        !normalizedSearchQuery.isEmpty
    }

    private func settingsMatch(_ keywords: String...) -> Bool {
        matchesQuery(keywords)
    }

    private func sectionVisible(_ sectionKeywords: [String], rowKeywords: [[String]]) -> Bool {
        let q = normalizedSearchQuery
        guard !q.isEmpty else { return true }
        if matchesQuery(sectionKeywords) { return true }
        return rowKeywords.contains { matchesQuery($0) }
    }

    /// Matches the query against a row's keywords, which are always written in
    /// English.
    ///
    /// Once the UI is Korean the user types 테마, which appears in no keyword
    /// list. Rather than duplicating every list per language, the query is
    /// mapped back through the string catalog — 테마 translates "Theme", so
    /// "theme" joins the terms being matched. Keyword lists stay single-source.
    private func matchesQuery(_ keywords: [String]) -> Bool {
        let q = normalizedSearchQuery
        guard !q.isEmpty else { return true }
        if keywords.contains(where: { $0.lowercased().contains(q) }) { return true }

        let translated = SettingsSearchIndex.englishTerms(
            matching: q,
            locale: LanguageSettings.locale(for: languageMode)
        )
        guard !translated.isEmpty else { return false }
        return keywords.contains { keyword in
            let k = keyword.lowercased()
            return translated.contains { $0.contains(k) || k.contains($0) }
        }
    }

    // MARK: - Sidebar Filtering

    /// Sections that match the current search query.
    private var visibleSections: [SettingsSection] {
        let workspaceFirstSections = SettingsSection.allCases.filter { $0 != .projectSync }
        guard isSearching else { return workspaceFirstSections }
        return workspaceFirstSections.filter { sectionMatchesSearch($0) }
    }

    private func sectionMatchesSearch(_ section: SettingsSection) -> Bool {
        matchesQuery(section.searchKeywords)
    }

    // MARK: - Body

    var body: some View {
        HStack(spacing: 0) {
            // --- Sidebar ---
            settingsSidebar
                .frame(width: 180)

            Divider()

            // --- Content ---
            ZStack(alignment: .top) {
                settingsContentPanel
                settingsTopBar
            }
        }
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .toggleStyle(.switch)
        .onAppear {
            browserHistory?.loadIfNeeded()
            browserThemeMode = BrowserThemeSettings.mode(defaults: .standard).rawValue
            browserHistoryEntryCount = browserHistory?.entries.count ?? 0
            browserInsecureHTTPAllowlistDraft = browserInsecureHTTPAllowlist
            reloadWorkspaceTabColorSettings()
        }
        .onChange(of: settingsSearchQuery) { _, _ in
            // Auto-select first matching section when searching
            if isSearching, let first = visibleSections.first, !visibleSections.contains(selectedSection) {
                selectedSection = first
            }
        }
        .onChange(of: browserInsecureHTTPAllowlist) { oldValue, newValue in
            if browserInsecureHTTPAllowlistDraft == oldValue {
                browserInsecureHTTPAllowlistDraft = newValue
            }
        }
        .onReceive(BrowserHistoryStore.shared.$entries) { entries in
            browserHistoryEntryCount = entries.count
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            reloadWorkspaceTabColorSettings()
        }
        .onReceive(SettingsNavigationRequests.shared.$pendingSection.compactMap { $0 }) { section in
            settingsSearchQuery = ""
            selectedSection = section
            // Taken once; cleared after this update so a later open does not
            // jump back to it.
            DispatchQueue.main.async {
                SettingsNavigationRequests.shared.pendingSection = nil
            }
        }
        .confirmationDialog(
            "Clear browser history?",
            isPresented: $showClearBrowserHistoryConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear History", role: .destructive) {
                browserHistory?.clearHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes visited-page suggestions from the browser omnibar.")
        }
        .confirmationDialog(
            "Enable full open access?",
            isPresented: $showOpenAccessConfirmation,
            titleVisibility: .visible
        ) {
            Button("Enable Full Open Access", role: .destructive) {
                socketControlMode = (pendingOpenAccessMode ?? .allowAll).rawValue
                pendingOpenAccessMode = nil
            }
            Button("Cancel", role: .cancel) {
                pendingOpenAccessMode = nil
            }
        } message: {
            Text("This disables ancestry and password checks and opens the socket to all local users. Only enable when you understand the risk.")
        }
        .confirmationDialog(
            pendingDaemonAction?.action == .stop
                ? Text("Stop the background service?") : Text("Restart the background service?"),
            isPresented: Binding(
                get: { pendingDaemonAction != nil },
                set: { if !$0 { pendingDaemonAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                if let action = pendingDaemonAction?.action { perform(action) }
                pendingDaemonAction = nil
            } label: {
                pendingDaemonAction?.action == .stop ? Text("Stop") : Text("Restart")
            }
            Button("Cancel", role: .cancel) {
                pendingDaemonAction = nil
            }
        } message: {
            Text(daemonRestartConfirmationMessage(pendingDaemonAction?.liveSurfaces))
        }
        .confirmationDialog(
            "Regenerate peer ID?",
            isPresented: $showPeerIDRegenerateConfirmation,
            titleVisibility: .visible
        ) {
            Button("Regenerate Peer ID", role: .destructive) {
                regeneratePeerIdentity()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Existing peer pairings may stop working. Durable Project ownership is retained on this Mac. Restart active peer sessions after regenerating this ID.")
        }
    }

    // MARK: - Sidebar

    private var settingsSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Search field in sidebar
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                TextField("Search", text: $settingsSearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !settingsSearchQuery.isEmpty {
                    Button(action: { settingsSearchQuery = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 12)
            .padding(.top, 52)
            .padding(.bottom, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    let sections = visibleSections

                    ForEach(Array(sections.enumerated()), id: \.element) { index, section in
                        let showCategoryHeader = index == 0 || sections[index - 1].category != section.category

                        if showCategoryHeader, section.category != .system {
                            if index > 0 {
                                Spacer().frame(height: 8)
                            }
                            Text(LocalizedStringKey(section.category.rawValue))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.secondary.opacity(0.7))
                                .textCase(.uppercase)
                                .padding(.leading, 16)
                                .padding(.top, 4)
                                .padding(.bottom, 2)
                        }

                        Button {
                            selectedSection = section
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: section.icon)
                                    .font(.system(size: 11))
                                    .frame(width: 16, alignment: .center)
                                    .foregroundColor(selectedSection == section ? .white : .secondary)
                                Text(LocalizedStringKey(section.title))
                                    .font(.system(size: 12))
                                    .foregroundColor(selectedSection == section ? .white : .primary)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(selectedSection == section ? Color.accentColor : Color.clear)
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 8)
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.5))
    }

    private func panePaddingRow(_ title: String, value: Binding<Double>, defaultValue: Double) -> some View {
        SettingsCardRow(
            LocalizedStringKey(title),
            verbatimSubtitle: settingsStatusSubtitle(
                appSettingSource(isCustom: value.wrappedValue != defaultValue),
                detail: "\(Int(PanePaddingSettings.clamped(value.wrappedValue))) px"
            ),
            controlWidth: pickerColumnWidth
        ) {
            HStack(spacing: 6) {
                Slider(value: value, in: PanePaddingSettings.range, step: 1)
                if value.wrappedValue != defaultValue {
                    Button("Reset") { value.wrappedValue = defaultValue }
                        .buttonStyle(.borderless)
                        .foregroundColor(.accentColor)
                        .font(.caption)
                }
            }
        }
    }

    // MARK: - Top Bar

    private var settingsTopBar: some View {
        ZStack(alignment: .top) {
            SettingsTitleLeadingInsetReader(inset: $settingsTitleLeadingInset)
                .frame(width: 0, height: 0)

            // Opaque under the title so scrolled settings never show through it;
            // only the last few points fade into the content.
            Color(nsColor: .windowBackgroundColor)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.8),
                            .init(color: .clear, location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            HStack(spacing: 12) {
                Text(LocalizedStringKey(selectedSection.title))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.primary.opacity(0.92))
                Spacer(minLength: 0)
            }
            .padding(.leading, 20)
            .padding(.trailing, 20)
            .padding(.top, 12)
        }
        .frame(height: 48)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea(.container, edges: .top)
        .allowsHitTesting(false)
    }

    // MARK: - Content Panel

    @ViewBuilder
    private var settingsContentPanel: some View {
        if selectedSection == .terminalThemes {
            // The page scrolls its own theme list and sizes its preview to the window, so it
            // cannot sit inside the shared ScrollView.
            TerminalThemeSettingsPage()
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
                .padding(.top, 52)
        } else {
            scrollingContentPanel
        }
    }

    private var scrollingContentPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                sectionContent(for: selectedSection)

                if isSearching && visibleSections.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 28))
                            .foregroundColor(.secondary.opacity(0.5))
                        Text("No settings match \"\(settingsSearchQuery)\"")
                            .font(.system(size: 13))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .padding(.top, 52)
        }
    }

    // MARK: - Section Content Router

    @ViewBuilder
    private func sectionContent(for section: SettingsSection) -> some View {
        switch section {
        case .app:
            sectionApp
        case .terminal:
            sectionTerminal
        case .terminalThemes:
            TerminalThemeSettingsPage()
        case .workspaceColors:
            sectionWorkspaceColors
        case .automation:
            sectionAutomation
        case .agentTeams:
            sectionAgentTeams
        case .agentRunbooks:
            AgentRunbookSettingsView()
        case .agentCLIPaths:
            sectionAgentCLIPaths
        case .agentModels:
            sectionAgentModels
        case .worktrees:
            sectionWorktrees
        case .dashboard:
            sectionDashboard
        case .mobileRemoteControl:
            sectionMobileRemoteControl
        case .services:
            sectionServices
        case .browser:
            sectionBrowser
        case .imeInputBar:
            sectionIMEInputBar
        case .keyboardShortcuts:
            sectionKeyboardShortcuts
        case .peerFederation:
            sectionPeerFederation
        case .projectSync:
            ProjectSyncPanelView()
        case .reset:
            sectionReset
        }
    }

    // MARK: - Section: App

    @ViewBuilder
    private var sectionApp: some View {
        SettingsCard {
                        let showsLanguageSetting = settingsMatch("language", "system", "english", "korean", "app")
                        if showsLanguageSetting {
                        SettingsCardRow(
                            "Language",
                            subtitle: "Follow the macOS language, or choose a language for term-mesh.",
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("Language", selection: $languageMode) {
                                ForEach(AppLanguage.allCases) { language in
                                    if let endonym = language.endonym {
                                        Text(verbatim: endonym).tag(language.rawValue)
                                    } else {
                                        Text(LocalizedStringKey(language.displayName)).tag(language.rawValue)
                                    }
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        }

                        if settingsMatch("theme", "appearance", "dark", "light", "app") {
                        if showsLanguageSetting {
                            SettingsCardDivider()
                        }

                        SettingsCardRow("Theme", controlWidth: pickerColumnWidth) {
                            Picker("Theme", selection: $appearanceMode) {
                                ForEach(AppearanceMode.visibleCases) { mode in
                                    Text(LocalizedStringKey(mode.displayName)).tag(mode.rawValue)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        }

                        if settingsMatch("workspace", "placement", "new tab", "position", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "New Workspace Placement",
                            subtitle: selectedWorkspacePlacement.description,
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: $newWorkspacePlacement) {
                                ForEach(NewWorkspacePlacement.allCases) { placement in
                                    Text(LocalizedStringKey(placement.displayName)).tag(placement.rawValue)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        }

                        if settingsMatch("reorder", "notification", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Reorder on Notification",
                            subtitle: "Move workspaces to the top when they receive a notification. Disable for stable shortcut positions."
                        ) {
                            Toggle("", isOn: $workspaceAutoReorder)
                                .labelsHidden()
                                .controlSize(.small)
                        }
                        }

                        if settingsMatch("session", "restore", "resume", "reopen", "directory", "folder", "startup", "launch", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Session Restore",
                            subtitle: sessionRestoreMode == SessionRestoreMode.always.rawValue
                                ? "Reopen previous workspaces and directories on launch."
                                : "Start with a fresh workspace on launch.",
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: $sessionRestoreMode) {
                                ForEach(SessionRestoreMode.allCases) { mode in
                                    Text(LocalizedStringKey(mode.displayName)).tag(mode.rawValue)
                                }
                            }
                            .labelsHidden()
                        }
                        }

                        if settingsMatch("dock", "badge", "unread", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Dock Badge",
                            subtitle: "Show unread count on app icon (Dock and Cmd+Tab)."
                        ) {
                            Toggle("", isOn: $notificationDockBadgeEnabled)
                                .labelsHidden()
                                .controlSize(.small)
                        }
                        }

                        if settingsMatch("quit", "warn", "confirmation", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Warn Before Quit",
                            subtitle: warnBeforeQuitShortcut
                                ? "Show a confirmation before quitting with Cmd+Q."
                                : "Cmd+Q quits immediately without confirmation."
                        ) {
                            Toggle("", isOn: $warnBeforeQuitShortcut)
                                .labelsHidden()
                                .controlSize(.small)
                        }
                        }

                        if settingsMatch("paste", "shelf", "clipboard", "copy", "privacy", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Save Copied Text to Paste Shelf",
                            subtitle: pasteShelfCaptureText
                                ? "Cmd+C in a terminal stores the text on disk for 7 days, unencrypted."
                                : "Only copied images are stored. Text copies are never written to disk."
                        ) {
                            Toggle("", isOn: $pasteShelfCaptureText)
                                .labelsHidden()
                                .controlSize(.small)
                        }
                        }

                        if settingsMatch("rename", "select", "command palette", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Rename Selects Existing Name",
                            subtitle: commandPaletteRenameSelectAllOnFocus
                                ? "Command Palette rename starts with all text selected."
                                : "Command Palette rename keeps the caret at the end."
                        ) {
                            Toggle("", isOn: $commandPaletteRenameSelectAllOnFocus)
                                .labelsHidden()
                                .controlSize(.small)
                        }
                        }

                        if settingsMatch("switcher", "style", "command palette", "workspace", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Switcher Style",
                            subtitle: LocalizedStringKey((CommandPaletteSwitcherStyle(rawValue: commandPaletteSwitcherStyle)
                                ?? CommandPaletteSwitcherSettings.defaultStyle).summary)
                        ) {
                            Picker("", selection: $commandPaletteSwitcherStyle) {
                                ForEach(CommandPaletteSwitcherStyle.allCases) { style in
                                    Text(LocalizedStringKey(style.label)).tag(style.rawValue)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .controlSize(.small)
                            .fixedSize()
                        }
                        }

                        if settingsMatch("sidebar", "branch", "layout", "git", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Sidebar Branch Layout",
                            subtitle: sidebarBranchVerticalLayout
                                ? "Vertical: each branch appears on its own line."
                                : "Inline: all branches share one line."
                        ) {
                            Picker("", selection: $sidebarBranchVerticalLayout) {
                                Text("Vertical").tag(true)
                                Text("Inline").tag(false)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        }

                        if settingsMatch("sidebar", "experimental", "local", "peer hosts", "mirror", "app") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "New Sidebar (Experimental)",
                            subtitle: "Separates local workspaces from Peer Hosts and presents peer workspaces as mirror actions."
                        ) {
                            Toggle("", isOn: $sidebarSeparatedSectionsEnabled)
                                .labelsHidden()
                                .controlSize(.small)
                                .accessibilityLabel("Use new sidebar")
                        }
                        }

                        if settingsMatch("distributed", "coordinator", "experimental", "review board", "peer hosts") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Distributed Workspaces (Experimental)",
                            subtitle: distributedWorkspacesActive
                                ? "Tracks projects, hosts, and team leaders across machines via the coordinator."
                                : "Tracks projects and team leaders across machines. Needs TERMMESH_COORDINATOR_ENABLED=1 in the environment to actually launch the coordinator."
                        ) {
                            Toggle("", isOn: distributedWorkspacesBinding)
                                .labelsHidden()
                                .controlSize(.small)
                                .accessibilityLabel("Enable distributed workspaces")
                        }
                        }

                        if settingsMatch("update", "channel", "preview", "stable", "homebrew", "app"),
                           let updater = AppDelegate.shared?.brewSelfUpdater {
                        SettingsCardDivider()

                        UpdateChannelSettingsRow(
                            model: updater.viewModel,
                            controlWidth: pickerColumnWidth,
                            select: { updater.selectChannel($0) }
                        )
                        }

        }
    }

    /// Both UserDefaults halves of the coordinator gate, flipped as one — the
    /// gate is an AND of the two, so a single switch is the honest control.
    private var distributedWorkspacesBinding: Binding<Bool> {
        // Reading the @AppStorage vars keeps the toggle reactive; writing
        // goes through the shared setter so the two-keys-as-one rule lives in
        // one place (and is unit-tested there).
        Binding(
            get: { distributedWorkspacesEnabled && reviewBoardEnabled },
            set: { on in
                distributedWorkspacesEnabled = on
                reviewBoardEnabled = on
                // Turning it on here has to actually show it. Writing only
                // `enabled` left a board that had been dismissed still
                // dismissed, so the switch read as broken.
                ReviewBoardSettings.setVisible(on)
            }
        )
    }

    /// Whether the gate is fully open — the env half is out of the UI's
    /// hands, so the subtitle tells the user when the toggle is not enough.
    private var distributedWorkspacesActive: Bool {
        ReviewBoardCoordinatorSettings.isIntegrationEnabled()
    }

    // MARK: - Section: Terminal

    @ViewBuilder
    private var sectionTerminal: some View {
        let showsFontFamily = settingsMatch("font", "family", "monospace", "terminal")
        let showsFallbackFont = settingsMatch("font", "fallback", "korean", "japanese", "chinese", "cjk", "hangul", "terminal")
        let showsFontSize = settingsMatch("font", "size", "terminal")
        let showsFontSmoothing = settingsMatch("font", "smoothing", "thicken", "terminal")
        let showsFontSettings = showsFontFamily || showsFallbackFont || showsFontSize || showsFontSmoothing
        let showsCursorStyle = settingsMatch("cursor", "style", "block", "bar", "underline", "terminal")
        let showsCursorColor = settingsMatch("cursor", "color", "terminal")
        let showsCursorEffect = settingsMatch("cursor", "effect", "trail", "pulse", "warp", "sweep", "tail", "ripple", "boom", "animation", "shader", "terminal")
        let showsCursorJump = settingsMatch("cursor", "jump", "pane", "focus", "effect", "animation", "lightning", "light", "beam", "rainbow", "comet", "elastic", "sparks", "card", "edge", "relay", "terminal")
        let showsScrollback = settingsMatch("scrollback", "limit", "history", "buffer", "terminal")
        let showsKeepShells = settingsMatch(
            "keep", "shell", "running", "quit", "restart", "background", "daemon", "session", "persist", "terminal"
        )
        let showsMemoryGuard = settingsMatch(
            "memory", "swap", "ram", "pause", "guard", "process", "terminal", "pane"
        )
        let showsOpacity = settingsMatch("unfocused", "split", "opacity", "dim", "focus", "terminal", "pane")
        let showsFocusEmphasis = settingsMatch("focus", "focused", "pane", "title", "bold", "highlight", "glow", "emphasis", "terminal")
        let showsDividerColor = settingsMatch("split", "divider", "color", "border", "separator", "terminal")
        let showsSpacing = settingsMatch("pane", "gap", "spacing", "margin", "split", "terminal")
        let showsPadding = settingsMatch("pane", "padding", "inset", "margin", "terminal")
        let showsMotion = settingsMatch(
            "pane", "animation", "transition", "motion", "split", "zoom", "glow", "duration", "speed", "terminal"
        )
        let showsTerminalBehavior = showsCursorStyle || showsCursorColor || showsCursorEffect || showsCursorJump
            || showsScrollback || showsKeepShells || showsMemoryGuard
        let showsPaneSettings = showsOpacity || showsFocusEmphasis || showsDividerColor || showsSpacing || showsPadding || showsMotion

        if showsFontSettings {
        SettingsCard {
            if !isSearching && showsFontSettings {
                SettingsSectionHeader(title: "Font")
            }
            if showsFontFamily {
                SettingsCardRow(
                    "Font Family",
                    verbatimSubtitle: settingsStatusSubtitle(ghosttySettingSource(isSet: !terminalFontFamily.isEmpty)),
                    controlWidth: pickerColumnWidth
                ) {
                    let fonts = MonospaceFontList.list()
                    let monoCount = MonospaceFontList.monospaceFontCount
                    FontFamilyComboBox(
                        selection: $terminalFontFamily,
                        emptyTitle: "Default (from config)",
                        sections: [Array(fonts.prefix(monoCount)), Array(fonts.suffix(from: monoCount))],
                        accessibilityLabel: "Font Family"
                    )
                }
            }

            if showsFallbackFont {
                if showsFontFamily {
                    SettingsCardDivider()
                }

                SettingsCardRow(
                    "Fallback Font",
                    verbatimSubtitle: terminalFontFamily.isEmpty
                        ? LanguageSettings.localized("Select a primary font first")
                        : settingsStatusSubtitle(
                            terminalFallbackFontSettingSource(
                                primary: terminalFontFamily,
                                fallback: terminalFallbackFontFamily
                            ),
                            detail: terminalFallbackFontFamily.isEmpty
                                ? LanguageSettings.localized("None")
                                : LanguageSettings.localized("Draws characters the primary font lacks (Korean, Japanese, Chinese, etc.)")
                        ),
                    controlWidth: pickerColumnWidth
                ) {
                    let fonts = MonospaceFontList.list()
                    let monoCount = MonospaceFontList.monospaceFontCount
                    let sections = fallbackFontSections(
                        mono: Array(fonts.prefix(monoCount)),
                        other: Array(fonts.suffix(from: monoCount))
                    )
                    FontFamilyComboBox(
                        selection: $terminalFallbackFontFamily,
                        emptyTitle: "None",
                        sections: [sections.preferred, sections.mono, sections.other],
                        accessibilityLabel: "Fallback Font"
                    )
                    .disabled(terminalFontFamily.isEmpty)
                    .task { await loadFallbackFontSupport() }
                }
            }

            if showsFontSize {
                if showsFontFamily || showsFallbackFont {
                    SettingsCardDivider()
                }

                SettingsCardRow(
                    "Font Size",
                    verbatimSubtitle: settingsStatusSubtitle(ghosttySettingSource(isSet: terminalFontSize > 0)),
                    controlWidth: pickerColumnWidth
                ) {
                    HStack(spacing: 6) {
                        TextField("", value: Binding(
                            get: { terminalFontSize == 0 ? 13 : Int(terminalFontSize) },
                            set: { terminalFontSize = Double($0) }
                        ), format: .number)
                        .frame(width: 50)
                        .textFieldStyle(.roundedBorder)

                        Stepper("", value: Binding(
                            get: { terminalFontSize == 0 ? 13.0 : terminalFontSize },
                            set: { terminalFontSize = $0 }
                        ), in: 8...32, step: 1)
                        .labelsHidden()

                        if terminalFontSize > 0 {
                            Button("Reset") {
                                terminalFontSize = 0
                            }
                            .buttonStyle(.borderless)
                            .foregroundColor(.accentColor)
                            .font(.caption)
                        }
                    }
                }
            }

            if showsFontSmoothing {
                if showsFontFamily || showsFallbackFont || showsFontSize {
                    SettingsCardDivider()
                }

                SettingsCardRow(
                    "Font Smoothing",
                    verbatimSubtitle: settingsStatusSubtitle(
                        ghosttySettingSource(
                            isSet: UserDefaults.standard.object(forKey: TerminalSettingsOverride.fontSmoothingKey) != nil
                        ),
                        detail: LanguageSettings.localized("Thickens text to match the macOS system rendering style.")
                    ),
                    controlWidth: pickerColumnWidth
                ) {
                    HStack(spacing: 6) {
                        Toggle("", isOn: $terminalFontSmoothing)
                            .labelsHidden()
                            .toggleStyle(.switch)

                        if UserDefaults.standard.object(forKey: TerminalSettingsOverride.fontSmoothingKey) != nil {
                            Button("Reset") {
                                UserDefaults.standard.removeObject(forKey: TerminalSettingsOverride.fontSmoothingKey)
                                UserDefaults.standard.removeObject(forKey: TerminalSettingsOverride.fontSmoothingStrengthKey)
                            }
                            .buttonStyle(.borderless)
                            .foregroundColor(.accentColor)
                            .font(.caption)
                        }
                    }
                }

                if showsFontSmoothingStrength(isEnabled: terminalFontSmoothing) {
                    SettingsCardDivider()

                    SettingsCardRow(
                        "Smoothing Strength",
                        verbatimSubtitle: settingsStatusSubtitle(
                            fontSmoothingStrengthSettingSource(isEnabled: terminalFontSmoothing),
                            detail: fontSmoothingStrengthDetail(for: terminalFontSmoothingStrength)
                        ),
                        controlWidth: pickerColumnWidth
                    ) {
                        HStack(spacing: 6) {
                            Slider(value: Binding(
                                get: { Double(terminalFontSmoothingStrengthDraft) },
                                set: { terminalFontSmoothingStrengthDraft = Int($0) }
                            ), in: 0...255, step: 1, onEditingChanged: { editing in
                                guard !editing else { return }
                                terminalFontSmoothingStrength = terminalFontSmoothingStrengthDraft
                            })
                            .onAppear {
                                terminalFontSmoothingStrengthDraft = terminalFontSmoothingStrength
                            }
                            .onChange(of: terminalFontSmoothingStrength) { _, value in
                                terminalFontSmoothingStrengthDraft = value
                            }

                            Text("\(terminalFontSmoothingStrength)")
                                .monospacedDigit()
                                .frame(width: 28, alignment: .trailing)
                        }
                    }
                }
            }
        }
        }

        if showsTerminalBehavior {
        SettingsCard {
            // Background Opacity: requires CAMetalLayer.isOpaque=false in ghostty — deferred
            if !isSearching && (showsCursorStyle || showsCursorColor || showsCursorEffect || showsCursorJump) {
                SettingsSectionHeader(title: "Cursor")
            }

            if showsCursorStyle {
                SettingsCardRow(
                    "Cursor Style",
                    verbatimSubtitle: settingsStatusSubtitle(ghosttySettingSource(isSet: !terminalCursorStyle.isEmpty)),
                    controlWidth: pickerColumnWidth
                ) {
                    Picker("", selection: $terminalCursorStyle) {
                        Text("Default (from config)").tag("")
                        Divider()
                        Text("Block").tag("block")
                        Text("Bar").tag("bar")
                        Text("Underline").tag("underline")
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            if showsCursorColor {
                if showsCursorStyle {
                    SettingsCardDivider()
                }

                SettingsCardRow(
                    "Cursor Color",
                    verbatimSubtitle: settingsStatusSubtitle(ghosttySettingSource(isSet: !terminalCursorColor.isEmpty)),
                    controlWidth: pickerColumnWidth
                ) {
                    HStack(spacing: 6) {
                        ColorPicker("", selection: Binding(
                            get: {
                                if terminalCursorColor.isEmpty { return .white }
                                return Color(nsColor: NSColor(hex: terminalCursorColor) ?? .white)
                            },
                            set: { newValue in
                                terminalCursorColor = NSColor(newValue).hexString()
                            }
                        ))
                        .labelsHidden()
                        if !terminalCursorColor.isEmpty {
                            Button("Reset") { terminalCursorColor = "" }
                                .buttonStyle(.borderless)
                                .foregroundColor(.accentColor)
                                .font(.caption)
                        }
                    }
                }
            }

            if showsCursorEffect {
                if showsCursorStyle || showsCursorColor {
                    SettingsCardDivider()
                }

                SettingsCardRow(
                    "Cursor Effect",
                    verbatimSubtitle: settingsStatusSubtitle(
                        appSettingSource(isCustom: !terminalCursorEffect.isEmpty),
                        detail: terminalCursorEffect.isEmpty ? nil : LanguageSettings.localized("Redraws every frame while focused")
                    ),
                    controlWidth: pickerColumnWidth
                ) {
                    Picker("", selection: $terminalCursorEffect) {
                        Text("Off").tag("")
                        Section("When the cursor moves") {
                            ForEach(CursorEffect.allCases.filter { !$0.firesOnShapeChange }, id: \.self) { effect in
                                Text(verbatim: LanguageSettings.localized(effect.title)).tag(effect.rawValue)
                            }
                        }
                        Section("When the cursor changes shape") {
                            ForEach(CursorEffect.allCases.filter(\.firesOnShapeChange), id: \.self) { effect in
                                Text(verbatim: LanguageSettings.localized(effect.title)).tag(effect.rawValue)
                            }
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            if showsCursorJump {
                if showsCursorStyle || showsCursorColor || showsCursorEffect {
                    SettingsCardDivider()
                }

                SettingsCardRow(
                    "Cursor Jump Between Panes",
                    subtitle: "How the cursor travels when focus moves to another pane. Pulse, ripple and boom cursor effects also play where it lands.",
                    controlWidth: pickerColumnWidth
                ) {
                    Picker("", selection: $paneCursorJumpStyle) {
                        ForEach(PaneCursorJumpStyle.allCases, id: \.self) { style in
                            Text(verbatim: LanguageSettings.localized(style.title)).tag(style.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            if showsScrollback {
                if showsCursorStyle || showsCursorColor || showsCursorEffect || showsCursorJump {
                    SettingsCardDivider()
                }
                if !isSearching {
                    SettingsSectionHeader(title: "History")
                }

                SettingsCardRow(
                    "Scrollback",
                    verbatimSubtitle: scrollbackSubtitle(for: terminalScrollback),
                    controlWidth: pickerColumnWidth
                ) {
                    Picker("", selection: $terminalScrollback) {
                        Text("Default (from config)").tag(0)
                        Divider()
                        Text("1 MB").tag(1_000_000)
                        Text("10 MB").tag(10_000_000)
                        Text("50 MB").tag(50_000_000)
                        Text("100 MB").tag(100_000_000)
                        Text("Unlimited").tag(Int.max)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            if showsMemoryGuard {
                if showsCursorStyle || showsCursorColor || showsCursorEffect || showsCursorJump || showsScrollback {
                    SettingsCardDivider()
                }

                SettingsCardRow(
                    "When a Pane Exhausts Memory",
                    verbatimSubtitle: settingsStatusSubtitle(
                        appSettingSource(isCustom: paneMemoryGuardAction != PaneMemoryGuardAction.default.rawValue),
                        detail: LanguageSettings.localized(
                            "Acts on its largest processes, never the shell. Pausing needs notifications. Ending loses their work."
                        )
                    ),
                    controlWidth: pickerColumnWidth
                ) {
                    Picker("", selection: $paneMemoryGuardAction) {
                        Text("Warn Only").tag(PaneMemoryGuardAction.warn.rawValue)
                        Text("Pause Processes").tag(PaneMemoryGuardAction.pause.rawValue)
                        Text("End Processes").tag(PaneMemoryGuardAction.terminate.rawValue)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            if showsKeepShells {
                if showsCursorStyle || showsCursorColor || showsCursorEffect || showsCursorJump || showsScrollback || showsMemoryGuard {
                    SettingsCardDivider()
                }

                SettingsCardRow(
                    "Keep Shells Running After Quit",
                    verbatimSubtitle: settingsStatusSubtitle(
                        appSettingSource(isCustom: daemonOwnedPanes != DaemonOwnedPaneSettings.defaultEnabled),
                        detail: LanguageSettings.localized(
                            "New terminals run in the background service and come back when the app starts again. Terminals already open move there the next time the app starts."
                        )
                    )
                ) {
                    Toggle("", isOn: $daemonOwnedPanes)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                .onAppear { refreshUnshownShells() }

                SettingsCardDivider()

                SettingsCardRow(
                    "Reopen Claude Sessions After a Restart",
                    verbatimSubtitle: settingsStatusSubtitle(
                        appSettingSource(isCustom: claudeResumeAfterRestart != ClaudeResume.defaultEnabled),
                        detail: LanguageSettings.localized(
                            "When a kept shell is gone after a reboot or a background service restart, its pane reopens the Claude session it ran, with the same options."
                        )
                    )
                ) {
                    Toggle("", isOn: $claudeResumeAfterRestart)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(!daemonOwnedPanes)
                }

                if !unshownShells.isEmpty {
                    SettingsCardDivider()

                    SettingsCardRow(
                        "Shells Without a Pane",
                        verbatimSubtitle: String(
                            format: LanguageSettings.localized(
                                "%lld shells still run in the background service but no pane shows them."
                            ),
                            unshownShells.count
                        )
                    ) {
                        HStack(spacing: 8) {
                            Button("Open") { openUnshownShells() }
                            Button("End Shells") { showEndUnshownShellsConfirmation = true }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .confirmationDialog(
                        "End shells no pane shows?",
                        isPresented: $showEndUnshownShellsConfirmation,
                        titleVisibility: .visible
                    ) {
                        Button("End Shells", role: .destructive) { endUnshownShells() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Anything running in them ends too.")
                    }
                }
            }
        }
        }

        if showsPaneSettings {
            SettingsCard {
                if showsOpacity {
                    if !isSearching {
                        SettingsSectionHeader(title: "Focus")
                    }
                    SettingsCardRow(
                        "Dim Inactive Panes",
                        verbatimSubtitle: settingsStatusSubtitle(
                            ghosttySettingSource(isSet: terminalUnfocusedOpacity >= 0),
                            detail: terminalUnfocusedOpacity >= 0 ? "\(Int(terminalUnfocusedOpacity * 100))%" : nil
                        ),
                        controlWidth: pickerColumnWidth
                    ) {
                        HStack(spacing: 6) {
                            Slider(
                                value: Binding(
                                    get: { terminalUnfocusedOpacity < 0 ? 0.7 : terminalUnfocusedOpacity },
                                    set: { terminalUnfocusedOpacity = $0 }
                                ),
                                in: 0...1,
                                step: 0.05
                            )
                            if terminalUnfocusedOpacity >= 0 {
                                Button("Reset") { terminalUnfocusedOpacity = -1 }
                                    .buttonStyle(.borderless)
                                    .foregroundColor(.accentColor)
                                    .font(.caption)
                            }
                        }
                    }
                }

                if showsFocusEmphasis {
                    if showsOpacity {
                        SettingsCardDivider()
                    } else if !isSearching {
                        SettingsSectionHeader(title: "Focus")
                    }

                    SettingsCardRow(
                        "Bold Focused Pane Title",
                        verbatimSubtitle: settingsStatusSubtitle(
                            appSettingSource(isCustom: paneFocusedTitleBold != PaneFocusEmphasisSettings.defaultTitle),
                            detail: LanguageSettings.localized("Draws the focused pane's tab title in bold.")
                        )
                    ) {
                        Toggle("", isOn: $paneFocusedTitleBold)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    SettingsCardDivider()

                    SettingsCardRow(
                        "Light Focused Pane Top Edge",
                        verbatimSubtitle: settingsStatusSubtitle(
                            appSettingSource(isCustom: paneFocusedTopHighlight != PaneFocusEmphasisSettings.defaultTopHighlight),
                            detail: LanguageSettings.localized("Adds a faint light along the top of the focused pane.")
                        )
                    ) {
                        Toggle("", isOn: $paneFocusedTopHighlight)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }
                }

                if showsDividerColor {
                    if showsOpacity || showsFocusEmphasis {
                        SettingsCardDivider()
                    } else if !isSearching {
                        SettingsSectionHeader(title: "Focus")
                    }

                    SettingsCardRow(
                        "Split Divider Color",
                        verbatimSubtitle: settingsStatusSubtitle(ghosttySettingSource(isSet: !terminalDividerColor.isEmpty)),
                        controlWidth: pickerColumnWidth
                    ) {
                        HStack(spacing: 6) {
                            ColorPicker(
                                "",
                                selection: Binding(
                                    get: {
                                        if terminalDividerColor.isEmpty { return .gray }
                                        return Color(nsColor: NSColor(hex: terminalDividerColor) ?? .gray)
                                    },
                                    set: { newValue in
                                        terminalDividerColor = NSColor(newValue).hexString()
                                    }
                                ),
                                supportsOpacity: false
                            )
                            .labelsHidden()
                            if !terminalDividerColor.isEmpty {
                                Button("Reset") { terminalDividerColor = "" }
                                    .buttonStyle(.borderless)
                                    .foregroundColor(.accentColor)
                                    .font(.caption)
                            }
                        }
                    }
                }

                if showsSpacing {
                    if showsOpacity || showsFocusEmphasis || showsDividerColor {
                        SettingsCardDivider()
                    }
                    if !isSearching {
                        SettingsSectionHeader(title: "Layout")
                    }

                    SettingsCardRow(
                        "Pane Spacing",
                        verbatimSubtitle: settingsStatusSubtitle(
                            appSettingSource(isCustom: paneCardGap != PaneGapSettings.defaultValue),
                            detail: "\(Int(PaneGapSettings.clamped(paneCardGap))) px"
                        ),
                        controlWidth: pickerColumnWidth
                    ) {
                        HStack(spacing: 6) {
                            Slider(value: $paneCardGap, in: PaneGapSettings.range, step: 1)
                            if paneCardGap != PaneGapSettings.defaultValue {
                                Button("Reset") { paneCardGap = PaneGapSettings.defaultValue }
                                    .buttonStyle(.borderless)
                                    .foregroundColor(.accentColor)
                                    .font(.caption)
                            }
                        }
                    }
                }

                if showsPadding {
                    if showsSpacing {
                        SettingsCardDivider()
                    } else {
                        if showsOpacity || showsFocusEmphasis || showsDividerColor {
                            SettingsCardDivider()
                        }
                        if !isSearching {
                            SettingsSectionHeader(title: "Layout")
                        }
                    }

                    panePaddingRow("Pane Padding (Sides)", value: $panePaddingX, defaultValue: PanePaddingSettings.defaultHorizontal)
                    SettingsCardDivider()
                    panePaddingRow("Pane Padding (Top)", value: $panePaddingTop, defaultValue: PanePaddingSettings.defaultTop)
                    SettingsCardDivider()
                    panePaddingRow("Pane Padding (Bottom)", value: $panePaddingBottom, defaultValue: PanePaddingSettings.defaultBottom)
                }

                if showsMotion {
                    if showsOpacity || showsFocusEmphasis || showsDividerColor || showsSpacing || showsPadding {
                        SettingsCardDivider()
                    }
                    if !isSearching {
                        SettingsSectionHeader(title: "Motion")
                    }

                    SettingsCardRow(
                        "Animate Pane Changes",
                        verbatimSubtitle: settingsStatusSubtitle(
                            appSettingSource(isCustom: paneTransitionAnimations != PaneTransitionAnimationSettings.defaultValue),
                            detail: LanguageSettings.localized("Slide panes when splitting or zooming, and briefly glow the pane that gets focus.")
                        )
                    ) {
                        Toggle("", isOn: $paneTransitionAnimations)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }

                    if showsPaneTransitionDuration(isEnabled: paneTransitionAnimations) {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Transition Speed",
                            verbatimSubtitle: settingsStatusSubtitle(
                                appSettingSource(isCustom: paneTransitionAnimationDuration != PaneTransitionAnimationSettings.defaultDuration),
                                detail: paneTransitionSpeedDetail(for: paneTransitionAnimationDuration)
                            ),
                            controlWidth: pickerColumnWidth
                        ) {
                            HStack(spacing: 6) {
                                Slider(
                                    value: $paneTransitionAnimationDuration,
                                    in: PaneTransitionAnimationSettings.durationRange,
                                    step: 0.05
                                )
                                if paneTransitionAnimationDuration != PaneTransitionAnimationSettings.defaultDuration {
                                    Button("Reset") {
                                        paneTransitionAnimationDuration = PaneTransitionAnimationSettings.defaultDuration
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundColor(.accentColor)
                                    .font(.caption)
                                }
                            }
                        }
                    }
                }
            }
        }

        if showsFontSettings || showsTerminalBehavior {
            SettingsCardNote("These settings override your ghostty config file. Select \"Default\" or \"Reset\" to use the config file value.")
        }
    }

    // MARK: - Section: Workspace Colors

    @ViewBuilder
    private var sectionWorkspaceColors: some View {
        SettingsCard {
                        SettingsCardRow(
                            "Workspace Color Indicator",
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: sidebarIndicatorStyleSelection) {
                                ForEach(SidebarActiveTabIndicatorStyle.allCases) { style in
                                    Text(LocalizedStringKey(style.displayName)).tag(style.rawValue)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }

                        SettingsCardDivider()

                        SettingsCardNote("Customize the workspace color palette used by Sidebar > Tab Color. \"Choose Custom Color...\" entries are persisted below.")

                        ForEach(Array(workspaceTabDefaultEntries.enumerated()), id: \.element.name) { index, entry in
                            if index > 0 {
                                SettingsCardDivider()
                            }
                            SettingsCardRow(
                                verbatim: entry.name,
                                verbatimSubtitle: "Base: \(baseTabColorHex(for: entry.name))"
                            ) {
                                HStack(spacing: 8) {
                                    ColorPicker(
                                        "",
                                        selection: defaultTabColorBinding(for: entry.name),
                                        supportsOpacity: false
                                    )
                                    .labelsHidden()
                                    .frame(width: 38)

                                    Text(entry.hex)
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 76, alignment: .trailing)
                                }
                            }
                        }

                        SettingsCardDivider()

                        if workspaceTabCustomColors.isEmpty {
                            SettingsCardNote("Custom colors: none yet. Use \"Choose Custom Color...\" from a workspace context menu.")
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Custom Colors")
                                    .font(.system(size: 13, weight: .semibold))

                                ForEach(workspaceTabCustomColors, id: \.self) { hex in
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(Color(nsColor: NSColor(hex: hex) ?? .gray))
                                            .frame(width: 11, height: 11)

                                        Text(hex)
                                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.secondary)

                                        Spacer(minLength: 8)

                                        Button("Remove") {
                                            removeWorkspaceCustomColor(hex)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }

                        SettingsCardDivider()

                        SettingsCardRow(
                            "Reset Palette",
                            subtitle: "Restore built-in defaults and clear all custom colors."
                        ) {
                            Button("Reset") {
                                resetWorkspaceTabColors()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
        }
    }

    // MARK: - Section: Automation

    @ViewBuilder
    private var sectionAutomation: some View {
        SettingsCard {
                        SettingsCardRow(
                            "Socket Control Mode",
                            subtitle: selectedSocketControlMode.description,
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: socketModeSelection) {
                                ForEach(SocketControlMode.uiCases) { mode in
                                    Text(LocalizedStringKey(mode.displayName)).tag(mode.rawValue)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .accessibilityIdentifier("AutomationSocketModePicker")
                        }

                        SettingsCardDivider()

                        SettingsCardNote("Controls access to the local Unix socket for programmatic control. Choose a mode that matches your threat model.")
                        if selectedSocketControlMode == .password {
                            SettingsCardDivider()
                            SettingsCardRow(
                                "Socket Password",
                                subtitle: hasSocketPasswordConfigured
                                    ? "Stored in login keychain."
                                    : "No password set. External clients will be blocked until one is configured."
                            ) {
                                HStack(spacing: 8) {
                                    SecureField("Password", text: $socketPasswordDraft)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 170)
                                    Button(hasSocketPasswordConfigured ? "Change" : "Set") {
                                        saveSocketPassword()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(socketPasswordDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                    if hasSocketPasswordConfigured {
                                        Button("Clear") {
                                            clearSocketPassword()
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                            if let message = socketPasswordStatusMessage {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(socketPasswordStatusIsError ? Color.red : Color.secondary)
                                    .padding(.horizontal, 14)
                                    .padding(.bottom, 8)
                            }
                        }
                        if selectedSocketControlMode == .allowAll {
                            SettingsCardDivider()
                            Text("Warning: Full open access makes the control socket world-readable/writable on this Mac and disables auth checks. Use only for local debugging.")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                        SettingsCardNote("Overrides: TERMMESH_SOCKET_ENABLE, TERMMESH_SOCKET_MODE, and TERMMESH_SOCKET_PATH (set TERMMESH_ALLOW_SOCKET_OVERRIDE=1 for stable/nightly builds). Legacy CMUX_* prefixes also accepted.")
                    }

                    SettingsCard {
                        SettingsCardRow(
                            "Claude Code Integration",
                            subtitle: claudeCodeHooksEnabled
                                ? "Sidebar shows Claude session status and notifications."
                                : "Claude Code runs without Term-Mesh integration."
                        ) {
                            Toggle("", isOn: $claudeCodeHooksEnabled)
                                .labelsHidden()
                                .controlSize(.small)
                                .accessibilityIdentifier("SettingsClaudeCodeHooksToggle")
                        }

                        SettingsCardDivider()

                        SettingsCardNote("When enabled, new panes load Term-Mesh's Claude Code plugin. It reports session status and notifications, and tells Claude how to work with the other panes when the workspace is a team. Requires Claude Code 2.1.280 or later. Disable if you prefer to manage Claude Code hooks yourself.")
                    }

                    SettingsCard {
                        SettingsCardRow("Port Base", subtitle: "Starting port for TERMMESH_PORT env var.", controlWidth: pickerColumnWidth) {
                            TextField("", value: $termMeshPortBase, format: .number.grouping(.never))
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                        }

                        SettingsCardDivider()

                        SettingsCardRow("Port Range Size", subtitle: "Number of ports per workspace.", controlWidth: pickerColumnWidth) {
                            TextField("", value: $termMeshPortRange, format: .number.grouping(.never))
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                        }

                        SettingsCardDivider()

                        SettingsCardNote("Each workspace gets TERMMESH_PORT and TERMMESH_PORT_END env vars with a dedicated port range. New terminals inherit these values.")
        }
    }

    // MARK: - Section: Agent Teams

    @ViewBuilder
    private var sectionAgentTeams: some View {
        SettingsCard {
                        if settingsMatch("agent", "pane", "native", "terminal",
                                         "surface", "stream", "team") {
                        SettingsCardRow(
                            "Agent Panes",
                            subtitle: agentNativePanes
                                ? "Agents run in the app and are drawn by it — streamed text, tool calls that fold, a message box. No terminal."
                                : "Agents run a CLI inside a terminal pane, as they always have.",
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: $agentNativePanes) {
                                Text("Terminal").tag(false)
                                Text("Native").tag(true)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                        }
                        // Two keys, one decision: the native pane is the pipe
                        // transport without a terminal around it, and turning
                        // on the pane alone would do nothing at all.
                        .onChange(of: agentNativePanes) { _, on in
                            UserDefaults.standard.set(on, forKey: AgentPipeTransport.enabledKey)
                        }

                        SettingsCardDivider()
                        }

                        if settingsMatch("leader", "mode", "repl", "claude", "agent", "team") {
                        SettingsCardRow(
                            "Default Leader Mode",
                            subtitle: teamDefaultLeaderMode == "claude"
                                ? "Leader runs Claude automatically. Used only when no template is pinned."
                                : "Leader provides a manual REPL console. Used only when no template is pinned.",
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: $teamDefaultLeaderMode) {
                                Text("REPL (Manual)").tag("repl")
                                Text("Claude (Auto)").tag("claude")
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }
                        }

                        if settingsMatch("model", "sonnet", "opus", "haiku", "agent", "team") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Default Agent Model",
                            subtitle: "Model used for new agents when creating a team.",
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: $teamDefaultModel) {
                                Text("Sonnet").tag("sonnet")
                                Text("Opus").tag("opus")
                                Text("Haiku").tag("haiku")
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }

                        }

                        // Its own `if`, not nested inside the model card's.
                        // Nesting made every keyword below dead: searching
                        // "위임" matched nothing because the outer condition
                        // was false.
                        if settingsMatch("delegation", "distribution", "work", "leader", "worker",
                                         "agent", "team", "위임", "분배", "리더", "작업") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Default Work Distribution",
                            subtitle: "How much of a new Project's work its leader hands to workers. Each Project can override this from its sidebar menu.",
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: $teamDefaultDelegationLevel) {
                                ForEach(ProjectDelegationLevel.allCases, id: \.self) { level in
                                    Text(level.displayName).tag(level.rawValue)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                        }
                        }

                        if settingsMatch("directory", "working", "path", "agent", "team") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Projects Under",
                            subtitle: "Default parent folder for new projects on This Mac."
                        ) {
                            HStack(spacing: 8) {
                                TextField("~/work/project", text: $localProjectsRoot)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 170)
                                Button("Browse…") {
                                    let panel = NSOpenPanel()
                                    panel.canChooseDirectories = true
                                    panel.canChooseFiles = false
                                    panel.allowsMultipleSelection = false
                                    panel.presentAsSheet { response in
                                        if response == .OK, let url = panel.url {
                                            localProjectsRoot = url.path
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }

                        SettingsCardDivider()

                        SettingsCardRow(
                            "Find Repositories In",
                            subtitle: "Folders scanned for already-cloned repositories, one per line. Empty uses Projects Under."
                        ) {
                            TextEditor(text: $repositorySearchRoots)
                                .font(.system(.caption, design: .monospaced))
                                .frame(width: 240, height: 54)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                                )
                        }

                        SettingsCardDivider()

                        SettingsCardRow(
                            "Default Working Directory",
                            verbatimSubtitle: teamDefaultWorkingDirectory.isEmpty
                                ? LanguageSettings.localized("Uses the current workspace directory.")
                                : teamDefaultWorkingDirectory
                        ) {
                            HStack(spacing: 8) {
                                TextField("~/projects", text: $teamDefaultWorkingDirectory)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 170)
                                Button("Browse…") {
                                    let panel = NSOpenPanel()
                                    panel.canChooseDirectories = true
                                    panel.canChooseFiles = false
                                    panel.allowsMultipleSelection = false
                                    panel.presentAsSheet { response in
                                        if response == .OK, let url = panel.url {
                                            teamDefaultWorkingDirectory = url.path
                                        }
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        }

                        if settingsMatch("rendering", "interval", "agent", "refresh", "pane") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Agent Rendering Interval",
                            subtitle: "How often to refresh agent panes when rendering is paused.",
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: $agentRenderingInterval) {
                                Text("1s").tag(1)
                                Text("3s").tag(3)
                                Text("5s").tag(5)
                                Text("10s").tag(10)
                                Text("15s").tag(15)
                                Text("30s").tag(30)
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .onChange(of: agentRenderingInterval) { _, _ in
                                TeamOrchestrator.shared.updatePeriodicRenderInterval()
                            }
                        }
                        }

                        // Phase 2 Headless options
                        if settingsMatch("headless", "park", "idle", "auto", "agent", "team") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Idle Auto-Park (min)",
                            subtitle: headlessIdleParkMinutes == 0
                                ? "Disabled — headless agents stay alive indefinitely."
                                : "Headless agents are parked after this many idle minutes (subprocess terminated, session preserved).",
                            controlWidth: pickerColumnWidth
                        ) {
                            HStack(spacing: 6) {
                                Stepper(value: $headlessIdleParkMinutes, in: 0...1440, step: 5) {
                                    Text(headlessIdleParkMinutes == 0 ? "Off" : "\(headlessIdleParkMinutes) min")
                                        .font(.system(.body, design: .monospaced))
                                        .frame(minWidth: 70, alignment: .trailing)
                                }
                                .labelsHidden()
                            }
                            .onChange(of: headlessIdleParkMinutes) { _, newValue in
                                pushIdleParkMinutes(newValue)
                            }
                        }
                        }

                        if settingsMatch("headless", "retention", "archive", "session", "days") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Session Retention (days)",
                            subtitle: "Destroyed headless team sessions remain resumable for this many days before they are garbage-collected.",
                            controlWidth: pickerColumnWidth
                        ) {
                            Stepper(value: $headlessSessionRetentionDays, in: 1...30, step: 1) {
                                Text("\(headlessSessionRetentionDays) day\(headlessSessionRetentionDays == 1 ? "" : "s")")
                                    .font(.system(.body, design: .monospaced))
                                    .frame(minWidth: 70, alignment: .trailing)
                            }
                            .labelsHidden()
                        }
                        }

                        if settingsMatch("recycle", "auto", "agent", "team") {
                        SettingsCardDivider()

                        SettingsCardRow(
                            "Auto-recycle default",
                            verbatimSubtitle: autoRecycleGlobalDefault == 0
                                ? LanguageSettings.localized("Disabled — new teams will not auto-recycle agents.")
                                : String(
                                    format: LanguageSettings.localized(
                                        autoRecycleGlobalDefault == 1
                                            ? "New teams will auto-recycle agents every %lld completed task."
                                            : "New teams will auto-recycle agents every %lld completed tasks."
                                    ),
                                    locale: LanguageSettings.currentLocale(),
                                    autoRecycleGlobalDefault
                                  )
                        ) {
                            Stepper(value: $autoRecycleGlobalDefault, in: 0...100, step: 1) {
                                Text(autoRecycleGlobalDefault == 0 ? "Off" : "\(autoRecycleGlobalDefault) tasks")
                                    .font(.system(.body, design: .monospaced))
                                    .frame(minWidth: 70, alignment: .trailing)
                            }
                            .labelsHidden()
                        }
                        }
        }
    }

    /// Phase 2: push idle-park threshold to the daemon. Fire-and-forget;
    /// failure is non-fatal (setting persists in AppStorage either way and
    /// re-syncs on next change). Off-main per "Socket command threading policy".
    private func pushIdleParkMinutes(_ minutes: Int) {
        let clamped = max(0, min(1440, minutes))
        DispatchQueue.global(qos: .utility).async {
            _ = TermMeshDaemon.shared.rpcCallRaw(
                method: "headless.set_idle_park_minutes",
                params: ["minutes": clamped]
            )
        }
    }

    // MARK: - Section: Agent CLI Paths

    @ViewBuilder
    private var sectionAgentCLIPaths: some View {
        SettingsCard {
                        CLIPathRow(label: "Claude", cliKey: "claude", path: $cliPathClaude)
                        SettingsCardDivider()
                        CLIPathRow(label: "Kiro", cliKey: "kiro", path: $cliPathKiro)
                        SettingsCardDivider()
                        CLIPathRow(label: "Codex", cliKey: "codex", path: $cliPathCodex)
                        SettingsCardDivider()
                        CLIPathRow(label: "Gemini", cliKey: "gemini", path: $cliPathGemini)
                    }
        SettingsCardNote("Select or create profiles to customize path, extra args, and env per CLI. Active profile takes priority over auto-detect.")
    }

    // MARK: - Section: Agent Models

    @ViewBuilder
    private var sectionAgentModels: some View {
        ForEach(AgentRolePreset.knownCLIs, id: \.self) { cli in
            CLICustomModelsSection(cli: cli)
        }
        SettingsCardNote("Add custom model names per CLI. These appear alongside built-in models in the team creation picker.")
    }

    // MARK: - Section: Worktrees

    @ViewBuilder
    private var sectionWorktrees: some View {
        SettingsCard {
                        SettingsCardRow("Base Directory", subtitle: "Where worktrees are created") {
                            HStack(spacing: 8) {
                                TextField("", text: Binding(
                                    get: { daemonService?.worktreeBaseDir ?? TermMeshDaemon.defaultWorktreeBaseDir },
                                    set: { daemonService?.worktreeBaseDir = $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 300)

                                Button("Reset") {
                                    UserDefaults.standard.removeObject(forKey: TermMeshDaemon.worktreeBaseDirKey)
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(.secondary)

                                Button("Open") {
                                    let path = daemonService?.worktreeBaseDir ?? TermMeshDaemon.defaultWorktreeBaseDir
                                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(.accentColor)
                            }
                        }

                        SettingsCardDivider()

                        SettingsCardRow("Auto-Cleanup on Quit", subtitle: "Remove stale worktrees when app closes") {
                            Toggle("", isOn: Binding(
                                // Matches the stored default (UserDefaults.bool
                                // is false when unset) — reading `true` here
                                // showed the switch on while nothing was set.
                                get: { daemonService?.worktreeAutoCleanup ?? false },
                                set: { daemonService?.worktreeAutoCleanup = $0 }
                            ))
                            .toggleStyle(.switch)
                        }
        }

        // Read from the daemon itself: the Settings window is not given a
        // `daemonService` environment value, so that path always yields the
        // default directory.
        DiskUsageSection(worktreeBaseDir: TermMeshDaemon.shared.worktreeBaseDir)

        WorkerBuildSettingsSection()

        WorktreeManagerSection(baseDir: daemonService?.worktreeBaseDir ?? TermMeshDaemon.defaultWorktreeBaseDir)

        WorktreeLogSection()
    }

    // MARK: - Section: Dashboard

    @ViewBuilder
    private var sectionDashboard: some View {
        SettingsCard {
                        SettingsCardRow(
                            "HTTP Dashboard",
                            verbatimSubtitle: dashboardEnabled
                                ? String(
                                    format: LanguageSettings.localized("Web dashboard at %@:%@"),
                                    dashboardLocalhostOnly ? "localhost" : "0.0.0.0",
                                    String(dashboardPort)
                                  ) + (dashboardPassword.isEmpty ? "" : " 🔒")
                                : LanguageSettings.localized("Dashboard is disabled. Daemon runs without HTTP server.")
                        ) {
                            Toggle("", isOn: $dashboardEnabled)
                                .labelsHidden()
                                .controlSize(.small)
                                .onChange(of: dashboardEnabled) { _ in
                                    scheduleDaemonRestart(delay: 0)
                                }
                        }

                        if dashboardEnabled {
                            SettingsCardDivider()

                            SettingsCardRow(
                                "Bind Address",
                                subtitle: dashboardLocalhostOnly
                                    ? "Only accessible from this Mac (127.0.0.1)."
                                    : "⚠️ Accessible from any network interface (0.0.0.0). Set a password for security.",
                                controlWidth: pickerColumnWidth
                            ) {
                                Picker("", selection: $dashboardLocalhostOnly) {
                                    Text("localhost (127.0.0.1)").tag(true)
                                    Text("All interfaces (0.0.0.0)").tag(false)
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                .onChange(of: dashboardLocalhostOnly) { _ in
                                    scheduleDaemonRestart(delay: 0)
                                }
                            }

                            SettingsCardDivider()

                            SettingsCardRow("Port", subtitle: "HTTP port for the dashboard.", controlWidth: pickerColumnWidth) {
                                TextField("", value: $dashboardPort, format: .number.grouping(.never))
                                    .textFieldStyle(.roundedBorder)
                                    .multilineTextAlignment(.trailing)
                                    .onChange(of: dashboardPort) { _ in
                                        scheduleDaemonRestart(delay: 1.5)
                                    }
                            }

                            SettingsCardDivider()

                            SettingsCardRow("Password", subtitle: "Require a password to access the dashboard. Leave empty to disable auth.", controlWidth: pickerColumnWidth) {
                                SecureField("Optional", text: $dashboardPassword)
                                    .textFieldStyle(.roundedBorder)
                                    .multilineTextAlignment(.trailing)
                                    .onChange(of: dashboardPassword) { _ in
                                        scheduleDaemonRestart(delay: 1.5)
                                    }
                            }
                        }

                        SettingsCardDivider()

                        SettingsCardNote("Dashboard settings auto-restart the daemon when changed. The dashboard shows system metrics, team status, agents, and task boards.")
        }

    }

    // MARK: - Section: Mobile Remote Control

    @ViewBuilder
    private var sectionMobileRemoteControl: some View {
        VStack(alignment: .leading, spacing: 14) {
        SettingsCard {
            SettingsCardRow(
                "Mobile Remote Control",
                verbatimSubtitle: mobileListenerSubtitle
            ) {
                Toggle("", isOn: $mobileEnabled)
                    .labelsHidden()
                    .controlSize(.small)
                    .onChange(of: mobileEnabled) { _ in
                        applyMobileSettings(delay: 0)
                    }
            }

            if mobileSettingsRefused {
                SettingsCardDivider()

                SettingsCardRow(
                    "Mobile Settings Not Applied",
                    subtitle: "The background service did not accept these settings and keeps the earlier ones. Another copy of term-mesh may own it."
                ) {
                    Button("Apply Settings") {
                        applyMobileSettings(delay: 0)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else if case .read(_, let mismatch)? = mobileListenerReport,
               mismatch != .consistent,
               !isDaemonRestarting {
                SettingsCardDivider()

                SettingsCardRow(
                    "Mobile Listener Differs From Settings",
                    verbatimSubtitle: mobileListenerMismatchMessage(mismatch)
                ) {
                    Button("Apply Settings") {
                        applyMobileSettings(delay: 0)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isDaemonRestarting)
                }
            }

            if mobileEnabled {
                SettingsCardDivider()

                SettingsCardRow(
                    "Show All Panes",
                    subtitle: "Lists every terminal and agent pane on the mobile page. An allowed login can type into all of them, including shells on other hosts. Use the phone button in a pane header to hide a pane."
                ) {
                    Toggle("", isOn: $mobileShowsAllPanes)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingsCardDivider()

                SettingsCardRow(
                    "Authentication",
                    subtitle: mobileAuth == "loopback"
                        ? "⚠️ Every local process passes. Development only."
                        : "Requests must carry a Tailscale identity from an allowed login (Tailscale Serve adds it; Funnel is refused).",
                    controlWidth: pickerColumnWidth
                ) {
                    Picker("", selection: $mobileAuth) {
                        Text("Tailscale identity").tag("tailscale")
                        Text("Loopback (development)").tag("loopback")
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .onChange(of: mobileAuth) { _ in
                        applyMobileSettings(delay: 0)
                    }
                }

                if mobileAuth == "tailscale" {
                    SettingsCardDivider()

                    SettingsCardRow(
                        "Allowed Logins",
                        subtitle: "Comma-separated tailnet logins, e.g. you@example.com. Empty refuses everyone.",
                        controlWidth: pickerColumnWidth
                    ) {
                        TextField("you@example.com", text: $mobileAllowedLogins)
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .onChange(of: mobileAllowedLogins) { _ in
                                applyMobileSettings(delay: 1.5)
                            }
                    }
                }

                SettingsCardDivider()

                SettingsCardRow("Port", subtitle: "Loopback port for the mobile listener.", controlWidth: pickerColumnWidth) {
                    TextField("", value: $mobilePort, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .onChange(of: mobilePort) { _ in
                            applyMobileSettings(delay: 1.5)
                        }
                }
            }

            SettingsCardDivider()

            SettingsCardNote("Only shown panes can be reached, and only on loopback. Reach them from your phone through Tailscale Serve.")
            if case .read(let state, _)? = mobileListenerReport {
                if state.configurable {
                    SettingsCardNote("Changes to these settings apply at once and keep your shells running.")
                } else {
                    SettingsCardNote("This background service is too old to change these settings while it runs. Changing them restarts it. If shells or agents are running in it, the restart ends them and you are asked first.")
                }
            }
        }

        if mobileEnabled {
            SettingsCard {
                SettingsCardNote("Connect from your phone with Tailscale")
                MobileSetupCommandRow(step: "1", command: serveCommand, isCopied: mobileSetupCopiedCommand == serveCommand) { copyMobileSetupCommand(serveCommand) }
                SettingsCardDivider()
                MobileSetupCommandRow(step: "2", command: "tailscale serve status", isCopied: mobileSetupCopiedCommand == "tailscale serve status") { copyMobileSetupCommand("tailscale serve status") }
                SettingsCardDivider()
                if mobileShowsAllPanes {
                    SettingsCardNote("Then open the address from step 2 on your phone and choose a pane.")
                } else {
                MobileSetupCommandRow(step: "3", command: "/rc on", isCopied: mobileSetupCopiedCommand == "/rc on") { copyMobileSetupCommand("/rc on") }
                SettingsCardDivider()
                SettingsCardNote("Run the first two commands in a Mac terminal. Run /rc on inside the term-mesh pane you want to open on your phone, then use the URL it prints.")
                }
            }
        }
        }
        .onAppear { refreshMobileListenerState() }
    }

    private enum MobileListenerReport: Sendable {
        case unreadable
        case read(RemoteExposureStore.MobileListenerState, RemoteExposureStore.MobileListenerMismatch)
    }

    /// What the running daemon serves, not what the settings ask for: an
    /// adopted daemon keeps the listener it was started with.
    private var mobileListenerSubtitle: String {
        switch mobileListenerReport {
        case nil:
            return LanguageSettings.localized("Checking...")
        case .unreadable?:
            return LanguageSettings.localized("Could not read the mobile listener from the background service.")
        case .read(let state, _)?:
            if state.enabled, state.serving == false {
                return LanguageSettings.localized("Not listening: the mobile listener did not start. See the daemon log.")
            }
            guard state.enabled, let addr = state.addr else {
                return LanguageSettings.localized("Disabled. Panes exposed with /rc stay unreachable until the listener is on.")
            }
            let port = addr.split(separator: ":").last.map(String.init) ?? addr
            return String(
                format: LanguageSettings.localized("Loopback listener at 127.0.0.1:%@. Expose it to your tailnet with `tailscale serve --bg %@`."),
                port, port
            )
        }
    }

    private func mobileListenerMismatchMessage(_ mismatch: RemoteExposureStore.MobileListenerMismatch) -> String {
        switch mismatch {
        case .consistent:
            return ""
        case .daemonOff(let expectedAddr):
            return String(
                format: LanguageSettings.localized("The background service has no mobile listener, but these settings expect one at %@."),
                expectedAddr
            )
        case .daemonOn(let actualAddr):
            return String(
                format: LanguageSettings.localized("The background service still accepts mobile connections at %@ although these settings turn them off."),
                actualAddr
            )
        case let .addressDiffers(expectedAddr, actualAddr):
            return String(
                format: LanguageSettings.localized("The background service accepts mobile connections at %@, but these settings expect %@."),
                actualAddr, expectedAddr
            )
        case .listenerFailed(let addr):
            return String(
                format: LanguageSettings.localized("The background service could not start its mobile listener at %@. Another process may be using the port; see the daemon log."),
                addr
            )
        }
    }

    private static let mobileListenerRefreshQueue = DispatchQueue(
        label: "com.termmesh.settings.mobile-listener", qos: .userInitiated
    )
    private static let mobileListenerRefreshes = LatestRequest()

    /// Off-main: `rpcCallRaw` blocks for up to its timeout, and the expected
    /// environment logs for a tagged build, so neither runs in a view body.
    /// Only the newest refresh reads and lands: a slow read from before a
    /// restart cannot overwrite the read made after it, and refreshes queued
    /// behind a daemon that does not answer do not each wait out the timeout.
    private func refreshMobileListenerState() {
        let daemon = resolvedDaemon
        let request = Self.mobileListenerRefreshes.begin()
        Self.mobileListenerRefreshQueue.async {
            guard Self.mobileListenerRefreshes.isLatest(request) else { return }
            let reported = RemoteExposureStore.listenerState(
                fromStatusReply: daemon?.rpcCallRaw(method: "remote.status", params: [:])
            )
            let expected = TermMeshDaemon.shared.expectedMobileListenerEnvironment()
            let report: MobileListenerReport = reported.map {
                .read($0, RemoteExposureStore.mobileListenerMismatch(expected: expected, reported: $0))
            } ?? .unreadable
            DispatchQueue.main.async {
                guard Self.mobileListenerRefreshes.isLatest(request) else { return }
                mobileListenerReport = report
            }
        }
    }

    /// Gives the running daemon the mobile settings, which keeps its shells.
    /// A daemon too old for that takes the restart, which asks first when it
    /// ends shells. Applies share one queue and read the settings when they
    /// run, so the last change wins.
    private func applyMobileSettings(delay: TimeInterval) {
        mobileApplyWork?.cancel()
        let daemon = resolvedDaemon
        let work = DispatchWorkItem {
            let outcome = RemoteExposureStore.applyMobileListener(
                expected: TermMeshDaemon.shared.expectedMobileListenerEnvironment(),
                to: daemon
            )
            DispatchQueue.main.async {
                mobileSettingsRefused = outcome == .refused
                if outcome == .needsRestart {
                    scheduleDaemonRestart(delay: 0)
                } else {
                    refreshMobileListenerState()
                }
            }
        }
        mobileApplyWork = work
        Self.mobileListenerRefreshQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The port the daemon will actually bind, mirroring TermMeshDaemon.mobilePort.
    ///
    /// The Port field accepts any integer; the daemon clamps to 1...65535 and otherwise
    /// falls back to its default, so the raw stored value would name a port nothing
    /// listens on in a command the user can copy in one click.
    private var resolvedMobilePort: Int {
        (1...65535).contains(mobilePort) ? mobilePort : TermMeshDaemon.defaultMobilePort
    }

    private var serveCommand: String { "tailscale serve --bg \(resolvedMobilePort)" }

    private func copyMobileSetupCommand(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        mobileSetupCopiedCommand = command
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if mobileSetupCopiedCommand == command { mobileSetupCopiedCommand = nil }
        }
    }

    // MARK: - Section: Services

    @ViewBuilder
    private var sectionServices: some View {
        SettingsCard {
                        // -- App variant & identity --
                        if let status = daemonStatusInfo {
                            SettingsCardRow(
                                "App Variant",
                                verbatimSubtitle: status.bundleIdentifier
                            ) {
                                Text(status.appVariant)
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }

                            SettingsCardDivider()
                        }

                        // -- Daemon connection status row --
                        SettingsCardRow(
                            "Daemon (term-meshd)",
                            verbatimSubtitle: daemonStatusSubtitle
                        ) {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(daemonStatusInfo?.connected == true ? Color.green : Color.red)
                                    .frame(width: 8, height: 8)
                                Text(LocalizedStringKey(daemonStatusInfo?.connected == true ? "Running" : "Stopped"))
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                        }

                        SettingsCardDivider()

                        // -- Socket & Binary paths (always visible) --
                        if let status = daemonStatusInfo {
                            SettingsCardRow(
                                "Socket",
                                verbatimSubtitle: status.socketPath
                            ) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(status.socketExists ? Color.green : Color.red)
                                        .frame(width: 7, height: 7)
                                    Text(LocalizedStringKey(status.socketExists ? "Exists" : "Missing"))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                            }

                            SettingsCardDivider()

                            SettingsCardRow(
                                "Binary",
                                verbatimSubtitle: status.binaryPath
                                    ?? LanguageSettings.localized("(not found)")
                            ) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(status.binaryExists ? Color.green : Color.red)
                                        .frame(width: 7, height: 7)
                                    if status.binaryExists, let binPath = status.binaryPath {
                                        Button {
                                            NSWorkspace.shared.selectFile(binPath, inFileViewerRootedAtPath: "")
                                        } label: {
                                            Image(systemName: "folder")
                                                .font(.system(size: 11))
                                        }
                                        .buttonStyle(.borderless)
                                        .help("Reveal in Finder")
                                    } else {
                                        Text("Missing")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(.red)
                                    }
                                }
                            }

                            SettingsCardDivider()

                            SettingsCardRow(
                                "Log",
                                verbatimSubtitle: status.logPath
                            ) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(status.logExists ? Color.green : Color.gray)
                                        .frame(width: 7, height: 7)
                                    Text(LocalizedStringKey(status.logExists ? "Exists" : "No log"))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                            }
                        }

                        // What this daemon leaves off because it predates
                        // it, and why; the same lines go to the log on adopt.
                        if let status = daemonStatusInfo, status.connected,
                           !status.unavailableFeatures.isEmpty {
                            SettingsCardDivider()

                            SettingsCardRow(
                                "Off With This Background Service",
                                verbatimSubtitle: DaemonCompatibility
                                    .describe(status.unavailableFeatures)
                                    .joined(separator: "\n")
                            ) {
                                Text(verbatim: "\(status.unavailableFeatures.count)")
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundColor(.secondary)
                            }
                        }

                        if let status = daemonStatusInfo, status.connected {
                            SettingsCardDivider()

                            // -- PID & Uptime --
                            if let pid = status.pid {
                                SettingsCardRow("PID") {
                                    Text(verbatim: "\(pid)")
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .textSelection(.enabled)
                                }
                                SettingsCardDivider()
                            }

                            if let uptime = status.uptimeSecs {
                                SettingsCardRow("Uptime") {
                                    Text(formatUptime(uptime))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                                SettingsCardDivider()
                            }

                            // -- Subsystem rows --
                            ForEach(status.subsystems) { sub in
                                SettingsCardRow(
                                    verbatim: sub.name,
                                    verbatimSubtitle: sub.detail
                                ) {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(sub.status == "running" ? Color.green : (sub.status == "disabled" ? Color.gray : Color.orange))
                                            .frame(width: 7, height: 7)
                                        subsystemStatusLabel(sub.status)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(.secondary)
                                    }
                                }
                                SettingsCardDivider()
                            }
                        }

                        // -- An update that had to keep the running shells --
                        if let notice = daemonUpdateNotice(daemonUpdateState) {
                            SettingsCardRow(notice.title, verbatimSubtitle: notice.detail) {
                                if notice.offersRestart {
                                    Button("Restart Now") {
                                        scheduleDaemonRestart(delay: 0)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(isDaemonRestarting)
                                } else {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                            SettingsCardDivider()
                        }

                        // -- Action buttons --
                        HStack(spacing: 10) {
                            Spacer(minLength: 0)

                            if daemonStatusInfo?.connected == true {
                                Button {
                                    scheduleDaemonRestart(delay: 0)
                                } label: {
                                    HStack(spacing: 4) {
                                        if isDaemonRestarting {
                                            ProgressView()
                                                .controlSize(.small)
                                                .scaleEffect(0.7)
                                        }
                                        Text("Restart")
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isDaemonRestarting)

                                Button("Stop") {
                                    confirmDaemonAction(.stop)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            } else {
                                Button("Start") {
                                    resolvedDaemon?.startDaemon()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                        refreshDaemonStatus()
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }

                            Button("Refresh") {
                                refreshDaemonStatus()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)

                        SettingsCardDivider()

                        // -- Log viewer --
                        SettingsCardRow("Recent Log") {
                            Button("View Log") {
                                loadDaemonLogTail()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if let logContent = daemonLogTail {
                            ScrollView(.vertical) {
                                Text(logContent)
                                    .font(.system(size: 10, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                            }
                            .frame(maxHeight: 200)
                            .background(Color.black.opacity(0.85))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .padding(.horizontal, 14)
                            .padding(.bottom, 10)
                        }

                        SettingsCardDivider()

                        // -- Copy diagnostics --
                        HStack {
                            Spacer(minLength: 0)
                            Button {
                                copyDiagnostics()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "doc.on.clipboard")
                                        .font(.system(size: 10))
                                    Text("Copy Diagnostics")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help(LocalizedStringKey("Copy system diagnostics to clipboard for bug reports"))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
        }
        .onAppear {
            refreshDaemonStatus()
            refreshShellIntegrationHealth()
        }
        .onReceive(TermMeshDaemon.shared.$inPlaceUpdate) { state in
            daemonUpdateState = state
        }

        shellIntegrationHealthCard
    }

    // MARK: - Section: Browser

    @ViewBuilder
    private var sectionBrowser: some View {
        SettingsCard {
                        SettingsCardRow(
                            "Default Search Engine",
                            subtitle: "Used by the browser address bar when input is not a URL.",
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: $browserSearchEngine) {
                                ForEach(BrowserSearchEngine.allCases) { engine in
                                    // Brand names — never translated.
                                    Text(verbatim: engine.displayName).tag(engine.rawValue)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }

                        SettingsCardDivider()

                        SettingsCardRow("Show Search Suggestions") {
                            Toggle("", isOn: $browserSearchSuggestionsEnabled)
                                .labelsHidden()
                                .controlSize(.small)
                        }

                        SettingsCardDivider()

                        SettingsCardRow(
                            "Browser Theme",
                            verbatimSubtitle: selectedBrowserThemeMode == .system
                                ? LanguageSettings.localized("System follows app and macOS appearance.")
                                : String(
                                    format: LanguageSettings.localized("%@ forces that color scheme for compatible pages."),
                                    LanguageSettings.localized(selectedBrowserThemeMode.displayName)
                                  ),
                            controlWidth: pickerColumnWidth
                        ) {
                            Picker("", selection: browserThemeModeSelection) {
                                ForEach(BrowserThemeMode.allCases) { mode in
                                    Text(LocalizedStringKey(mode.displayName)).tag(mode.rawValue)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }

                        SettingsCardDivider()

                        SettingsCardRow(
                            "Open Terminal Links in Term-Mesh Browser",
                            subtitle: "When off, links clicked in terminal output open in your default browser."
                        ) {
                            Toggle("", isOn: $openTerminalLinksInTermMeshBrowser)
                                .labelsHidden()
                                .controlSize(.small)
                        }

                        SettingsCardDivider()

                        SettingsCardRow(
                            "Intercept open http(s) in Terminal",
                            subtitle: "When off, `open https://...` and `open http://...` always use your default browser."
                        ) {
                            Toggle("", isOn: $interceptTerminalOpenCommandInTermMeshBrowser)
                                .labelsHidden()
                                .controlSize(.small)
                        }

                        if openTerminalLinksInTermMeshBrowser || interceptTerminalOpenCommandInTermMeshBrowser {
                            SettingsCardDivider()

                            VStack(alignment: .leading, spacing: 6) {
                                SettingsCardRow(
                                    "Hosts to Open in Embedded Browser",
                                    subtitle: "Applies to terminal link clicks and intercepted `open https://...` calls. Only these hosts open in term-mesh. Others open in your default browser. One host or wildcard per line (for example: example.com, *.internal.example). Leave empty to open all hosts in term-mesh."
                                ) {
                                    EmptyView()
                                }

                                TextEditor(text: $browserHostWhitelist)
                                    .font(.system(.body, design: .monospaced))
                                    .frame(minHeight: 60, maxHeight: 120)
                                    .scrollContentBackground(.hidden)
                                    .padding(6)
                                    .background(Color(nsColor: .controlBackgroundColor))
                                    .cornerRadius(6)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                                    )
                                    .padding(.horizontal, 16)
                                    .padding(.bottom, 12)
                            }
                        }

                        SettingsCardDivider()

                        VStack(alignment: .leading, spacing: 8) {
                            Text("HTTP Hosts Allowed in Embedded Browser")
                                .font(.system(size: 13, weight: .semibold))

                            Text("Controls which HTTP (non-HTTPS) hosts can open in Term-Mesh without a warning prompt. Defaults include localhost, 127.0.0.1, ::1, 0.0.0.0, and *.localtest.me.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            TextEditor(text: $browserInsecureHTTPAllowlistDraft)
                                .font(.system(size: 12, weight: .regular, design: .monospaced))
                                .frame(minHeight: 86)
                                .padding(6)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color(nsColor: .textBackgroundColor))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                                )
                                .accessibilityIdentifier("SettingsBrowserHTTPAllowlistField")

                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .center, spacing: 10) {
                                    Text("One host or wildcard per line (for example: localhost, 127.0.0.1, ::1, 0.0.0.0, *.localtest.me).")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)

                                    Spacer(minLength: 0)

                                    Button("Save") {
                                        saveBrowserInsecureHTTPAllowlist()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(!browserInsecureHTTPAllowlistHasUnsavedChanges)
                                    .accessibilityIdentifier("SettingsBrowserHTTPAllowlistSaveButton")
                                }

                                VStack(alignment: .leading, spacing: 8) {
                                    Text("One host or wildcard per line (for example: localhost, 127.0.0.1, ::1, 0.0.0.0, *.localtest.me).")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)

                                    HStack {
                                        Spacer(minLength: 0)
                                        Button("Save") {
                                            saveBrowserInsecureHTTPAllowlist()
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(!browserInsecureHTTPAllowlistHasUnsavedChanges)
                                        .accessibilityIdentifier("SettingsBrowserHTTPAllowlistSaveButton")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)

                        SettingsCardDivider()

                        SettingsCardRow("Browsing History", verbatimSubtitle: browserHistorySubtitle) {
                            Button("Clear History…") {
                                showClearBrowserHistoryConfirmation = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(browserHistoryEntryCount == 0)
                        }
        }
    }

    // MARK: - Section: IME Input Bar

    @ViewBuilder
    private var sectionIMEInputBar: some View {
        SettingsCard {
                        SettingsCardRow("Font Size", subtitle: "Text size in the IME input bar (pt).", controlWidth: pickerColumnWidth) {
                            TextField("", value: $imeBarFontSize, format: .number.grouping(.never))
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                        }

                        SettingsCardDivider()

                        SettingsCardRow("Bar Height", subtitle: "Height of the IME input bar (px).", controlWidth: pickerColumnWidth) {
                            TextField("", value: $imeBarHeight, format: .number.grouping(.never))
                                .textFieldStyle(.roundedBorder)
                                .multilineTextAlignment(.trailing)
                        }

                        SettingsCardDivider()

                        SettingsCardNote("The IME input bar (Cmd+Shift+I) provides a native text field for CJK composition. Adjust font size and bar height to your preference.")
        }
    }

    // MARK: - Section: Keyboard Shortcuts

    @ViewBuilder
    private var sectionKeyboardShortcuts: some View {
        SettingsCard {
                        let actions = KeyboardShortcutSettings.Action.allCases
                        ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                            ShortcutSettingRow(action: action)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                            if index < actions.count - 1 {
                                SettingsCardDivider()
                            }
                        }
                    }
        .id(shortcutResetToken)

        Text("Click a shortcut value to record a new shortcut.")
            .font(.caption)
            .foregroundColor(.secondary)
            .padding(.leading, 2)
    }

    // MARK: - Section: Peer Federation

    private var peerKeepAwakeSubtitle: LocalizedStringKey {
        switch PeerKeepAwakeMode(rawValue: peerFederationKeepAwake) ?? PeerFederationSettings.defaultKeepAwakeMode {
        case .never:
            return "This Mac sleeps on its usual schedule even while remote sessions are connected, and they drop each time it sleeps."
        case .onPowerAdapter:
            return "While a remote host is connected or another computer is connected to this Mac, and for a minute after the last connection ends, this Mac does not sleep on its own while on the power adapter. On battery it sleeps as usual. The display still turns off."
        case .always:
            return "While a remote host is connected or another computer is connected to this Mac, and for a minute after the last connection ends, this Mac does not sleep on its own, even on battery. The display still turns off."
        }
    }

    @ViewBuilder
    private var sectionPeerFederation: some View {
        SettingsCard {
            SettingsCardRow(
                "Enable peer server",
                verbatimSubtitle: peerFederationServerRunning
                    ? String(
                        format: LanguageSettings.localized("Listening at %@. Remote clients can attach now."),
                        peerFederationSocketPath
                      )
                    : LanguageSettings.localized("Server is off. Toggle on to accept incoming relay attaches.")
            ) {
                Toggle("", isOn: $peerFederationServerRunning)
                    .labelsHidden()
                    .controlSize(.small)
                    .onChange(of: peerFederationServerRunning) { _, newValue in
                        Task { @MainActor in
                            await PeerHostCoordinator.shared.setRunning(newValue)
                            peerFederationServerRunning = PeerHostCoordinator.shared.isRunning
                        }
                    }
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Auto-start at app launch",
                subtitle: peerFederationAutoStart
                    ? "Server will start automatically when the app launches."
                    : "Server stays off until you toggle it on or click \"Start Peer Server…\" in the menu bar."
            ) {
                Toggle("", isOn: $peerFederationAutoStart)
                    .labelsHidden()
                    .controlSize(.small)
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Socket path",
                subtitle: "Local Unix socket the peer server binds. SSH clients tunnel into this path on the remote machine.",
                controlWidth: 280
            ) {
                TextField(PeerFederationSettings.defaultSocketPath, text: $peerFederationSocketPath)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Display name",
                subtitle: "Shown in remote clients' connect dialogs and Bonjour LAN browse list. Defaults to this Mac's hostname.",
                controlWidth: 280
            ) {
                TextField(PeerFederationSettings.defaultDisplayName, text: $peerFederationDisplayName)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Peer ID",
                subtitle: "Stable 16-byte identity stored in this Mac's keychain. Regenerating can invalidate existing pairings.",
                controlWidth: 360
            ) {
                VStack(alignment: .trailing, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(peerFederationPeerIDHex)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(peerFederationPeerIDHex)
                        Button("Regenerate") {
                            showPeerIDRegenerateConfirmation = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    if let message = peerFederationPeerIDStatusMessage {
                        Text(message)
                            .font(.caption2)
                            .foregroundColor(peerFederationPeerIDStatusIsError ? .red : .secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Force TUI redraw on attach",
                subtitle: peerFederationForceRedraw
                    ? "Sends a window-change signal to the host PTY whenever a peer attaches so vim, htop, less repaint themselves. Programs running inside ssh, mosh, or tmux are not redrawn. The redraw is also visible to the host's local viewer."
                    : "The attach snapshot keeps text and colors; full-screen TUIs may show a stale cursor until they redraw on their own."
            ) {
                Toggle("", isOn: $peerFederationForceRedraw)
                    .labelsHidden()
                    .controlSize(.small)
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Share where relayed panes run",
                subtitle: peerFederationExportPaneOrigins
                    ? "Someone viewing this Mac's workspaces also sees the panes this Mac shows from other machines, by connecting to those machines with their own access. This Mac shares only which machine and pane, never the terminal's contents."
                    : "Someone viewing this Mac's workspaces sees a blocked pane where this Mac shows a pane from another machine."
            ) {
                Toggle("", isOn: $peerFederationExportPaneOrigins)
                    .labelsHidden()
                    .controlSize(.small)
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Let other Macs add remote panes here",
                subtitle: peerFederationAcceptAddedPanes
                    ? "Someone viewing this Mac's workspaces can add a pane that runs on another machine. This Mac connects to that machine with its own access, and only to hosts registered on this Mac."
                    : "Someone viewing this Mac's workspaces cannot add panes from other machines to them."
            ) {
                Toggle("", isOn: $peerFederationAcceptAddedPanes)
                    .labelsHidden()
                    .controlSize(.small)
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Shared terminal size",
                subtitle: peerFederationSharedSizeRule == PeerSharedSizeRule.smallest.rawValue
                    ? "A terminal open in several windows takes the smallest window's size, so full-screen programs such as vim fit in every window. Larger windows show empty margin. Applies while this Mac is attached, and needs a host running a term-mesh version that supports it."
                    : "A terminal open in several windows takes the size of the window that was most recently focused or typed in. Other windows may show it cut off or wrapped until you use them.",
                controlWidth: pickerColumnWidth
            ) {
                Picker("", selection: $peerFederationSharedSizeRule) {
                    ForEach(PeerSharedSizeRule.allCases) { rule in
                        Text(LocalizedStringKey(rule.displayName)).tag(rule.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .onChange(of: peerFederationSharedSizeRule) { _, _ in
                    NotificationCenter.default.post(
                        name: PeerFederationSettings.sharedSizeRuleDidChange, object: nil
                    )
                }
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Keep Mac awake while connected",
                subtitle: peerKeepAwakeSubtitle,
                controlWidth: pickerColumnWidth
            ) {
                Picker("", selection: $peerFederationKeepAwake) {
                    ForEach(PeerKeepAwakeMode.allCases) { mode in
                        Text(LocalizedStringKey(mode.displayName)).tag(mode.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Allow Tailnet port sharing",
                subtitle: peerFederationTailnetPortSharing
                    ? "Connected peers can request a confirmed share for a live pane listener. Applies when they reconnect."
                    : "Off. Enable on the Mac hosting the pane before viewers can share its live listener. Applies when they reconnect."
            ) {
                Toggle("", isOn: $peerFederationTailnetPortSharing)
                    .labelsHidden()
                    .controlSize(.small)
                    .onChange(of: peerFederationTailnetPortSharing) { _, enabled in
                        if !enabled {
                            Task { await PeerHostCoordinator.shared.disablePortSharing() }
                        }
                    }
            }

            SettingsCardDivider()

            SettingsCardRow(
                "Peer input & tunnel diagnostics",
                subtitle: peerFederationInputPathTelemetry
                    ? "This Mac times each peer keystroke through inject, PTY callback and send, and logs shared-tunnel EOF, refresh ownership and generation changes. Takes effect within a couple of seconds; no keystroke content is recorded."
                    : "Off: peer keystrokes are relayed untimed and shared-tunnel lifecycle incidents are not captured. Turn on only while investigating slow remote typing or reconnects."
            ) {
                Toggle("", isOn: $peerFederationInputPathTelemetry)
                    .labelsHidden()
                    .controlSize(.small)
            }

            SettingsCardDivider()

            SettingsCardNote("Peer federation lets another term-mesh.app instance attach this Mac's terminal panes via SSH (workspace mirror with live layout sync). \"Enable peer server\" controls the running state right now; \"Auto-start at app launch\" persists across restarts.")
        }
        .onAppear {
            peerFederationServerRunning = PeerHostCoordinator.shared.isRunning
            refreshPeerIdentityDisplay()
        }
    }

    private func refreshPeerIdentityDisplay() {
        Task.detached {
            let result = Result { PeerIdentity.defaultPeerID() }
            await MainActor.run {
                switch result {
                case .success(let id):
                    peerFederationPeerIDHex = PeerIdentity.hexString(id)
                    peerFederationPeerIDStatusMessage = nil
                    peerFederationPeerIDStatusIsError = false
                case .failure(let error):
                    peerFederationPeerIDHex = LanguageSettings.localized("Unavailable")
                    peerFederationPeerIDStatusMessage = String(describing: error)
                    peerFederationPeerIDStatusIsError = true
                }
            }
        }
    }

    private func regeneratePeerIdentity() {
        Task.detached {
            let result = Result { try PeerIdentity.regenerate() }
            await MainActor.run {
                switch result {
                case .success(let id):
                    peerFederationPeerIDHex = PeerIdentity.hexString(id)
                    peerFederationPeerIDStatusMessage = LanguageSettings.localized("Regenerated. Restart active peer sessions.")
                    peerFederationPeerIDStatusIsError = false
                case .failure(let error):
                    peerFederationPeerIDStatusMessage = String(describing: error)
                    peerFederationPeerIDStatusIsError = true
                }
            }
        }
    }

    // MARK: - Section: Reset

    @ViewBuilder
    private var sectionReset: some View {
        SettingsCard {
                        HStack {
                            Spacer(minLength: 0)
                            Button("Reset All Settings") {
                                resetAllSettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
        }
    }

    // MARK: - Services / Doctor

    private var daemonStatusSubtitle: String {
        guard let status = daemonStatusInfo else {
            return LanguageSettings.localized("Checking...")
        }
        if !status.connected {
            if !status.binaryExists {
                return LanguageSettings.localized("Binary not found. Launch a dev build with ./scripts/reload.sh --tag, or set TERMMESH_DAEMON_BINARY_PATH.")
            }
            if !status.socketExists {
                return LanguageSettings.localized("Socket missing. Daemon may not be running.")
            }
            return String(
                format: LanguageSettings.localized("Not responding on %@"),
                status.socketPath
            )
        }
        if let pid = status.pid, let uptime = status.uptimeSecs {
            return String(
                format: LanguageSettings.localized("PID %@ — up %@"),
                String(pid),
                formatUptime(uptime)
            )
        }
        return LanguageSettings.localized("Connected")
    }

    private var resolvedDaemon: (any DaemonService)? {
        daemonService ?? TermMeshDaemon.shared
    }

    private enum DaemonAction: Equatable {
        case restart(delay: TimeInterval)
        case stop
    }

    private func scheduleDaemonRestart(delay: TimeInterval) {
        confirmDaemonAction(.restart(delay: delay))
    }

    /// Every restart and stop from Settings comes through here, the buttons
    /// and the settings that only take effect in a new daemon alike. Either
    /// ends the shells and agents the daemon runs, including the ones the
    /// app keeps after quitting, so it is asked about first when there are any.
    private func confirmDaemonAction(_ action: DaemonAction) {
        dashboardRestartWork?.cancel()
        daemonActionGeneration += 1
        let generation = daemonActionGeneration
        let daemon = resolvedDaemon
        DispatchQueue.global(qos: .userInitiated).async {
            let status = daemon?.daemonStatus()
            DispatchQueue.main.async {
                guard generation == daemonActionGeneration else { return }
                if let status, TermMeshDaemon.restartNeedsConfirmation(status) {
                    pendingDaemonAction = (action, status.liveSurfaces)
                } else {
                    perform(action)
                }
            }
        }
    }

    private func perform(_ action: DaemonAction) {
        switch action {
        case .restart(let delay):
            performDaemonRestart(delay: delay)
        case .stop:
            resolvedDaemon?.stopDaemon()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                refreshDaemonStatus()
            }
        }
    }

    /// Read which shells no pane shows now, then `body` with them. Open and
    /// End Shells act on this, not on the list shown: a pane may have taken
    /// a shell since, or a restore may be attaching it, and two panes on one
    /// shell end it when either closes.
    private func withCurrentUnshownShells(_ body: @escaping ([TermMeshDaemon.UserShell]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let shells = TermMeshDaemon.shared.userShells() ?? []
            DispatchQueue.main.async {
                let unshown = DaemonOwnedPanes.unshown(shells, shown: DaemonOwnedPanes.shownKeys())
                unshownShells = unshown
                body(unshown)
            }
        }
    }

    private func refreshUnshownShells() {
        withCurrentUnshownShells { _ in }
    }

    private func openUnshownShells() {
        guard let workspace = AppDelegate.shared?.tabManager?.selectedWorkspace else { return }
        unshownShells = []
        withCurrentUnshownShells { shells in
            DaemonOwnedPanes.reopen(shells, in: workspace)
            refreshUnshownShells()
        }
    }

    private func endUnshownShells() {
        unshownShells = []
        withCurrentUnshownShells { shells in
            Task { @MainActor in
                await DaemonOwnedPanes.end(shells)
                refreshUnshownShells()
            }
        }
    }

    private struct DaemonUpdateNotice {
        let title: LocalizedStringKey
        let detail: String
        let offersRestart: Bool
    }

    /// The restart offered here is the same confirmed restart as the Restart
    /// button: it ends the running shells and agents, and says so first.
    private func daemonUpdateNotice(_ state: TermMeshDaemon.InPlaceUpdateState) -> DaemonUpdateNotice? {
        let version = TermMeshDaemon.appMarketingVersion ?? "?"
        switch state {
        case .idle:
            return nil
        case .replacing:
            return DaemonUpdateNotice(
                title: "Updating Background Service",
                detail: String(
                    format: LanguageSettings.localized("Updating to %@ while keeping its shells running."),
                    version
                ),
                offersRestart: false
            )
        case .waiting(let reason):
            // `reason` is the daemon's own wording, shown as it gave it.
            return DaemonUpdateNotice(
                title: "Update Waiting",
                detail: String(
                    format: LanguageSettings.localized("Updates to %@ without ending its shells once this clears: %@. Restart now to update at once."),
                    version, reason
                ),
                offersRestart: true
            )
        case .failed(let reason):
            let detail = reason.map {
                String(
                    format: LanguageSettings.localized("Could not update to %@ while keeping its shells: %@. Restart to update."),
                    version, $0
                )
            } ?? String(
                format: LanguageSettings.localized("Could not update to %@ while keeping its shells. Restart to update."),
                version
            )
            return DaemonUpdateNotice(title: "Update Not Applied", detail: detail, offersRestart: true)
        case .deferredUntilShellsEnd(_, let liveSurfaces):
            return DaemonUpdateNotice(
                title: "Update Waiting",
                detail: String(
                    format: LanguageSettings.localized("This background service is too old to update while %lld shells run. It updates the next time it starts with none running, or restart now."),
                    liveSurfaces
                ),
                offersRestart: true
            )
        }
    }

    private func daemonRestartConfirmationMessage(_ liveSurfaces: Int?) -> String {
        guard let liveSurfaces else {
            return LanguageSettings.localized("Shells and agents running in it may end.")
        }
        return String(format: LanguageSettings.localized("%lld shells and agents running in it will end."), liveSurfaces)
    }

    private func performDaemonRestart(delay: TimeInterval) {
        dashboardRestartWork?.cancel()
        if delay <= 0 {
            isDaemonRestarting = true
            resolvedDaemon?.restartDaemon {
                refreshDaemonStatus()
                refreshMobileListenerState()
                isDaemonRestarting = false
            }
            return
        }
        let work = DispatchWorkItem {
            isDaemonRestarting = true
            resolvedDaemon?.restartDaemon {
                refreshDaemonStatus()
                refreshMobileListenerState()
                isDaemonRestarting = false
            }
        }
        dashboardRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func refreshDaemonStatus() {
        let daemon = resolvedDaemon
        DispatchQueue.global(qos: .userInitiated).async {
            let status = daemon?.daemonStatus()
            DispatchQueue.main.async { daemonStatusInfo = status }
        }
    }

    private func loadDaemonLogTail() {
        let logPath = "/tmp/term-meshd.log"
        DispatchQueue.global(qos: .userInitiated).async {
            guard let data = FileManager.default.contents(atPath: logPath),
                  let content = String(data: data, encoding: .utf8) else {
                let fallback = AttributedString(LanguageSettings.localized("(no log file found)"))
                DispatchQueue.main.async { daemonLogTail = fallback }
                return
            }
            let lines = content.components(separatedBy: .newlines)
            let tail = lines.suffix(50).joined(separator: "\n")
            let attributed = parseAnsiLog(tail)
            DispatchQueue.main.async { daemonLogTail = attributed }
        }
    }

    /// Parse ANSI escape codes into an AttributedString with colors.
    private func parseAnsiLog(_ raw: String) -> AttributedString {
        var result = AttributedString()
        let defaultColor = Color.gray

        // ANSI SGR code → Color mapping
        func colorForCode(_ code: Int) -> Color? {
            switch code {
            case 0: return nil                // reset
            case 2: return nil                // dim — handled via opacity
            case 22: return nil               // reset dim
            case 30: return .black
            case 31: return .red
            case 32: return .green
            case 33: return .yellow
            case 34: return .blue
            case 35: return .purple
            case 36: return .cyan
            case 37: return .white
            case 90: return .gray
            case 91: return Color(.systemRed)
            case 92: return Color(.systemGreen)
            case 93: return Color(.systemYellow)
            case 94: return Color(.systemBlue)
            case 95: return Color(.systemPurple)
            case 96: return Color(.systemTeal)
            default: return nil
            }
        }

        var currentColor: Color = defaultColor
        var isDim = false

        // Split by ESC[ sequences: \x1b[ or \033[
        let pattern = "\u{1b}\\[([0-9;]*)m"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return AttributedString(raw)
        }

        let nsString = raw as NSString
        var lastEnd = 0

        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: nsString.length))

        for match in matches {
            // Append text before this escape sequence
            if match.range.location > lastEnd {
                let textRange = NSRange(location: lastEnd, length: match.range.location - lastEnd)
                let text = nsString.substring(with: textRange)
                var segment = AttributedString(text)
                segment.foregroundColor = isDim ? currentColor.opacity(0.5) : currentColor
                result.append(segment)
            }

            // Parse SGR codes
            let codesStr = nsString.substring(with: match.range(at: 1))
            let codes = codesStr.split(separator: ";").compactMap { Int($0) }
            if codes.isEmpty {
                // bare ESC[m is reset
                currentColor = defaultColor
                isDim = false
            }
            for code in codes {
                if code == 0 {
                    currentColor = defaultColor
                    isDim = false
                } else if code == 2 {
                    isDim = true
                } else if code == 22 {
                    isDim = false
                } else if let color = colorForCode(code) {
                    currentColor = color
                }
            }

            lastEnd = match.range.location + match.range.length
        }

        // Append remaining text
        if lastEnd < nsString.length {
            let text = nsString.substring(from: lastEnd)
            var segment = AttributedString(text)
            segment.foregroundColor = isDim ? currentColor.opacity(0.5) : currentColor
            result.append(segment)
        }

        return result
    }

    private func formatUptime(_ seconds: Int) -> String {
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 { return "\(h)h \(m)m \(s)s" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(s)s"
    }

    // MARK: - Shell Integration Health

    @ViewBuilder
    private var shellIntegrationHealthCard: some View {
        SettingsCard {
            SettingsCardRow("Shell Integration", verbatimSubtitle: shellHealthSummary) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(shellHealthOverallColor)
                        .frame(width: 8, height: 8)
                    Text(shellHealthOverallLabel)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }

            if !shellHealthEntries.isEmpty {
                ForEach(shellHealthEntries) { entry in
                    SettingsCardDivider()

                    let displayStatus = entry.isAgentPanel ? IntegrationStatus.agentMode : entry.health.status
                    SettingsCardRow(
                        verbatim: "\(entry.workspaceTitle) / \(entry.panelTitle)",
                        verbatimSubtitle: entry.isAgentPanel
                            ? LanguageSettings.localized("TUI agent — shell integration N/A")
                            : shellHealthDetail(entry)
                    ) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(displayStatus.settingsColor)
                                .frame(width: 7, height: 7)
                            Text(LocalizedStringKey(displayStatus.label))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }

            SettingsCardDivider()

            HStack {
                Spacer(minLength: 0)
                if shellHealthEntries.filter({ !$0.isAgentPanel })
                    .contains(where: { $0.health.status == .notLoaded || $0.health.status == .stale }) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(shellFixCommand, forType: .string)
                        shellFixCopied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            shellFixCopied = false
                        }
                    } label: {
                        Label(
                            shellFixCopied
                                ? LanguageSettings.localized(isZshShell ? "Copied — opens a fixed shell" : "Copied!")
                                : LanguageSettings.localized("Copy Fix Command"),
                            systemImage: shellFixCopied ? "checkmark" : "doc.on.clipboard"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button("Refresh") {
                    refreshShellIntegrationHealth()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private var shellHealthSummary: String {
        let total = shellHealthEntries.count
        if total == 0 { return LanguageSettings.localized("No terminal panels detected") }
        let key = total == 1
            ? "%lld terminal panel across all workspaces"
            : "%lld terminal panels across all workspaces"
        return String(
            format: LanguageSettings.localized(key),
            locale: LanguageSettings.currentLocale(),
            total
        )
    }

    private var shellHealthOverallColor: Color {
        if shellHealthEntries.isEmpty { return .gray }
        // Agent panels are expected to lack shell integration; exclude from health assessment.
        let nonAgentStatuses = shellHealthEntries
            .filter { !$0.isAgentPanel }
            .map { $0.health.status }
        if nonAgentStatuses.isEmpty {
            // All panels are agent panels — show blue if any exist, gray otherwise.
            return shellHealthEntries.isEmpty ? .gray : .blue
        }
        if nonAgentStatuses.contains(.notLoaded) { return .red }
        if nonAgentStatuses.contains(.partial) || nonAgentStatuses.contains(.stale) { return .orange }
        if nonAgentStatuses.allSatisfy({ $0 == .starting }) { return .gray }
        return .green
    }

    /// "N agents", using the manual plural-key convention the catalog already uses
    /// for the unread-notification counts.
    private func shellHealthAgentPhrase(_ count: Int) -> String {
        String(format: LanguageSettings.localized(count == 1 ? "%lld agent" : "%lld agents"), count)
    }

    private var shellHealthOverallLabel: String {
        if shellHealthEntries.isEmpty { return LanguageSettings.localized("No panels") }
        let agentCount = shellHealthEntries.filter { $0.isAgentPanel }.count
        // Evaluate health only for non-agent panels.
        let nonAgentStatuses = shellHealthEntries
            .filter { !$0.isAgentPanel }
            .map { $0.health.status }
        if nonAgentStatuses.isEmpty {
            return shellHealthAgentPhrase(agentCount)
        }
        let suffix = agentCount > 0 ? " · \(shellHealthAgentPhrase(agentCount))" : ""
        let notLoadedCount = nonAgentStatuses.filter { $0 == .notLoaded }.count
        if notLoadedCount > 0 {
            return String(format: LanguageSettings.localized("%lld not loaded"), notLoadedCount) + suffix
        }
        let problemCount = nonAgentStatuses.filter { $0 == .partial || $0 == .stale }.count
        if problemCount > 0 {
            return String(format: LanguageSettings.localized("%lld degraded"), problemCount) + suffix
        }
        if nonAgentStatuses.allSatisfy({ $0 == .starting }) { return LanguageSettings.localized("Starting...") }
        return LanguageSettings.localized("All healthy") + suffix
    }

    private func shellHealthDetail(_ entry: ShellHealthEntry) -> String {
        let h = entry.health
        let pwdAge: String
        if let lastPwd = h.lastReportPwd {
            let secs = Int(Date().timeIntervalSince(lastPwd))
            pwdAge = "\(secs)s ago"
        } else {
            pwdAge = "never"
        }
        return "pwd: \(h.reportPwdCount), last \(pwdAge) | tty: \(h.reportTtyCount > 0 ? "yes" : "no") | git: \(h.reportGitBranchCount > 0 ? "yes" : "no")"
    }

    private var isZshShell: Bool {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        return URL(fileURLWithPath: shell).lastPathComponent == "zsh"
    }

    private var shellFixCommand: String {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let shellName = URL(fileURLWithPath: shell).lastPathComponent
        guard let integrationDir = Bundle.main.resourceURL?.appendingPathComponent("shell-integration").path else {
            return "# Shell integration directory not found. Try reinstalling term-mesh."
        }
        let escaped = integrationDir.replacingOccurrences(of: "\"", with: "\\\"")
        switch shellName {
        case "zsh":
            // zsh integration requires ZDOTDIR at startup; cannot source into running session.
            // This opens a nested zsh with integration active.
            return "ZDOTDIR=\"\(escaped)/zsh\" zsh"
        case "bash":
            return "source \"\(escaped)/bash/ghostty.bash\""
        case "fish":
            return "source \"\(escaped)/fish/vendor_conf.d/ghostty.fish\""
        default:
            return "# Open a new term-mesh tab to reload shell integration (detected shell: \(shellName))"
        }
    }

    private func refreshShellIntegrationHealth() {
        guard let appDelegate = AppDelegate.shared else {
            shellHealthEntries = []
            return
        }
        // Collect all agent panel IDs across all teams for quick lookup
        let agentPanelIds: Set<UUID> = {
            var ids = Set<UUID>()
            for team in TeamOrchestrator.shared.teams.values {
                for agent in team.agents {
                    if let pid = agent.panelId {
                        ids.insert(pid)
                    }
                }
            }
            return ids
        }()
        var entries: [ShellHealthEntry] = []
        for context in appDelegate.mainWindowContexts.values {
            let tabManager = context.tabManager
            for workspace in tabManager.tabs {
                for panelId in workspace.panels.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                    guard workspace.panels[panelId] is TerminalPanel else { continue }
                    let health = workspace.shellIntegrationHealth[panelId]
                        ?? ShellIntegrationHealth(createdAt: workspace.createdAt)
                    let panelTitle = workspace.panelTitles[panelId]
                        ?? String(panelId.uuidString.prefix(8))
                    let title = workspace.customTitle ?? workspace.title
                    entries.append(ShellHealthEntry(
                        id: panelId,
                        workspaceTitle: title,
                        panelTitle: panelTitle,
                        health: health,
                        isAgentPanel: agentPanelIds.contains(panelId)
                    ))
                }
            }
        }
        shellHealthEntries = entries
    }

    /// Collection, redaction, and formatting all live in `DiagnosticsReport`
    /// so this button and the bug-report flow cannot drift into producing
    /// two different bundles — and so nothing reaches the pasteboard that
    /// has not passed the redactor.
    private func copyDiagnostics() {
        let text = DiagnosticsReport.build(daemonStatus: daemonStatusInfo)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Fonts supporting the user's non-English languages go first. Support is probed once off
    /// the main thread; until it lands the picker shows the plain mono/other sections.
    private func fallbackFontSections(
        mono: [String], other: [String]
    ) -> (preferred: [String], mono: [String], other: [String]) {
        let languages = FallbackFontLanguages.languageIDs(preferredLanguages: Locale.preferredLanguages)
        guard let support = fallbackFontSupport, !languages.isEmpty else { return ([], mono, other) }
        let monoSplit = FallbackFontLanguages.partition(fonts: mono, supportedLanguages: support, languages: languages)
        let otherSplit = FallbackFontLanguages.partition(fonts: other, supportedLanguages: support, languages: languages)
        return (monoSplit.preferred + otherSplit.preferred, monoSplit.rest, otherSplit.rest)
    }

    private func loadFallbackFontSupport() async {
        if let cached = FallbackFontLanguages.cachedSupport {
            fallbackFontSupport = cached
            return
        }
        let languages = FallbackFontLanguages.languageIDs(preferredLanguages: Locale.preferredLanguages)
        guard !languages.isEmpty else { return }
        let families = MonospaceFontList.list()
        let support = await Task.detached(priority: .userInitiated) {
            FallbackFontLanguages.supportedLanguages(families: families, languages: languages)
        }.value
        FallbackFontLanguages.cachedSupport = support
        fallbackFontSupport = support
    }

    private func resetAllSettings() {
        languageMode = LanguageSettings.defaultMode.rawValue
        appearanceMode = AppearanceSettings.defaultMode.rawValue
        terminalFontFamily = ""
        terminalFallbackFontFamily = ""
        terminalFontSize = 0
        terminalFontSmoothing = false
        terminalFontSmoothingStrength = TerminalSettingsOverride.defaultFontSmoothingStrength
        UserDefaults.standard.removeObject(forKey: TerminalSettingsOverride.fontSmoothingKey)
        UserDefaults.standard.removeObject(forKey: TerminalSettingsOverride.fontSmoothingStrengthKey)
        terminalThemeLight = ""
        terminalThemeDark = ""
        terminalBgOpacity = -1
        terminalCursorColor = ""
        terminalCursorStyle = ""
        terminalCursorEffect = ""
        paneCursorJumpStyle = PaneCursorJumpSettings.defaultStyle.rawValue
        terminalScrollback = 0
        terminalUnfocusedOpacity = -1
        terminalDividerColor = ""
        panePaddingX = PanePaddingSettings.defaultHorizontal
        panePaddingTop = PanePaddingSettings.defaultTop
        panePaddingBottom = PanePaddingSettings.defaultBottom
        paneCardGap = PaneGapSettings.defaultValue
        paneFocusedTitleBold = PaneFocusEmphasisSettings.defaultTitle
        daemonOwnedPanes = DaemonOwnedPaneSettings.defaultEnabled
        claudeResumeAfterRestart = ClaudeResume.defaultEnabled
        paneMemoryGuardAction = PaneMemoryGuardAction.default.rawValue
        paneFocusedTopHighlight = PaneFocusEmphasisSettings.defaultTopHighlight
        paneTransitionAnimations = PaneTransitionAnimationSettings.defaultValue
        paneTransitionAnimationDuration = PaneTransitionAnimationSettings.defaultDuration
        TerminalSettingsOverride.remove()
        socketControlMode = SocketControlSettings.defaultMode.rawValue
        claudeCodeHooksEnabled = ClaudeCodeIntegrationSettings.defaultHooksEnabled
        browserSearchEngine = BrowserSearchSettings.defaultSearchEngine.rawValue
        browserSearchSuggestionsEnabled = BrowserSearchSettings.defaultSearchSuggestionsEnabled
        browserThemeMode = BrowserThemeSettings.defaultMode.rawValue
        openTerminalLinksInTermMeshBrowser = BrowserLinkOpenSettings.defaultOpenTerminalLinksInTermMeshBrowser
        interceptTerminalOpenCommandInTermMeshBrowser = BrowserLinkOpenSettings.defaultInterceptTerminalOpenCommandInTermMeshBrowser
        browserHostWhitelist = BrowserLinkOpenSettings.defaultBrowserHostWhitelist
        browserInsecureHTTPAllowlist = BrowserInsecureHTTPSettings.defaultAllowlistText
        browserInsecureHTTPAllowlistDraft = BrowserInsecureHTTPSettings.defaultAllowlistText
        notificationDockBadgeEnabled = NotificationBadgeSettings.defaultDockBadgeEnabled
        warnBeforeQuitShortcut = QuitWarningSettings.defaultWarnBeforeQuit
        pasteShelfCaptureText = PasteShelfCaptureSettings.defaultCaptureText
        commandPaletteRenameSelectAllOnFocus = CommandPaletteRenameSelectionSettings.defaultSelectAllOnFocus
        commandPaletteSwitcherStyle = CommandPaletteSwitcherSettings.defaultStyle.rawValue
        newWorkspacePlacement = WorkspacePlacementSettings.defaultPlacement.rawValue
        workspaceAutoReorder = WorkspaceAutoReorderSettings.defaultValue
        sidebarBranchVerticalLayout = SidebarBranchLayoutSettings.defaultVerticalLayout
        sidebarActiveTabIndicatorStyle = SidebarActiveTabIndicatorSettings.defaultStyle.rawValue
        showOpenAccessConfirmation = false
        pendingOpenAccessMode = nil
        socketPasswordDraft = ""
        socketPasswordStatusMessage = nil
        socketPasswordStatusIsError = false
        imeBarFontSize = IMEInputBarSettings.defaultFontSize
        imeBarHeight = IMEInputBarSettings.defaultHeight
        KeyboardShortcutSettings.resetAll()
        WorkspaceTabColorSettings.reset()
        reloadWorkspaceTabColorSettings()
        shortcutResetToken = UUID()
    }

    private func defaultTabColorBinding(for name: String) -> Binding<Color> {
        Binding(
            get: {
                let hex = WorkspaceTabColorSettings.defaultColorHex(named: name)
                return Color(nsColor: NSColor(hex: hex) ?? .systemBlue)
            },
            set: { newValue in
                let hex = NSColor(newValue).hexString()
                WorkspaceTabColorSettings.setDefaultColor(named: name, hex: hex)
                reloadWorkspaceTabColorSettings()
            }
        )
    }

    private func baseTabColorHex(for name: String) -> String {
        WorkspaceTabColorSettings.defaultPalette
            .first(where: { $0.name == name })?
            .hex ?? "#1565C0"
    }

    private func removeWorkspaceCustomColor(_ hex: String) {
        WorkspaceTabColorSettings.removeCustomColor(hex)
        reloadWorkspaceTabColorSettings()
    }

    private func resetWorkspaceTabColors() {
        WorkspaceTabColorSettings.reset()
        reloadWorkspaceTabColorSettings()
    }

    private func reloadWorkspaceTabColorSettings() {
        workspaceTabDefaultEntries = WorkspaceTabColorSettings.defaultPaletteWithOverrides()
        workspaceTabCustomColors = WorkspaceTabColorSettings.customColors()
    }

    private func saveBrowserInsecureHTTPAllowlist() {
        browserInsecureHTTPAllowlist = browserInsecureHTTPAllowlistDraft
    }
}

/// Numbers requests so a caller can drop work and replies that a newer request superseded.
private final class LatestRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = 0

    func begin() -> Int {
        lock.lock()
        defer { lock.unlock() }
        latest += 1
        return latest
    }

    func isLatest(_ request: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return request == latest
    }
}

private struct SettingsTitleLeadingInsetReader: NSViewRepresentable {
    @Binding var inset: CGFloat

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = nsView.window else { return }
            let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            let maxX = buttons
                .compactMap { window.standardWindowButton($0)?.frame.maxX }
                .max() ?? 78
            let nextInset = maxX + 14
            if abs(nextInset - inset) > 0.5 {
                inset = nextInset
            }
        }
    }
}

private struct SettingsSectionHeader: View {
    let title: String

    var body: some View {
        Text(LocalizedStringKey(title))
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsCard<Content: View>: View {
    @ViewBuilder let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(Color(nsColor: NSColor.controlBackgroundColor).opacity(0.76))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(Color(nsColor: NSColor.separatorColor).opacity(0.5), lineWidth: 1)
                )
        )
    }
}

/// A settings row.
///
/// Title and subtitle are `LocalizedStringKey`, not `String`, so the compiler
/// separates UI wording from data. When these were `String` the view turned
/// every one into a catalog key, which silently translated runtime values: a
/// peer named "Terminal" rendered as 터미널. Pass runtime text through the
/// `verbatim` initializers instead — the distinction is then checked, not
/// remembered.
struct SettingsCardRow<Trailing: View>: View {
    private let title: Text
    private let subtitle: Text?
    let controlWidth: CGFloat?
    @ViewBuilder let trailing: Trailing

    init(
        _ title: LocalizedStringKey,
        subtitle: LocalizedStringKey? = nil,
        controlWidth: CGFloat? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title: Text(title),
            subtitle: subtitle.map { Text($0) },
            controlWidth: controlWidth,
            trailing: trailing
        )
    }

    /// A translated title with a subtitle that carries runtime data (a path, a
    /// summary, a formatted count).
    init(
        _ title: LocalizedStringKey,
        verbatimSubtitle: String?,
        controlWidth: CGFloat? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title: Text(title),
            subtitle: verbatimSubtitle.map { Text(verbatim: $0) },
            controlWidth: controlWidth,
            trailing: trailing
        )
    }

    /// A row whose title is data — a device, project, model or role name.
    init(
        verbatim title: String,
        verbatimSubtitle: String? = nil,
        controlWidth: CGFloat? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title: Text(verbatim: title),
            subtitle: verbatimSubtitle.map { Text(verbatim: $0) },
            controlWidth: controlWidth,
            trailing: trailing
        )
    }

    /// A data title with a translated subtitle (a "built-in" / "custom" tag).
    init(
        verbatim title: String,
        subtitle: LocalizedStringKey?,
        controlWidth: CGFloat? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title: Text(verbatim: title),
            subtitle: subtitle.map { Text($0) },
            controlWidth: controlWidth,
            trailing: trailing
        )
    }

    private init(
        title: Text,
        subtitle: Text?,
        controlWidth: CGFloat?,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.controlWidth = controlWidth
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: subtitle == nil ? 0 : 3) {
                title
                    .font(.system(size: 13, weight: .medium))
                if let subtitle {
                    subtitle
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if let controlWidth {
                    trailing
                        .frame(width: controlWidth, alignment: .trailing)
                } else {
                    trailing
                }
            }
                .layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SettingsCardDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color(nsColor: NSColor.separatorColor).opacity(0.5))
            .frame(height: 1)
    }
}

private struct CLIPathRow: View {
    let label: String
    let cliKey: String
    @Binding var path: String

    @State private var profiles: [CliProfile] = []
    @State private var activeProfileId: UUID? = nil
    @State private var detectedCandidates: [String] = []
    @State private var recentPaths: [String] = []
    @State private var showManageSheet = false

    private var activeProfile: CliProfile? {
        profiles.first { $0.id == activeProfileId }
    }

    private var resolvedPath: String {
        if let exe = activeProfile?.executable, !exe.isEmpty { return exe }
        return detectedCandidates.first ?? ""
    }

    private var pathExists: Bool {
        !resolvedPath.isEmpty && FileManager.default.fileExists(atPath: resolvedPath)
    }

    var body: some View {
        SettingsCardRow(
            verbatim: label,
            verbatimSubtitle: resolvedPath.isEmpty
                ? LanguageSettings.localized("Not found")
                : resolvedPath
        ) {
            HStack(spacing: 6) {
                Circle()
                    .fill(resolvedPath.isEmpty ? Color.red : (pathExists ? Color.green : Color.red))
                    .frame(width: 8, height: 8)
                    .help(
                        LocalizedStringKey(
                            resolvedPath.isEmpty
                                ? "Not found"
                                : (pathExists ? "Found" : "File not found at path")
                        )
                    )

                Text(activeProfile?.name ?? "auto-detect")
                    .font(.system(size: 12))
                    .foregroundColor(activeProfileId == nil ? .secondary : .primary)
                    .frame(minWidth: 60, maxWidth: 120, alignment: .leading)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Menu {
                    if !profiles.isEmpty {
                        Section("Profiles") {
                            Picker(
                                selection: Binding<UUID?>(
                                    get: { activeProfileId },
                                    set: { id in
                                        guard let id,
                                              let p = profiles.first(where: { $0.id == id })
                                        else { return }
                                        activateProfile(p)
                                    }
                                )
                            ) {
                                ForEach(profiles) { p in
                                    Text(p.name).tag(Optional(p.id))
                                }
                            } label: { EmptyView() }
                                .pickerStyle(.inline)
                        }
                        Divider()
                    }
                    if !detectedCandidates.isEmpty {
                        Section("Detected") {
                            ForEach(detectedCandidates, id: \.self) { p in
                                Button(p) { useExecutable(p) }
                            }
                        }
                    }
                    if !recentPaths.isEmpty {
                        Section("Recent") {
                            ForEach(recentPaths, id: \.self) { p in
                                Button(p) { useExecutable(p) }
                            }
                        }
                    }
                    Divider()
                    Button("Browse…") { browse() }
                    Button("Manage Profiles…") { showManageSheet = true }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .menuStyle(.borderlessButton)
                .frame(width: 22)
            }
        }
        .sheet(isPresented: $showManageSheet, onDismiss: refresh) {
            CLIProfileManageSheet(cliKey: cliKey, cliLabel: label)
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .cliActiveProfileChanged)) { _ in
            refresh()
        }
    }

    private func refresh() {
        profiles = CLIPathSettings.profiles(for: cliKey)
        activeProfileId = CLIPathSettings.activeProfile(for: cliKey)?.id
        detectedCandidates = Self.allCandidates(for: cliKey)
        recentPaths = CLIPathSettings.recent(for: cliKey)
    }

    private func activateProfile(_ profile: CliProfile) {
        CLIPathSettings.setActiveProfile(profile, for: cliKey)
        if !profile.executable.isEmpty {
            CLIPathSettings.addRecent(profile.executable, for: cliKey)
            path = profile.executable
        }
        refresh()
    }

    private func useExecutable(_ exe: String) {
        CLIPathSettings.addRecent(exe, for: cliKey)
        if var active = CLIPathSettings.activeProfile(for: cliKey) {
            active.executable = exe
            CliProfileStore.shared.save(active, for: cliKey)
            CLIPathSettings.setActiveProfile(active, for: cliKey)
        } else {
            let newProfile = CliProfile(name: "Default", family: cliKey, executable: exe)
            CliProfileStore.shared.save(newProfile, for: cliKey)
            CLIPathSettings.setActiveProfile(newProfile, for: cliKey)
        }
        path = exe
        refresh()
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.presentAsSheet { response in
            if response == .OK, let url = panel.url {
                useExecutable(url.path)
            }
        }
    }

    private static func allCandidates(for cli: String) -> [String] {
        let home = NSHomeDirectory()
        let list: [String]
        switch cli {
        case "claude":
            list = [
                (home as NSString).appendingPathComponent(".local/bin/claude"),
                "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
                (home as NSString).appendingPathComponent(".npm-global/bin/claude"),
                "/opt/homebrew/opt/node/bin/claude",
            ]
        case "kiro":
            list = [
                (home as NSString).appendingPathComponent(".local/bin/kiro-cli"),
                "/usr/local/bin/kiro-cli",
                "/opt/homebrew/bin/kiro-cli",
            ]
        case "codex":
            list = [
                "/opt/homebrew/bin/codex",
                "/usr/local/bin/codex",
                (home as NSString).appendingPathComponent(".local/bin/codex"),
                (home as NSString).appendingPathComponent(".cargo/bin/codex"),
                (home as NSString).appendingPathComponent(".npm-global/bin/codex"),
                (home as NSString).appendingPathComponent(".volta/bin/codex"),
                "/opt/homebrew/opt/node/bin/codex",
            ]
        case "gemini":
            list = [
                "/opt/homebrew/bin/gemini",
                "/usr/local/bin/gemini",
                (home as NSString).appendingPathComponent(".local/bin/gemini"),
                (home as NSString).appendingPathComponent(".npm-global/bin/gemini"),
                (home as NSString).appendingPathComponent(".volta/bin/gemini"),
                "/opt/homebrew/opt/node/bin/gemini",
            ]
        default:
            list = []
        }
        return list.filter { FileManager.default.fileExists(atPath: $0) }
    }
}

private struct CLIProfileManageSheet: View {
    let cliKey: String
    let cliLabel: String
    @Environment(\.dismiss) private var dismiss

    @State private var profiles: [CliProfile] = []
    @State private var activeId: UUID? = nil
    @State private var editingProfile: CliProfile? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
            Text(
                String(
                    format: LanguageSettings.localized("%@ Profiles"),
                    locale: LanguageSettings.currentLocale(),
                    cliLabel
                )
            )
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            if profiles.isEmpty {
                VStack(spacing: 8) {
                    Text("No profiles yet.")
                        .foregroundColor(.secondary)
                    Text("Add a profile to customize the executable, extra args, or environment variables.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(profiles) { profile in
                        HStack(spacing: 10) {
                            Button {
                                CLIPathSettings.setActiveProfile(profile, for: cliKey)
                                activeId = profile.id
                            } label: {
                                Image(systemName: activeId == profile.id
                                      ? "largecircle.fill.circle" : "circle")
                                    .font(.system(size: 16))
                                    .foregroundColor(activeId == profile.id ? .accentColor : .secondary)
                            }
                            .buttonStyle(.plain)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.system(size: 13, weight: .medium))
                                Text(profile.executable.isEmpty ? "auto-detect" : profile.executable)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if !profile.extraArgs.isEmpty {
                                    Text(LanguageSettings.localized("Args:") + " " + profile.extraArgs.joined(separator: " "))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()

                            Button("Edit") { editingProfile = profile }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                            Button(role: .destructive) { deleteProfile(profile) } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                            .foregroundColor(.red)
                            .help("Delete \"\(profile.name)\"")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
            }

            Divider()

            HStack {
                Button {
                    editingProfile = CliProfile(name: "", family: cliKey, executable: "")
                } label: {
                    Label("Add Profile", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 360)
        .onAppear { loadProfiles() }
        .sheet(item: $editingProfile, onDismiss: loadProfiles) { profile in
            CLIProfileEditView(profile: profile, cliKey: cliKey)
        }
    }

    private func loadProfiles() {
        profiles = CLIPathSettings.profiles(for: cliKey)
        activeId = CLIPathSettings.activeProfile(for: cliKey)?.id
    }

    private func deleteProfile(_ profile: CliProfile) {
        CliProfileStore.shared.delete(profile, for: cliKey)
        if activeId == profile.id {
            UserDefaults.standard.removeObject(forKey: "cliProfiles.active.\(cliKey)")
        }
        loadProfiles()
    }
}

private struct CLIProfileEditView: View {
    @State private var profile: CliProfile
    let cliKey: String
    let titleText: String
    @Environment(\.dismiss) private var dismiss

    @State private var extraArgsText = ""
    @State private var envText = ""

    private static let bannedArgs = [
        "--model", "--dangerously-skip-permissions", "--session-id",
        "--resume", "--print", "--append-system-prompt"
    ]

    private var hasBannedArgs: Bool {
        extraArgsText.split(separator: " ").contains { Self.bannedArgs.contains(String($0)) }
    }

    init(profile: CliProfile, cliKey: String) {
        _profile = State(initialValue: profile)
        self.cliKey = cliKey
        let exists = CliProfileStore.shared.profiles(for: cliKey).contains { $0.id == profile.id }
        self.titleText = exists ? "Edit Profile" : "Add Profile"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(titleText).font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    fieldRow(label: "Name") {
                        TextField("e.g. Work, Opus Heavy", text: $profile.name)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                    }

                    fieldRow(label: "Executable") {
                        HStack(spacing: 6) {
                            TextField("auto-detect", text: $profile.executable)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 220)
                            Button("Browse…") {
                                let panel = NSOpenPanel()
                                panel.canChooseFiles = true
                                panel.canChooseDirectories = false
                                panel.allowsMultipleSelection = false
                                panel.treatsFilePackagesAsDirectories = true
                                panel.presentAsSheet { response in
                                    if response == .OK, let url = panel.url {
                                        profile.executable = url.path
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text("Extra Args")
                                .font(.system(size: 13, weight: .medium))
                            if hasBannedArgs {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.yellow)
                                    .font(.system(size: 12))
                                    .help("Contains flags auto-injected by term-mesh:\n"
                                          + Self.bannedArgs.joined(separator: ", "))
                            }
                        }
                        TextField("e.g. --no-cache --timeout 60", text: $extraArgsText)
                            .textFieldStyle(.roundedBorder)
                        Text("Space-separated. Appended after term-mesh's built-in flags.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Environment Variables")
                            .font(.system(size: 13, weight: .medium))
                        TextEditor(text: $envText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 64, maxHeight: 96)
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                            )
                        Text("One KEY=VALUE per line.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    fieldRow(label: "Model Override") {
                        Picker("", selection: $profile.modelOverride) {
                            Text("None (use team default)").tag(Optional<String>.none)
                            Text("opus").tag(Optional<String>.some("opus"))
                            Text("sonnet").tag(Optional<String>.some("sonnet"))
                            Text("haiku").tag(Optional<String>.some("haiku"))
                        }
                        .pickerStyle(.menu)
                        .frame(width: 200)
                    }
                }
                .padding(20)
            }

            Divider()

            HStack {
                Spacer()
                Button("Save") { saveAndDismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(profile.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 480)
        .onAppear {
            extraArgsText = profile.extraArgs.joined(separator: " ")
            envText = profile.env
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: "\n")
        }
    }

    @ViewBuilder
    private func fieldRow<Content: View>(
        label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 120, alignment: .trailing)
            content()
            Spacer()
        }
    }

    private func saveAndDismiss() {
        profile.name = profile.name.trimmingCharacters(in: .whitespaces)
        profile.extraArgs = extraArgsText
            .split(separator: " ")
            .map(String.init)
            .filter { !$0.isEmpty }
        profile.env = [:]
        for line in envText.split(separator: "\n") {
            let kv = line.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                profile.env[String(kv[0]).trimmingCharacters(in: .whitespaces)] = String(kv[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        CliProfileStore.shared.save(profile, for: cliKey)
        dismiss()
    }
}

private struct WorktreeLogSection: View {
    @State private var fileSize = WorktreeLog.fileSizeFormatted
    @State private var lineCount = WorktreeLog.lineCount
    @State private var lastModified: String = ""
    @State private var tailPreview = ""
    @State private var showPreview = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Worktree Log")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                Spacer()
            }
            .padding(.horizontal, 2)

            SettingsCard {
                SettingsCardRow("Log File", verbatimSubtitle: WorktreeLog.logFile.path) {
                    HStack(spacing: 8) {
                        Text(fileSize)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if lineCount > 0 {
                            Text("(\(lineCount) lines)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                SettingsCardDivider()

                SettingsCardRow(
                    "Last Modified",
                    verbatimSubtitle: lastModified.isEmpty
                        ? LanguageSettings.localized("No log yet")
                        : lastModified
                ) {
                    EmptyView()
                }

                SettingsCardDivider()

                HStack(spacing: 8) {
                    Button("Reveal in Finder") {
                        let url = WorktreeLog.logFile
                        if FileManager.default.fileExists(atPath: url.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else {
                            NSWorkspace.shared.open(WorktreeLog.logDir)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button(showPreview ? "Hide Preview" : "Preview") {
                        if !showPreview {
                            tailPreview = WorktreeLog.tail(30)
                        }
                        showPreview.toggle()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button("Clear Log") {
                        WorktreeLog.clear()
                        refresh()
                        tailPreview = ""
                        showPreview = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(lineCount == 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)

                if showPreview && !tailPreview.isEmpty {
                    SettingsCardDivider()
                    ScrollView(.vertical) {
                        Text(tailPreview)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 200)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
        }
        .onAppear { refresh() }
    }

    private func refresh() {
        fileSize = WorktreeLog.fileSizeFormatted
        lineCount = WorktreeLog.lineCount
        if let date = WorktreeLog.lastModified {
            let df = DateFormatter()
            df.dateStyle = .medium
            df.timeStyle = .medium
            lastModified = df.string(from: date)
        } else {
            lastModified = ""
        }
    }
}

private struct CLICustomModelsSection: View {
    let cli: String
    @State private var customModels: [String] = []
    @State private var newModelName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(cli.capitalized)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Text(
                    String(
                        format: LanguageSettings.localized("%lld built-in, %lld custom"),
                        locale: LanguageSettings.currentLocale(),
                        AgentRolePreset.builtInModels(for: cli).count,
                        customModels.count
                    )
                )
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 2)

            SettingsCard {
                // Built-in models (read-only)
                ForEach(AgentRolePreset.builtInModels(for: cli), id: \.self) { model in
                    SettingsCardRow(verbatim: model, subtitle: "built-in") {
                        EmptyView()
                    }
                    SettingsCardDivider()
                }

                // Custom models (editable)
                ForEach(customModels, id: \.self) { model in
                    SettingsCardRow(verbatim: model, subtitle: "custom") {
                        Button(role: .destructive) {
                            AgentRolePreset.removeCustomModel(model, for: cli)
                            customModels = AgentRolePreset.customModels(for: cli)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                    }
                    SettingsCardDivider()
                }

                // Add new model row
                HStack(spacing: 8) {
                    TextField("e.g. gemini-2.5-pro-preview-06-05", text: $newModelName)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        guard !newModelName.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                        AgentRolePreset.addCustomModel(newModelName, for: cli)
                        customModels = AgentRolePreset.customModels(for: cli)
                        newModelName = ""
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(newModelName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
            }
        }
        .onAppear {
            customModels = AgentRolePreset.customModels(for: cli)
        }
    }
}

enum CLIPathSettings {
    static func resolvedPath(for cli: String, defaults: UserDefaults = .standard) -> String? {
        let key = "cliPath.\(cli)"
        let custom = defaults.string(forKey: key) ?? ""
        if !custom.isEmpty && FileManager.default.fileExists(atPath: custom) {
            return custom
        }
        let detected = autoDetect(cli: cli)
        return detected.isEmpty ? nil : detected
    }

    static func autoDetect(cli: String) -> String {
        let home = NSHomeDirectory()
        let candidates: [String]
        switch cli {
        case "claude":
            candidates = [
                (home as NSString).appendingPathComponent(".local/bin/claude"),
                "/opt/homebrew/bin/claude",
                "/usr/local/bin/claude",
                (home as NSString).appendingPathComponent(".npm-global/bin/claude"),
                "/opt/homebrew/opt/node/bin/claude",
            ]
        case "kiro":
            candidates = [
                (home as NSString).appendingPathComponent(".local/bin/kiro-cli"),
                "/usr/local/bin/kiro-cli",
                "/opt/homebrew/bin/kiro-cli",
            ]
        case "codex":
            candidates = [
                "/opt/homebrew/bin/codex",
                "/usr/local/bin/codex",
                (home as NSString).appendingPathComponent(".local/bin/codex"),
                (home as NSString).appendingPathComponent(".cargo/bin/codex"),
                (home as NSString).appendingPathComponent(".npm-global/bin/codex"),
                (home as NSString).appendingPathComponent(".volta/bin/codex"),
                "/opt/homebrew/opt/node/bin/codex",
            ]
        case "gemini":
            candidates = [
                "/opt/homebrew/bin/gemini",
                "/usr/local/bin/gemini",
                (home as NSString).appendingPathComponent(".local/bin/gemini"),
                (home as NSString).appendingPathComponent(".npm-global/bin/gemini"),
                (home as NSString).appendingPathComponent(".volta/bin/gemini"),
                "/opt/homebrew/opt/node/bin/gemini",
            ]
        case "cursor":
            // The binary is `cursor-agent`; plain `cursor` is the editor.
            candidates = [
                (home as NSString).appendingPathComponent(".local/bin/cursor-agent"),
                "/usr/local/bin/cursor-agent",
                "/opt/homebrew/bin/cursor-agent",
            ]
        case "agy":
            candidates = [
                (home as NSString).appendingPathComponent(".local/bin/agy"),
                "/usr/local/bin/agy",
                "/opt/homebrew/bin/agy",
            ]
        default:
            candidates = []
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0) } ?? ""
    }
}

extension IntegrationStatus {
    var settingsColor: Color {
        switch self {
        case .starting: return .gray
        case .healthy: return .green
        case .stale, .partial: return .orange
        case .notLoaded: return .red
        case .agentMode: return .blue
        }
    }
}

private struct ShellHealthEntry: Identifiable {
    let id: UUID
    let workspaceTitle: String
    let panelTitle: String
    let health: ShellIntegrationHealth
    /// True if this panel belongs to a team agent (TUI mode, shell integration N/A).
    let isAgentPanel: Bool
}

/// An explanatory note under a settings card.
///
/// The text is a `LocalizedStringKey` for the same reason `SettingsCardRow`'s is:
/// `Text(String)` selects the verbatim initializer, so every translation the
/// catalog holds for a note used to render in English. Runtime text (an error, a
/// daemon-supplied summary) goes through `verbatim:` instead.
struct SettingsCardNote: View {
    private let text: Text

    init(_ text: LocalizedStringKey) {
        self.text = Text(text)
    }

    init(verbatim text: String) {
        self.text = Text(verbatim: text)
    }

    var body: some View {
        text
            .font(.caption)
            .foregroundColor(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A localized label for a daemon subsystem status.
///
/// The daemon emits a closed set — `running`, `disabled`, `starting` (socket.rs) —
/// plus `unknown` when a subsystem entry is malformed (TermMeshDaemon.swift). Mapping
/// those explicitly keeps a daemon-supplied string from being turned into a catalog
/// key: `Text(LocalizedStringKey(sub.status.capitalized))` rendered a Korean row above
/// an English one whenever the value had no matching entry.
private func subsystemStatusLabel(_ status: String) -> Text {
    switch status {
    case "running": return Text("Running")
    case "disabled": return Text("Disabled")
    case "starting": return Text("Starting")
    case "unknown": return Text("Unknown")
    default: return Text(verbatim: status.capitalized)
    }
}

private struct MobileSetupCommandRow: View {
    let step: String
    let command: String
    let isCopied: Bool
    let copy: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(step)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundColor(.secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.secondary.opacity(0.12)))
            Text(verbatim: command)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { copy() } label: {
                Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private struct ShortcutSettingRow: View {
    let action: KeyboardShortcutSettings.Action
    @State private var shortcut: StoredShortcut

    init(action: KeyboardShortcutSettings.Action) {
        self.action = action
        _shortcut = State(initialValue: KeyboardShortcutSettings.shortcut(for: action))
    }

    var body: some View {
        KeyboardShortcutRecorder(label: action.label, shortcut: $shortcut)
            .onChange(of: shortcut) { newValue in
                KeyboardShortcutSettings.setShortcut(newValue, for: action)
            }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
                let latest = KeyboardShortcutSettings.shortcut(for: action)
                if latest != shortcut {
                    shortcut = latest
                }
            }
    }
}

// MARK: - Worktree Manager Section

private struct WorktreeManagerSection: View {
    let baseDir: String

    struct FoundWorktree: Identifiable {
        var id: String { path }
        let path: String
        let name: String
        let branch: String
        let repoName: String
        /// The repository that registered this worktree, or nil if it is gone.
        let repoPath: String?
    }

    /// A delete the daemon refused because the worktree still holds work.
    struct ForceDeletePrompt: Identifiable {
        var id: String { worktree.id }
        let worktree: FoundWorktree
        let reason: String
    }

    @State private var worktrees: [FoundWorktree] = []
    @State private var isScanning = false
    @State private var hasScanResult = false
    @State private var confirmDelete: FoundWorktree? = nil
    @State private var confirmForceDelete: ForceDeletePrompt? = nil
    @State private var errorMessage: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Worktrees on Disk")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
                    .textCase(.uppercase)
                Spacer()
                Button(isScanning ? "Scanning…" : "Refresh") {
                    Task { await scan() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isScanning)
            }
            .padding(.horizontal, 2)

            if isScanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(
                        String(
                            format: LanguageSettings.localized("Scanning %@…"),
                            locale: LanguageSettings.currentLocale(),
                            baseDir
                        )
                    )
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            } else if hasScanResult {
                if worktrees.isEmpty {
                    Text("No worktrees found.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 4)
                } else {
                    SettingsCard {
                        ForEach(Array(worktrees.enumerated()), id: \.element.id) { index, wt in
                            if index > 0 { SettingsCardDivider() }
                            WorktreeRow(worktree: wt) {
                                confirmDelete = wt
                            }
                        }
                    }
                }
            }

            if let err = errorMessage {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.top, 2)
            }
        }
        .confirmationDialog(
            "Delete Worktree?",
            isPresented: Binding(
                get: { confirmDelete != nil },
                set: { if !$0 { confirmDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let wt = confirmDelete {
                Button(
                    String(
                        format: LanguageSettings.localized("Delete \"%@\""),
                        locale: LanguageSettings.currentLocale(),
                        wt.name
                    ),
                    role: .destructive
                ) { delete(wt) }
                Button("Cancel", role: .cancel) {}
            }
        } message: {
            if let wt = confirmDelete {
                Text(
                    String(
                        format: LanguageSettings.localized("This removes the worktree and its git registration:\n%@\n\nA worktree with uncommitted changes is kept — you will be asked again before anything is discarded."),
                        locale: LanguageSettings.currentLocale(),
                        wt.path
                    )
                )
            }
        }
        // A refused delete is a second, explicitly destructive decision: the
        // first dialog promised nothing would be discarded.
        .confirmationDialog(
            "Discard uncommitted work?",
            isPresented: Binding(
                get: { confirmForceDelete != nil },
                set: { if !$0 { confirmForceDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let prompt = confirmForceDelete {
                Button("Delete and discard changes", role: .destructive) {
                    forceDelete(prompt.worktree)
                }
                Button("Keep it", role: .cancel) {}
            }
        } message: {
            if let prompt = confirmForceDelete {
                Text(
                    String(
                        format: LanguageSettings.localized("%@\n\n%@\n\nDeleting now throws that work away permanently."),
                        locale: LanguageSettings.currentLocale(),
                        prompt.worktree.path,
                        prompt.reason
                    )
                )
            }
        }
        // Re-scan when baseDir changes (e.g. user edits the base directory setting)
        .task(id: baseDir) { await scan() }
    }

    @MainActor
    private func scan() async {
        isScanning = true
        errorMessage = nil
        let dir = baseDir.isEmpty ? TermMeshDaemon.defaultWorktreeBaseDir : baseDir
        let found = await Task.detached(priority: .userInitiated) {
            scanWorktreeDirectory(dir)
        }.value
        worktrees = found
        hasScanResult = true
        isScanning = false
    }

    /// Delete through the daemon so git's own registration goes with the
    /// directory.
    ///
    /// Removing the directory alone — what this used to do — left the parent
    /// repo holding a `prunable` entry, which is why the dialog had to tell
    /// people to run `git worktree prune` themselves. The daemon refuses a
    /// worktree with uncommitted changes, and that refusal becomes the second
    /// confirmation rather than a silent failure.
    private func delete(_ wt: FoundWorktree) {
        confirmDelete = nil
        guard let repoPath = wt.repoPath else {
            // No repo left to ask: nothing can be registered anywhere, so the
            // directory is all there is.
            forceDelete(wt)
            return
        }
        let name = wt.name
        Task.detached(priority: .userInitiated) {
            let removed = TermMeshDaemon.shared.removeWorktree(
                repoPath: repoPath, name: name, force: false
            )
            let status = removed
                ? nil
                : TermMeshDaemon.shared.worktreeStatus(repoPath: repoPath, name: name)
            await MainActor.run {
                if removed {
                    worktrees.removeAll { $0.id == wt.id }
                    return
                }
                let reason = LanguageSettings.localized(
                    (status?.dirty ?? false)
                        ? "It has uncommitted changes."
                        : "The daemon refused to remove it."
                )
                confirmForceDelete = ForceDeletePrompt(worktree: wt, reason: reason)
            }
        }
    }

    /// Last resort: discard the worktree even though git objected, and fall
    /// back to a plain directory delete when there is no repo to go through.
    private func forceDelete(_ wt: FoundWorktree) {
        confirmForceDelete = nil
        let path = wt.path
        let wtId = wt.id
        let repoPath = wt.repoPath
        let name = wt.name
        Task.detached(priority: .userInitiated) {
            if let repoPath,
               TermMeshDaemon.shared.removeWorktree(repoPath: repoPath, name: name, force: true) {
                await MainActor.run { worktrees.removeAll { $0.id == wtId } }
                return
            }
            do {
                try FileManager.default.removeItem(atPath: path)
                await MainActor.run {
                    worktrees.removeAll { $0.id == wtId }
                    if repoPath != nil {
                        errorMessage = LanguageSettings.localized("Removed the directory only — run `git worktree prune` in the parent repo to clear its metadata.")
                    }
                }
            } catch {
                await MainActor.run {
                    errorMessage = "Failed to delete: \(error.localizedDescription)"
                }
            }
        }
    }
}

private struct WorktreeRow: View {
    let worktree: WorktreeManagerSection.FoundWorktree
    let onDelete: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Text(worktree.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                Text(worktree.path)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    Text(LocalizedStringKey("Branch:"))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(worktree.branch)
                        .font(.caption2)
                        .foregroundColor(.accentColor)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: worktree.path))
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help(LocalizedStringKey("Open in Finder"))

                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.plain)
                .foregroundColor(.red)
                .help(LocalizedStringKey("Delete worktree directory"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

private func scanWorktreeDirectory(_ baseDir: String) -> [WorktreeManagerSection.FoundWorktree] {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: baseDir, isDirectory: &isDir), isDir.boolValue else { return [] }

    var results: [WorktreeManagerSection.FoundWorktree] = []
    guard let repoDirs = try? fm.contentsOfDirectory(atPath: baseDir) else { return [] }

    for repoName in repoDirs.sorted() {
        let repoDir = (baseDir as NSString).appendingPathComponent(repoName)
        var isDirFlag: ObjCBool = false
        guard fm.fileExists(atPath: repoDir, isDirectory: &isDirFlag), isDirFlag.boolValue else { continue }
        guard let wtNames = try? fm.contentsOfDirectory(atPath: repoDir) else { continue }

        for wtName in wtNames.sorted() {
            guard wtName.hasPrefix("term-mesh_wt_") else { continue }
            let wtPath = (repoDir as NSString).appendingPathComponent(wtName)
            var isWtDir: ObjCBool = false
            guard fm.fileExists(atPath: wtPath, isDirectory: &isWtDir), isWtDir.boolValue else { continue }
            let branch = readWorktreeBranch(at: wtPath)
            results.append(WorktreeManagerSection.FoundWorktree(
                path: wtPath,
                name: wtName,
                branch: branch,
                repoName: repoName,
                // Needed to delete through git rather than behind its back.
                // nil when the parent repo is gone, which the delete path
                // treats as its own case.
                repoPath: TermMeshDaemon.primaryRepoPath(
                    ofWorktreeAt: URL(fileURLWithPath: wtPath)
                )
            ))
        }
    }
    return results
}

/// Reads the branch name from a git worktree directory.
/// A worktree has a `.git` FILE containing `gitdir: /path/to/.git/worktrees/{name}`,
/// and the actual HEAD is inside that linked gitdir.
private func readWorktreeBranch(at path: String) -> String {
    let gitFile = (path as NSString).appendingPathComponent(".git")
    if let content = try? String(contentsOfFile: gitFile, encoding: .utf8) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("gitdir: ") {
            let gitDir = String(trimmed.dropFirst("gitdir: ".count))
            let linkedHead = (gitDir as NSString).appendingPathComponent("HEAD")
            if let head = try? String(contentsOfFile: linkedHead, encoding: .utf8) {
                return parseBranchFromHead(head)
            }
        }
    }
    // Fallback: try HEAD directly (bare worktree layout)
    let headFile = (path as NSString).appendingPathComponent("HEAD")
    if let head = try? String(contentsOfFile: headFile, encoding: .utf8) {
        return parseBranchFromHead(head)
    }
    return "unknown"
}

private func parseBranchFromHead(_ content: String) -> String {
    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("ref: refs/heads/") {
        return String(trimmed.dropFirst("ref: refs/heads/".count))
    }
    if trimmed.hasPrefix("ref: ") {
        return String(trimmed.dropFirst("ref: ".count))
    }
    // Detached HEAD — show abbreviated hash
    return trimmed.isEmpty ? "unknown" : "detached:\(trimmed.prefix(8))"
}

enum SettingsNavigationUserInfoKey {
    static let section = "settingsSection"
}

extension Notification.Name {
    static let settingsNavigateToSection = Notification.Name("TermMeshSettingsNavigateToSection")
}

/// Holds the section the last `.settingsNavigateToSection` asked for, until
/// the settings view takes it.
///
/// The view subscribes only once SwiftUI installs it, which can be after a
/// request posted right after `SettingsWindowController.show()` created the
/// window; that request was lost and the first open landed on the default
/// section. A `@Published` value is delivered to a late subscriber, so the
/// request survives the gap.
@MainActor
final class SettingsNavigationRequests: ObservableObject {
    static let shared = SettingsNavigationRequests()

    @Published var pendingSection: SettingsSection?
    private var observer: NSObjectProtocol?

    func startListening(center: NotificationCenter = .default) {
        guard observer == nil else { return }
        observer = center.addObserver(
            forName: .settingsNavigateToSection, object: nil, queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[SettingsNavigationUserInfoKey.section] as? String,
                  let section = SettingsSection(rawValue: raw) else { return }
            MainActor.assumeIsolated { self?.pendingSection = section }
        }
    }
}

struct SettingsRootView: View {
    var body: some View {
        SettingsView()
            // The main window gets these at its root; this window has its own
            // root, and without them `daemonService` and `browserHistory`
            // were nil here: the worktree directory always showed the
            // default, and its edits, the auto-cleanup toggle and
            // Clear History did nothing.
            .withServices()
            .termMeshLanguage()
            .background(WindowAccessor { window in
                configureSettingsWindow(window)
            })
    }

    private func configureSettingsWindow(_ window: NSWindow) {
        window.identifier = NSUserInterfaceItemIdentifier("term-mesh.settings")
        applyCurrentSettingsWindowStyle(to: window)

        let accessories = window.titlebarAccessoryViewControllers
        for index in accessories.indices.reversed() {
            guard let identifier = accessories[index].view.identifier?.rawValue else { continue }
            guard identifier.hasPrefix("term-mesh.") else { continue }
            window.removeTitlebarAccessoryViewController(at: index)
        }
        AppDelegate.shared?.applyWindowDecorations(to: window)
    }

    private func applyCurrentSettingsWindowStyle(to window: NSWindow) {
        SettingsAboutTitlebarDebugStore.shared.applyCurrentOptions(to: window, for: .settings)
    }
}

/// Stable or preview. Moving to preview reinstalls at once; moving back to
/// stable waits for a stable release that is not older than the installed
/// preview, and the subtitle says which of those is happening.
private struct UpdateChannelSettingsRow: View {
    @ObservedObject var model: BrewSelfUpdateViewModel
    let controlWidth: CGFloat
    let select: (UpdateChannel) -> Void

    var body: some View {
        SettingsCardRow("Update Channel", subtitle: subtitle, controlWidth: controlWidth) {
            Picker("Update Channel", selection: Binding(
                get: { model.targetChannel ?? model.channel ?? .stable },
                set: { select($0) }
            )) {
                ForEach(UpdateChannel.allCases, id: \.self) { channel in
                    Text(LocalizedStringKey(channel.displayName)).tag(channel)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .disabled(model.channel == nil)
        }
    }

    private var subtitle: LocalizedStringKey {
        guard let installed = model.channel else {
            return "Available when term-mesh is installed with Homebrew."
        }
        if let version = model.stableSwitchVersion {
            return "Stable \(version) is ready. Use the update button to switch."
        }
        if installed == .preview, model.targetChannel == .stable {
            let waiting = model.waitingForStable
                ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
            return "Switching to Stable when a stable release reaches \(waiting). Preview updates are paused until then."
        }
        return installed == .preview
            ? "Early builds of the next release. They can have more bugs than stable releases."
            : "Stable releases only."
    }
}
