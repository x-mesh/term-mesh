import SwiftUI
import AppKit
import Bonsplit

struct SidebarResizerAccessibilityModifier: ViewModifier {
    let accessibilityIdentifier: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let accessibilityIdentifier {
            content.accessibilityIdentifier(accessibilityIdentifier)
        } else {
            content
        }
    }
}

struct VerticalTabsSidebar: View {
    @ObservedObject var updateViewModel: UpdateViewModel
    @Environment(TabManager.self) var tabManager
    @EnvironmentObject private var notificationStore: TerminalNotificationStore
    @Binding var selection: SidebarSelection
    @Binding var selectedTabIds: Set<UUID>
    @Binding var lastSidebarSelectionIndex: Int?
    @StateObject private var commandKeyMonitor = SidebarCommandKeyMonitor()
    @StateObject private var dragAutoScrollController = SidebarDragAutoScrollController()
    @StateObject private var dragFailsafeMonitor = SidebarDragFailsafeMonitor()
    @ObservedObject private var remoteHostStore = RemoteHostStore.shared
    @ObservedObject private var teamOrchestrator = TeamOrchestrator.shared
    @ObservedObject private var activeDrag = SidebarActiveDrag.shared
    @StateObject private var remoteProjectRestoreState = SidebarRemoteProjectRestoreState()
    @State private var draggedTabId: UUID?
    @State private var dropIndicator: SidebarDropIndicator?
    @StableAppStorage(SidebarLayoutSettings.localTabsCollapsedKey)
    private var localTabsCollapsed = false
    @StableAppStorage(SidebarPresentationSettings.separatedSectionsEnabledKey)
    private var sidebarSeparatedSectionsEnabled = SidebarPresentationSettings.defaultSeparatedSectionsEnabled
    @StableAppStorage(SidebarAxisSettings.featureFlagKey)
    private var isAxisControlEnabled = true
    @StableAppStorage(SidebarAxisSettings.selectedAxisKey)
    private var selectedAxisRaw = SidebarAxisSettings.defaultAxis.rawValue

    /// Space at the top of the sidebar content. The window's traffic lights
    /// need the default; a host that starts the sidebar below the titlebar
    /// passes a small inset instead.
    var trafficLightPadding: CGFloat = 28
    private let tabRowSpacing: CGFloat = 2

    /// With the switch turned off there is no way to reach the Project view,
    /// so the axis has to read as Host no matter what was stored.
    private var axis: SidebarAxis {
        guard isAxisControlEnabled else { return .host }
        return SidebarAxisSettings.axis(from: selectedAxisRaw)
    }

    private var visibleLocalWorkspaceIds: [UUID] {
        SidebarPresentationSettings.visibleLocalWorkspaceIDs(
            from: tabManager.tabs.map { (id: $0.id, isPeerMirror: $0.isPeerMirror) },
            separatedSectionsEnabled: sidebarSeparatedSectionsEnabled
        )
    }

    /// A workspace from another window is in flight, so this sidebar is a
    /// place to put it. Says so with a border, because outside the Local
    /// Workspaces list there are no row indicators to imply it.
    private var isAcceptingWindowMoveDrop: Bool {
        guard let id = activeDrag.tabId else { return false }
        return !tabManager.tabs.contains { $0.id == id }
    }

    var body: some View {
        let notificationSummaryByWorkspaceId = notificationStore.sidebarSummaryCache
        let teamSnapshotByWorkspaceId = teamOrchestrator.teams.values.reduce(
            into: [UUID: SidebarTeamRuntimeSnapshot]()
        ) { result, team in
            // Preserve the old `first(where:)` behavior for the unlikely case
            // where stale team records temporarily share a workspace.
            if result[team.workspaceId] == nil {
                result[team.workspaceId] = SidebarTeamRuntimeSnapshot(
                    teamName: team.id,
                    attentionCount: teamOrchestrator.inboxItems(teamName: team.id).count,
                    agentStates: team.agents.map { agent in
                        SidebarTeamRuntimeSnapshot.AgentState(
                            agentInstanceId: agent.agentInstanceId,
                            state: teamOrchestrator.agentState(teamName: team.id, agentName: agent.name)
                        )
                    }
                )
            }
        }
        VStack(spacing: 0) {
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        // Space for traffic lights / fullscreen controls
                        Spacer()
                            .frame(height: trafficLightPadding)

                        if isAxisControlEnabled {
                            SidebarAxisPicker(
                                selection: selectedAxisRaw,
                                onSelectionChange: { selectedAxisRaw = $0 }
                            )
                                .equatable()
                                .padding(.top, 2)
                                .padding(.bottom, 2)
                        }

                        // The two axes are alternatives, not layers. Leaving
                        // Local Workspaces mounted under the Project view was
                        // the whole complaint: the switch appeared to change
                        // what the sidebar was about while the section above
                        // it — selection highlight and all — never moved.
                        switch axis {
                        case .host:
                            SidebarSectionHeader(
                                title: sidebarSeparatedSectionsEnabled ? "Local Workspaces" : "Workspaces",
                                isCollapsed: $localTabsCollapsed
                            )
                            .padding(.top, sidebarSeparatedSectionsEnabled ? 6 : 4)

                            if !localTabsCollapsed {
                                LazyVStack(spacing: tabRowSpacing) {
                                    ForEach(Array(tabManager.tabs.enumerated()), id: \.element.id) { index, tab in
                                        if SidebarPresentationSettings.includesInLocalWorkspaces(
                                            isPeerMirror: tab.isPeerMirror,
                                            separatedSectionsEnabled: sidebarSeparatedSectionsEnabled
                                        ) {
                                            TabItemView(
                                                tabManager: tabManager,
                                                tab: tab,
                                                index: index,
                                                isActive: tabManager.selectedTabId == tab.id,
                                                isMultiSelected: selectedTabIds.contains(tab.id),
                                                workspaceCount: tabManager.tabs.count,
                                                teamRuntimeSnapshot: teamSnapshotByWorkspaceId[tab.id],
                                                remoteHostLabel: tab.dominantRemoteHostKey.map {
                                                    PeerHostProfileStore.shared.displayLabel(for: $0)
                                                },
                                                notificationSummary: notificationSummaryByWorkspaceId[tab.id] ?? SidebarNotificationSummary(),
                                                visibleTabIds: visibleLocalWorkspaceIds,
                                                rowSpacing: tabRowSpacing,
                                                selection: $selection,
                                                selectedTabIds: $selectedTabIds,
                                                lastSidebarSelectionIndex: $lastSidebarSelectionIndex,
                                                showsCommandShortcutHints: commandKeyMonitor.isCommandPressed,
                                                dragAutoScrollController: dragAutoScrollController,
                                                draggedTabId: $draggedTabId,
                                                dropIndicator: $dropIndicator
                                            )
                                            .equatable()
                                        }
                                    }
                                }
                                .padding(.bottom, 8)
                                .padding(.top, 2)
                            }

                            SidebarRemoteHostsSection(
                                store: remoteHostStore,
                                remoteRestoreState: remoteProjectRestoreState,
                                usesSeparatedPresentation: sidebarSeparatedSectionsEnabled,
                                dragAutoScrollController: dragAutoScrollController
                            )
                            .equatable()
                        case .project:
                            SidebarProjectsSection(
                                store: remoteHostStore,
                                remoteRestoreState: remoteProjectRestoreState,
                                usesSeparatedPresentation: sidebarSeparatedSectionsEnabled
                            )
                        }

                        if let selectedWorkspace = tabManager.tabs.first(where: { $0.id == tabManager.selectedTabId }) {
                            WorkspaceRetrievalSidebarSection(workspace: selectedWorkspace)
                        }

                        SidebarEmptyArea(
                            rowSpacing: tabRowSpacing,
                            selection: $selection,
                            selectedTabIds: $selectedTabIds,
                            lastSidebarSelectionIndex: $lastSidebarSelectionIndex,
                            dragAutoScrollController: dragAutoScrollController,
                            draggedTabId: $draggedTabId,
                            dropIndicator: $dropIndicator
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(minHeight: proxy.size.height, alignment: .top)
                    // Inside the scrolled content: a background of the
                    // ScrollView itself has no enclosing scroll view.
                    .background(
                        SidebarScrollViewResolver { scrollView in
                            dragAutoScrollController.attach(scrollView: scrollView)
                        }
                        .frame(width: 0, height: 0)
                    )
                }
                .overlay(alignment: .top) {
                    // Double-click the sidebar title-bar area to zoom the
                    // window, matching the panel top-bar behaviour.
                    DoubleClickZoomView()
                        .frame(height: trafficLightPadding)
                }
                .background(Color.clear)
                .modifier(ClearScrollBackground())
                // Last in line: the row and empty-area delegates above take
                // their drops first, and whatever they leave — the Projects
                // axis, the Remote Hosts section, a list too full to leave any
                // empty area — lands here as a move into this window.
                .onDrop(
                    of: [SidebarTabDragPayload.typeIdentifier],
                    delegate: SidebarWindowMoveDropDelegate(
                        tabManager: tabManager,
                        selectedTabIds: $selectedTabIds,
                        lastSidebarSelectionIndex: $lastSidebarSelectionIndex
                    )
                )
                .overlay {
                    if isAcceptingWindowMoveDrop {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 2)
                            .padding(4)
                            .allowsHitTesting(false)
                    }
                }
            }
            SidebarWorktreeSandboxToggle()
                .frame(maxWidth: .infinity, alignment: .leading)

            // Restore Fleet — crash-recovery banner. Empty when no live
            // snapshots were found at launch (or all were restored/dismissed).
            SidebarFleetRestoreBanner()
                .frame(maxWidth: .infinity, alignment: .leading)

            SidebarDetachedShellsBanner()
                .frame(maxWidth: .infinity, alignment: .leading)

            // Phase 2.5 — resumable team counter. Hidden when count == 0.
            SidebarResumableFooter()
                .frame(maxWidth: .infinity, alignment: .leading)

            SidebarLowDiskFooter()
                .frame(maxWidth: .infinity, alignment: .leading)

#if DEBUG
            SidebarDevFooter(updateViewModel: updateViewModel)
                .frame(maxWidth: .infinity, alignment: .leading)
#else
            UpdatePill(model: updateViewModel)
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
#endif
        }
        .accessibilityIdentifier("Sidebar")
        .ignoresSafeArea()
        .background(SidebarBackdrop().ignoresSafeArea())
        .background(
            WindowAccessor { window in
                commandKeyMonitor.setHostWindow(window)
            }
            .frame(width: 0, height: 0)
        )
        .onAppear {
            commandKeyMonitor.start()
            draggedTabId = nil
            dropIndicator = nil
            SidebarDragLifecycleNotification.postStateDidChange(
                tabId: nil,
                reason: "sidebar_appear"
            )
        }
        .onDisappear {
            commandKeyMonitor.stop()
            dragAutoScrollController.stop()
            dragFailsafeMonitor.stop()
            draggedTabId = nil
            dropIndicator = nil
            SidebarDragLifecycleNotification.postStateDidChange(
                tabId: nil,
                reason: "sidebar_disappear"
            )
        }
        .onChange(of: draggedTabId) { newDraggedTabId in
            SidebarDragLifecycleNotification.postStateDidChange(
                tabId: newDraggedTabId,
                reason: "drag_state_change"
            )
#if DEBUG
            dlog("sidebar.dragState.sidebar tab=\(debugShortSidebarTabId(newDraggedTabId))")
#endif
            if newDraggedTabId != nil {
                dragFailsafeMonitor.start {
                    SidebarDragLifecycleNotification.postClearRequest(reason: $0)
                }
                return
            }
            dragFailsafeMonitor.stop()
            dragAutoScrollController.stop()
            dropIndicator = nil
        }
        // A peer row drags without `draggedTabId`, so its end has to stop the
        // scrolling here: a cancelled drag never reaches `performDrop`.
        .onChange(of: activeDrag.peerWorkspace) { drag in
            if drag == nil { dragAutoScrollController.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: SidebarDragLifecycleNotification.requestClear)) { notification in
            let reason = SidebarDragLifecycleNotification.reason(from: notification)
            // The app-wide source is cleared even when this window never held
            // the drag: a peer row drags without setting `draggedTabId`, and a
            // stale id there would move that workspace on the next drop
            // anywhere.
            SidebarActiveDrag.shared.end(reason: reason)
            // A window that only received the drag holds an insertion line too.
            dropIndicator = nil
            guard draggedTabId != nil else { return }
#if DEBUG
            dlog("sidebar.dragClear tab=\(debugShortSidebarTabId(draggedTabId)) reason=\(reason)")
#endif
            draggedTabId = nil
        }
    }

    private func debugShortSidebarTabId(_ id: UUID?) -> String {
        guard let id else { return "nil" }
        return String(id.uuidString.prefix(5))
    }
}

// MARK: - Restore Fleet Layer 3 — crash-recovery banner

/// One row per crash-recoverable team snapshot (`TeamOrchestrator.
/// restorableFleets`, populated by `detectRestorableFleets()` at launch in
/// `ask` mode). Restore routes through `.restoreFleetRequested` so the
/// handler with an active `TabManager` (TermMeshApp) performs the adopt;
/// the X button hides the row for this app run.
struct SidebarFleetRestoreBanner: View {
    @ObservedObject private var orchestrator = TeamOrchestrator.shared

    var body: some View {
        ForEach(orchestrator.restorableFleets) { fleet in
            HStack(spacing: 6) {
                Image(systemName: "arrow.counterclockwise.circle.fill")
                    .font(.system(size: 10))
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(fleet.teamName)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                    Text(subtitle(for: fleet))
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button("Restore") {
                    MainWindowPresentationRouter.post(
                        name: .restoreFleetRequested,
                        userInfo: ["team_uuid": fleet.teamUuid]
                    )
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.accentColor)
                .help("Restore this team's workspace, agents, and task board")
                Button {
                    orchestrator.dismissRestorableFleet(teamUuid: fleet.teamUuid)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss (snapshot stays on disk)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
    }

    private func subtitle(for fleet: TeamOrchestrator.RestorableFleet) -> String {
        var parts = ["\(fleet.agentCount) agent\(fleet.agentCount == 1 ? "" : "s")"]
        if let at = fleet.lastSnapshotAt {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            parts.append(formatter.localizedString(for: at, relativeTo: Date()))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Phase 2.5 — Resumable team counter (sidebar footer)

/// Footer row showing the number of resumable headless teams plus the
/// configured auto-park threshold. Hidden entirely when no resumable teams
/// exist. Click the count → opens the New Agent Team sheet in Resume mode;
/// click the info glyph → jumps to Settings > Agent Teams (where the
/// Headless idle-park threshold lives).
struct SidebarResumableFooter: View {
    @State private var resumableCount: Int = 0
    @AppStorage("headlessIdleParkMinutes") private var headlessIdleParkMinutes: Int = 60

    var body: some View {
        Group {
            if resumableCount > 0 {
                HStack(spacing: 6) {
                    Button {
                        MainWindowPresentationRouter.post(
                            name: .openCreateTeamSheetInResumeMode
                        )
                    } label: {
                        Text("\(resumableCount) resumable team\(resumableCount == 1 ? "" : "s")")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.primary)
                    }
                    .buttonStyle(.plain)
                    .help("Open New Agent Team in Resume mode")

                    Text("·")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)

                    Text(autoParkLabel)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)

                    Button {
                        SettingsWindowController.shared.show(navigateTo: .agentTeams)
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Open Settings > Agent Teams")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .headlessTeamDestroyed)) { _ in
            refresh()
        }
    }

    private var autoParkLabel: String {
        if headlessIdleParkMinutes <= 0 { return "Auto-park off" }
        return "Auto-park \(headlessIdleParkMinutes)min"
    }

    private func refresh() {
        TeamOrchestrator.shared.countResumableTeams { count in
            self.resumableCount = count
        }
    }
}

// MARK: - Worktree Sandbox Toggle

struct SidebarWorktreeSandboxToggle: View {
    @ObservedObject private var daemon = TermMeshDaemon.shared

    var body: some View {
        Button(action: {
            daemon.worktreeEnabled.toggle()
        }) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10))
                Text("Sandbox")
                    .font(.system(size: 11))
            }
            .foregroundColor(daemon.worktreeEnabled ? .green : .secondary)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .help(daemon.worktreeEnabled ? "Worktree Sandbox: ON" : "Worktree Sandbox: OFF")
    }
}

// MARK: - Sidebar Visual Effect Background

struct SidebarVisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    let state: NSVisualEffectView.State
    let opacity: Double
    let tintColor: NSColor?
    let cornerRadius: CGFloat
    let preferLiquidGlass: Bool

    init(
        material: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        state: NSVisualEffectView.State = .active,
        opacity: Double = 1.0,
        tintColor: NSColor? = nil,
        cornerRadius: CGFloat = 0,
        preferLiquidGlass: Bool = false
    ) {
        self.material = material
        self.blendingMode = blendingMode
        self.state = state
        self.opacity = opacity
        self.tintColor = tintColor
        self.cornerRadius = cornerRadius
        self.preferLiquidGlass = preferLiquidGlass
    }

    static var liquidGlassAvailable: Bool {
        NSClassFromString("NSGlassEffectView") != nil
    }

    func makeNSView(context: Context) -> NSView {
        // Try NSGlassEffectView if preferred or if we want to test availability
        if preferLiquidGlass, let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type {
            let glass = glassClass.init(frame: .zero)
            glass.autoresizingMask = [.width, .height]
            glass.wantsLayer = true
            return glass
        }

        // Use NSVisualEffectView
        let view = NSVisualEffectView()
        view.autoresizingMask = [.width, .height]
        view.wantsLayer = true
        view.layerContentsRedrawPolicy = .onSetNeedsDisplay
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Configure based on view type
        if nsView.className == "NSGlassEffectView" {
            // NSGlassEffectView configuration via private API
            nsView.alphaValue = max(0.0, min(1.0, opacity))
            nsView.layer?.cornerRadius = cornerRadius
            nsView.layer?.masksToBounds = cornerRadius > 0

            // Try to set tint color via private selector
            if let color = tintColor {
                let selector = NSSelectorFromString("setTintColor:")
                if nsView.responds(to: selector) {
                    nsView.perform(selector, with: color)
                }
            }
        } else if let visualEffect = nsView as? NSVisualEffectView {
            // NSVisualEffectView configuration
            visualEffect.material = material
            visualEffect.blendingMode = blendingMode
            visualEffect.state = state
            visualEffect.alphaValue = max(0.0, min(1.0, opacity))
            visualEffect.layer?.cornerRadius = cornerRadius
            visualEffect.layer?.masksToBounds = cornerRadius > 0
            visualEffect.needsDisplay = true
        }
    }
}

// MARK: - Sidebar Backdrop

struct SidebarBackdrop: View {
    @AppStorage("sidebarTintOpacity") private var sidebarTintOpacity = 0.75
    @AppStorage("sidebarTintHex") private var sidebarTintHex = "#FFFFFF"
    @AppStorage("sidebarMaterial") private var sidebarMaterial = SidebarMaterialOption.sidebar.rawValue
    @AppStorage("sidebarBlendMode") private var sidebarBlendMode = SidebarBlendModeOption.withinWindow.rawValue
    @AppStorage("sidebarState") private var sidebarState = SidebarStateOption.followWindow.rawValue
    @AppStorage("sidebarCornerRadius") private var sidebarCornerRadius = 0.0
    @AppStorage("sidebarBlurOpacity") private var sidebarBlurOpacity = 1.0
    /// Authoritative dark/light source: the user's explicit appearance
    /// preference. SwiftUI's `\.colorScheme` is derived from the window's
    /// `effectiveAppearance`, which lags behind on the first frame after
    /// a brew upgrade relaunch — the sidebar would render with the white
    /// `sidebarTintHex` while the rest of the app is already dark. Reading
    /// the saved preference directly closes that gap.
    @AppStorage(AppearanceSettings.appearanceModeKey) private var appearanceMode = AppearanceSettings.defaultMode.rawValue
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let materialOption = SidebarMaterialOption(rawValue: sidebarMaterial)
        let blendingMode = SidebarBlendModeOption(rawValue: sidebarBlendMode)?.mode ?? .behindWindow
        let state = SidebarStateOption(rawValue: sidebarState)?.state ?? .active
        // Resolve dark/light: explicit user preference wins; only fall
        // through to the SwiftUI environment when the user picked
        // `.system` (or the legacy `.auto`).
        let isDark: Bool = {
            switch AppearanceMode(rawValue: appearanceMode) ?? .system {
            case .dark: return true
            case .light: return false
            case .system, .auto: return colorScheme == .dark
            }
        }()
        // In dark mode, use a deep dark tint instead of the user-configured (typically white) tint
        let effectiveTintColor: NSColor = {
            if isDark {
                return (NSColor(hex: "#0a0e14") ?? .black).withAlphaComponent(0.85)
            }
            return (NSColor(hex: sidebarTintHex) ?? .black).withAlphaComponent(sidebarTintOpacity)
        }()
        let tintColor = effectiveTintColor
        let cornerRadius = CGFloat(max(0, sidebarCornerRadius))
        let useLiquidGlass = materialOption?.usesLiquidGlass ?? false
        let useWindowLevelGlass = useLiquidGlass && blendingMode == .behindWindow

        return ZStack {
            if let material = materialOption?.material {
                // When using liquidGlass + behindWindow, window handles glass + tint
                // Sidebar is fully transparent
                if !useWindowLevelGlass {
                    SidebarVisualEffectBackground(
                        material: material,
                        blendingMode: blendingMode,
                        state: state,
                        opacity: sidebarBlurOpacity,
                        tintColor: tintColor,
                        cornerRadius: cornerRadius,
                        preferLiquidGlass: useLiquidGlass
                    )
                    // Tint overlay for NSVisualEffectView fallback
                    if !useLiquidGlass {
                        Color(nsColor: tintColor)
                    }
                }
            }
            // When material is none or useWindowLevelGlass, render nothing
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

// MARK: - Sidebar Material Options

enum SidebarMaterialOption: String, CaseIterable, Identifiable {
    case none
    case liquidGlass  // macOS 26+ NSGlassEffectView
    case sidebar
    case hudWindow
    case menu
    case popover
    case underWindowBackground
    case windowBackground
    case contentBackground
    case fullScreenUI
    case sheet
    case headerView
    case toolTip

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "None"
        case .liquidGlass: return "Liquid Glass (macOS 26+)"
        case .sidebar: return "Sidebar"
        case .hudWindow: return "HUD Window"
        case .menu: return "Menu"
        case .popover: return "Popover"
        case .underWindowBackground: return "Under Window"
        case .windowBackground: return "Window Background"
        case .contentBackground: return "Content Background"
        case .fullScreenUI: return "Full Screen UI"
        case .sheet: return "Sheet"
        case .headerView: return "Header View"
        case .toolTip: return "Tool Tip"
        }
    }

    /// Returns true if this option should use NSGlassEffectView (macOS 26+)
    var usesLiquidGlass: Bool {
        self == .liquidGlass
    }

    var material: NSVisualEffectView.Material? {
        switch self {
        case .none: return nil
        case .liquidGlass: return .underWindowBackground  // Fallback material
        case .sidebar: return .sidebar
        case .hudWindow: return .hudWindow
        case .menu: return .menu
        case .popover: return .popover
        case .underWindowBackground: return .underWindowBackground
        case .windowBackground: return .windowBackground
        case .contentBackground: return .contentBackground
        case .fullScreenUI: return .fullScreenUI
        case .sheet: return .sheet
        case .headerView: return .headerView
        case .toolTip: return .toolTip
        }
    }
}

enum SidebarBlendModeOption: String, CaseIterable, Identifiable {
    case behindWindow
    case withinWindow

    var id: String { rawValue }

    var title: String {
        switch self {
        case .behindWindow: return "Behind Window"
        case .withinWindow: return "Within Window"
        }
    }

    var mode: NSVisualEffectView.BlendingMode {
        switch self {
        case .behindWindow: return .behindWindow
        case .withinWindow: return .withinWindow
        }
    }
}

enum SidebarStateOption: String, CaseIterable, Identifiable {
    case active
    case inactive
    case followWindow

    var id: String { rawValue }

    var title: String {
        switch self {
        case .active: return "Active"
        case .inactive: return "Inactive"
        case .followWindow: return "Follow Window"
        }
    }

    var state: NSVisualEffectView.State {
        switch self {
        case .active: return .active
        case .inactive: return .inactive
        case .followWindow: return .followsWindowActiveState
        }
    }
}

enum SidebarPresetOption: String, CaseIterable, Identifiable {
    case nativeSidebar
    case glassBehind
    case softBlur
    case popoverGlass
    case hudGlass
    case underWindow

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nativeSidebar: return "Native Sidebar"
        case .glassBehind: return "Raycast Gray"
        case .softBlur: return "Soft Blur"
        case .popoverGlass: return "Popover Glass"
        case .hudGlass: return "HUD Glass"
        case .underWindow: return "Under Window"
        }
    }

    var material: SidebarMaterialOption {
        switch self {
        case .nativeSidebar: return .sidebar
        case .glassBehind: return .sidebar
        case .softBlur: return .sidebar
        case .popoverGlass: return .popover
        case .hudGlass: return .hudWindow
        case .underWindow: return .underWindowBackground
        }
    }

    var blendMode: SidebarBlendModeOption {
        switch self {
        case .nativeSidebar: return .withinWindow
        case .glassBehind: return .behindWindow
        case .softBlur: return .behindWindow
        case .popoverGlass: return .behindWindow
        case .hudGlass: return .withinWindow
        case .underWindow: return .withinWindow
        }
    }

    var state: SidebarStateOption {
        switch self {
        case .nativeSidebar: return .followWindow
        case .glassBehind: return .active
        case .softBlur: return .active
        case .popoverGlass: return .active
        case .hudGlass: return .active
        case .underWindow: return .followWindow
        }
    }

    var tintHex: String {
        switch self {
        case .nativeSidebar: return "#FFFFFF"
        case .glassBehind: return "#000000"
        case .softBlur: return "#000000"
        case .popoverGlass: return "#000000"
        case .hudGlass: return "#000000"
        case .underWindow: return "#000000"
        }
    }

    var tintOpacity: Double {
        switch self {
        case .nativeSidebar: return 0.75
        case .glassBehind: return 0.36
        case .softBlur: return 0.28
        case .popoverGlass: return 0.10
        case .hudGlass: return 0.62
        case .underWindow: return 0.14
        }
    }

    var cornerRadius: Double {
        switch self {
        case .nativeSidebar: return 0.0
        case .glassBehind: return 0.0
        case .softBlur: return 0.0
        case .popoverGlass: return 10.0
        case .hudGlass: return 10.0
        case .underWindow: return 6.0
        }
    }

    var blurOpacity: Double {
        switch self {
        case .nativeSidebar: return 1.0
        case .glassBehind: return 0.6
        case .softBlur: return 0.45
        case .popoverGlass: return 0.9
        case .hudGlass: return 0.98
        case .underWindow: return 0.9
        }
    }
}

extension NSColor {
    func hexString() -> String {
        let color = usingColorSpace(.sRGB) ?? self
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return String(
            format: "#%02X%02X%02X",
            min(255, max(0, Int(red * 255))),
            min(255, max(0, Int(green * 255))),
            min(255, max(0, Int(blue * 255)))
        )
    }
}

// MARK: - Sidebar layout persistence

/// Persisted sidebar layout state: width, section collapse, and per-host
/// group collapse. Imperative UserDefaults helpers are used where a view
/// needs the value at init time (width, per-key host folding); the two
/// section flags are consumed directly via @AppStorage on the same keys.
enum SidebarLayoutSettings {
    static let widthKey = "sidebar.width"
    static let localTabsCollapsedKey = "sidebar.section.localTabs.collapsed"
    static let remoteHostsCollapsedKey = "sidebar.section.remoteHosts.collapsed"
    static let collapsedHostKeysKey = "sidebar.remoteHost.collapsedKeys"
    static let hostWorkspaceOrdersKey = "sidebar.remoteHost.workspaceOrders"

    /// Last user-committed sidebar width (saved on drag end only, so
    /// transient window-resize clamps never overwrite user intent).
    /// nil when the user has never resized the sidebar.
    static func loadWidth() -> CGFloat? {
        let raw = UserDefaults.standard.double(forKey: widthKey)
        return raw > 0 ? CGFloat(raw) : nil
    }

    static func saveWidth(_ width: CGFloat) {
        UserDefaults.standard.set(Double(width), forKey: widthKey)
    }

    /// Collapsed host groups, stored as an array of stable host keys.
    /// Default (expanded) needs no entry, so the list only holds hosts
    /// the user explicitly folded — no per-launch key accumulation.
    private static func collapsedHostKeys() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: collapsedHostKeysKey) ?? [])
    }

    static func isHostCollapsed(_ hostKey: String) -> Bool {
        collapsedHostKeys().contains(hostKey)
    }

    static func setHostCollapsed(_ hostKey: String, _ collapsed: Bool) {
        var keys = collapsedHostKeys()
        if collapsed { keys.insert(hostKey) } else { keys.remove(hostKey) }
        UserDefaults.standard.set(Array(keys).sorted(), forKey: collapsedHostKeysKey)
    }

    /// Workspace ids in display order, by stable host key. Only hosts whose
    /// rows were moved have an entry.
    static func hostWorkspaceOrders() -> [String: [Data]] {
        UserDefaults.standard.dictionary(forKey: hostWorkspaceOrdersKey) as? [String: [Data]] ?? [:]
    }

    static func setHostWorkspaceOrders(_ orders: [String: [Data]]) {
        UserDefaults.standard.set(orders, forKey: hostWorkspaceOrdersKey)
    }
}

/// Collapsible sidebar section header: chevron + caption title. The whole
/// row toggles `isCollapsed`; persistence is the caller's @AppStorage.
struct SidebarSectionHeader: View {
    let title: String
    @Binding var isCollapsed: Bool

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { isCollapsed.toggle() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .foregroundColor(Color.secondary.opacity(0.7))
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Remote Hosts Sidebar

struct PeerPaneExpansionCommand: Equatable {
    let isExpanded: Bool
    let generation: Int
}

private enum PeerSidebarPaletteRole {
    case hostExpanded
    case hostCollapsed
    case hostBusy
    case workspaceConnected
    case workspaceWorking
    case workspaceViewing

    /// A host owns the workspaces drawn under it, and the values used to say
    /// the opposite: the host row sat at brightness 0.27 while the workspace
    /// being viewed skipped this table entirely and painted the accent at full
    /// strength, roughly 0.95. The parent read as the faintest thing in the
    /// sidebar and its child as the only lit surface on screen.
    ///
    /// So the ladder is now deliberate and narrow — host 0.34, connected 0.36,
    /// working 0.46, viewing 0.54. States stay distinguishable without any of
    /// them glowing, and white label text gains contrast as the fills darken.
    /// "Being viewed" is carried by the accent border on the card instead of by
    /// a bright fill: a line reads at a glance and costs no legibility.
    func components(for colorScheme: ColorScheme) -> (saturation: CGFloat, brightness: CGFloat) {
        let isDark = colorScheme == .dark
        switch self {
        case .hostExpanded: return isDark ? (0.44, 0.34) : (0.20, 0.95)
        case .hostCollapsed: return isDark ? (0.52, 0.38) : (0.28, 0.93)
        case .hostBusy: return isDark ? (0.62, 0.46) : (0.44, 0.90)
        case .workspaceConnected: return isDark ? (0.52, 0.36) : (0.32, 0.94)
        case .workspaceWorking: return isDark ? (0.58, 0.46) : (0.52, 0.88)
        case .workspaceViewing: return isDark ? (0.60, 0.54) : (0.64, 0.82)
        }
    }
}

private enum PeerSidebarPalette {
    static func colors(
        from sourceColors: [NSColor],
        role: PeerSidebarPaletteRole,
        colorScheme: ColorScheme
    ) -> [Color] {
        let components = role.components(for: colorScheme)
        return sourceColors.map { sourceColor in
            let rgb = sourceColor.usingColorSpace(.deviceRGB) ?? sourceColor
            var hue: CGFloat = 0
            var saturation: CGFloat = 0
            var brightness: CGFloat = 0
            var alpha: CGFloat = 0
            rgb.getHue(
                &hue,
                saturation: &saturation,
                brightness: &brightness,
                alpha: &alpha
            )
            return Color(nsColor: NSColor(
                hue: hue,
                saturation: components.saturation,
                brightness: components.brightness,
                alpha: 1
            ))
        }
    }
}

/// The sidebar's top-level switch. It sits above every section on purpose:
/// as a control tucked inside the Peer Hosts header it looked like it governed
/// the sidebar but only regrouped one section of it.
struct SidebarAxisPicker: View, Equatable {
    let selection: String
    let onSelectionChange: (String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selection == rhs.selection
    }

    var body: some View {
        HStack(spacing: 0) {
            UnderlineTabPicker(
                items: SidebarAxis.allCases.map {
                    UnderlineTabItem(value: $0.rawValue, title: $0.title, accessibilityLabel: $0.accessibilityDescription)
                },
                selection: selection,
                onSelect: onSelectionChange
            )
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .accessibilityIdentifier("sidebar.axis")
        .accessibilityLabel("Sidebar grouping")
        .help("Lead with machines, or lead with projects")
    }
}

/// The Project axis: every workspace this app can see, local and peer, grouped
/// by the project it works inside.
struct SidebarProjectsSection: View {
    @ObservedObject var store: RemoteHostStore
    @ObservedObject var remoteRestoreState: SidebarRemoteProjectRestoreState
    let usesSeparatedPresentation: Bool
    @StableAppStorage(SidebarLayoutSettings.localTabsCollapsedKey)
    private var isCollapsed = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { isCollapsed.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .foregroundColor(Color.secondary.opacity(0.7))
                        Text("Projects")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Projects")

                // Under the Host axis this same corner adds a peer host. Here
                // it has to add a project, which is what the button's position
                // promises — a project is not a thing to register, though, it
                // is where work happens, so opening a folder is how one starts
                // existing.
                Button {
                    // A project's own questions, and the same agent composer
                    // the team sheet uses for the rest. Pointing this at the
                    // team sheet was closer than the duplicate before it, but
                    // it still asked about pair mode and worktree isolation of
                    // someone who had not chosen a folder yet.
                    //
                    // The sheet itself belongs to the app, not to this header:
                    // the titlebar's + opens the same one, and it is visible
                    // exactly when the sidebar — and so this button — is not.
                    MainWindowPresentationRouter.post(
                        name: .projectCreationRequested
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar.projects.add")
                .accessibilityLabel("New Project")
                .help(
                    KeyboardShortcutSettings.Action.newProject.tooltip(
                        "Start a project and the team that works on it"
                    )
                )
            }
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .padding(.vertical, 4)

            if !isCollapsed {
                SidebarPeerProjectsView(
                    remoteRestoreState: remoteRestoreState,
                    hosts: store.peerProjectHosts,
                    store: store,
                    usesSeparatedPresentation: usesSeparatedPresentation,
                    paneExpansionCommand: PeerPaneExpansionCommand(isExpanded: false, generation: 0)
                )
            }
        }
        .padding(.bottom, 4)
    }
}


struct SidebarRemoteHostsSection: View, Equatable {
    @ObservedObject var store: RemoteHostStore
    @ObservedObject private var hostStats = PeerHostStatsStore.shared
    @ObservedObject var remoteRestoreState: SidebarRemoteProjectRestoreState
    let usesSeparatedPresentation: Bool
    let dragAutoScrollController: SidebarDragAutoScrollController
    @StableAppStorage(SidebarLayoutSettings.remoteHostsCollapsedKey)
    private var isCollapsed = false
    /// Non-nil presents the add/edit sheet.
    @State private var editorContext: PeerHostEditorContext?
    @State private var areAllPaneDetailsExpanded = false
    @State private var paneExpansionCommand = PeerPaneExpansionCommand(
        isExpanded: false,
        generation: 0
    )

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store
            && lhs.usesSeparatedPresentation == rhs.usesSeparatedPresentation
            && lhs.remoteRestoreState === rhs.remoteRestoreState
    }

    private var hasPeerPaneDetails: Bool {
        store.peerListHosts.contains { host in
            host.workspaces.contains { !$0.panes.isEmpty }
        }
    }

    private func toggleAllPaneDetails() {
        areAllPaneDetailsExpanded.toggle()
        paneExpansionCommand = PeerPaneExpansionCommand(
            isExpanded: areAllPaneDetailsExpanded,
            generation: paneExpansionCommand.generation + 1
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
                .padding(.horizontal, 10)
                .padding(.top, usesSeparatedPresentation ? 10 : 4)
                .padding(.bottom, usesSeparatedPresentation ? 5 : 2)

            // "Peer Hosts", not "Remote Hosts" — plain "hosts" read as
            // direct-SSH terminal access; these entries are term-mesh
            // peer daemons (Peer menu / Peer Connections vocabulary).
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { isCollapsed.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                            .foregroundColor(Color.secondary.opacity(0.7))
                        Text("Peer Hosts")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Peer Hosts")

                if !isCollapsed, hasPeerPaneDetails {
                    Button(action: toggleAllPaneDetails) {
                        Image(systemName: areAllPaneDetailsExpanded
                              ? "chevron.up"
                              : "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundColor(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(areAllPaneDetailsExpanded
                                        ? "Collapse all peer pane details"
                                        : "Expand all peer pane details")
                    .help(areAllPaneDetailsExpanded
                          ? "Collapse all peer pane details"
                          : "Expand all peer pane details")
                }

                Button {
                    editorContext = PeerHostEditorContext(
                        profile: PeerHostProfile(sshTarget: ""),
                        isNew: true
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add Peer Host")
                .help("Add Peer Host…")
            }
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .padding(.vertical, 4)

            if !isCollapsed {
                if store.peerListHosts.isEmpty {
                    Text("No saved hosts — click + to add")
                        .font(.system(size: 10))
                        .foregroundColor(Color.secondary.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)
                } else {
                    // Hosts only. Grouping by project is now the sidebar's own
                    // axis, chosen above this section rather than inside it.
                    VStack(spacing: usesSeparatedPresentation ? 8 : 0) {
                        ForEach(store.peerListHosts) { host in
                            RemoteHostGroupView(
                                host: host,
                                store: store,
                                usesSeparatedPresentation: usesSeparatedPresentation,
                                paneExpansionCommand: paneExpansionCommand,
                                expandSignal: store.expandSignal,
                                workspaceOrder: store.workspaceOrders[host.id] ?? [],
                                dragAutoScrollController: dragAutoScrollController,
                                diskWarningText: host.isConnected
                                    ? hostStats.stats(for: host.paneHostSpec.hostKey)?.diskWarningText
                                    : nil,
                                restoreState: remoteRestoreState
                            ) { context in
                                editorContext = context
                            }
                            .equatable()
                        }
                    }
                }
            }
        }
        .padding(.bottom, 4)
        .alert(
            "Couldn’t Open Project",
            isPresented: Binding(
                get: { remoteRestoreState.failureMessage != nil },
                set: { if !$0 { remoteRestoreState.failureMessage = nil } }
            )
        ) {
            Button("OK") { remoteRestoreState.failureMessage = nil }
        } message: {
            Text(remoteRestoreState.failureMessage ?? "")
        }
        .sheet(item: $editorContext) { context in
            PeerHostEditorView(
                context: context,
                onSave: { profile in
                    PeerHostProfileStore.shared.upsert(profile)
                    editorContext = nil
                },
                onRepair: { profile in
                    await RemoteHostStore.shared.repairConnection(using: profile)
                },
                onCancel: { editorContext = nil }
            )
        }
        // Menu-bar / main-menu "Add Remote Host…" routes here — the
        // sheet is sidebar-hosted, so menus just ask for it.
        .onReceive(NotificationCenter.default.publisher(
            for: PeerClientCoordinator.addRemoteHostRequestedNotification
        )) { _ in
            guard editorContext == nil else { return }
            editorContext = PeerHostEditorContext(
                profile: PeerHostProfile(sshTarget: ""),
                isNew: true
            )
        }
    }
}

struct SidebarProjectDelegateTarget: Identifiable {
    let label: String
    let rootPath: String?
    var id: String { rootPath ?? label }
}

private struct SidebarProjectDelegationTarget: Identifiable {
    let teamName: String
    let projectLabel: String
    var id: String { teamName }
}

private struct SidebarProjectDelegationSheet: View {
    let target: SidebarProjectDelegationTarget
    let onClose: () -> Void
    @State private var selection: ProjectDelegationLevel

    init(target: SidebarProjectDelegationTarget, onClose: @escaping () -> Void) {
        self.target = target
        self.onClose = onClose
        let level = TeamOrchestrator.shared.teams[target.teamName]?
            .delegationState.configured ?? .leaderFirst
        _selection = State(initialValue: level)
    }

    private var state: ProjectDelegationState {
        TeamOrchestrator.shared.teams[target.teamName]?.delegationState ?? .default
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Work distribution for \(target.projectLabel)")
                .font(.headline)
            Picker("Execution level", selection: $selection) {
                ForEach(ProjectDelegationLevel.allCases, id: \.self) { level in
                    Text(level.displayName).tag(level)
                }
            }
            .pickerStyle(.radioGroup)
            Text(selection.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let pending = state.pending {
                // Interpolating `Text` rather than the keys themselves keeps
                // this a catalog key ("Current: %@ · Next request: %@") while
                // each level still translates on its own.
                Text("Current: \(Text(state.effective.displayName)) · Next request: \(Text(pending.displayName))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Button("Apply") {
                    _ = TeamOrchestrator.shared.setProjectDelegationLevel(
                        teamName: target.teamName, level: selection
                    )
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 410)
    }
}

/// Hand a project some work. The coordinator picks which machine runs it, so
/// this asks for the work and nothing about where — choosing a host here would
/// re-decide, by hand and with less information, the one thing the coordinator
/// exists to decide.
/// Which project is getting a member, and where that member should run.
struct SidebarRemoteAgentTarget: Identifiable {
    let projectLabel: String
    /// The team the member joins. Nil when the project has no team here, which
    /// is the one case this cannot serve — a member needs teammates.
    let teamName: String?
    var id: String { projectLabel }
}

enum SidebarDetachedProject {
    /// Mirrors the gates in `restoreDetachedProjectPresentation`; keep in sync.
    static func isRestorable(
        hasPreservedPresentation: Bool,
        agents: [TeamOrchestrator.AgentMember]
    ) -> Bool {
        hasPreservedPresentation
            || agents.allSatisfy { $0.hostKey != nil && $0.remoteSurfaceID != nil }
    }
}

private struct SidebarProjectDeletionTarget: Identifiable {
    let label: String
    let teamName: String
    let locations: [TeamOrchestrator.Team.RemoteProjectLocation]
    let removalScope: TeamOrchestrator.ProjectRemovalScope
    var id: String { teamName }
}

/// Put a member of this project's team on another machine.
///
/// The delegate sheet beside this one deliberately asks nothing about where —
/// the coordinator picks a host, and choosing one by hand would re-decide with
/// less information. This is the opposite case, and the reason both exist: the
/// machine IS the request. Tests want the Mac; a build may want the Linux box.
///
/// The directory is asked for rather than inferred. Two machines rarely lay a
/// checkout out the same way, so the local path is not an answer; what the host
/// reports about itself is, and that is what prefills the field.
struct SidebarRemoteAgentSheet: View {
    let target: SidebarRemoteAgentTarget
    let onClose: () -> Void

    @ObservedObject private var store = RemoteHostStore.shared
    @State private var hostKey: String = ""
    @State private var directory: String = ""
    @State private var role: String = "executor"
    @State private var failure: String?
    @State private var isAdding = false

    private var connectedHosts: [HostEntry] {
        RemoteHostStore.selectableLaunchHosts(in: store.sortedHosts)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Add Agent on Another Machine")
                    .font(.system(size: 14, weight: .semibold))
                Text(target.projectLabel)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            if connectedHosts.isEmpty {
                Text("No peer is connected. Connect one from the Host list first.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Machine")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                    Picker("", selection: $hostKey) {
                        ForEach(connectedHosts, id: \.id) { host in
                            Text(host.displayName).tag(host.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: hostKey) { _, _ in prefillDirectory() }
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Working directory on that machine")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                    TextField("/root/project", text: $directory)
                        .textFieldStyle(.roundedBorder)
                    // The same convention creation uses: an agent never
                    // shares the project's checkout with the leader.
                    Text("A folder this project owns gets the agent its own dated worktree beside it; any other path is used as typed.")
                        .font(.system(size: 9))
                        .foregroundColor(Color.secondary.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Role")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                    TextField("executor", text: $role)
                        .textFieldStyle(.roundedBorder)
                }
            }

            if let failure {
                Text(failure)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("The pane opens here, beside its team.")
                    .font(.system(size: 10))
                    .foregroundColor(Color.secondary.opacity(0.8))
                Spacer()
                Button("Cancel", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Button(isAdding ? "Adding…" : "Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isAdding || !isReady)
            }
        }
        .padding(18)
        .frame(width: 420)
        .onAppear {
            if hostKey.isEmpty { hostKey = connectedHosts.first?.id ?? "" }
            prefillDirectory()
        }
        .accessibilityIdentifier("sidebar.project.addRemoteAgent")
    }

    private var isReady: Bool {
        target.teamName != nil
            && !hostKey.isEmpty
            && !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Offer what the machine says about itself, preferring a folder named the
    /// same as this project. A wrong guess here is cheap — the field is right
    /// there — but a blank one makes the person go and look it up.
    private func prefillDirectory() {
        guard let host = connectedHosts.first(where: { $0.id == hostKey }) else { return }
        var roots = host.workspaces
            .flatMap(\.panes)
            .compactMap(\.projectRootPath)
            .filter { !$0.isEmpty }
        roots.append(contentsOf: host.teams.compactMap(\.projectRootPath).filter { !$0.isEmpty })
        let byName = roots.first {
            URL(fileURLWithPath: $0).lastPathComponent == target.projectLabel
        }
        directory = byName ?? roots.first ?? ""
    }

    private func add() {
        guard let teamName = target.teamName else {
            failure = "This project has no team here to join."
            return
        }
        isAdding = true
        failure = nil
        let name = role.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = hostKey
        Task { @MainActor in
            do {
                _ = try await TeamOrchestrator.shared.attachRemoteAgent(
                    teamName: teamName,
                    agentName: name,
                    hostKey: key,
                    workingDirectory: dir,
                    agentType: name
                )
                onClose()
            } catch {
                isAdding = false
                failure = String(describing: error)
            }
        }
    }
}

struct SidebarProjectDelegateSheet: View {
    let target: SidebarProjectDelegateTarget
    let onClose: () -> Void

    @State private var title = ""
    @State private var body_ = ""
    @State private var failure: String?
    @State private var isSending = false
    @FocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Delegate Work")
                    .font(.system(size: 14, weight: .semibold))
                Text(target.label)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("What needs doing")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                TextField("Add a retry to the peer reconnect", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .focused($titleFocused)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Detail (optional)")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
                TextEditor(text: $body_)
                    .font(.system(size: 12))
                    .frame(height: 110)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                    )
            }

            if let failure {
                Text(failure)
                    .font(.system(size: 11))
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("A host is chosen for you.")
                    .font(.system(size: 10))
                    .foregroundColor(Color.secondary.opacity(0.8))
                Spacer()
                Button("Cancel", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Button(isSending ? "Sending…" : "Delegate", action: send)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSending || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 420)
        .onAppear { titleFocused = true }
        .accessibilityIdentifier("sidebar.project.delegate")
    }

    private func send() {
        guard let rootPath = target.rootPath else {
            failure = "This project has no folder on this machine to delegate into."
            return
        }
        isSending = true
        failure = nil
        Task {
            do {
                let coordinator = ReviewBoardCoordinatorService.shared
                try await coordinator.delegate(
                    projectRoot: rootPath,
                    projectName: target.label,
                    title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                    body: body_
                )
                await MainActor.run { onClose() }
            } catch {
                await MainActor.run {
                    isSending = false
                    // Placement fails for a reason worth reading — no host has
                    // the project checked out, every host is full — so the
                    // coordinator's own words go straight through.
                    failure = error.localizedDescription
                }
            }
        }
    }
}

private struct SidebarPeerProjectGroup: Identifiable {
    /// A project is a place work happens, not a place work is hosted, so the
    /// same group holds workspaces from either side of the wire.
    enum WorkspaceItem: Identifiable {
        case local(Workspace)
        case peer(host: HostEntry, workspace: WorkspaceSummary)

        var id: String {
            switch self {
            case .local(let workspace):
                return "local:\(workspace.id.uuidString)"
            case .peer(let host, let workspace):
                return "\(host.id):\(workspace.id.base64EncodedString())"
            }
        }

        var isLocal: Bool {
            if case .local = self { return true }
            return false
        }
    }

    let identity: PeerProjectIdentity
    var items: [WorkspaceItem]

    var id: String { identity.id }

    /// Which sides of the wire this project spans — drives the header badges.
    var spansLocal: Bool { items.contains { $0.isLocal } }
    var spansPeer: Bool { items.contains { !$0.isLocal } }
}

@MainActor
final class SidebarRemoteProjectRestoreState: ObservableObject {
    @Published private(set) var restoringKeys: Set<String> = []
    @Published var failureMessage: String?

    func begin(host: HostEntry, team: RemoteTeamSummary) -> String? {
        let key = TeamOrchestrator.sidebarRemoteManifestKey(hostID: host.id, team: team)
        guard restoringKeys.insert(key).inserted else { return nil }
        return key
    }

    func finish(key: String, failure: String? = nil) {
        restoringKeys.remove(key)
        if let failure { failureMessage = failure }
    }

    func isRestoring(host: HostEntry, team: RemoteTeamSummary) -> Bool {
        restoringKeys.contains(
            TeamOrchestrator.sidebarRemoteManifestKey(hostID: host.id, team: team)
        )
    }
}

/// One durable Project manifest a peer daemon holds, offered for adoption.
///
/// Shared by both axes on purpose. The Host axis lists what a host serves from
/// its `activeSockPath`, and on a Mac peer that socket belongs to the GUI app,
/// which publishes no project manifest — only its session-owner daemon does.
/// A Project created on such a host was therefore absent from the machine it
/// runs on, and absence reads as deletion rather than as a second endpoint
/// holding the answer. Listing the same manifests under the host closes that
/// gap without asking the user to know which socket answered.
private struct SidebarRemoteProjectRow: View {
    @Environment(TabManager.self) private var tabManager
    @ObservedObject private var orchestrator = TeamOrchestrator.shared
    @ObservedObject var restoreState: SidebarRemoteProjectRestoreState
    let host: HostEntry
    let team: RemoteTeamSummary
    /// Axis-specific so a manifest listed under both does not answer to one
    /// identifier twice.
    let accessibilityPrefix: String
    @State private var showDeleteConfirmation = false
    @State private var isDeleting = false
    @State private var deletionFailure: String?

    var body: some View {
        let isRestoring = restoreState.isRestoring(host: host, team: team)
        let state = TeamOrchestrator.sidebarRemoteManifestState(
            localTeam: orchestrator.teams[team.name],
            remote: team, hostKey: host.id
        )
        let isUpdate = state.isUpdate && state.shouldOffer
        let canOpen = !team.leaderSurfaceID.isEmpty
            && TeamOrchestrator.remoteManifestLeaderIsAdoptable(team)
        Button {
            guard canOpen, team.rosterVerified else { return }
            if state.isUpdate, !state.shouldOffer,
               let local = orchestrator.teams[team.name] {
                let manager = AppDelegate.shared?.tabManagerFor(tabId: local.workspaceId) ?? tabManager
                manager.selectedTabId = local.workspaceId
                return
            }
            guard let restoreKey = restoreState.begin(host: host, team: team) else { return }
            Task { @MainActor in
                let restored = await orchestrator.adoptRemoteProjectPresentation(
                    team,
                    host: host,
                    tabManager: tabManager
                )
                restoreState.finish(
                    key: restoreKey,
                    failure: restored ? nil :
                        "The live project surfaces could not be attached from \(host.displayName)."
                )
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(team.name)
                        .font(.system(size: 12, weight: .semibold))
                    Image(systemName: "server.rack")
                        .font(.system(size: 8))
                        .foregroundColor(.orange)
                    Spacer(minLength: 0)
                    if isRestoring {
                        ProgressView().controlSize(.small)
                    }
                }
                Text(team.rosterVerified
                     ? (canOpen ? "\(isUpdate ? "Update from" : "Open on") \(host.displayName)"
                        : "Leader inactive")
                        + " · \(team.agentNames.count) live agents"
                     : "Status unconfirmed · Resync host")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                Text(team.workingDirectory)
                    .font(.system(size: 9))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("\(team.projectID)\n\(team.workingDirectory)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isRestoring || isDeleting)
        .accessibilityIdentifier(
            "\(accessibilityPrefix)."
                + TeamOrchestrator.sidebarRemoteManifestKey(hostID: host.id, team: team)
        )
        .help(
            !canOpen ? "The saved project remains on the host. Use its menu to delete it." : isUpdate
                ? "Replace this viewer with the host's latest project topology"
                : "Attach the leader and agents already running on this host"
        )
        .contextMenu {
            if !team.isGUILive, !team.projectID.isEmpty {
                Button(team.presentationOwnedByRequester ? "Stop and Delete Project…" : "Delete Stale Project…", role: .destructive) {
                    showDeleteConfirmation = true
                }
                .disabled(!team.rosterVerified || !host.isConnected)
                .accessibilityIdentifier("\(accessibilityPrefix).delete.\(team.projectID)")
            }
        }
        .alert("Delete “\(team.name)” from \(host.displayName)?", isPresented: $showDeleteConfirmation) {
            Button("Delete Project", role: .destructive) {
                isDeleting = true
                Task { @MainActor in
                    defer { isDeleting = false }
                    do {
                        try await orchestrator.deleteHostProject(host: host, project: team, tabManager: tabManager)
                    } catch {
                        deletionFailure = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(team.presentationOwnedByRequester
                 ? "The leader and agents will stop, and the saved project record will be removed. Project folders and repositories stay."
                 : "This removes the saved record only if the host confirms that no project process is alive. Project folders and repositories stay.")
        }
        .alert("Couldn’t Delete Project", isPresented: Binding(
            get: { deletionFailure != nil },
            set: { if !$0 { deletionFailure = nil } }
        )) {
            Button("OK", role: .cancel) { deletionFailure = nil }
        } message: {
            Text(deletionFailure ?? "")
        }
    }
}

/// Project-axis rendering of the peer section. Deliberately shows NOTHING but
/// projects: a host that contributes no workspace has no place on this axis,
/// and listing it here just reproduced the Host view one toggle away. Host
/// lifecycle (connect, retry, edit, delete) lives in the Host view alone.
private struct SidebarPeerProjectsView: View {
    private struct RemoteManifestItem: Identifiable {
        let host: HostEntry
        let team: RemoteTeamSummary
        var id: String { "\(host.id)|\(team.id)" }
    }
    @Environment(TabManager.self) private var tabManager
    @ObservedObject private var coordinator = ReviewBoardCoordinatorService.shared
    @ObservedObject private var orchestrator = TeamOrchestrator.shared
    @ObservedObject var remoteRestoreState: SidebarRemoteProjectRestoreState
    let hosts: [HostEntry]
    let store: RemoteHostStore
    let usesSeparatedPresentation: Bool
    let paneExpansionCommand: PeerPaneExpansionCommand
    /// The same key the switch above writes, so the unassigned footer can send
    /// the user to the view that actually lists those workspaces.
    @StableAppStorage(SidebarAxisSettings.selectedAxisKey)
    private var selectedAxisRaw = SidebarAxisSettings.defaultAxis.rawValue
    /// Non-nil presents the delegate sheet.
    @State private var delegateTarget: SidebarProjectDelegateTarget?
    /// Non-nil presents the remote-agent sheet.
    @State private var remoteAgentTarget: SidebarRemoteAgentTarget?
    @State private var pairReviewTarget: PairReviewTarget?
    @State private var delegationTarget: SidebarProjectDelegationTarget?
    @State private var deletionTarget: SidebarProjectDeletionTarget?
    @State private var deletionFailure: String?
    @State private var layoutResetFailure: String?
    @State private var presentationRestoreFailure: String?
    @State private var restoringTeamNames: Set<String> = []

    private var projectOpenFailure: String? {
        presentationRestoreFailure ?? remoteRestoreState.failureMessage
    }

    private func clearProjectOpenFailure() {
        presentationRestoreFailure = nil
        remoteRestoreState.failureMessage = nil
    }

    private var connectedHosts: [HostEntry] {
        hosts.filter { $0.isConnected && !$0.workspaces.isEmpty }
    }

    private var discoverableRemoteProjects: [RemoteManifestItem] {
        hosts
            .flatMap { host in
                TeamOrchestrator.hostAxisOfferedManifests(
                    isConnected: host.isConnected,
                    teams: host.teams,
                    hostKey: host.id,
                    localTeamForName: { orchestrator.teams[$0] }
                ).map { team in
                    RemoteManifestItem(host: host, team: team)
                }
            }
            .sorted {
                $0.team.name.localizedCaseInsensitiveCompare($1.team.name) == .orderedAscending
            }
    }

    /// Every local workspace, paired with the project it belongs to — or an
    /// unknown identity when it belongs to none. A peer mirror is excluded on
    /// purpose: it is a view onto someone else's workspace, already
    /// represented by that peer's own row, and counting it here would list one
    /// remote workspace twice. Matches the rule the Local Workspaces section
    /// applies (`SidebarPresentationSettings`).
    ///
    /// A local workspace naming no project is counted rather than listed: the
    /// Host view already shows it under Workspaces, so a second copy here was
    /// duplication. What it contributes is the footer's count — the one thing
    /// the Host view cannot say from over there.
    private var localMembers: [(Workspace, PeerProjectIdentity)] {
        tabManager.tabs.compactMap { workspace in
            guard !workspace.isPeerMirror else { return nil }
            // A project that named itself is not up for reinterpretation. Only
            // workspaces nobody declared fall through to the path rule.
            let declared = WorkspaceProjectNames.shared.identity(for: workspace.id)
            let runtimeTeamName = orchestrator.teams.values.first {
                $0.workspaceId == workspace.id
            }?.id
            return (
                workspace,
                TeamOrchestrator.sidebarProjectIdentity(
                    declared: declared,
                    runtimeTeamName: runtimeTeamName,
                    inferred: projectIdentity(
                        forWorkingDirectories: localWorkingDirectories(workspace)
                    )
                )
            )
        }
    }

    private func localWorkingDirectories(_ workspace: Workspace) -> [String] {
        let panelPaths = workspace.panelDirectories.values.filter { !$0.isEmpty }
        if !panelPaths.isEmpty { return Array(panelPaths) }
        return workspace.currentDirectory.isEmpty ? [] : [workspace.currentDirectory]
    }

    /// Split the connected roster into named projects and the leftovers.
    /// A workspace whose panes do not name a project (a shell sitting in the
    /// home directory, panes spread across unrelated trees) is NOT given a
    /// group header — calling it a project would be a lie — and it is not
    /// listed either: the Host view is where those live. Only the count
    /// survives, so the axis admits what it is leaving out.
    private var groupedWorkspaces: (
        projects: [SidebarPeerProjectGroup],
        unassigned: [SidebarPeerProjectGroup.WorkspaceItem]
    ) {
        var indexes: [PeerProjectIdentity: Int] = [:]
        var groups: [SidebarPeerProjectGroup] = []
        var unassigned: [SidebarPeerProjectGroup.WorkspaceItem] = []

        func append(_ item: SidebarPeerProjectGroup.WorkspaceItem, to identity: PeerProjectIdentity) {
            if let index = indexes[identity] {
                groups[index].items.append(item)
            } else {
                indexes[identity] = groups.count
                groups.append(SidebarPeerProjectGroup(identity: identity, items: [item]))
            }
        }

        // Local first so a project the user is working on locally leads its
        // own group instead of trailing the peers that joined it.
        for (workspace, identity) in localMembers {
            let item = SidebarPeerProjectGroup.WorkspaceItem.local(workspace)
            guard !identity.isUnknown else {
                unassigned.append(item)
                continue
            }
            append(item, to: identity)
        }
        for host in connectedHosts {
            for workspace in host.workspaces {
                let identity = peerProjectIdentity(for: workspace.panes)
                let item = SidebarPeerProjectGroup.WorkspaceItem.peer(
                    host: host,
                    workspace: workspace
                )
                guard !identity.isUnknown else {
                    unassigned.append(item)
                    continue
                }
                append(item, to: identity)
            }
        }
        let sorted = groups.sorted {
            $0.identity.label.localizedCaseInsensitiveCompare($1.identity.label) == .orderedAscending
        }
        return (sorted, unassigned)
    }

    /// Live projects outlive any individual NSWindow. When their former
    /// workspace has no registered window, keep them visible so a new window
    /// can attach fresh viewers to the same peer-owned surfaces.
    private var detachedTeams: [TeamOrchestrator.Team] {
        return orchestrator.teams.values
            .filter { team in
                AppDelegate.shared?.contextContainingTabId(team.workspaceId) == nil
            }
            .sorted {
                $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending
            }
    }

    private func detachedProjectRow(
        _ team: TeamOrchestrator.Team,
        showsHeader: Bool = true
    ) -> some View {
        let restorable = SidebarDetachedProject.isRestorable(
            hasPreservedPresentation: orchestrator.hasPreservedProjectPresentation(teamName: team.id),
            agents: team.agents
        )
        return VStack(spacing: 4) {
            if showsHeader {
                HStack(spacing: 5) {
                    Text(team.id)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color.primary.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 8))
                        .foregroundColor(Color.orange.opacity(0.8))
                    Spacer(minLength: 0)
                }
                .padding(.leading, 16)
                .padding(.trailing, 12)
                .padding(.top, 7)
                .padding(.bottom, 2)
            }

            Button {
                guard restorable else {
                    deletionTarget = SidebarProjectDeletionTarget(
                        label: team.id,
                        teamName: team.id,
                        locations: team.remoteProjectLocations,
                        removalScope: .stateOnly
                    )
                    return
                }
                guard !restoringTeamNames.contains(team.id) else { return }
                restoringTeamNames.insert(team.id)
                Task { @MainActor in
                    let restored = await orchestrator.restoreDetachedProjectPresentation(
                        teamName: team.id,
                        tabManager: tabManager
                    )
                    restoringTeamNames.remove(team.id)
                    if !restored {
                        presentationRestoreFailure =
                            "The live project could not be attached to this window."
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if restoringTeamNames.contains(team.id) {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.left.and.arrow.up.right")
                            .font(.system(size: 9))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(restorable ? "Open live project" : "Project closed")
                            .font(.system(size: 11))
                        Text(restorable
                             ? "\(team.agents.count) agents · processes still running"
                             : "Can't reopen · delete to clean up")
                            .font(.system(size: 9))
                    }
                    Spacer(minLength: 4)
                }
                .foregroundColor(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(restoringTeamNames.contains(team.id))
            .padding(.horizontal, usesSeparatedPresentation ? 10 : 8)
            .accessibilityIdentifier("sidebar.projects.detached.\(team.id)")
            .help(restorable
                  ? "Attach this project's existing leader and agents to the current window"
                  : "This project can't be reopened. Delete it to clean up.")
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Delete Project…", role: .destructive) {
                deletionTarget = SidebarProjectDeletionTarget(
                    label: team.id,
                    teamName: team.id,
                    locations: team.remoteProjectLocations,
                    removalScope: .stateOnly
                )
            }
        }
    }

    private func remoteManifestRow(_ item: RemoteManifestItem) -> some View {
        SidebarRemoteProjectRow(
            restoreState: remoteRestoreState,
            host: item.host,
            team: item.team,
            accessibilityPrefix: "sidebar.projects.remote"
        )
    }

    @ViewBuilder
    private func workspaceRow(
        _ item: SidebarPeerProjectGroup.WorkspaceItem
    ) -> some View {
        switch item {
        case .local(let workspace):
            SidebarProjectLocalRowView(
                workspace: workspace,
                usesSeparatedPresentation: usesSeparatedPresentation
            )
        case .peer(let host, let workspace):
            RemoteWorkspaceRowView(
                workspace: workspace,
                host: host,
                store: store,
                usesSeparatedPresentation: usesSeparatedPresentation,
                paneExpansionCommand: paneExpansionCommand
            )
        }
    }

    /// `⌂` / `▣` badges telling, at a glance, whether a project lives here,
    /// out there, or both — the question the Host axis used to answer by
    /// nesting workspaces under a host.
    @ViewBuilder
    private func spanBadges(_ group: SidebarPeerProjectGroup) -> some View {
        HStack(spacing: 3) {
            if group.spansLocal {
                Image(systemName: "house")
                    .accessibilityLabel("Has local workspaces")
            }
            if group.spansPeer {
                Image(systemName: "rectangle.inset.filled")
                    .accessibilityLabel("Has peer workspaces")
            }
            // A leader on a peer machine can only be known through the
            // coordinator; the local row's own star covers the local case.
            if !group.spansLocal, coordinatorLeaderIdentities.contains(group.identity) {
                Image(systemName: "star.fill")
                    .foregroundColor(.orange)
                    .accessibilityLabel("Team leader runs on a peer host")
            }
        }
        .font(.system(size: 8))
        .foregroundColor(Color.secondary.opacity(0.6))
    }

    private var coordinatorLeaderIdentities: Set<PeerProjectIdentity> {
        coordinator.leaderProjectIdentities
    }

    /// The absolute path the coordinator will register this project under.
    /// A project the sidebar groups purely from peer panes has no path this
    /// machine can name, so delegation is offered only where one exists.
    /// What can be done to a project, wherever it is right-clicked.
    @ViewBuilder
    private func projectActions(for group: SidebarPeerProjectGroup) -> some View {
        Button("Pair Review…") {
            guard let teamName = teamName(for: group),
                  let team = TeamOrchestrator.shared.teams[teamName]
            else { return }
            pairReviewTarget = PairReviewTarget(
                projectLabel: group.identity.label,
                teamName: teamName,
                workingDirectory: team.workingDirectory,
                leaderCLI: team.leaderMode == "adopted" ? (team.leaderCli ?? "") : team.leaderMode,
                baseRef: team.projectTargetBranch
            )
        }
        .disabled(teamName(for: group) == nil)
        .accessibilityIdentifier("project.pairReview")
        Divider()
        Button("Delegate Work to \(group.identity.label)…") {
            delegateTarget = SidebarProjectDelegateTarget(
                label: group.identity.label,
                rootPath: delegateRootPath(for: group)
            )
        }
        .disabled(delegateRootPath(for: group) == nil)
        // Under the delegate item because it answers the other half of the
        // same question: that one asks what needs doing and lets the
        // coordinator pick a machine, this one is for when the machine is
        // the point.
        Button("Add Agent on Another Machine…") {
            remoteAgentTarget = SidebarRemoteAgentTarget(
                projectLabel: group.identity.label,
                teamName: teamName(for: group)
            )
        }
        .disabled(teamName(for: group) == nil)
        Button("Reset Layout") {
            guard let teamName = teamName(for: group) else { return }
            if !TeamOrchestrator.shared.resetProjectPresentationLayout(teamName: teamName) {
                layoutResetFailure = "This project does not have a complete remote pane presentation to reset."
            }
        }
        .disabled(!canResetLayout(for: group))
        .accessibilityIdentifier("project.resetLayout")
        // "Delegate Work to …" sits in this same menu and hands over one piece
        // of work. This one sets the standing policy, so it must not read as a
        // second way to do that.
        Button("Work Distribution…") {
            guard let teamName = teamName(for: group) else { return }
            delegationTarget = SidebarProjectDelegationTarget(
                teamName: teamName, projectLabel: group.identity.label
            )
        }
        .disabled(teamName(for: group) == nil)
        .accessibilityIdentifier("project.delegationSettings")
        Divider()
        if let teamName = teamName(for: group),
           let team = TeamOrchestrator.shared.teams[teamName],
           !team.ownsRemotePresentation,
           !isDetached(teamName) {
            Button("Detach Project") {
                _ = TeamOrchestrator.shared.destroyTeam(
                    name: teamName,
                    tabManager: tabManager,
                    archive: false
                )
            }
        } else {
            Button("Delete Project…", role: .destructive) {
                guard let teamName = teamName(for: group),
                      let team = TeamOrchestrator.shared.teams[teamName]
                else { return }
                deletionTarget = SidebarProjectDeletionTarget(
                    label: group.identity.label,
                    teamName: teamName,
                    locations: team.remoteProjectLocations,
                    removalScope: isDetached(teamName) ? .stateOnly : .fullDelete
                )
            }
            .disabled(teamName(for: group) == nil)
        }
    }


    /// The team running in this project on this machine, if there is one.
    /// A remote member joins an existing team — there is no such thing as a
    /// team with only a member somewhere else.
    private func teamName(for group: SidebarPeerProjectGroup) -> String? {
        let workspaceIDs = Set(group.items.compactMap { item -> UUID? in
            guard case .local(let workspace) = item else { return nil }
            return workspace.id
        })
        if let live = TeamOrchestrator.shared.teams.values
            .first(where: { workspaceIDs.contains($0.workspaceId) }) {
            return live.id
        }
        // A project closed with the sidebar "x" keeps its team but loses its workspace.
        return detachedTeams.first { $0.id == group.identity.label }?.id
    }

    private func isDetached(_ teamName: String) -> Bool {
        detachedTeams.contains { $0.id == teamName }
    }

    private func canResetLayout(for group: SidebarPeerProjectGroup) -> Bool {
        guard let teamName = teamName(for: group),
              let team = TeamOrchestrator.shared.teams[teamName],
              let manager = AppDelegate.shared?.tabManagerFor(tabId: team.workspaceId),
              let workspace = manager.tabs.first(where: { $0.id == team.workspaceId }),
              workspace.peerSurfaceID(forPanelID: team.leaderPanelId) != nil
        else { return false }
        return team.agents.allSatisfy { agent in
            agent.panelId.flatMap(workspace.peerSurfaceID(forPanelID:)) != nil
        }
    }

    private func delegateRootPath(for group: SidebarPeerProjectGroup) -> String? {
        for item in group.items {
            guard case .local(let workspace) = item else { continue }
            let directories = localWorkingDirectories(workspace)
            if let root = directories.first(where: { !$0.isEmpty }) {
                return root
            }
        }
        return nil
    }

    var body: some View {
        let grouped = groupedWorkspaces
        let detached = detachedTeams
        let remoteProjects = discoverableRemoteProjects
        let groupedLabels = Set(grouped.projects.map { $0.identity.label })
        return VStack(spacing: usesSeparatedPresentation ? 8 : 0) {
            if grouped.projects.isEmpty && detached.isEmpty && remoteProjects.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("No projects yet")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                    // The empty state is the only place this view mentions
                    // hosts at all — without it a peerless Project view would
                    // be a dead end with no route to connecting one. Once
                    // there ARE workspaces the footer below already accounts
                    // for them, so this line only has to say what to do next.
                    Text(grouped.unassigned.isEmpty
                         ? "Click + to start a project, or connect a peer in the Host view."
                         : "Click + to start one.")
                        .font(.system(size: 9))
                        .foregroundColor(Color.secondary.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 4)
            }

            ForEach(remoteProjects) { item in
                remoteManifestRow(item)
            }

            ForEach(grouped.projects) { group in
                VStack(spacing: 4) {
                    HStack(spacing: 5) {
                        Text(group.identity.label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Color.primary.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .accessibilityLabel("Project \(group.identity.label)")
                        spanBadges(group)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 12)
                    .padding(.top, 7)
                    .padding(.bottom, 2)
                    // Delegating from the project's own row means the target
                    // is already chosen — nothing to pick again, nothing to
                    // pick wrongly.
                    .contentShape(Rectangle())
                    .contextMenu { projectActions(for: group) }
                    ForEach(group.items) { item in
                        // The same two actions on the rows themselves. They
                        // were on the group's header alone, which is a thin
                        // grey label that does not read as a row — so the
                        // menu was on the one thing nobody right-clicks,
                        // while the workspace beneath it, which is what
                        // people actually aim at, had nothing to say about
                        // its own project.
                        workspaceRow(item)
                            .contextMenu { projectActions(for: group) }
                    }
                    if let detachedTeam = detached.first(where: {
                        $0.id == group.identity.label
                    }) {
                        detachedProjectRow(detachedTeam, showsHeader: false)
                    }
                }
            }

            ForEach(detached.filter { !groupedLabels.contains($0.id) }) { team in
                detachedProjectRow(team)
            }

            let remembered = ReviewBoardCoordinatorService.rememberedProjects(
                knownHosts: coordinator.knownHosts,
                sidebarHosts: hosts,
                liveIdentities: Set(grouped.projects.map(\.identity))
            )
            ForEach(remembered, id: \.identity) { project in
                rememberedProjectRow(project)
            }

            if !grouped.unassigned.isEmpty {
                unassignedFooter(grouped.unassigned)
            }
        }
        .sheet(item: $delegateTarget) { target in
            SidebarProjectDelegateSheet(target: target) { delegateTarget = nil }
        }
        .sheet(item: $remoteAgentTarget) { target in
            SidebarRemoteAgentSheet(target: target) { remoteAgentTarget = nil }
        }
        .sheet(item: $pairReviewTarget) { target in
            PairReviewSheet(target: target) { pairReviewTarget = nil }
        }
        .sheet(item: $delegationTarget) { target in
            SidebarProjectDelegationSheet(target: target) { delegationTarget = nil }
        }
        .alert(
            "Delete “\(deletionTarget?.label ?? "Project")”?",
            isPresented: Binding(
                get: { deletionTarget != nil },
                set: { if !$0 { deletionTarget = nil } }
            ),
            presenting: deletionTarget
        ) { target in
            Button("Delete Project", role: .destructive) {
                deletionTarget = nil
                Task { @MainActor in
                    do {
                        try await TeamOrchestrator.shared.deleteProject(
                            teamName: target.teamName,
                            tabManager: tabManager,
                            removalScope: target.removalScope
                        )
                    } catch {
                        deletionFailure = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) { deletionTarget = nil }
        } message: { target in
            if target.removalScope == .stateOnly {
                Text("The project, its panes, and its saved state will be removed. Repositories, working folders, checkouts, and worktrees are kept.")
            } else if target.locations.isEmpty {
                Text("The project and its panes will close. Local folders are kept.")
            } else {
                let paths = target.locations
                    .map { "\($0.hostKey): \($0.path)" }
                    .joined(separator: "\n")
                Text("The leader and agents will stop. These remote folders will be permanently deleted:\n\n\(paths)")
            }
        }
        .alert(
            "Couldn’t Delete Project",
            isPresented: Binding(
                get: { deletionFailure != nil },
                set: { if !$0 { deletionFailure = nil } }
            )
        ) {
            Button("OK") { deletionFailure = nil }
        } message: {
            Text(deletionFailure ?? "")
        }
        .alert(
            "Couldn’t Reset Layout",
            isPresented: Binding(
                get: { layoutResetFailure != nil },
                set: { if !$0 { layoutResetFailure = nil } }
            )
        ) {
            Button("OK") { layoutResetFailure = nil }
        } message: {
            Text(layoutResetFailure ?? "")
        }
        .alert(
            "Couldn’t Open Project",
            isPresented: Binding(
                get: { projectOpenFailure != nil },
                set: { if !$0 { clearProjectOpenFailure() } }
            )
        ) {
            Button("OK") { clearProjectOpenFailure() }
        } message: {
            Text(projectOpenFailure ?? "")
        }
    }

    /// A project the coordinator remembers on a host that is currently off.
    /// Dimmed, and not expandable — there is no live workspace to expand —
    /// but clicking reconnects the machine it was last seen on, which is the
    /// only useful action here.
    private func rememberedProjectRow(
        _ project: ReviewBoardCoordinatorService.RememberedProject
    ) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 5) {
                Text(project.identity.label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color.secondary.opacity(0.68))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 8))
                    .foregroundColor(Color.secondary.opacity(0.45))
                Spacer(minLength: 0)
            }
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .padding(.top, 7)
            .padding(.bottom, 2)

            Button {
                if let host = hosts.first(where: { $0.id == project.hostKey }) {
                    store.connectSavedHost(host)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.horizontal.circle")
                        .font(.system(size: 9))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(project.hostDisplayName)
                            .font(.system(size: 11))
                            .lineLimit(1)
                        Text("Last seen · not connected")
                            .font(.system(size: 9))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .foregroundColor(Color.secondary.opacity(0.7))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, usesSeparatedPresentation ? 10 : 8)
            .help("Reconnect \(project.hostDisplayName) to open \(project.identity.label)")
            .accessibilityLabel("\(project.identity.label) on \(project.hostDisplayName), not connected")
        }
    }

    /// What this axis is leaving out, in one line.
    ///
    /// These workspaces used to be listed here in an expandable section, which
    /// was the Host view's roster reprinted under a heading saying the opposite
    /// of what its rows are. The count still has to be said — a workspace
    /// silently missing from the sidebar reads as lost — but saying it once,
    /// next to the way to go and see them, does that job without turning the
    /// project axis back into the host one.
    private func unassignedFooter(
        _ items: [SidebarPeerProjectGroup.WorkspaceItem]
    ) -> some View {
        let count = items.count
        let noun = count == 1 ? "workspace" : "workspaces"
        return Button {
            selectedAxisRaw = SidebarAxis.host.rawValue
        } label: {
            HStack(spacing: 4) {
                Text("\(count) \(noun) without a project")
                    .font(.system(size: 9))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.right")
                    .font(.system(size: 7, weight: .semibold))
                Spacer(minLength: 0)
            }
            .foregroundColor(Color.secondary.opacity(0.6))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.top, 6)
        .padding(.bottom, 1)
        .accessibilityIdentifier("sidebar.projects.unassignedLink")
        .accessibilityLabel("\(count) \(noun) without a project — show the Host view")
        .help("Listed under Workspaces and Peer Hosts in the Host view")
    }
}

/// A local workspace as it appears on the project axis. Deliberately NOT
/// `TabItemView`: that row carries the local list's drag-reorder, multi-select
/// and index bookkeeping, none of which mean anything under a project header
/// (reordering across projects would be reordering across hosts). This row
/// does the two things that do make sense here — show where it is working,
/// and select it.
private struct SidebarProjectLocalRowView: View {
    @Environment(TabManager.self) private var tabManager
    @ObservedObject private var orchestrator = TeamOrchestrator.shared
    let workspace: Workspace
    let usesSeparatedPresentation: Bool
    @State private var isHovering = false

    private var isSelected: Bool { tabManager.selectedTabId == workspace.id }

    /// The team whose leader pane lives in THIS workspace. In adopted mode the
    /// leader sits in its own workspace, apart from the agents, so the leader
    /// workspace takes precedence over the agent one.
    private var ledTeamName: String? {
        orchestrator.teams.values.first {
            ($0.leaderWorkspaceId ?? $0.workspaceId) == workspace.id
        }?.id
    }

    private var directoryName: String? {
        let path = workspace.currentDirectory
        guard !path.isEmpty else { return nil }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }

    private var background: Color {
        if isSelected { return Color.accentColor.opacity(0.22) }
        return isHovering ? Color.secondary.opacity(0.12) : Color.clear
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "house")
                .font(.system(size: 9))
                .foregroundColor(isSelected ? .primary : .secondary)
                .accessibilityLabel("Local workspace")
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(workspace.title)
                        .font(.system(size: 11.5))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    // Where the leader sits is the first thing you need when a
                    // project spans machines. Only local teams can be answered
                    // today — a peer-hosted leader has no reporting path yet.
                    if let ledTeamName {
                        Image(systemName: "star.fill")
                            .font(.system(size: 7))
                            .foregroundColor(.orange)
                            .help("Team leader: \(ledTeamName)")
                            .accessibilityLabel("Team leader for \(ledTeamName)")
                    }
                }
                if let directoryName {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 8))
                        Text(directoryName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(.system(size: 9))
                    .foregroundColor(Color.secondary.opacity(0.75))
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6).fill(background)
        )
        .padding(.horizontal, usesSeparatedPresentation ? 10 : 8)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture {
            tabManager.selectedTabId = workspace.id
            if let ledTeamName {
                Task { @MainActor in
                    _ = await orchestrator.recoverRemoteLeaderIfNeeded(
                        teamName: ledTeamName
                    )
                }
            }
        }
        .help(workspace.currentDirectory)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct PeerShellCleanupSheet: View {
    let hostName: String
    var scopeName: String? = nil
    let items: [TeamOrchestrator.PeerShellCleanupItem]
    let projects: [TeamOrchestrator.PeerProjectCleanupItem]
    let isLoading: Bool
    let error: String?
    @Binding var selection: Set<Data>
    @Binding var projectSelection: Set<String>
    let onRefresh: () -> Void
    let onClose: (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showCloseConfirm = false
    @State private var force = false

    private var closeableCount: Int {
        items.filter { $0.state != .inUse && !$0.isBusy }.count
    }

    /// Running and claimed panes are never bulk-close candidates. A person can
    /// stop the process first and refresh; the cleanup flow itself stays safe.
    private var closeableIDs: Set<Data> {
        force
            ? Set(items.map(\.id))
            : Set(items.filter { $0.state != .inUse && !$0.isBusy }.map(\.id))
    }

    private var protectedSelectedCount: Int {
        TeamOrchestrator.protectedPeerShellCount(items: items, selection: selection)
    }

    private var allCloseableSelected: Bool {
        !closeableIDs.isEmpty && closeableIDs.isSubset(of: selection)
    }

    private func projectState(
        _ project: TeamOrchestrator.PeerProjectCleanupItem
    ) -> (TeamOrchestrator.PeerProjectCleanupItem.State, Int) {
        if case .unresolved = project.state {
            return (project.state, project.remainingLiveSurfaceCount)
        }
        return TeamOrchestrator.projectCleanupState(
            liveSurfaceCount: project.liveSurfaceCount,
            projectSurfaceIDs: project.surfaceIDs,
            selectedPaneIDs: selection
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Clean Up Panes")
                        .font(.headline)
                    Text([hostName, scopeName].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            // Unlike Disconnect, this reaches across the link and ends
            // processes on the host. Say so before the list, not after —
            // the sheet title alone reads like local housekeeping.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text("These shells run on \(hostName). Closing them ends the processes inside — anything unsaved there is lost.")
            }
            .font(.caption)

            Text(force
                 ? "Force is on. In-use and busy panes may be selected; their local viewers close too."
                 : "Orphans and panes whose folder was deleted are selected automatically. Panes in use or running a command are protected.")
                .font(.caption)
                .foregroundColor(.secondary)

            Toggle("Force close panes that are in use or busy", isOn: $force)
                .toggleStyle(.switch)
                .disabled(isLoading)
                .onChange(of: force) { enabled in
                    if !enabled { selection.formIntersection(closeableIDs) }
                }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            // A host accumulates a shell per project run, so the list is
            // routinely dozens long and the automatic selection covers only the
            // two states it can prove are dead. Clearing the rest one checkbox
            // at a time is the whole reason this sheet felt unusable.
            HStack(spacing: 10) {
                Button(allCloseableSelected ? "Deselect All" : "Select All") {
                    if allCloseableSelected {
                        selection.subtract(closeableIDs)
                    } else {
                        selection.formUnion(closeableIDs)
                    }
                }
                .disabled(closeableIDs.isEmpty || isLoading)
                // Force widens what may be selected, so the denominator has
                // to widen with it — otherwise selecting everything reads as
                // "8 of 7 selected".
                Text("\(selection.count) of \(force ? items.count : closeableCount) selected")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }

            List(items) { item in
                HStack(spacing: 10) {
                    Toggle("", isOn: Binding(
                        get: { selection.contains(item.id) },
                        set: { selected in
                            if selected {
                                selection.insert(item.id)
                            } else {
                                selection.remove(item.id)
                            }
                        }
                    ))
                    .labelsHidden()
                    .disabled(!force && (item.state == .inUse || item.isBusy))

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(item.title.isEmpty ? "Shell" : item.title)
                                .lineLimit(1)
                            Text(item.idLabel)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        Text(item.workingDirectory.isEmpty ? "Unknown folder" : item.workingDirectory)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()
                    if item.isBusy {
                        Text("busy")
                            .foregroundColor(.orange)
                    }
                    Text(stateLabel(item.state))
                        .foregroundColor(stateColor(item.state))
                }
                .font(.caption)
            }
            .frame(minHeight: 300)

            if !projects.isEmpty {
                Text("Projects")
                    .font(.subheadline.weight(.semibold))
                ForEach(projects) { project in
                    let state = projectState(project)
                    HStack(spacing: 10) {
                        Toggle("", isOn: Binding(
                            get: { projectSelection.contains(project.id) },
                            set: { selected in
                                if selected { projectSelection.insert(project.id) }
                                else { projectSelection.remove(project.id) }
                            }
                        ))
                        .labelsHidden()
                        .disabled(!projectStateIsResettable(state.0) || isLoading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(project.name)
                            Text(project.workingDirectory)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Text(projectStateLabel(state.0, remaining: state.1))
                            .foregroundColor(
                                projectStateIsResettable(state.0) ? .orange : .secondary
                            )
                    }
                    .font(.caption)
                }
            }

            HStack {
                Text("\(items.count) panes · \(closeableCount) safe to close")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button("Refresh", action: onRefresh)
                    .disabled(isLoading)
                Button("Cancel") { dismiss() }
                Button(cleanupButtonLabel, role: .destructive) {
                    showCloseConfirm = true
                }
                .disabled((selection.isEmpty && projectSelection.isEmpty) || isLoading)
            }
        }
        .padding(18)
        .frame(minWidth: 680, minHeight: 430)
        .onChange(of: selection) { _ in
            let eligible = Set(projects.compactMap { project in
                projectStateIsResettable(projectState(project).0) ? project.id : nil
            })
            projectSelection.formIntersection(eligible)
        }
        // Select All puts every closeable shell one click from termination,
        // so the irreversible step gets its own confirmation. This is the one
        // place in the host menu that earns a prompt.
        .confirmationDialog(
            "Clean up selected state on \"\(hostName)\"?",
            isPresented: $showCloseConfirm
        ) {
            Button(cleanupButtonLabel, role: .destructive) {
                onClose(force)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(protectedSelectedCount > 0
                 ? "Force overrides protection for \(protectedSelectedCount) in-use or busy panes. Their local panes close too. This cannot be undone."
                 : "The processes inside end immediately. This cannot be undone.")
        }
    }

    private var cleanupButtonLabel: String {
        if projectSelection.isEmpty { return "Close \(selection.count) Panes" }
        return "Clean Up \(selection.count) Panes and \(projectSelection.count) Projects"
    }

    private func projectStateLabel(
        _ state: TeamOrchestrator.PeerProjectCleanupItem.State,
        remaining: Int
    ) -> String {
        switch state {
        case .dead: return "dead · reset state"
        case .closesWithSelectedPanes: return "dead after selected panes close"
        case .live: return "\(remaining) live surfaces remain"
        case .unresolved(let reason): return "unavailable · \(reason)"
        }
    }

    private func projectStateIsResettable(
        _ state: TeamOrchestrator.PeerProjectCleanupItem.State
    ) -> Bool {
        switch state {
        case .dead, .closesWithSelectedPanes: return true
        case .live, .unresolved: return false
        }
    }

    private func stateLabel(_ state: TeamOrchestrator.PeerShellCleanupItem.State) -> String {
        switch state {
        case .inUse: return "in use"
        case .managedOrphan: return "orphan"
        case .missingDirectory: return "folder deleted"
        case .unclaimed: return "unclaimed"
        }
    }

    private func stateColor(_ state: TeamOrchestrator.PeerShellCleanupItem.State) -> Color {
        switch state {
        case .inUse: return .green
        case .managedOrphan, .missingDirectory: return .orange
        case .unclaimed: return .secondary
        }
    }
}

struct RemoteHostGroupView: View, Equatable {
    @Environment(\.colorScheme) private var colorScheme
    /// Adopting a project elsewhere changes what this host still has to offer,
    /// and `Equatable` above only compares the inputs the parent passes down.
    @ObservedObject private var orchestrator = TeamOrchestrator.shared
    let host: HostEntry
    let store: RemoteHostStore
    let usesSeparatedPresentation: Bool
    let paneExpansionCommand: PeerPaneExpansionCommand
    let expandSignal: RemoteHostStore.ExpandSignal
    let workspaceOrder: [Data]
    let dragAutoScrollController: SidebarDragAutoScrollController
    let diskWarningText: String?
    @ObservedObject var restoreState: SidebarRemoteProjectRestoreState
    /// Opens the shared add/edit sheet (owned by the section view).
    let onEdit: (PeerHostEditorContext) -> Void
    @State private var isExpanded: Bool
    @State private var workspaceDropTarget: PeerWorkspaceDropTarget?
    @State private var showDeleteConfirm = false
    @State private var showForceDisconnectConfirm = false
    @State private var showDaemonRestartConfirm = false
    @State private var daemonRestartError: String?
    @State private var showNewWorkspaceAlert = false
    @State private var newWorkspaceTitle = ""
    @State private var showShellCleanup = false
    @State private var shellCleanupItems: [TeamOrchestrator.PeerShellCleanupItem] = []
    @State private var shellCleanupSelection = Set<Data>()
    @State private var projectCleanupItems: [TeamOrchestrator.PeerProjectCleanupItem] = []
    @State private var projectCleanupSelection = Set<String>()
    @State private var shellCleanupLoading = false
    @State private var shellCleanupError: String?
    init(host: HostEntry, store: RemoteHostStore,
         usesSeparatedPresentation: Bool,
         paneExpansionCommand: PeerPaneExpansionCommand,
         expandSignal: RemoteHostStore.ExpandSignal,
         workspaceOrder: [Data],
         dragAutoScrollController: SidebarDragAutoScrollController,
         diskWarningText: String?,
         restoreState: SidebarRemoteProjectRestoreState,
         onEdit: @escaping (PeerHostEditorContext) -> Void) {
        self.host = host
        self.store = store
        self.usesSeparatedPresentation = usesSeparatedPresentation
        self.paneExpansionCommand = paneExpansionCommand
        self.expandSignal = expandSignal
        self.workspaceOrder = workspaceOrder
        self.dragAutoScrollController = dragAutoScrollController
        self.diskWarningText = diskWarningText
        self.restoreState = restoreState
        self.onEdit = onEdit
        // Fold state persists per stable host key; default is expanded.
        _isExpanded = State(initialValue: !SidebarLayoutSettings.isHostCollapsed(host.id))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.host == rhs.host
            && lhs.usesSeparatedPresentation == rhs.usesSeparatedPresentation
            && lhs.paneExpansionCommand == rhs.paneExpansionCommand
            && lhs.expandSignal == rhs.expandSignal
            && lhs.workspaceOrder == rhs.workspaceOrder
            && lhs.diskWarningText == rhs.diskWarningText
            && lhs.restoreState === rhs.restoreState
    }

    /// Profile-management items shared by every connection state.
    @ViewBuilder
    private var profileMenuItems: some View {
        if let profileID = host.profileID,
           let profile = PeerHostProfileStore.shared.profile(id: profileID) {
            Divider()
            Button("Edit…") {
                Task { @MainActor in
                    // Let AppKit finish its nested context-menu event loop
                    // before presenting a SwiftUI sheet. Presenting inline
                    // re-enters AttributeGraph while the menu is still
                    // tracking and can spin the main thread indefinitely.
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    onEdit(PeerHostEditorContext(profile: profile, isNew: false))
                }
            }
            Button("Delete…", role: .destructive) {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    showDeleteConfirm = true
                }
            }
        } else if let draft = store.profileDraft(for: host) {
            // Ad-hoc SSH connection → offer promotion to a saved host.
            Divider()
            Button("Save as Host…") {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    onEdit(PeerHostEditorContext(profile: draft, isNew: true))
                }
            }
        }
    }

    private var emptyBodyText: String {
        switch host.connectionState {
        case .connecting: return "Connecting…"
        case .connected: return "Loading…"
        case .saved: return "Not connected"
        case .failed: return "Connection failed"
        }
    }

    private var peerAccentNSColors: [NSColor] {
        PeerHostAccent.colors(for: host.paneHostSpec.hostKey)
    }

    private var peerAccentPrimary: Color {
        Color(nsColor: PeerHostAccent.primaryColor(for: host.paneHostSpec.hostKey))
    }

    private var peerAccentGradient: LinearGradient {
        LinearGradient(
            colors: peerAccentNSColors.map { Color(nsColor: $0) },
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    private var hostBusyCount: Int {
        host.workspaces.reduce(0) { $0 + $1.busyCount }
    }

    private var isCollapsedHostBusy: Bool {
        host.isConnected && !isExpanded && hostBusyCount > 0
    }

    private var peerHeaderPaletteRole: PeerSidebarPaletteRole {
        if isCollapsedHostBusy { return .hostBusy }
        return isExpanded ? .hostExpanded : .hostCollapsed
    }

    private var peerHeaderBackground: AnyShapeStyle {
        guard host.isConnected else { return AnyShapeStyle(Color.clear) }
        return AnyShapeStyle(LinearGradient(
            colors: PeerSidebarPalette.colors(
                from: peerAccentNSColors,
                role: peerHeaderPaletteRole,
                colorScheme: colorScheme
            ),
            startPoint: .leading,
            endPoint: .trailing
        ))
    }

    private var hostAccessibilityValue: String {
        switch host.connectionState {
        case .connected:
            if isCollapsedHostBusy {
                return "Connected, collapsed, work in progress"
            }
            return isExpanded ? "Connected, expanded" : "Connected, collapsed"
        case .connecting: return "Connecting"
        case .saved: return "Not connected"
        case .failed: return "Connection failed"
        }
    }

    private var hostAccessibilityLabel: String {
        isCollapsedHostBusy ? "\(host.displayName), work in progress" : host.displayName
    }

    @ViewBuilder
    private var hostStatusIcon: some View {
        switch host.connectionState {
        case .connecting:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 11, height: 11)
        case .connected:
            Image(systemName: host.symbolName ?? "network")
                .font(.system(size: 9))
                .foregroundColor(peerAccentPrimary)
        case .saved:
            Image(systemName: host.symbolName ?? "network.slash")
                .font(.system(size: 9))
                .foregroundColor(Color.secondary.opacity(0.4))
        case .failed(let reason):
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 9))
                .foregroundColor(.red)
                .help(reason)
        }
    }

    /// Row tap: saved/failed SSH hosts connect (+ auto-expand on
    /// success); a connected host just toggles its fold.
    private func handleRowTap() {
        switch host.connectionState {
        case .failed:
            if host.sshTarget != nil {
                // Same reason as the context menu's Retry: a failed attempt can
                // leave its connect task behind, and connectSavedHost returns
                // early when it sees one, so tapping the row would do nothing.
                store.retryConnectingHost(host)
            } else {
                withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
            }
        case .saved:
            if host.sshTarget != nil {
                store.connectSavedHost(host)
            } else {
                withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
            }
        case .connected:
            withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
        case .connecting:
            break
        }
    }

    /// Free space on the peer, shown only once it is worth acting on.
    ///
    /// Agent checkouts and their build output are what fill a remote host, and
    /// the failure mode is a job that dies mid-run with no obvious cause. A
    /// host that reports no capacity — an older build, or one that cannot
    /// measure it — shows nothing rather than a fake reading.
    ///
    /// The figure itself lives in the tooltip, not on the row. Spelled out it
    /// ran to `166.1GB free`, which is wider than the host name it sits beside
    /// and truncated it to `term-mesh-…`. The row's job is to say *which host*
    /// and *that something is wrong*; how many gigabytes remain is what you
    /// read once you have decided to look, and by then a hover costs nothing.
    @ViewBuilder
    private var diskBadge: some View {
        if host.isConnected,
           let text = diskWarningText {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 8, weight: .semibold))
                .foregroundColor(.orange)
                .help("Low disk space on \(host.displayName) — \(text). Agent checkouts and builds may fail. Reclaim with `tm-agent gc plan` on that host.")
        }
    }

    private var hostHeader: some View {
        HStack(spacing: 2) {
            Button(action: handleRowTap) {
                HStack(spacing: 3) {
                    if host.isConnected {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(peerAccentGradient)
                            .frame(width: 3, height: 12)
                            .accessibilityHidden(true)
                    }
                    hostStatusIcon
                    Text(host.displayName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(host.isConnected ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    if isCollapsedHostBusy {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundColor(peerAccentPrimary)
                            .accessibilityHidden(true)
                    }
                    if host.isConnected, !host.workspaces.isEmpty {
                        let panes = host.workspaces.reduce(0) { $0 + $1.paneCount }
                        let busy = host.workspaces.reduce(0) { $0 + $1.busyCount }
                        Text("(\(host.workspaces.count) · \(panes)p)")
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundColor(Color.secondary.opacity(0.7))
                            // Left flexible, the count wrapped onto three lines
                            // and squeezed the host name down to its first letter.
                            .lineLimit(1)
                            .fixedSize()
                        if busy > 0 {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 5, height: 5)
                                .help("\(busy) pane\(busy == 1 ? "" : "s") running a command across this host")
                        }
                    }
                    diskBadge
                    Spacer(minLength: 4)
                    if showsInlineOfflineStatus {
                        Text("Offline")
                            .font(.system(size: 10))
                            .foregroundColor(Color.secondary.opacity(0.8))
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .contentShape(Rectangle())
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(.plain)
            .accessibilityLabel(hostAccessibilityLabel)
            .accessibilityValue(hostAccessibilityValue)

            Button {
                withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundColor(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "Collapse \(host.displayName)" : "Expand \(host.displayName)")
            .help(isExpanded ? "Collapse \(host.displayName)" : "Expand \(host.displayName)")

            // Ahead of the acting controls beside it: everything they operate
            // on is what this row currently shows, and project state reaches
            // the app only when the app asks for it. Work done on the host
            // itself stays invisible until then, so the way to ask belongs
            // where the stale number is read.
            if host.isConnected {
                Button {
                    store.resyncConnectedHost(host)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(.secondary)
                        .opacity(host.isRefreshing ? 0.4 : 1)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(host.isRefreshing)
                .accessibilityLabel(
                    host.isRefreshing
                        ? "Resyncing \(host.displayName)"
                        : "Resync \(host.displayName) from the host"
                )
                .help(
                    host.isRefreshing
                        ? "Resyncing…"
                        : "Resync from Host — re-read workspaces and projects. "
                            + "Keeps the connection and open panes."
                )

                Button {
                    showShellCleanup = true
                    Task { await loadShellCleanup() }
                } label: {
                    Image(systemName: "eraser")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clean Up Panes…")
            }

            if host.isConnected, host.supportsWorkspaceLifecycle == true {
                Button {
                    newWorkspaceTitle = ""
                    showNewWorkspaceAlert = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New Workspace…")
            }
        }
        .padding(.leading, host.isConnected ? 2 : 10)
        .padding(.trailing, 10)
        // A shade taller than the rows it heads. At 3pt the host name band was
        // thinner than the workspace cards under it, which reads as the child
        // outranking the parent; the fill change alone did not settle that.
        .padding(.vertical, 5)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(peerHeaderBackground)
        }
        .padding(.horizontal, usesSeparatedPresentation ? 6 : 0)
        .contextMenu {
            switch host.connectionState {
            case .saved:
                if host.sshTarget != nil {
                    Button("Connect") { store.connectSavedHost(host) }
                }
            case .failed:
                if host.sshTarget != nil {
                    Button("Retry Connection") { store.retryConnectingHost(host) }
                }
            case .connected:
                // Grouped by what the action touches. Reading the host,
                // browsing it, closing local views, and ending remote
                // processes are four different scopes and their labels must
                // say which one they affect.
                //
                // Reading comes first because everything under it acts on what
                // this list currently shows, and the list can be out of date:
                // project state reaches the app only when the app asks, so
                // anything done on the host itself is invisible until it does.
                Button(host.isRefreshing ? "Resyncing…" : "Resync from Host") {
                    store.resyncConnectedHost(host)
                }
                .disabled(host.isRefreshing)

                Divider()
                Button("Open Surface as Pane…") {
                    store.openSurfaceAsPane(host)
                }
                Button("New Workspace…") {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        newWorkspaceTitle = ""
                        showNewWorkspaceAlert = true
                    }
                }
                .disabled(host.supportsWorkspaceLifecycle != true)

                Divider()
                // Transport scope, least destructive first: replace it, end
                // it, end it and the local views. Resync above keeps the
                // tunnel; Reconnect is for a tunnel that is up but wrong.
                Button("Reconnect Host") {
                    store.reconnectHost(host)
                }
                .help("Replace the SSH tunnel and reconnect. Open panes and mirrors reattach; processes on the host keep running.")
                // Disconnect ends only the transport: pane UI and host-side
                // processes survive, and the pane's banner offers reconnect.
                // Closing local views is a separate, explicitly labelled
                // action because it discards the visible pane layout.
                Button("Disconnect Host") {
                    store.disconnectSavedHost(host)
                }
                Button("Close All Panes and Disconnect…", role: .destructive) {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        showForceDisconnectConfirm = true
                    }
                }

                Divider()
                Button("Clean Up Panes…", role: .destructive) {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        showShellCleanup = true
                        await loadShellCleanup()
                    }
                }
                // The cure for shells Clean Up Panes cannot remove. Kept next
                // to it so the person who just hit that wall does not have to
                // find a terminal.
                Button("Restart Host Daemon…", role: .destructive) {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        showDaemonRestartConfirm = true
                    }
                }
            case .connecting:
                Button("Cancel Connection") { store.cancelConnectingHost(host) }
                Button("Retry Connection") { store.retryConnectingHost(host) }
            }
            profileMenuItems
        }
    }

    /// Manifests this host's session owner holds that no local team has taken
    /// over yet.
    ///
    /// These never reach `host.workspaces` on a Mac peer: workspaces come from
    /// the serving GUI socket, manifests from the separate session-owner
    /// daemon (`RemoteHostStore.fetchTeamRoster`). Reusing the Project axis's
    /// own offer rule keeps one answer to "is this worth showing" rather than
    /// two that can disagree.
    private var offeredProjects: [RemoteTeamSummary] {
        TeamOrchestrator.hostAxisOfferedManifests(
            isConnected: host.isConnected,
            teams: host.teams,
            hostKey: host.id,
            localTeamForName: { orchestrator.teams[$0] },
            includeInactiveAndOpen: true
        )
    }

    /// Listed above the workspaces on purpose: a Project is the thing the user
    /// named and went looking for, while the workspaces under it are where it
    /// happens to be running.
    private var projectsSubsection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Projects")
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(Color.secondary.opacity(0.7))
                .padding(.leading, 20)
                .padding(.bottom, 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(offeredProjects) { team in
                SidebarRemoteProjectRow(
                    restoreState: restoreState,
                    host: host,
                    team: team,
                    accessibilityPrefix: "sidebar.hosts.project"
                )
            }
        }
    }

    @ViewBuilder
    private var hostContent: some View {
        VStack(spacing: 4) {
            if !offeredProjects.isEmpty {
                projectsSubsection
            }
            hostWorkspacesContent
        }
    }

    /// A saved host with nothing on it says so on its own row instead of in a
    /// second "Not connected" line under it, so a list of idle hosts stays one
    /// line per host.
    private var showsInlineOfflineStatus: Bool {
        guard case .saved = host.connectionState else { return false }
        return host.workspaces.isEmpty && offeredProjects.isEmpty
    }

    private func workspaceRow(_ workspace: WorkspaceSummary, siblings: [WorkspaceSummary]) -> some View {
        RemoteWorkspaceRowView(
            workspace: workspace,
            host: host,
            store: store,
            usesSeparatedPresentation: usesSeparatedPresentation,
            paneExpansionCommand: paneExpansionCommand,
            reorder: PeerWorkspaceReorder(
                siblingIDs: siblings.map(\.id),
                dropTarget: $workspaceDropTarget,
                autoScroll: dragAutoScrollController
            )
        )
    }

    @ViewBuilder
    private var hostWorkspacesContent: some View {
        if host.workspaces.isEmpty {
            if offeredProjects.isEmpty && !showsInlineOfflineStatus {
                HStack(spacing: 8) {
                    if host.connectionPhase == nil {
                        Text(emptyBodyText)
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    if case .connecting = host.connectionState {
                        Spacer(minLength: 4)
                        Button("Cancel") { store.cancelConnectingHost(host) }
                            .buttonStyle(.borderless)
                            .controlSize(.mini)
                            .help("Cancel connection attempt")
                        Button("Retry") { store.retryConnectingHost(host) }
                            .buttonStyle(.borderless)
                            .controlSize(.mini)
                            .help("Abandon this attempt and start a new one")
                    }
                    if case .failed = host.connectionState, host.sshTarget != nil {
                        Spacer(minLength: 4)
                        Button("Retry") { store.retryConnectingHost(host) }
                            .buttonStyle(.borderless)
                            .controlSize(.mini)
                            .help("Start over with a new SSH tunnel")
                    }
                }
                .padding(.leading, 20)
                .padding(.trailing, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            let windowGroups = PeerWorkspaceOrder.groups(host.workspaces, saved: workspaceOrder)
            VStack(spacing: 4) {
                if windowGroups.count > 1 {
                    ForEach(windowGroups, id: \.windowID) { group in
                        Text(peerWindowLabel(title: group.windowTitle, id: group.windowID))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Color.secondary.opacity(0.7))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.leading, 20)
                            .padding(.top, 4)
                            .padding(.bottom, 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(group.items) { workspace in
                            workspaceRow(workspace, siblings: group.items)
                        }
                    }
                } else {
                    let workspaces = windowGroups.first?.items ?? []
                    ForEach(workspaces) { workspace in
                        workspaceRow(workspace, siblings: workspaces)
                    }
                }
            }
        }
    }

    /// `m:ss`, or `h:mm:ss` from an hour on: the form `Text(_, style: .timer)` showed.
    static func connectionElapsedText(since start: Date, now: Date) -> String {
        let total = max(0, Int(now.timeIntervalSince(start)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    var body: some View {
        VStack(spacing: 0) {
            hostHeader
            if let phase = host.connectionPhase, let startedAt = host.connectionStartedAt {
                HStack(spacing: 4) {
                    Text(phase.label).lineLimit(1)
                    Spacer(minLength: 4)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(Self.connectionElapsedText(since: startedAt, now: context.date))
                            .monospacedDigit()
                    }
                }
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .padding(.leading, 20)
                .padding(.trailing, 8)
                .padding(.top, 2)
            }
            if isExpanded {
                hostContent
                    .padding(.top, 4)
            }
        }
        .confirmationDialog(
            "Delete \"\(host.displayName)\"?",
            isPresented: $showDeleteConfirm
        ) {
            Button("Delete", role: .destructive) {
                store.deleteProfile(for: host)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The saved host profile is removed. Open panes and mirrors stay connected.")
        }
        .confirmationDialog(
            "Close all panes from \"\(host.displayName)\"?",
            isPresented: $showForceDisconnectConfirm
        ) {
            Button("Close All Panes and Disconnect", role: .destructive) {
                store.forceDisconnectSavedHost(host)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Closes every pane, mirror, and relay window opened from this host. Processes running on the host continue.")
        }
        .confirmationDialog(
            "Restart the term-mesh daemon on \"\(host.displayName)\"?",
            isPresented: $showDaemonRestartConfirm
        ) {
            Button("Restart Daemon", role: .destructive) {
                Task { @MainActor in await restartHostDaemon() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            // Say what survives, because that is the question someone asks
            // before pressing this: the agents keep running, only the
            // bookkeeping is rebuilt.
            Text("Panes disconnect and reattach. Agent and shell processes on the host keep running. "
                 + "Shell records left behind by processes that already exited are cleared — "
                 + "this is the way to remove the ones Clean Up Panes reports it cannot close.")
        }
        .alert("Restart failed", isPresented: Binding(
            get: { daemonRestartError != nil },
            set: { if !$0 { daemonRestartError = nil } }
        )) {
            Button("OK", role: .cancel) { daemonRestartError = nil }
        } message: {
            Text(daemonRestartError ?? "")
        }
        .alert("New Workspace", isPresented: $showNewWorkspaceAlert) {
            TextField("Workspace name", text: $newWorkspaceTitle)
            Button("Create") {
                let title = newWorkspaceTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { return }
                store.createWorkspace(host: host, title: title)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Creates a new workspace on \"\(host.displayName)\".")
        }
        .sheet(isPresented: $showShellCleanup) {
            PeerShellCleanupSheet(
                hostName: host.displayName,
                items: shellCleanupItems,
                projects: projectCleanupItems,
                isLoading: shellCleanupLoading,
                error: shellCleanupError,
                selection: $shellCleanupSelection,
                projectSelection: $projectCleanupSelection,
                onRefresh: {
                    Task { await loadShellCleanup() }
                },
                onClose: { force in
                    Task { await closeSelectedShells(force: force) }
                }
            )
        }
        .padding(.horizontal, usesSeparatedPresentation ? 0 : 6)
        .onChange(of: isExpanded) { newValue in
            SidebarLayoutSettings.setHostCollapsed(host.id, !newValue)
        }
        .onChange(of: expandSignal) { signal in
            if signal.key == host.id { isExpanded = true }
        }
    }

    @MainActor
    private func loadShellCleanup() async {
        shellCleanupLoading = true
        shellCleanupError = nil
        do {
            let currentHost = RemoteHostStore.currentHostSnapshot(
                for: host, in: store.hosts
            )
            let inspection = try await TeamOrchestrator.shared.inspectPeerCleanup(
                host: currentHost,
                selectedPaneIDs: shellCleanupSelection
            )
            shellCleanupItems = inspection.panes
            shellCleanupSelection = Set(inspection.panes.compactMap { item in
                guard !item.isBusy else { return nil }
                switch item.state {
                case .managedOrphan, .missingDirectory: return item.id
                case .inUse, .unclaimed: return nil
                }
            })
            projectCleanupItems = inspection.projects
            projectCleanupSelection = Set(inspection.projects.compactMap { project in
                let state: TeamOrchestrator.PeerProjectCleanupItem.State
                if case .unresolved = project.state {
                    state = project.state
                } else {
                    state = TeamOrchestrator.projectCleanupState(
                        liveSurfaceCount: project.liveSurfaceCount,
                        projectSurfaceIDs: project.surfaceIDs,
                        selectedPaneIDs: shellCleanupSelection
                    ).0
                }
                switch state {
                case .dead, .closesWithSelectedPanes: return project.id
                case .live, .unresolved: return nil
                }
            })
        } catch {
            shellCleanupItems = []
            shellCleanupSelection = []
            projectCleanupItems = []
            projectCleanupSelection = []
            shellCleanupError = String(describing: error)
        }
        shellCleanupLoading = false
    }

    @MainActor
    /// Restart the host's daemon, then let the app reconnect on its own.
    private func restartHostDaemon() async {
        daemonRestartError = nil
        do {
            let currentHost = RemoteHostStore.currentHostSnapshot(
                for: host, in: store.hosts
            )
            try await TeamOrchestrator.shared.restartPeerHostDaemon(host: currentHost)
            // Drop the transport rather than waiting for it to notice the
            // daemon is gone: reconnecting starts a fresh daemon, so doing it
            // here makes recovery immediate instead of a retry cycle.
            store.disconnectSavedHost(currentHost)
        } catch {
            daemonRestartError = String(describing: error)
        }
    }

    private func closeSelectedShells(force: Bool) async {
        shellCleanupLoading = true
        shellCleanupError = nil
        do {
            let currentHost = RemoteHostStore.currentHostSnapshot(
                for: host, in: store.hosts
            )
            let result = try await TeamOrchestrator.shared.cleanPeerState(
                host: currentHost,
                paneIDs: shellCleanupSelection,
                projectIDs: projectCleanupSelection,
                force: force
            )
            if !result.failedProjects.isEmpty {
                throw TeamOrchestrator.PeerCleanupProjectResetError.partial(result)
            }
            // ClosePane is asynchronous on the host and protected selections
            // may be skipped. Re-read the authoritative roster instead of
            // making the sheet claim that every selected row disappeared.
            await loadShellCleanup()
        } catch {
            // Part of the sweep may have landed before the failure, so the list
            // on screen no longer describes the host. Re-read it, then restore
            // the message the refresh clears on its way in.
            let message = String(describing: error)
            await loadShellCleanup()
            shellCleanupError = message
        }
        shellCleanupLoading = false
    }
}

struct RemoteWorkspaceRowView: View {
    private enum MirrorVisualState {
        case closed
        case connected
        case working
        case viewing
        /// Open, but living in a different window of this app. The row still
        /// reads "open" everywhere (one app holds one view of a host
        /// workspace), so without this the only feedback for a click is focus
        /// jumping to a window the person may not even be looking at.
        case elsewhere
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(TabManager.self) private var tabManager
    @ObservedObject private var activeDrag = SidebarActiveDrag.shared
    let workspace: WorkspaceSummary
    /// The host group this row is rendered under. Passed explicitly so the
    /// mirror open uses THIS host's spec (SSH vs direct) — a workspace.id can
    /// be shared across host groups (same daemon reached two ways), so an
    /// id-based reverse lookup could pick the wrong (non-SSH) host.
    let host: HostEntry
    let store: RemoteHostStore
    let usesSeparatedPresentation: Bool
    let paneExpansionCommand: PeerPaneExpansionCommand
    /// nil where the row's place is not the user's to choose (Projects).
    var reorder: PeerWorkspaceReorder?
    @State private var isHovering = false
    @State private var isRenaming = false
    @State private var renameTitle = ""
    @State private var showDeleteConfirm = false
    @State private var showShellCleanup = false
    @State private var shellCleanupItems: [TeamOrchestrator.PeerShellCleanupItem] = []
    @State private var shellCleanupSelection = Set<Data>()
    @State private var projectCleanupItems: [TeamOrchestrator.PeerProjectCleanupItem] = []
    @State private var projectCleanupSelection = Set<String>()
    @State private var shellCleanupLoading = false
    @State private var shellCleanupError: String?
    @State private var panesExpanded = false
    @State private var manuallyCollapsedWhileSelected = false
    @State private var hoveredPaneID: Data?
    @FocusState private var renameFieldFocused: Bool

    private var canManage: Bool { host.supportsWorkspaceLifecycle == true }

    private var mirroredWorkspace: Workspace? {
        // App-wide on purpose: one app holds one view of a host workspace,
        // so the row reads "open" in every window and clicking it goes to
        // wherever that view lives.
        PeerClientCoordinator.shared.mirroredWorkspace(
            forHostKey: host.paneHostSpec.hostKey,
            hostWorkspaceID: workspace.id
        )
    }

    private var isMirrorOpen: Bool { mirroredWorkspace != nil }

    private var isBeingDragged: Bool {
        if let drag = activeDrag.peerWorkspace {
            return drag.hostID == host.id && drag.workspaceID == workspace.id
        }
        guard let id = mirroredWorkspace?.id else { return false }
        return activeDrag.tabId == id
    }

    private var isMirrorSelected: Bool {
        mirroredWorkspace?.id == tabManager.selectedTabId
    }

    private func moveBy(_ step: Int) {
        guard let target = reorder?.neighbor(of: workspace.id, step: step) else { return }
        store.moveWorkspace(workspace.id, to: target.edge, of: target.workspaceID, hostID: host.id)
    }

    /// The window that actually holds this mirror, which is not necessarily
    /// the window drawing this row — `RemoteHostStore` is a singleton, so
    /// every window's sidebar renders the same host list.
    private var mirrorHomeContext: AppDelegate.MainWindowContext? {
        guard let id = mirroredWorkspace?.id else { return nil }
        return AppDelegate.shared?.contextContainingTabId(id)
    }

    private var isMirrorInAnotherWindow: Bool {
        guard let home = mirrorHomeContext?.tabManager else { return false }
        return home !== tabManager
    }

    /// Names the other window by what it is showing rather than by index —
    /// "Window 2" has to be counted, a workspace title is recognized.
    private var mirrorHomeWindowLabel: String? {
        guard isMirrorInAnotherWindow, let home = mirrorHomeContext else { return nil }
        if let title = home.window?.title, !title.isEmpty { return title }
        guard let selected = home.tabManager.selectedTabId,
              let tab = home.tabManager.tabs.first(where: { $0.id == selected }),
              !tab.title.isEmpty
        else { return nil }
        return tab.title
    }

    private var mirrorVisualState: MirrorVisualState {
        if isMirrorSelected { return .viewing }
        if isMirrorInAnotherWindow { return .elsewhere }
        if isMirrorOpen, workspace.busyCount > 0 { return .working }
        if isMirrorOpen { return .connected }
        return .closed
    }

    private var mirrorActionTitle: String {
        switch mirrorVisualState {
        case .closed: return LanguageSettings.localized("Open Mirror")
        case .connected: return LanguageSettings.localized("Connected")
        case .working: return LanguageSettings.localized("Working")
        case .viewing: return LanguageSettings.localized("Viewing")
        case .elsewhere:
            guard let label = mirrorHomeWindowLabel else { return LanguageSettings.localized("Other Window") }
            return String(format: LanguageSettings.localized("Other Window · %@"), label)
        }
    }

    private var mirrorStatusIcon: String {
        switch mirrorVisualState {
        case .closed: return "arrow.triangle.2.circlepath"
        case .connected: return "link"
        case .working: return "bolt.fill"
        case .viewing: return "eye.fill"
        case .elsewhere: return "macwindow.on.rectangle"
        }
    }

    private var peerAccentNSColors: [NSColor] {
        PeerHostAccent.colors(for: host.paneHostSpec.hostKey)
    }

    private var originalPeerGradient: LinearGradient {
        LinearGradient(
            colors: peerAccentNSColors.map { Color(nsColor: $0) },
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    private func peerTintGradient(role: PeerSidebarPaletteRole) -> LinearGradient {
        LinearGradient(
            colors: PeerSidebarPalette.colors(
                from: peerAccentNSColors,
                role: role,
                colorScheme: colorScheme
            ),
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    private var usesInvertedMirrorForeground: Bool {
        switch mirrorVisualState {
        case .working, .viewing: return true
        case .closed, .connected, .elsewhere: return false
        }
    }

    private var mirrorPrimaryColor: Color {
        usesInvertedMirrorForeground ? .white : .primary
    }

    private func mirrorSecondaryColor(_ opacity: Double = 0.75) -> Color {
        switch mirrorVisualState {
        case .working, .viewing: return .white.opacity(opacity)
        case .connected: return .primary.opacity(opacity)
        case .closed: return .secondary.opacity(opacity)
        case .elsewhere: return .secondary.opacity(opacity * 0.8)
        }
    }

    private var separatedCardBackground: AnyShapeStyle {
        switch mirrorVisualState {
        case .closed: return AnyShapeStyle(rowBackgroundFill)
        case .connected: return AnyShapeStyle(peerTintGradient(role: .workspaceConnected))
        case .working: return AnyShapeStyle(peerTintGradient(role: .workspaceWorking))
        // Through the palette like every other state. This used to paint the
        // accent undimmed, which made the card the brightest surface in the
        // sidebar — brighter than the host that owns it.
        case .viewing: return AnyShapeStyle(peerTintGradient(role: .workspaceViewing))
        // Deliberately the plain row fill, not a tint: the host accent means
        // "live here", and this window is not where it lives.
        case .elsewhere: return AnyShapeStyle(rowBackgroundFill)
        }
    }

    /// What now says "you are looking at this one", in place of the bright
    /// fill: the accent as a line rather than a field. It survives the fill
    /// being dimmed because an edge is read by shape, not by luminance.
    private var separatedCardBorder: Color {
        switch mirrorVisualState {
        case .viewing: return Color(nsColor: peerAccentNSColors[min(1, peerAccentNSColors.count - 1)])
        case .closed, .connected, .working, .elsewhere: return .clear
        }
    }

    private var mirrorAccessibilityValue: String {
        guard isMirrorOpen else { return LanguageSettings.localized("Not open") }
        return LanguageSettings.localized(isMirrorSelected ? "Mirroring, selected" : "Mirroring")
    }

    private var mirrorAccessibilityHint: String {
        if isMirrorSelected {
            return LanguageSettings.localized("This mirror workspace is open.")
        }
        if isMirrorOpen {
            return LanguageSettings.localized("Selects the mirror workspace that is already open.")
        }
        return LanguageSettings.localized("Opens the peer workspace as a live mirror in this window.")
    }

    /// Row fill: an accent wash while renaming (so the mode reads at a
    /// glance), a faint hover highlight otherwise.
    private var rowBackgroundFill: Color {
        if isRenaming { return Color.accentColor.opacity(0.12) }
        return isHovering ? Color.primary.opacity(0.07) : Color.clear
    }

    @ViewBuilder
    private var mirrorStatus: some View {
        HStack(spacing: 3) {
            Image(systemName: mirrorStatusIcon)
                .font(.system(size: 8.5, weight: .semibold))
            // Not fixedSize: "다른 창 · <window title>" can be wider than the
            // sidebar, and an unshrinkable row widens the whole sidebar
            // scroll content past the card's trailing edge. Left flexible, the
            // row's HStack gives a short state its full width and splits the
            // rest with the workspace title.
            Text(mirrorActionTitle)
                .font(.system(size: 9.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundColor(mirrorSecondaryColor(0.9))
    }

    /// Enter Finder-style inline rename: swap the label for a focused,
    /// pre-selected text field.
    private func beginRename() {
        renameTitle = workspace.title
        isRenaming = true
    }

    /// Row tap: open the live workspace mirror. Rename is a context-menu
    /// action (the slow-second-click gesture was dropped — it fought the
    /// click-to-open primary action and felt unpredictable).
    private func handleTap() {
        guard !isRenaming else { return }
        store.openWorkspaceAsMirror(workspace, host: host, live: true)
    }

    /// Commit the edit if it changed and is non-empty; always exit edit mode.
    private func commitRename() {
        let title = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title != workspace.title {
            store.renameWorkspace(workspace, host: host, title: title)
        }
        isRenaming = false
    }

    @ViewBuilder
    private var workspaceIdentity: some View {
        Image(systemName: "terminal")
            .font(.system(size: 9))
            .foregroundColor(.secondary)
        if isRenaming {
            // Finder-style inline edit: Enter commits, Esc cancels,
            // focus loss commits (matching macOS rename behavior).
            // Distinct field chrome (filled background + accent ring)
            // so entering rename reads clearly in both light and dark
            // — a bare inline field was too easy to miss.
            TextField("", text: $renameTitle)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundColor(.primary)
                .focused($renameFieldFocused)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(nsColor: .textBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(Color.accentColor, lineWidth: 1.5)
                        )
                )
                .onSubmit { commitRename() }
                .onExitCommand { isRenaming = false }   // Esc = cancel
                .onChange(of: renameFieldFocused) { focused in
                    if !focused && isRenaming { commitRename() }
                }
                .onAppear { renameFieldFocused = true }
        } else {
            Text(workspace.title)
                .font(.system(size: 11.5))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var busyIndicator: some View {
        if workspace.busyCount > 0 {
            Circle()
                .fill(Color.orange)
                .frame(width: 5, height: 5)
                .help("\(workspace.busyCount) pane\(workspace.busyCount == 1 ? "" : "s") running a command")
        }
    }

    private var legacyRow: some View {
        HStack(spacing: 5) {
            workspaceIdentity
            Spacer()
            // Pane/surface counts + a busy dot — the workspace's live
            // inventory at a glance (hidden mid-rename so the field is
            // uncluttered). "2p" when panes == surfaces, else "2p·4s".
            if !isRenaming {
                Text(workspace.paneCount == workspace.surfaceCount
                     ? "\(workspace.paneCount)p"
                     : "\(workspace.paneCount)p·\(workspace.surfaceCount)s")
                    .font(.system(size: 9.5))
                    .monospacedDigit()
                    .foregroundColor(Color.secondary.opacity(0.7))
                busyIndicator
            }
        }
    }

    private func rowChrome<Content: View>(
        leadingPadding: CGFloat = 20,
        _ content: Content
    ) -> some View {
        content
            .padding(.leading, leadingPadding)
            .padding(.trailing, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(rowBackgroundFill)
                    .padding(.horizontal, 4)
            )
            .contentShape(Rectangle())
    }

    private var paneDetails: some View {
        VStack(spacing: 3) {
            ForEach(workspace.panes) { pane in
                VStack(spacing: 1) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(
                                pane.isBusy
                                    ? (usesInvertedMirrorForeground ? Color.white : Color.orange)
                                    : mirrorSecondaryColor(0.45)
                            )
                            .frame(width: 5, height: 5)
                        Text(pane.title)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(mirrorPrimaryColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        if hoveredPaneID == pane.id {
                            Button {
                                store.openPaneInCurrentWorkspace(pane, workspace: workspace, host: host)
                            } label: {
                                Image(systemName: "rectangle.righthalf.inset.filled")
                                    .font(.system(size: 10))
                                    .foregroundColor(mirrorPrimaryColor)
                            }
                            .buttonStyle(.plain)
                            .help(LanguageSettings.localized("Open Pane in Current Workspace"))
                        } else if pane.columns > 0, pane.rows > 0 {
                            Text("\(pane.columns)×\(pane.rows)")
                                .font(.system(size: 9))
                                .monospacedDigit()
                                .foregroundColor(mirrorSecondaryColor(0.65))
                        }
                    }
                    HStack(spacing: 4) {
                        if let directory = pane.workingDirectoryName {
                            Image(systemName: "folder")
                                .font(.system(size: 8))
                            Text(directory)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if pane.workingDirectoryName != nil {
                            Text("·")
                        }
                        Text("\(pane.tabCount) tab\(pane.tabCount == 1 ? "" : "s")")
                    }
                    .font(.system(size: 9))
                    .foregroundColor(mirrorSecondaryColor(0.75))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10)
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(mirrorPrimaryColor.opacity(hoveredPaneID == pane.id ? 0.14 : 0))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(mirrorPrimaryColor.opacity(hoveredPaneID == pane.id ? 0.35 : 0))
                )
                .padding(.horizontal, -6)
                .contentShape(Rectangle())
                .onHover { hovering in
                    if hovering {
                        hoveredPaneID = pane.id
                    } else if hoveredPaneID == pane.id {
                        hoveredPaneID = nil
                    }
                }
                .contextMenu {
                    Button("Open Pane in Current Workspace") {
                        store.openPaneInCurrentWorkspace(pane, workspace: workspace, host: host)
                    }
                }
                // An AppKit session, not onDrag, so the drag ends where it was let go and
                // no other application (Finder) is offered the payload: outside every
                // window the row opens one more viewer of its surface in a new window.
                .background(
                    DragSessionSourceView(
                        onBegin: { paneRowDragPayload(for: pane) },
                        dragImage: {
                            PaneDragPreviewCard(
                                icon: "terminal",
                                title: pane.title,
                                trailing: host.displayName,
                                lines: dragPreviewLines(for: pane),
                                details: [
                                    pane.workingDirectoryPath,
                                    pane.columns > 0 && pane.rows > 0 ? "\(pane.columns)×\(pane.rows)" : nil
                                ].compactMap { $0 },
                                appearance: dragPreviewAppearance
                            ).image()
                        },
                        outsideDragImage: {
                            PaneDragPreviewCard(
                                icon: "terminal",
                                title: pane.title,
                                trailing: host.displayName,
                                lines: dragPreviewLines(for: pane),
                                details: [pane.workingDirectoryPath].compactMap { $0 },
                                appearance: dragPreviewAppearance,
                                badge: TabTearOffPolicy.dragBadge(for: .copyViewer)
                            ).image()
                        },
                        onEnd: { point, operation in
                            guard operation.isEmpty,
                                  let panelId = mirroredWorkspace?.peerMirror?.panelBySurfaceID[pane.id],
                                  let app = AppDelegate.shared,
                                  app.isOutsideAllAppWindows(point) else { return }
                            let result = app.tearOffViewerCopy(panelId: panelId, dropPoint: point)
#if DEBUG
                            dlog("sidebar.peerPane.tearOff outcome=\(result.outcome.rawValue) reason=\(result.reason ?? "-")")
#else
                            _ = result
#endif
                        }
                    )
                )
            }
        }
        .padding(.leading, 33)
        .padding(.trailing, 11)
        .padding(.bottom, 5)
        .contentShape(Rectangle())
        .onTapGesture { handleTap() }
        .transition(.opacity)
    }

    /// A pane row represents one already-open relay viewer. Export its backing
    /// Bonsplit tab so dropping it into a local workspace creates another viewer
    /// of the same host surface. The workspace card itself remains draggable for
    /// the separate move-to-another-window interaction.
    private func paneRowDragPayload(for pane: RemotePaneSummary) -> Data? {
        guard let mirror = mirroredWorkspace,
              let panelId = mirror.peerMirror?.panelBySurfaceID[pane.id],
              let tabId = mirror.surfaceIdFromPanelId(panelId),
              let payload = mirror.bonsplitController.externalTabDragPayload(for: tabId)
        else {
#if DEBUG
            dlog("sidebar.drag.peerPane.skip reason=noBackingTab host=\(host.displayName)")
#endif
            return nil
        }
#if DEBUG
        dlog("sidebar.drag.peerPane tab=\(tabId.uuid.uuidString.prefix(5)) host=\(host.displayName)")
#endif
        return payload
    }

    /// The pane's latest screen lines, read from its live mirror when one is
    /// open here. Empty otherwise: the host only sends a screen to an attached
    /// viewer, and attaching just to draw a drag image would resize its PTY.
    private func dragPreviewLines(for pane: RemotePaneSummary) -> [String] {
        guard let mirror = mirroredWorkspace,
              let panelId = mirror.peerMirror?.panelBySurfaceID[pane.id],
              let panel = mirror.panels[panelId] as? TerminalPanel,
              let surface = panel.surface.surface,
              let text = remotePaneViewportText(surface)
        else { return [] }
        return RemotePaneDragPreviewText.lines(from: text)
    }

    /// The chrome the dragged pane will take on: the mirror's when it is open,
    /// else the selected workspace's, which is where a drop usually lands.
    private var dragPreviewAppearance: BonsplitConfiguration.Appearance {
        (mirroredWorkspace ?? AppDelegate.shared?.tabManager?.selectedWorkspace)?
            .bonsplitController.configuration.appearance ?? BonsplitConfiguration.Appearance()
    }

    @ViewBuilder
    private var separatedRow: some View {
        if isRenaming {
            rowChrome(HStack(spacing: 5) {
                workspaceIdentity
                Spacer()
            })
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if !workspace.panes.isEmpty {
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                panesExpanded.toggle()
                                manuallyCollapsedWhileSelected = isMirrorSelected && !panesExpanded
                            }
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .rotationEffect(.degrees(panesExpanded ? 90 : 0))
                                .foregroundColor(mirrorSecondaryColor(0.8))
                                .frame(width: 20, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(panesExpanded
                                            ? "Hide pane details for \(workspace.title)"
                                            : "Show pane details for \(workspace.title)")
                        .padding(.leading, 8)
                        .help(panesExpanded ? "Hide pane details" : "Show pane details")
                    }
                    Button(action: handleTap) {
                        HStack(spacing: 5) {
                            Image(systemName: "terminal")
                                .font(.system(size: 9))
                                .foregroundColor(mirrorSecondaryColor(0.85))
                            Text(workspace.title)
                                .font(.system(size: 11.5))
                                .foregroundColor(mirrorPrimaryColor)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 0)
                            mirrorStatus
                        }
                        .padding(.leading, workspace.panes.isEmpty ? 10 : 0)
                        .padding(.trailing, 10)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(workspace.title), \(mirrorActionTitle)")
                    .accessibilityValue(mirrorAccessibilityValue)
                    .accessibilityHint(mirrorAccessibilityHint)
                    .help(isMirrorOpen
                          ? "Select the open mirror for \(workspace.title)"
                          : "Open \(workspace.title) as a live workspace mirror")
                }
                if panesExpanded {
                    paneDetails
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(separatedCardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(separatedCardBorder, lineWidth: 1.5)
            )
            .padding(.horizontal, 6)
        }
    }

    var body: some View {
        Group {
            if usesSeparatedPresentation {
                separatedRow
            } else {
                rowChrome(legacyRow)
                    .onTapGesture { handleTap() }
            }
        }
        // Dragging this row moves the open mirror to another window. What
        // travels is the local Workspace backing it, so the drop side needs no
        // peer-specific handling — the same payload the Local Workspaces rows
        // use. A row with nothing open has no view to move, so it can only
        // change its place among the host's rows; opening one belongs to the
        // menu above, where the person can say which window.
        // Let go outside every window, the mirror moves into a new window of its
        // own, and over another window's terminal area into that window, as a
        // local workspace row does: its host-owned layout is untouched.
        .opacity(isBeingDragged ? 0.6 : 1)
        .background(
            DragSessionSourceView(
                pasteboardType: NSPasteboard.PasteboardType(SidebarTabDragPayload.typeIdentifier),
                onBegin: {
                    if let reorder, reorder.siblingIDs.count > 1 {
#if DEBUG
                        dlog("sidebar.drag.peer workspace=\(workspace.title) host=\(host.displayName)")
#endif
                        return SidebarTabDragPayload.payload(
                            for: .init(
                                hostID: host.id, workspaceID: workspace.id,
                                sourceWindow: ObjectIdentifier(tabManager)
                            ),
                            mirrorId: mirroredWorkspace?.id
                        )
                    }
                    guard let mirror = mirroredWorkspace else {
#if DEBUG
                        dlog("sidebar.drag.peer.skip reason=noMirror host=\(host.displayName)")
#endif
                        return nil
                    }
#if DEBUG
                    dlog("sidebar.drag.peer tab=\(mirror.id.uuidString.prefix(5)) host=\(host.displayName)")
#endif
                    return SidebarTabDragPayload.payload(for: mirror.id)
                },
                dragImage: {
                    mirroredWorkspace?.dragPreviewImage() ?? PaneDragPreviewCard(
                        icon: "terminal", title: workspace.title, trailing: host.displayName,
                        lines: [], details: [], appearance: dragPreviewAppearance
                    ).image()
                },
                outsideDragImage: {
                    guard let mirror = mirroredWorkspace else { return nil }
                    let workspaceCount = AppDelegate.shared?.tabManagerFor(tabId: mirror.id)?.tabs.count ?? 1
                    return mirror.dragPreviewImage(
                        badge: TabTearOffPolicy.dragBadge(for: workspaceCount > 1 ? .moveWorkspace : .noop)
                    )
                },
                onEnd: { point, operation in
                    SidebarDragLifecycleNotification.postClearRequest(reason: "session_end")
                    guard operation.isEmpty,
                          let mirror = mirroredWorkspace,
                          let app = AppDelegate.shared else { return }
                    let result = app.finishUnacceptedWorkspaceDrag(workspaceId: mirror.id, dropPoint: point)
#if DEBUG
                    dlog("sidebar.tearOff.peer tab=\(mirror.id.uuidString.prefix(5)) outcome=\(result.outcome.rawValue) reason=\(result.reason ?? "-")")
#else
                    _ = result
#endif
                }
            )
        )
        .modifier(PeerWorkspaceReorderModifier(
            workspaceID: workspace.id, hostID: host.id, tabManager: tabManager, store: store, reorder: reorder
        ))
        .contextMenu {
            // Live mirror (Phase 2B): host-authoritative layout sync —
            // splits/closes follow the host and local actions forward.
            Button("Open as Live Workspace in Main Window") {
                store.openWorkspaceAsMirror(workspace, host: host, live: true)
            }
            // Legacy standalone viewer window.
            Button("Open in Relay Window") {
                store.openWorkspace(workspace, host: host)
            }
            // Phase 1.5 remote pane primitive, scoped to this workspace's
            // surfaces: single-surface workspaces attach directly (no
            // picker), multi-surface workspaces fall through to a picker
            // restricted to this workspace. Surface count isn't cached in
            // WorkspaceSummary, so the branch is resolved at click time —
            // see RemoteHostStore.openWorkspaceSurfaceAsPane.
            Button("Open as Pane in Current Workspace…") {
                store.openWorkspaceSurfaceAsPane(workspace, host: host)
            }
            // Snapshot mode (live: false — detached layout copy) is
            // intentionally NOT offered: with content always streaming
            // live, users read the near-identical workspace as a broken
            // mirror. The code path stays for a future, clearer surface.
            Divider()
            Button("Clean Up Panes…") {
                showShellCleanup = true
                Task { await loadShellCleanup() }
            }
            if reorder != nil {
                Button("Move Up") { moveBy(-1) }
                    .disabled(reorder?.neighbor(of: workspace.id, step: -1) == nil)
                Button("Move Down") { moveBy(1) }
                    .disabled(reorder?.neighbor(of: workspace.id, step: 1) == nil)
            }
            // Rename opens Finder-style inline edit (no modal). Always
            // shown, disabled when the host hasn't negotiated
            // workspace.lifecycle.v1 — keeps the menu shape stable.
            Button("Rename") { beginRename() }
                .disabled(!canManage)
            // Any workspace (including the default) can be deleted, but
            // the host refuses to remove the LAST one — disable delete
            // then so the action never silently no-ops.
            Button("Delete…", role: .destructive) {
                showDeleteConfirm = true
            }
            .disabled(!canManage || host.workspaces.count <= 1)
        }
        .onHover { isHovering = $0 }
        .onAppear {
            if isMirrorSelected, !manuallyCollapsedWhileSelected {
                panesExpanded = true
            }
        }
        .onChange(of: isMirrorSelected) { isSelected in
            if isSelected {
                if !manuallyCollapsedWhileSelected {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        panesExpanded = true
                    }
                }
            } else {
                manuallyCollapsedWhileSelected = false
            }
        }
        .onChange(of: paneExpansionCommand) { command in
            withAnimation(.easeInOut(duration: 0.15)) {
                panesExpanded = command.isExpanded
                manuallyCollapsedWhileSelected = isMirrorSelected && !command.isExpanded
            }
        }
        .confirmationDialog(
            "Delete \"\(workspace.title)\"?",
            isPresented: $showDeleteConfirm
        ) {
            Button("Delete", role: .destructive) {
                store.deleteWorkspace(workspace, host: host)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(workspace.isDefault
                 ? "All panes on the host for this workspace are closed. This is the default workspace — another one is promoted in its place."
                 : "All panes on the host for this workspace are closed.")
        }
        .sheet(isPresented: $showShellCleanup) {
            PeerShellCleanupSheet(
                hostName: host.displayName,
                scopeName: workspace.title,
                items: shellCleanupItems,
                projects: projectCleanupItems,
                isLoading: shellCleanupLoading,
                error: shellCleanupError,
                selection: $shellCleanupSelection,
                projectSelection: $projectCleanupSelection,
                onRefresh: {
                    Task { await loadShellCleanup() }
                },
                onClose: { force in
                    Task { await closeSelectedShells(force: force) }
                }
            )
        }
    }

    @MainActor
    private func loadShellCleanup() async {
        shellCleanupLoading = true
        shellCleanupError = nil
        do {
            let currentHost = RemoteHostStore.currentHostSnapshot(
                for: host, in: store.hosts
            )
            let inspection = try await TeamOrchestrator.shared.inspectPeerCleanup(
                host: currentHost,
                workspaceID: workspace.id,
                selectedPaneIDs: shellCleanupSelection
            )
            shellCleanupItems = inspection.panes
            shellCleanupSelection = Set(inspection.panes.compactMap { item in
                guard !item.isBusy else { return nil }
                switch item.state {
                case .managedOrphan, .missingDirectory: return item.id
                case .inUse, .unclaimed: return nil
                }
            })
            projectCleanupItems = inspection.projects
            projectCleanupSelection = Set(inspection.projects.compactMap { project in
                let state: TeamOrchestrator.PeerProjectCleanupItem.State
                if case .unresolved = project.state {
                    state = project.state
                } else {
                    state = TeamOrchestrator.projectCleanupState(
                        liveSurfaceCount: project.liveSurfaceCount,
                        projectSurfaceIDs: project.surfaceIDs,
                        selectedPaneIDs: shellCleanupSelection
                    ).0
                }
                switch state {
                case .dead, .closesWithSelectedPanes: return project.id
                case .live, .unresolved: return nil
                }
            })
        } catch {
            shellCleanupItems = []
            shellCleanupSelection = []
            projectCleanupItems = []
            projectCleanupSelection = []
            shellCleanupError = String(describing: error)
        }
        shellCleanupLoading = false
    }

    @MainActor
    private func closeSelectedShells(force: Bool) async {
        shellCleanupLoading = true
        shellCleanupError = nil
        do {
            let currentHost = RemoteHostStore.currentHostSnapshot(
                for: host, in: store.hosts
            )
            let result = try await TeamOrchestrator.shared.cleanPeerState(
                host: currentHost,
                paneIDs: shellCleanupSelection,
                projectIDs: projectCleanupSelection,
                force: force
            )
            if !result.failedProjects.isEmpty {
                throw TeamOrchestrator.PeerCleanupProjectResetError.partial(result)
            }
            await loadShellCleanup()
        } catch {
            let message = String(describing: error)
            await loadShellCleanup()
            shellCleanupError = message
        }
        shellCleanupLoading = false
    }
}

/// Trims a terminal's visible text to what a drag image can show.
enum RemotePaneDragPreviewText {
    static let maxLines = 12
    static let maxColumns = 64

    /// The last `maxLines` lines of `text` with trailing blank lines dropped,
    /// each cut to `maxColumns` characters without trailing spaces.
    static func lines(from text: String, maxLines: Int = maxLines, maxColumns: Int = maxColumns) -> [String] {
        var rows = text.components(separatedBy: "\n").map { line -> String in
            var trimmed = Substring(line)
            while let last = trimmed.last, last == " " || last == "\r" { trimmed.removeLast() }
            return String(trimmed.prefix(maxColumns))
        }
        while rows.last?.isEmpty == true { rows.removeLast() }
        return Array(rows.suffix(maxLines))
    }
}

@MainActor
func remotePaneViewportText(_ surface: ghostty_surface_t) -> String? {
    let selection = ghostty_selection_s(
        top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
        bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
        rectangle: true
    )
    var text = ghostty_text_s()
    guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
    defer { ghostty_surface_free_text(surface, &text) }
    guard let pointer = text.text, text.text_len > 0 else { return "" }
    return String(decoding: Data(bytes: pointer, count: Int(text.text_len)), as: UTF8.self)
}

/// A small copy of a pane card in the same card, tab-title and border colors,
/// used as the image that follows the pointer while a pane is dragged. Shows
/// `lines` (the pane's latest screen lines) when there are any, else `details`.
struct PaneDragPreviewCard: View {
    let icon: String
    let title: String
    let trailing: String?
    let lines: [String]
    let details: [String]
    let appearance: BonsplitConfiguration.Appearance
    /// What a drop will do, shown while the pointer is outside every window.
    var badge: TabTearOffBadge? = nil

    private var primary: Color { Color(nsColor: BonsplitCardPalette.primaryText(for: appearance)) }
    private var secondary: Color { Color(nsColor: BonsplitCardPalette.secondaryText(for: appearance)) }

    var body: some View {
        let card = RoundedRectangle(cornerRadius: BonsplitCardMetrics.cornerRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                    .foregroundColor(secondary)
                Text(title)
                    .font(.system(size: 11))
                    .foregroundColor(primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 10))
                        .foregroundColor(secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)

            if let badge {
                HStack(spacing: 4) {
                    Image(systemName: badge.systemImage)
                    Text(badge.text)
                        .lineLimit(1)
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.accentColor))
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            }

            Group {
                if lines.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(details.enumerated()), id: \.offset) { _, detail in
                            Text(detail)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .monospacedDigit()
                        }
                    }
                    .font(.system(size: 10))
                    .foregroundColor(secondary)
                } else {
                    Text(lines.joined(separator: "\n"))
                        .font(.system(size: 7, design: .monospaced))
                        .foregroundColor(primary)
                        .lineLimit(RemotePaneDragPreviewText.maxLines)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .frame(width: 300, alignment: .leading)
        // The drag image is laid out in a size the system proposes, which
        // collapsed the screen text to one line; keep the card's ideal height.
        .fixedSize(horizontal: false, vertical: true)
        .background(card.fill(Color(nsColor: BonsplitCardPalette.cardBackground(for: appearance))))
        .overlay(
            card.strokeBorder(
                Color(nsColor: BonsplitCardPalette.cardBorder(for: appearance, isFocused: true)),
                lineWidth: BonsplitCardMetrics.borderWidth
            )
        )
        .clipShape(card)
    }

    /// The card as an AppKit drag image.
    @MainActor
    func image() -> NSImage? {
        let renderer = ImageRenderer(content: self)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        return renderer.nsImage
    }
}
