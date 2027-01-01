import AppKit
import Bonsplit
import SwiftUI
import ObjectiveC
import UniformTypeIdentifiers
import WebKit

// MARK: - NSHostingView sizing control

/// Protocol to access `sizingOptions` on any `NSHostingView<V>` without knowing `V`.
/// Swift generics are invariant, so `NSHostingView<AnyView>` casts always fail.
/// This protocol-based type erasure lets us disable sizingOptions on the primary
/// window's hosting view (fixes dark/light mode toggle causing window shrink).
@available(macOS 13.0, *)
private protocol HostingViewSizingControl: AnyObject {
    func disableSizingOptions()
}
@available(macOS 13.0, *)
extension NSHostingView: HostingViewSizingControl {
    func disableSizingOptions() { sizingOptions = [] }
}

struct TitlebarGitSnapshot: Equatable {
    let branch: String
    let isDirty: Bool
    let dirtyCount: Int
    let isWorktree: Bool
}

struct TitlebarGitStatusSnapshot: Equatable {
    let branch: String
    let dirtyCount: Int
}

func parseTitlebarGitStatusPorcelainV2(_ output: String) -> TitlebarGitStatusSnapshot? {
    var branch = ""
    var dirtyCount = 0

    for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
        if line.hasPrefix("# branch.head ") {
            let head = line.dropFirst("# branch.head ".count)
            if head != "(detached)" {
                branch = String(head)
            }
        } else if line.hasPrefix("1 ") ||
                    line.hasPrefix("2 ") ||
                    line.hasPrefix("u ") ||
                    line.hasPrefix("? ") {
            dirtyCount += 1
        }
    }

    guard !branch.isEmpty else { return nil }
    return TitlebarGitStatusSnapshot(branch: branch, dirtyCount: dirtyCount)
}

/// Process-wide cache for the titlebar's fallback git probe. Workspace cycling
/// can ask for the same directory several times before the first three-process
/// git query finishes, so callers both reuse recent results and join in-flight
/// work instead of spawning another query.
final class TitlebarGitSnapshotCache: @unchecked Sendable {
    private struct Entry {
        let snapshot: TitlebarGitSnapshot
        let completedAt: TimeInterval
    }
    private struct InFlight {
        let id: UUID
        let claimedAt: TimeInterval
        var completions: [(TitlebarGitSnapshot) -> Void]
    }

    private let lock = NSLock()
    private let ttl: TimeInterval
    private let negativeTTL: TimeInterval
    private let inFlightTimeout: TimeInterval
    private var entries: [String: Entry] = [:]
    private var inFlight: [String: InFlight] = [:]

    init(
        ttl: TimeInterval = 2.0,
        negativeTTL: TimeInterval = 10.0,
        inFlightTimeout: TimeInterval = 5.0
    ) {
        self.ttl = ttl
        self.negativeTTL = negativeTTL
        self.inFlightTimeout = inFlightTimeout
    }

    func resolve(
        directory: String,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        load: () -> TitlebarGitSnapshot,
        completion: @escaping (TitlebarGitSnapshot) -> Void
    ) {
        let key = (directory as NSString).standardizingPath
        lock.lock()
        if let entry = entries[key],
           now - entry.completedAt < (entry.snapshot.branch.isEmpty ? negativeTTL : ttl) {
            lock.unlock()
            completion(entry.snapshot)
            return
        }
        if var claim = inFlight[key], now - claim.claimedAt < inFlightTimeout {
            claim.completions.append(completion)
            inFlight[key] = claim
            lock.unlock()
            return
        }
        let claimID = UUID()
        let inheritedCompletions = inFlight[key]?.completions ?? []
        inFlight[key] = InFlight(
            id: claimID,
            claimedAt: now,
            completions: inheritedCompletions + [completion]
        )
        lock.unlock()

        let snapshot = load()

        lock.lock()
        guard inFlight[key]?.id == claimID else {
            lock.unlock()
            return
        }
        entries[key] = Entry(snapshot: snapshot, completedAt: now)
        let completions = inFlight.removeValue(forKey: key)?.completions ?? []
        lock.unlock()
        completions.forEach { $0(snapshot) }
    }
}

/// Short-lived cache for the titlebar worktree badge. Project switching can
/// revisit the same directory faster than the daemon round trip completes, so
/// reuse recent counts and let concurrent requests join the same load.
final class TitlebarWorktreeCountCache: @unchecked Sendable {
    private struct Entry {
        let count: Int
        let completedAt: TimeInterval
    }

    private let lock = NSLock()
    private let ttl: TimeInterval
    private var entries: [String: Entry] = [:]
    private var waiters: [String: [(Int) -> Void]] = [:]

    init(ttl: TimeInterval = 2.0) {
        self.ttl = ttl
    }

    func resolve(
        directory: String,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        load: () -> Int,
        completion: @escaping (Int) -> Void
    ) {
        let key = (directory as NSString).standardizingPath
        lock.lock()
        if let entry = entries[key], now - entry.completedAt < ttl {
            lock.unlock()
            completion(entry.count)
            return
        }
        if waiters[key] != nil {
            waiters[key, default: []].append(completion)
            lock.unlock()
            return
        }
        waiters[key] = [completion]
        lock.unlock()

        let count = load()

        lock.lock()
        entries[key] = Entry(count: count, completedAt: now)
        let completions = waiters.removeValue(forKey: key) ?? []
        lock.unlock()
        completions.forEach { $0(count) }
    }
}

/// Installs a FileDropOverlayView on the window's theme frame for Finder file drag support.

extension Notification.Name {
    static let reviewBoardToggleRequested = Notification.Name("term-mesh.reviewBoardToggleRequested")
}

enum ReviewBoardWindowCommand {
    struct State: Equatable {
        var enabled: Bool
        var isClosed: Bool
    }

    static func toggled(_ state: State) -> State {
        guard state.enabled else { return State(enabled: true, isClosed: false) }
        return State(enabled: true, isClosed: !state.isClosed)
    }

    static func requestToggle(in window: NSWindow? = NSApp.keyWindow ?? NSApp.mainWindow) {
        NotificationCenter.default.post(name: .reviewBoardToggleRequested, object: window)
    }
}

enum ReviewBoardResizerLayout {
    static let hitTargetWidth: CGFloat = 9
}

struct ContentView: View {
    @ObservedObject var updateViewModel: UpdateViewModel
    @ObservedObject private var rainbowBanner = RainbowBannerStore.shared
    @ObservedObject private var teamOrchestrator = TeamOrchestrator.shared
    /// Bumped whenever `RemoteHostStore` publishes while the peer scope is
    /// showing, purely to force a body re-evaluation.
    ///
    /// `@ObservedObject` on this view is not enough. The palette is not part
    /// of this view's own hierarchy — it is pushed into a separate
    /// `NSHostingView` as a `rootView` from the `WindowAccessor` below — so
    /// the hosted tree only refreshes when something re-runs this body and
    /// hands it a new snapshot. Query edits did that; a connection completing
    /// did not, which left a host that had just finished connecting rendered
    /// with the spinner row it had a second earlier.
    @State private var peerStoreRevision = 0
    let windowId: UUID
    @Environment(TabManager.self) var tabManager
    @EnvironmentObject var notificationStore: TerminalNotificationStore
    @EnvironmentObject var sidebarState: SidebarState
    @EnvironmentObject var sidebarSelectionState: SidebarSelectionState
    @Environment(\.ghosttyTheme) private var theme
    @Environment(\.daemonService) private var daemonService
    @Environment(\.configProvider) private var configProvider
    @Environment(\.browserHistoryService) private var browserHistory
    @Environment(\.reviewBoardCoordinatorService) private var reviewBoardCoordinator
    // Live width stays @State (avoids a defaults write per drag frame);
    // the persisted value is read once here and committed on drag end.
    @State private var sidebarWidth: CGFloat = SidebarLayoutSettings.loadWidth() ?? 200
    @State private var reviewBoardWidth: CGFloat = ReviewBoardSettings.loadWidth()
    @State private var reviewBoardDragPreviousTranslation: CGFloat?
    @State private var isReviewBoardClosed = ReviewBoardSettings.initiallyClosed
    @State private var lastClampedWidth: CGFloat = 0
    @State private var hoveredResizerHandles: Set<SidebarResizerHandle> = []
    @State private var isResizerDragging = false
    @State private var sidebarDragStartWidth: CGFloat?
    @State private var selectedTabIds: Set<UUID> = []
    @State private var mountedWorkspaceIds: [UUID] = []
    @State private var lastSidebarSelectionIndex: Int? = nil
    @State private var titlebarText: String = ""
    @State private var titlebarGitBranch: String = ""
    @State private var titlebarGitDirty: Bool = false
    @State private var titlebarGitDirtyCount: Int = 0
    @State private var titlebarStableName: String = ""
    @State private var titlebarHasWorktree: Bool = false
    @State private var titlebarIsWorktree: Bool = false
    @State private var titlebarDirBasename: String = ""
    @State private var titlebarHostKey: PeerPaneHostKey? = nil
    /// Pre-rendered by `PeerHostStats`, never composed here: this view's
    /// update is a measured hot path (TERM-MESH-1K/1N), so it may read
    /// finished strings but must not build them.
    @State private var titlebarHostStats: [PeerHostStats.Group] = []
    /// Set while the focused pane is remote. The local branch and directory
    /// describe this Mac then, so the titlebar shows the host's instead.
    @State private var titlebarRemote: TitlebarRemoteContext? = nil
    @State private var titlebarPorts: [Int] = []
    @State private var titlebarSessionStart: Date? = nil
    @State private var titlebarTag: String? = nil
    @State private var titlebarDashboardPort: Int? = nil
    @State private var titlebarWorktreeCount: Int = 0
    @State private var titlebarGitFallbackGeneration: UInt64 = 0
    @State private var isFullScreen: Bool = false
    @State private var observedWindow: NSWindow?
    @StateObject private var fullscreenControlsViewModel = TitlebarControlsViewModel()
    @State private var previousSelectedWorkspaceId: UUID?
    @State private var retiringWorkspaceId: UUID?
    @State private var workspaceHandoffGeneration: UInt64 = 0
    @State private var workspaceHandoffFallbackTask: Task<Void, Never>?
    @State private var titlebarThemeGeneration: UInt64 = 0
    @State private var sidebarDraggedTabId: UUID?
    @State private var titlebarTextUpdateCoalescer = NotificationBurstCoalescer(delay: 1.0 / 30.0)
    @State private var sidebarResizerCursorReleaseWorkItem: DispatchWorkItem?
    @State private var sidebarResizerPointerMonitor: Any?
    @State private var isResizerBandActive = false
    @State private var isSidebarResizerCursorActive = false
    @State private var sidebarResizerCursorStabilizer: DispatchSourceTimer?
    @State private var isCommandPalettePresented = false
    @State private var commandPaletteQuery: String = ""
    @State private var commandPaletteMode: CommandPaletteMode = .commands
    @State private var commandPaletteRenameDraft: String = ""
    @State private var commandPaletteSelectedResultIndex: Int = 0
    @State private var commandPaletteHoveredResultIndex: Int?
    @State private var commandPaletteScrollTargetIndex: Int?
    @State private var commandPaletteScrollTargetAnchor: UnitPoint?
    @State private var commandPaletteRestoreFocusTarget: CommandPaletteRestoreFocusTarget?
    @State private var commandPaletteUsageHistoryByCommandId: [String: CommandPaletteUsageEntry] = [:]
    @StableAppStorage(CommandPaletteRenameSelectionSettings.selectAllOnFocusKey)
    private var commandPaletteRenameSelectAllOnFocus = CommandPaletteRenameSelectionSettings.defaultSelectAllOnFocus
    @StableAppStorage(CommandPaletteSwitcherSettings.styleKey)
    private var commandPaletteSwitcherStyleRaw = CommandPaletteSwitcherSettings.defaultStyle.rawValue
    @StableAppStorage(CommandPaletteSwitcherSettings.groupingKey)
    private var commandPaletteSwitcherGroupingRaw = CommandPaletteSwitcherSettings.defaultGrouping.rawValue
    @State private var commandPaletteSwitcherSelectedRowId: String?
    @State private var commandPaletteSwitcherPaneCursor: [UUID: Int] = [:]
    @State private var commandPaletteSwitcherHostScope: String?
    @State private var commandPaletteSwitcherExpanded: [UUID: Bool] = [:]
    @State private var commandPaletteSwitcherCollapsedHosts: Set<String> = []
    @State private var commandPalettePreviewFits = true
    @FocusState private var isCommandPaletteSearchFocused: Bool
    @FocusState private var isCommandPaletteRenameFocused: Bool
    @State private var commandPaletteNavigationIgnoredEmptyCount: Int = 0
    @StateObject private var reviewBoardViewModel = ReviewBoardViewModel()

    private static let fixedSidebarResizeCursor = NSCursor(
        image: NSCursor.resizeLeftRight.image,
        hotSpot: NSCursor.resizeLeftRight.hotSpot
    )
    private static let commandPaletteUsageDefaultsKey = "commandPalette.commandUsage.v1"
    private static let titlebarGitSnapshotCache = TitlebarGitSnapshotCache()
    private static let titlebarWorktreeCountCache = TitlebarWorktreeCountCache()
    private static let commandPaletteCommandsPrefix = ">"
    /// Peer-workspace scope prefix. Same mechanism as `>` for commands: the
    /// scope is derived from the query, so ⌘⇧O is just a shortcut that seeds
    /// this prefix, and typing it by hand inside an already-open palette
    /// switches scope without reopening.
    private static let commandPalettePeersPrefix = "@"
    private static let commandPaletteRemoteShellsPrefix = "@@"
    private static let minimumSidebarWidth: CGFloat = 186
    private static let maximumSidebarWidthRatio: CGFloat = 1.0 / 3.0

    private enum SidebarResizerHandle: Hashable {
        case divider
    }

    private var sidebarResizerHitWidthPerSide: CGFloat {
        SidebarResizeInteraction.hitWidthPerSide
    }

    private func maxSidebarWidth(availableWidth: CGFloat? = nil) -> CGFloat {
        let resolvedAvailableWidth = availableWidth
            ?? observedWindow?.contentView?.bounds.width
            ?? observedWindow?.contentLayoutRect.width
            ?? NSApp.keyWindow?.contentView?.bounds.width
            ?? NSApp.keyWindow?.contentLayoutRect.width
        if let resolvedAvailableWidth, resolvedAvailableWidth > 0 {
            return max(Self.minimumSidebarWidth, resolvedAvailableWidth * Self.maximumSidebarWidthRatio)
        }

        let fallbackScreenWidth = NSApp.keyWindow?.screen?.frame.width
            ?? NSScreen.main?.frame.width
            ?? 1920
        return max(Self.minimumSidebarWidth, fallbackScreenWidth * Self.maximumSidebarWidthRatio)
    }

    private func clampSidebarWidthIfNeeded(availableWidth: CGFloat? = nil) {
        let nextWidth = max(
            Self.minimumSidebarWidth,
            min(maxSidebarWidth(availableWidth: availableWidth), sidebarWidth)
        )
        guard abs(nextWidth - sidebarWidth) > 0.5 else { return }
        guard abs(nextWidth - lastClampedWidth) > 0.5 else { return }
        lastClampedWidth = nextWidth
        withTransaction(Transaction(animation: nil)) {
            sidebarWidth = nextWidth
        }
    }

    private func activateSidebarResizerCursor() {
        sidebarResizerCursorReleaseWorkItem?.cancel()
        sidebarResizerCursorReleaseWorkItem = nil
        isSidebarResizerCursorActive = true
        Self.fixedSidebarResizeCursor.set()
    }

    private func releaseSidebarResizerCursorIfNeeded(force: Bool = false) {
        let isLeftMouseButtonDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        let shouldKeepCursor = !force
            && (isResizerDragging || isResizerBandActive || !hoveredResizerHandles.isEmpty || isLeftMouseButtonDown)
        guard !shouldKeepCursor else { return }
        guard isSidebarResizerCursorActive else { return }
        isSidebarResizerCursorActive = false
        NSCursor.arrow.set()
    }

    private func scheduleSidebarResizerCursorRelease(force: Bool = false, delay: TimeInterval = 0) {
        sidebarResizerCursorReleaseWorkItem?.cancel()
        let workItem = DispatchWorkItem {
            sidebarResizerCursorReleaseWorkItem = nil
            releaseSidebarResizerCursorIfNeeded(force: force)
        }
        sidebarResizerCursorReleaseWorkItem = workItem
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        } else {
            DispatchQueue.main.async(execute: workItem)
        }
    }

    private func dividerBandContains(pointInContent point: NSPoint, contentBounds: NSRect) -> Bool {
        guard point.y >= contentBounds.minY, point.y <= contentBounds.maxY else { return false }
        let minX = sidebarWidth - sidebarResizerHitWidthPerSide
        let maxX = sidebarWidth + sidebarResizerHitWidthPerSide
        return point.x >= minX && point.x <= maxX
    }

    private func updateSidebarResizerBandState(using event: NSEvent? = nil) {
        guard sidebarState.isVisible,
              let window = observedWindow,
              let contentView = window.contentView else {
            isResizerBandActive = false
            scheduleSidebarResizerCursorRelease(force: true)
            return
        }

        // Use live global pointer location instead of per-event coordinates.
        // Overlapping tracking areas (notably WKWebView) can deliver stale/jittery
        // event locations during cursor updates, which causes visible cursor flicker.
        let pointInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let pointInContent = contentView.convert(pointInWindow, from: nil)
        let isInDividerBand = dividerBandContains(pointInContent: pointInContent, contentBounds: contentView.bounds)
        isResizerBandActive = isInDividerBand

        if isInDividerBand || isResizerDragging {
            activateSidebarResizerCursor()
            startSidebarResizerCursorStabilizer()
            // AppKit cursorUpdate handlers from overlapped portal/web views can run
            // after our local monitor callback and temporarily reset the cursor.
            // Re-assert on the next runloop turn to keep the resize cursor stable.
            DispatchQueue.main.async {
                Self.fixedSidebarResizeCursor.set()
            }
        } else {
            stopSidebarResizerCursorStabilizer()
            scheduleSidebarResizerCursorRelease()
        }
    }

    private func startSidebarResizerCursorStabilizer() {
        guard sidebarResizerCursorStabilizer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        timer.setEventHandler {
            updateSidebarResizerBandState()
            if isResizerBandActive || isResizerDragging {
                Self.fixedSidebarResizeCursor.set()
            } else {
                stopSidebarResizerCursorStabilizer()
            }
        }
        sidebarResizerCursorStabilizer = timer
        timer.resume()
    }

    private func stopSidebarResizerCursorStabilizer() {
        sidebarResizerCursorStabilizer?.cancel()
        sidebarResizerCursorStabilizer = nil
    }

    private func installSidebarResizerPointerMonitorIfNeeded() {
        guard sidebarResizerPointerMonitor == nil else { return }
        observedWindow?.acceptsMouseMovedEvents = true
        sidebarResizerPointerMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [
                .mouseMoved,
                .mouseEntered,
                .mouseExited,
                .cursorUpdate,
                .appKitDefined,
                .systemDefined,
                .leftMouseDown,
                .leftMouseUp,
                .leftMouseDragged,
            ]
        ) { event in
            updateSidebarResizerBandState(using: event)
            let shouldOverrideCursorEvent: Bool = {
                switch event.type {
                case .cursorUpdate, .mouseMoved, .mouseEntered, .mouseExited, .appKitDefined, .systemDefined:
                    return true
                default:
                    return false
                }
            }()
            if shouldOverrideCursorEvent, (isResizerBandActive || isResizerDragging) {
                // Consume hover motion in divider band so overlapped views cannot
                // continuously reassert their own cursor while we are resizing.
                activateSidebarResizerCursor()
                Self.fixedSidebarResizeCursor.set()
                return nil
            }
            return event
        }
        updateSidebarResizerBandState()
    }

    private func removeSidebarResizerPointerMonitor() {
        if let monitor = sidebarResizerPointerMonitor {
            NSEvent.removeMonitor(monitor)
            sidebarResizerPointerMonitor = nil
        }
        isResizerBandActive = false
        isSidebarResizerCursorActive = false
        stopSidebarResizerCursorStabilizer()
        scheduleSidebarResizerCursorRelease(force: true)
    }

    private func sidebarResizerHandleOverlay(
        _ handle: SidebarResizerHandle,
        width: CGFloat,
        availableWidth: CGFloat,
        accessibilityIdentifier: String? = nil
    ) -> some View {
        Color.clear
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    hoveredResizerHandles.insert(handle)
                    activateSidebarResizerCursor()
                } else {
                    hoveredResizerHandles.remove(handle)
                    let isLeftMouseButtonDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
                    if isLeftMouseButtonDown {
                        // Keep resize cursor pinned through mouse-down so AppKit
                        // cursorUpdate events from overlapping views do not flash arrow.
                        activateSidebarResizerCursor()
                    } else {
                        // Give mouse-down + drag-start callbacks time to establish state
                        // before any cursor pop is attempted.
                        scheduleSidebarResizerCursorRelease(delay: 0.05)
                    }
                }
                updateSidebarResizerBandState()
            }
            .onDisappear {
                hoveredResizerHandles.remove(handle)
                isResizerDragging = false
                sidebarDragStartWidth = nil
                isResizerBandActive = false
                scheduleSidebarResizerCursorRelease(force: true)
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        if !isResizerDragging {
                            isResizerDragging = true
                            sidebarDragStartWidth = sidebarWidth
                            #if DEBUG
                            dlog("sidebar.resizeDragStart")
                            #endif
                        }

                        activateSidebarResizerCursor()
                        let startWidth = sidebarDragStartWidth ?? sidebarWidth
                        let nextWidth = max(
                            Self.minimumSidebarWidth,
                            min(maxSidebarWidth(availableWidth: availableWidth), startWidth + value.translation.width)
                        )
                        withTransaction(Transaction(animation: nil)) {
                            sidebarWidth = nextWidth
                        }
                    }
                    .onEnded { _ in
                        if isResizerDragging {
                            isResizerDragging = false
                            sidebarDragStartWidth = nil
                            // Commit user intent only — transient window-resize
                            // clamps never overwrite the saved width.
                            SidebarLayoutSettings.saveWidth(sidebarWidth)
                        }
                        activateSidebarResizerCursor()
                        scheduleSidebarResizerCursorRelease()
                    }
            )
            .modifier(SidebarResizerAccessibilityModifier(accessibilityIdentifier: accessibilityIdentifier))
    }

    private var sidebarResizerOverlay: some View {
        GeometryReader { proxy in
            let totalWidth = max(0, proxy.size.width)
            let dividerX = min(max(sidebarWidth, 0), totalWidth)
            let leadingWidth = max(0, dividerX - sidebarResizerHitWidthPerSide)

            HStack(spacing: 0) {
                Color.clear
                    .frame(width: leadingWidth)
                    .allowsHitTesting(false)

                sidebarResizerHandleOverlay(
                    .divider,
                    width: sidebarResizerHitWidthPerSide * 2,
                    availableWidth: totalWidth,
                    accessibilityIdentifier: "SidebarResizer"
                )

                Color.clear
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
            }
            .frame(width: totalWidth, height: proxy.size.height, alignment: .leading)
            .preference(key: SidebarOverlayWidthPreferenceKey.self, value: totalWidth)
        }
    }

    private var sidebarView: some View {
        let cardShape = RoundedRectangle(cornerRadius: BonsplitCardMetrics.cornerRadius, style: .continuous)
        // The trailing gap comes from the terminal area's own outer margin.
        let inset = PaneGapSettings.clamped(paneCardGap)
        // The card starts below the titlebar strip, level with the pane cards,
        // so the traffic lights and titlebar controls sit on the window
        // background instead of inside the card.
        return VerticalTabsSidebar(
            updateViewModel: updateViewModel,
            selection: $sidebarSelectionState.selection,
            selectedTabIds: $selectedTabIds,
            lastSidebarSelectionIndex: $lastSidebarSelectionIndex,
            trafficLightPadding: Self.sidebarCardContentTopInset
        )
        .frame(width: max(0, sidebarWidth - inset))
        // The sidebar's own material and tint are translucent; the card color
        // under them makes it read as the same surface as the pane cards.
        .background(Color(nsColor: BonsplitCardPalette.cardBackground(for: cardChromeAppearance)))
        // A fixed frame constrains layout, but SwiftUI still allows descendants
        // with a wider intrinsic size to draw outside it. Keep long peer names,
        // paths, and status labels inside the sidebar card.
        .clipShape(cardShape)
        .overlay(
            cardShape.strokeBorder(
                Color(nsColor: BonsplitCardPalette.cardBorder(for: cardChromeAppearance, isFocused: false)),
                lineWidth: BonsplitCardMetrics.borderWidth
            )
        )
        .padding([.leading, .bottom], inset)
        .padding(.top, titlebarPadding + BonsplitCardMetrics.outerTopMargin)
        .frame(width: sidebarWidth)
        .background(cardWindowBackground.ignoresSafeArea())
        .overlay(alignment: .top) {
            // Double-clicking the titlebar strip zooms the window, as it did
            // when the strip was the top of the sidebar.
            DoubleClickZoomView()
                .frame(height: titlebarPadding)
        }
    }

    private static let sidebarCardContentTopInset: CGFloat = 8

    /// The same colors bonsplit derives for its pane cards, so the sidebar,
    /// titlebar and panes sit on one window background.
    private var cardChromeAppearance: BonsplitConfiguration.Appearance {
        _ = titlebarThemeGeneration
        return Workspace.bonsplitAppearance(from: theme.backgroundColor)
    }

    private var cardWindowBackground: Color {
        Color(nsColor: BonsplitCardPalette.windowBackground(for: cardChromeAppearance))
    }

    /// Space at top of content area for the titlebar. This must be at least the actual titlebar
    /// height; otherwise controls like Bonsplit tab dragging can be interpreted as window drags.
    @State private var titlebarPadding: CGFloat = 32

    private var terminalContent: some View {
        let mountedWorkspaceIdSet = Set(mountedWorkspaceIds)
        let mountedWorkspaces = tabManager.tabs.filter { mountedWorkspaceIdSet.contains($0.id) }
        let selectedWorkspaceId = tabManager.selectedTabId
        let retiringWorkspaceId = self.retiringWorkspaceId
        let hasOverlappingWorkspaceHandoff = retiringWorkspaceId != nil

        return ZStack {
            ZStack {
                ForEach(mountedWorkspaces) { tab in
                    let isSelectedWorkspace = selectedWorkspaceId == tab.id
                    let isRetiringWorkspace = retiringWorkspaceId == tab.id
                    // Keep the retiring workspace visible during handoff, but never input-active.
                    // Allowing both selected+retiring workspaces to be input-active lets the
                    // old workspace steal first responder (notably with WKWebView), which can
                    // delay handoff completion and make browser returns feel laggy.
                    let isInputActive = isSelectedWorkspace
                    let isVisible = isSelectedWorkspace || isRetiringWorkspace
                    let visualPriority = WorkspaceHandoffPolicy.visualPriority(
                        isSelected: isSelectedWorkspace,
                        isRetiring: isRetiringWorkspace,
                        hasOverlap: hasOverlappingWorkspaceHandoff
                    )
                    WorkspaceRetrievalChrome(workspace: tab) {
                        SelectedWorkspaceContentView(
                            workspace: tab,
                            isWorkspaceVisible: isVisible,
                            isWorkspaceInputActive: isInputActive,
                            windowOwnsWorkspace: { [weak tabManager] in
                                tabManager?.tabs.contains { $0 === tab } ?? false
                            },
                            workspacePortalPriority: visualPriority,
                            onThemeRefreshRequest: { reason, eventId, source, payloadHex in
                                scheduleTitlebarThemeRefreshFromWorkspace(
                                    workspaceId: tab.id,
                                    reason: reason,
                                    backgroundEventId: eventId,
                                    backgroundSource: source,
                                    notificationPayloadHex: payloadHex
                                )
                            }
                        )
                    }
                    .opacity(isVisible ? 1 : WorkspaceMountPolicy.inactiveWorkspaceOpacity)
                    .allowsHitTesting(isSelectedWorkspace)
                    .accessibilityHidden(!isVisible)
                    .zIndex(Double(visualPriority))
                }
            }
            .opacity(sidebarSelectionState.selection == .tabs ? 1 : 0)
            .allowsHitTesting(sidebarSelectionState.selection == .tabs)

            NotificationsPage(selection: $sidebarSelectionState.selection)
                .opacity(sidebarSelectionState.selection == .notifications ? 1 : 0)
                .allowsHitTesting(sidebarSelectionState.selection == .notifications)
        }
        .padding(.top, titlebarPadding)
        .overlay(alignment: .top) {
            customTitlebar
        }
        .overlay(alignment: .top) {
            if rainbowBanner.isVisible {
                RainbowBannerView(keyword: rainbowBanner.keyword)
                    .padding(.top, titlebarPadding)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(500)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: rainbowBanner.isVisible)
    }

    private var terminalContentWithSidebarDropOverlay: some View {
        terminalContent
            .overlay {
                SidebarExternalDropOverlay(draggedTabId: sidebarDraggedTabId)
            }
    }

    /// The team whose Project owns `workspaceId`, when exactly one does.
    ///
    /// Ambiguity resolves to nil rather than to a guess. The board's
    /// work-distribution section writes to whatever team this returns, and
    /// silently editing the wrong Project's execution level is worse than
    /// showing no section at all.
    @MainActor
    static func reviewBoardTeamName(forWorkspace workspaceId: UUID?) -> String? {
        guard let workspaceId else { return nil }
        let candidates = TeamOrchestrator.shared.teams.values.filter {
            $0.workspaceId == workspaceId || $0.leaderWorkspaceId == workspaceId
        }
        return candidates.count == 1 ? candidates[0].id : nil
    }

    @MainActor
    static func reviewBoardTerminalPanes(
        manager: TabManager, scope: ReviewBoardProjectScope
    ) -> [BoardTerminalPane] {
        let workspaces: [Workspace]
        switch scope {
        case .currentProject:
            workspaces = manager.selectedWorkspace.map { [$0] } ?? []
        case .allProjects:
            workspaces = AppDelegate.shared.map {
                SessionHostPanes.allTabManagers(app: $0, fallback: manager).flatMap(\.tabs)
            } ?? manager.tabs
        }
        return workspaces.flatMap { workspace in
            workspace.panels.values
                .filter { $0.panelType == .terminal }
                .map { panel in
                    BoardTerminalPane(
                        panelID: panel.id,
                        title: workspace.panelTitle(panelId: panel.id) ?? panel.displayTitle,
                        workspaceTitle: workspace.title,
                        isRemote: (panel as? TerminalPanel)?.peerPaneSession != nil
                    )
                }
                .sorted { ($0.title, $0.panelID.uuidString) < ($1.title, $1.panelID.uuidString) }
        }
    }

    @MainActor
    static func reviewBoardRemoteContext(
        forWorkspace workspaceId: UUID?
    ) -> RemoteLiveProject.BoardContext? {
        RemoteLiveProject.boardContext(for: workspaceId)
    }

    private var terminalContentWithReviewBoard: some View {
        HStack(spacing: 0) {
            terminalContentWithSidebarDropOverlay
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if isReviewBoardShowing {
                ReviewBoardPanelView(
                    viewModel: reviewBoardViewModel,
                    onClose: { isReviewBoardClosed = true }
                )
                // Level with the pane cards; the leading gap is the terminal
                // area's own trailing margin.
                .padding(.top, titlebarPadding + BonsplitCardMetrics.outerTopMargin)
                .padding([.trailing, .bottom], PaneGapSettings.clamped(paneCardGap))
                .frame(width: reviewBoardWidth)
                .cardWindowBackground()
                // The handle straddles that gap instead of taking width of its
                // own, so this gap matches the ones between the pane cards.
                .overlay(alignment: .leading) {
                    reviewBoardResizer
                        .offset(x: -(PaneGapSettings.clamped(paneCardGap) + ReviewBoardResizerLayout.hitTargetWidth) / 2)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.16), value: isReviewBoardShowing)
    }

    /// The gap between the terminal cards and the Review Board card is the
    /// divider, so the handle draws no line of its own; it only paints the
    /// window background the cards sit on.
    private var reviewBoardResizer: some View {
        cardWindowBackground
            .frame(width: ReviewBoardResizerLayout.hitTargetWidth)
            .contentShape(Rectangle())
            .onHover { hovering in
                hovering ? Self.fixedSidebarResizeCursor.set() : NSCursor.arrow.set()
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        let previous = reviewBoardDragPreviousTranslation ?? 0
                        reviewBoardDragPreviousTranslation = value.translation.width
                        withTransaction(Transaction(animation: nil)) {
                            reviewBoardWidth = ReviewBoardSettings.widthAfterDrag(
                                current: reviewBoardWidth,
                                previousTranslation: previous,
                                translation: value.translation.width
                            )
                        }
                        Self.fixedSidebarResizeCursor.set()
                    }
                    .onEnded { _ in
                        reviewBoardDragPreviousTranslation = nil
                        ReviewBoardSettings.saveWidth(reviewBoardWidth)
                        NSCursor.arrow.set()
                    }
            )
            .accessibilityLabel("Review Board resizer")
            .accessibilityIdentifier("ReviewBoardResizer")
    }

    @AppStorage("sidebarBlendMode") private var sidebarBlendMode = SidebarBlendModeOption.withinWindow.rawValue
    @StableAppStorage(ReviewBoardSettings.enabledKey)
    private var isReviewBoardEnabled = ReviewBoardSettings.defaultEnabled
    @AppStorage("hideWelcomeScreen") private var hideWelcomeScreen: Bool = false
    @AppStorage("showStatusBar") private var showStatusBar: Bool = true
    @AppStorage(AppearanceSettings.appearanceModeKey) private var appearanceMode = AppearanceSettings.defaultMode.rawValue

    // Background glass settings
    @AppStorage("bgGlassTintHex") private var bgGlassTintHex = "#000000"
    @AppStorage("bgGlassTintOpacity") private var bgGlassTintOpacity = 0.03
    @AppStorage("bgGlassEnabled") private var bgGlassEnabled = true
    @AppStorage("debugTitlebarLeadingExtra") private var debugTitlebarLeadingExtra: Double = 0

    @State private var titlebarLeadingInset: CGFloat = 12
    @AppStorage(PaneGapSettings.key) private var paneCardGap = PaneGapSettings.defaultValue
    @AppStorage(PaneFocusEmphasisSettings.titleKey) private var paneFocusedTitleBold = PaneFocusEmphasisSettings.defaultTitle
    @AppStorage(PaneFocusEmphasisSettings.topHighlightKey)
    private var paneFocusedTopHighlight = PaneFocusEmphasisSettings.defaultTopHighlight
    @AppStorage(PaneTransitionAnimationSettings.key) private var paneTransitionAnimations = PaneTransitionAnimationSettings.defaultValue
    @AppStorage(PaneTransitionAnimationSettings.durationKey)
    private var paneTransitionAnimationDuration = PaneTransitionAnimationSettings.defaultDuration
    @AppStorage(PanePaddingSettings.horizontalKey) private var panePaddingX = PanePaddingSettings.defaultHorizontal
    @AppStorage(PanePaddingSettings.topKey) private var panePaddingTop = PanePaddingSettings.defaultTop
    @AppStorage(PanePaddingSettings.bottomKey) private var panePaddingBottom = PanePaddingSettings.defaultBottom
    private var windowIdentifier: String { "term-mesh.main.\(windowId.uuidString)" }
    /// The titlebar sits on the card window background, which is derived from
    /// the terminal background, so its text follows that color rather than the
    /// app appearance: a light app with a dark terminal theme has a dark strip.
    private func titlebarColor(opacity: Double) -> Color {
        _ = titlebarThemeGeneration
        let isLight = BonsplitCardPalette.cardBackground(for: cardChromeAppearance).isLightForTitlebar
        return isLight ? Color.black.opacity(opacity) : Color.white.opacity(opacity)
    }
    private var fullscreenControls: some View {
        TitlebarControlsView(
            notificationStore: notificationStore,
            viewModel: fullscreenControlsViewModel,
            onToggleSidebar: { sidebarState.toggle() },
            onToggleNotifications: { [fullscreenControlsViewModel] in
                AppDelegate.shared?.toggleNotificationsPopover(
                    animated: true,
                    anchorView: fullscreenControlsViewModel.notificationsAnchorView
                )
            },
            onNewTab: { tabManager.addTab() },
            onNewAgentTeam: {
                MainWindowPresentationRouter.post(
                    name: .teamCreationRequested,
                    windowID: windowId
                )
            },
            onSpawnCLI: {
                MainWindowPresentationRouter.post(
                    name: .spawnCLIRequested,
                    windowID: windowId
                )
            },
            onNewProject: {
                MainWindowPresentationRouter.post(
                    name: .projectCreationRequested,
                    windowID: windowId
                )
            }
        )
    }

    private var customTitlebar: some View {
        ZStack {
            TitlebarLeadingInsetReader(inset: $titlebarLeadingInset)
                .allowsHitTesting(false)

            HStack(spacing: 6) {
                if isFullScreen && !sidebarState.isVisible {
                    fullscreenControls
                        .padding(.trailing, 4)
                }

                // Git branch + directory basename
                titlebarBranchAndDirectory
                    .background(WindowDragHandleView())

                // The drag handle takes the gap instead of sitting under the
                // whole strip.
                //
                // It is an `NSView`; the controls beside it are not — SwiftUI
                // draws them inside the hosting view without a platform view
                // of their own. AppKit's hit test finds subviews first, so a
                // handle spanning the strip answered for every point in it and
                // no titlebar button could be clicked at all. Bounded to the
                // gap, it can only claim space that has nothing in it.
                WindowDragHandleView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                titlebarRightInfo
            }
            .frame(height: 28)
            .padding(.top, 2)
            .padding(.leading, (isFullScreen && !sidebarState.isVisible) ? 8 : (sidebarState.isVisible ? 12 : titlebarLeadingInset + CGFloat(debugTitlebarLeadingExtra)))
            .padding(.trailing, TitlebarInsetPolicy.trailingBaseInset + TitlebarInsetPolicy.reviewBoardToggleLane)

            HStack(spacing: 0) {
                Spacer(minLength: 0)
                titlebarReviewBoardToggle
            }
            .frame(height: 28)
            .padding(.top, 2)
            .padding(.trailing, TitlebarInsetPolicy.trailingBaseInset)
        }
        .frame(height: titlebarPadding)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .background(cardWindowBackground)
        .overlay(alignment: .top) {
            if let progress = tabManager.titlebarProgress {
                TitlebarProgressBar(progress: progress)
                    .transition(.opacity)
            }
        }
    }

    private var titlebarBranchAndDirectory: some View {
        HStack(spacing: 8) {
            if let remote = titlebarRemote {
                titlebarRemoteChips(remote)
            } else {
                titlebarLocalBranchAndDirectory
            }
        }
        .lineLimit(1)
    }

    /// The focused pane is remote: where it is, in the host's color, then
    /// the host's branch when it reports one. No local branch or directory.
    @ViewBuilder
    private func titlebarRemoteChips(_ remote: TitlebarRemoteContext) -> some View {
        // This Mac's own daemon pane: no host to name, since a pane with no
        // host label is read as local, as everywhere else.
        if PeerHostProfileStore.isThisMac(remote.hostKey) {
            if !remote.directory.isEmpty {
                Text(remote.directory)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(titlebarColor(opacity: 0.85))
                    .truncationMode(.middle)
                    .modifier(TitlebarChipBackground(appearance: cardChromeAppearance, shape: .rounded))
            }
        } else {
            titlebarRemoteHostChip(remote)
        }
        titlebarRemoteBranchChip(remote)
        titlebarHostStatsFitting
    }

    @ViewBuilder
    private func titlebarRemoteHostChip(_ remote: TitlebarRemoteContext) -> some View {
        let hostColor = Color(nsColor: PeerHostAccent.paneColor(for: remote.hostKey))
        let hostLabel = PeerHostProfileStore.shared.displayLabel(for: remote.hostKey)
        let isLight = BonsplitCardPalette.cardBackground(for: cardChromeAppearance).isLightForTitlebar
        let text = Workspace.tabHostBadge(for: remote.hostKey).labelRGB(onLightBackground: isLight)
        let hostTextColor = Color(.sRGB, red: text.red, green: text.green, blue: text.blue, opacity: 1)
        HStack(spacing: 5) {
            Circle()
                .fill(hostColor)
                .frame(width: 6, height: 6)
            // The host is what this chip is for; in a narrow titlebar the
            // directory gives way first.
            Text(hostLabel)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(hostTextColor)
                .fixedSize()
            if !remote.directory.isEmpty {
                Text("·")
                    .font(.system(size: 11))
                    .foregroundColor(titlebarColor(opacity: 0.4))
                    .fixedSize()
                Text(remote.directory)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(titlebarColor(opacity: 0.85))
                    .truncationMode(.middle)
            }
        }
        .modifier(TitlebarChipBackground(appearance: cardChromeAppearance, shape: .rounded, tint: hostColor))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            remote.directory.isEmpty
                ? "Remote host \(hostLabel)"
                : "Remote host \(hostLabel), directory \(remote.directory)"
        )
    }

    @ViewBuilder
    private func titlebarRemoteBranchChip(_ remote: TitlebarRemoteContext) -> some View {
        if !remote.branch.isEmpty {
            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(titlebarColor(opacity: 0.7))
                Text(remote.branch)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(titlebarColor(opacity: 0.85))
            }
            .modifier(TitlebarChipBackground(appearance: cardChromeAppearance, shape: .rounded))
        }
    }

    private var titlebarLocalBranchAndDirectory: some View {
        let labels = Self.titlebarNameLabels(
            chipShown: !titlebarGitBranch.isEmpty,
            name: titlebarStableName,
            directory: titlebarDirBasename,
            isWorktree: titlebarHasWorktree
        )
        return HStack(spacing: 8) {
            if !titlebarGitBranch.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: titlebarIsWorktree ? "arrow.triangle.swap" : "arrow.triangle.branch")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(titlebarIsWorktree ? .cyan.opacity(0.8) : titlebarColor(opacity: 0.7))
                    Text(titlebarGitBranch)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(titlebarIsWorktree ? .cyan.opacity(0.9) : titlebarColor(opacity: 0.85))
                    if !labels.chipName.isEmpty {
                        Text("⋮")
                            .font(.system(size: 11))
                            .foregroundColor(titlebarColor(opacity: 0.4))
                        Text(labels.chipName)
                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                            .foregroundColor(titlebarColor(opacity: 0.65))
                    }
                    if titlebarGitDirty {
                        Text(titlebarGitDirtyCount > 0 ? "±\(titlebarGitDirtyCount)" : "±")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(.orange.opacity(0.9))
                    }
                }
                .modifier(TitlebarChipBackground(appearance: cardChromeAppearance, shape: .rounded))
            }
            if !labels.directoryLabel.isEmpty {
                Text(labels.directoryLabel)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(titlebarColor(opacity: 0.6))
            }
            if let hostKey = titlebarHostKey {
                if !PeerHostProfileStore.isThisMac(hostKey) {
                    let hostColor = Color(nsColor: PeerHostAccent.paneColor(for: hostKey))
                    Circle()
                        .fill(hostColor)
                        .frame(width: 5, height: 5)
                        .padding(.leading, 6)
                    Text(PeerHostProfileStore.shared.displayLabel(for: hostKey))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(hostColor)
                }
                // How loaded that machine is, when it tells us. Dimmer than
                // the host name: it is context for the pane, not its identity,
                // and it changes every couple of seconds.
                //
                // One view per reading, each with its own priority, so a
                // narrow window drops whole groups from the right instead of
                // cutting the last one mid-number. All of them rank below the
                // branch and directory, which say where you are.
                titlebarHostStatsFitting
            }
        }
    }

    private var titlebarHostStatsFitting: some View {
        ViewThatFits(in: .horizontal) {
            titlebarHostStatsRow(titlebarHostStats[...])
            titlebarHostStatsRow(titlebarHostStats.dropLast(1))
            titlebarHostStatsRow(titlebarHostStats.dropLast(2))
            titlebarHostStatsRow(titlebarHostStats.dropLast(3))
            titlebarHostStatsRow(titlebarHostStats.prefix(0))
        }
    }

    /// One row of host readings, for `ViewThatFits` to accept or reject whole.
    ///
    /// `layoutPriority` cannot express "drop this group": it decides who gets
    /// space, not who disappears — and every group here is `fixedSize`, so
    /// none of them can give any back. The row just overflowed instead, which
    /// is what cut the last reading mid-number and pushed the branch name
    /// under the sidebar.
    ///
    /// Candidates are offered longest-first and groups arrive in priority
    /// order (load, mem, net, agent io), so dropping from the end sheds the
    /// least important first — the order `dropPriority` describes.
    ///
    /// Separator and reading stay in one group so a dropped reading takes its
    /// divider with it, instead of leaving a dangling "|" at the end.
    @ViewBuilder
    private func titlebarHostStatsRow(_ groups: ArraySlice<PeerHostStats.Group>) -> some View {
        HStack(spacing: 5) {
            ForEach(groups, id: \.text) { group in
                titlebarInfoSeparator
                Text(group.text)
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundColor(titlebarColor(opacity: 0.55))
            }
        }
        .fixedSize()
    }

    private var titlebarInfoSeparator: some View {
        Text("|")
            .font(.system(size: 10))
            .foregroundColor(titlebarColor(opacity: 0.15))
    }

    private var titlebarRightInfo: some View {
        HStack(spacing: 8) {
            Button(action: {
                if let workspace = tabManager.selectedWorkspace {
                    ContentView.showWorkspaceTagPrompt(for: workspace)
                }
            }) {
                if let tag = titlebarTag, !tag.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 9))
                        Text(tag)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(.yellow.opacity(0.8))
                } else {
                    Image(systemName: "bookmark")
                        .font(.system(size: 9))
                        .foregroundColor(titlebarColor(opacity: 0.3))
                }
            }
            .buttonStyle(.plain)
            .help(titlebarTag != nil ? "Edit Tag" : "Set Tag")

            if !titlebarPorts.isEmpty {
                titlebarInfoSeparator
                HStack(spacing: 3) {
                    Image(systemName: "network")
                        .font(.system(size: 9))
                    Text(verbatim: titlebarPorts.prefix(3).map { ":\($0)" }.joined(separator: " "))
                        .font(.system(size: 11, design: .monospaced))
                }
                .foregroundColor(.cyan.opacity(0.8))
            }

            if let port = titlebarDashboardPort {
                titlebarInfoSeparator
                let host = daemonService?.isLocalhostOnly ?? true ? "localhost" : "0.0.0.0"
                Button(action: {
                    if let url = URL(string: "http://localhost:\(port)") {
                        _ = tabManager.createBrowserSplit(direction: .right, url: url)
                    }
                }) {
                    HStack(spacing: 3) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 9))
                        Text(verbatim: "\(host):\(port)")
                            .font(.system(size: 11, design: .monospaced))
                    }
                    .foregroundColor(titlebarColor(opacity: 0.45))
                }
                .buttonStyle(.plain)
                .help("Open Dashboard")
            }

            if titlebarWorktreeCount > 0 {
                titlebarInfoSeparator
                Button(action: {
                    guard let workspace = tabManager.selectedWorkspace else { return }
                    let dir = workspace.currentDirectory
                    let daemon = self.daemonService
                    DispatchQueue.global(qos: .userInitiated).async {
                        guard let repoPath = daemon?.findGitRoot(from: dir), !repoPath.isEmpty else {
                            DispatchQueue.main.async { NSSound.beep() }
                            return
                        }
                        let worktrees = daemon?.listWorktrees(repoPath: repoPath) ?? []
                        DispatchQueue.main.async {
                            Self.showWorktreeManager(worktrees: worktrees, repoPath: repoPath)
                        }
                    }
                }) {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 9))
                        Text(verbatim: "\(titlebarWorktreeCount)")
                            .font(.system(size: 11, design: .monospaced))
                    }
                    .foregroundColor(.green.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help("Manage Worktrees")
            }

            // Zoom indicator
            if tabManager.selectedWorkspace?.isPaneZoomed == true {
                titlebarInfoSeparator
                Button(action: {
                    tabManager.toggleFocusedPaneZoom()
                }) {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 9, weight: .semibold))
                        Text("ZOOM")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                    }
                    .foregroundColor(.orange.opacity(0.9))
                }
                .buttonStyle(.plain)
                .help("Exit zoom (⇧⌘↩)")
            }

            // Theme toggle (sun/moon)
            titlebarInfoSeparator
            Button(action: {
                let isDark = Self.isEffectivelyDark(appearanceMode)
                appearanceMode = isDark ? AppearanceMode.light.rawValue : AppearanceMode.dark.rawValue
            }) {
                Image(systemName: Self.isEffectivelyDark(appearanceMode) ? "sun.max.fill" : "moon.fill")
                    .font(.system(size: 11))
                    .foregroundColor(Self.isEffectivelyDark(appearanceMode) ? .yellow.opacity(0.8) : .indigo.opacity(0.8))
            }
            .buttonStyle(.plain)
            .help(Self.isEffectivelyDark(appearanceMode) ? "Switch to light theme" : "Switch to dark theme")

            if let start = titlebarSessionStart {
                titlebarInfoSeparator
                Text(Self.formatDuration(since: start))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(titlebarColor(opacity: 0.5))
            }

            if !teamOrchestrator.teams.isEmpty {
                titlebarInfoSeparator
                Button(action: { teamOrchestrator.toggleAgentRendering() }) {
                    Image(systemName: teamOrchestrator.agentRenderingPaused ? "eye.slash" : "eye")
                        .font(.system(size: 10))
                        .foregroundColor(teamOrchestrator.agentRenderingPaused ? .orange.opacity(0.8) : .green.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help(teamOrchestrator.agentRenderingPaused ? "Resume agent rendering" : "Pause agent rendering")
            }
            titlebarInfoSeparator
            SocketStatusControl()
            KeepAwakeStatusControl()

            titlebarInfoSeparator
            Text(Self.appVersion)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(titlebarColor(opacity: 0.4))

            // The pill used to be a `.right` titlebar accessory. The window is
            // `.fullSizeContentView`, so that AppKit view drew over this strip
            // and swallowed the clicks meant for whatever the strip had put at
            // its own trailing edge — the Review Board toggle. In the row it
            // competes for space by the same rules as everything else.
            UpdatePill(model: updateViewModel)

            // Somewhere to click. The board's close button was the only
            // control it had and closing was one-way; a menu item and a
            // shortcut fix that for anyone who goes looking, which is not how
            // a person finds their way back to a panel they dismissed by
            // accident.
            //
            // Last in the row, on the same side as the panel it opens, and
            // not inside the agent-rendering cluster where it would read as
            // another thing about agents. Shown whether or not a team exists,
            // because someone who closed the board needs the way back
            // regardless of what is running.
        }
        .lineLimit(1)
        .modifier(TitlebarChipBackground(appearance: cardChromeAppearance, shape: .capsule))
    }

    /// The Review Board toggle, kept out of `titlebarRightInfo`.
    ///
    /// That row is a single `HStack` of fixed-size groups: when it outgrows
    /// the strip the overflow is simply clipped, and the toggle — last in the
    /// row — went first. Anything else in the row can be lost to a narrow
    /// window without stranding the user; the way back to a dismissed panel
    /// cannot.
    private var titlebarReviewBoardToggle: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            titlebarInfoSeparator
            ReviewBoardTitlebarToggle(
                isShowing: isReviewBoardShowing,
                inactiveColor: titlebarColor(opacity: 0.5),
                onToggle: toggleReviewBoard
            )
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func toggleReviewBoard() {
        let next = ReviewBoardWindowCommand.toggled(
            .init(enabled: isReviewBoardEnabled, isClosed: isReviewBoardClosed)
        )
        isReviewBoardEnabled = next.enabled
        isReviewBoardClosed = next.isClosed
    }

    /// Whether this window shows the board while the global feature is enabled.
    private var isReviewBoardShowing: Bool {
        isReviewBoardEnabled && !isReviewBoardClosed
    }

    private static let appVersion: String = {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        return "v\(ver)"
    }()

    private static func isEffectivelyDark(_ rawMode: String) -> Bool {
        let mode = AppearanceMode(rawValue: rawMode) ?? .system
        switch mode {
        case .dark: return true
        case .light: return false
        case .system, .auto:
            return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
    }

    @MainActor
    static func showWorkspaceTagPrompt(for target: Workspace) {
        let alert = NSAlert()
        alert.messageText = "Set Workspace Tag"
        alert.informativeText = "Enter a short tag or bookmark label for this workspace."
        let input = NSTextField(string: target.tag ?? "")
        input.placeholderString = "e.g. debug, prod, test"
        input.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        alert.accessoryView = input
        alert.addButton(withTitle: "Set Tag")
        alert.addButton(withTitle: "Cancel")
        if target.tag != nil {
            alert.addButton(withTitle: "Clear")
        }
        let alertWindow = alert.window
        alertWindow.initialFirstResponder = input
        DispatchQueue.main.async {
            alertWindow.makeFirstResponder(input)
            input.selectText(nil)
        }
        alert.presentAsSheet { response in
            if response == .alertFirstButtonReturn {
                let value = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                target.tag = value.isEmpty ? nil : value
            } else if response == .alertThirdButtonReturn {
                target.tag = nil
            }
        }
    }

    private func createWorktreeWorkspace() {
        let daemon = TermMeshDaemon.shared
        guard let workspace = tabManager.selectedWorkspace else {
            NSSound.beep()
            return
        }
        let dir = workspace.currentDirectory
        DispatchQueue.global(qos: .userInitiated).async { [tabManager] in
            let repoPath = daemon.findGitRoot(from: dir) ?? ""
            guard !repoPath.isEmpty else {
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "Not a Git Repository"
                    alert.informativeText = "Current directory (\(dir)) is not inside a git repository."
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "OK")
                    alert.presentAsSheet()
                }
                return
            }
            let branches = daemon.listBranches(repoPath: repoPath)
            DispatchQueue.main.async {
                Self.showWorktreeCreationSheet(
                    repoPath: repoPath,
                    branches: branches,
                    tabManager: tabManager
                )
            }
        }
    }

    @MainActor
    private static func showWorktreeCreationSheet(
        repoPath: String,
        branches: [String],
        tabManager: TabManager
    ) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 160),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "New Worktree Workspace"
        panel.isFloatingPanel = true

        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 160))

        // Base branch label + popup
        let branchLabel = NSTextField(labelWithString: "Base branch:")
        branchLabel.frame = NSRect(x: 20, y: 112, width: 100, height: 20)
        branchLabel.font = .systemFont(ofSize: 13)
        contentView.addSubview(branchLabel)

        let branchPopup = NSPopUpButton(frame: NSRect(x: 130, y: 108, width: 270, height: 28))
        let branchList = branches.isEmpty ? ["main"] : branches
        branchPopup.addItems(withTitles: branchList)
        if let mainIdx = branchList.firstIndex(of: "main") {
            branchPopup.selectItem(at: mainIdx)
        } else if let masterIdx = branchList.firstIndex(of: "master") {
            branchPopup.selectItem(at: masterIdx)
        }
        contentView.addSubview(branchPopup)

        // Worktree name label + field
        let nameLabel = NSTextField(labelWithString: "Worktree name:")
        nameLabel.frame = NSRect(x: 20, y: 72, width: 110, height: 20)
        nameLabel.font = .systemFont(ofSize: 13)
        contentView.addSubview(nameLabel)

        let nameField = NSTextField(frame: NSRect(x: 130, y: 68, width: 270, height: 28))
        nameField.placeholderString = "optional (e.g. fix-login-bug)"
        contentView.addSubview(nameField)

        // Buttons
        let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        cancelButton.frame = NSRect(x: 220, y: 16, width: 80, height: 32)
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        contentView.addSubview(cancelButton)

        let createButton = NSButton(title: "Create", target: nil, action: nil)
        createButton.frame = NSRect(x: 310, y: 16, width: 90, height: 32)
        createButton.bezelStyle = .rounded
        createButton.keyEquivalent = "\r"
        contentView.addSubview(createButton)

        // Repo info
        let repoName = (repoPath as NSString).lastPathComponent
        let repoLabel = NSTextField(labelWithString: "Repository: \(repoName)")
        repoLabel.frame = NSRect(x: 20, y: 20, width: 190, height: 16)
        repoLabel.font = .systemFont(ofSize: 11)
        repoLabel.textColor = .secondaryLabelColor
        contentView.addSubview(repoLabel)

        panel.contentView = contentView
        panel.center()
        panel.makeKeyAndOrderFront(nil)

        let handler = WorktreeCreationHandler(
            panel: panel,
            branchPopup: branchPopup,
            nameField: nameField,
            repoPath: repoPath,
            tabManager: tabManager
        )
        objc_setAssociatedObject(panel, &WorktreeAssocKeys.creationHandler, handler, .OBJC_ASSOCIATION_RETAIN)

        cancelButton.target = handler
        cancelButton.action = #selector(WorktreeCreationHandler.cancel(_:))
        createButton.target = handler
        createButton.action = #selector(WorktreeCreationHandler.create(_:))
    }

    @MainActor
    static func showWorktreeManager(worktrees: [WorktreeInfo], repoPath: String) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Worktrees (\(worktrees.count))"
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.minSize = NSSize(width: 400, height: 250)

        if worktrees.isEmpty {
            let label = NSTextField(labelWithString: "No active worktrees.")
            label.font = .systemFont(ofSize: 14)
            label.alignment = .center
            label.frame = NSRect(x: 0, y: 0, width: 520, height: 400)
            label.autoresizingMask = [.width, .height]
            panel.contentView = label
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 400))
        contentView.autoresizingMask = [.width, .height]

        // Table data source
        let dataSource = WorktreeTableDataSource(worktrees: worktrees, repoPath: repoPath)

        let scrollView = NSScrollView(frame: NSRect(x: 16, y: 50, width: 488, height: 334))
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder

        let tableView = NSTableView()
        tableView.style = .fullWidth
        tableView.rowHeight = 52
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.headerView = nil
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle

        let actionWidth: CGFloat = 130
        let nameCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        nameCol.title = "Worktree"
        nameCol.width = scrollView.frame.width - actionWidth
        nameCol.resizingMask = .autoresizingMask
        tableView.addTableColumn(nameCol)

        let actionCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("action"))
        actionCol.title = ""
        actionCol.width = actionWidth
        actionCol.maxWidth = actionWidth
        actionCol.minWidth = actionWidth
        actionCol.resizingMask = []
        tableView.addTableColumn(actionCol)

        tableView.dataSource = dataSource
        tableView.delegate = dataSource
        scrollView.documentView = tableView
        contentView.addSubview(scrollView)

        // Bottom bar: Cleanup All + Close
        let closeButton = NSButton(title: "Close", target: nil, action: #selector(NSPanel.close))
        closeButton.frame = NSRect(x: 520 - 16 - 80, y: 12, width: 80, height: 28)
        closeButton.autoresizingMask = [.minXMargin]
        closeButton.bezelStyle = .rounded
        closeButton.target = panel
        contentView.addSubview(closeButton)

        let cleanupButton = NSButton(title: "Cleanup Stale", target: dataSource, action: #selector(WorktreeTableDataSource.cleanupStale(_:)))
        cleanupButton.frame = NSRect(x: 16, y: 12, width: 120, height: 28)
        cleanupButton.bezelStyle = .rounded
        contentView.addSubview(cleanupButton)

        // Store dataSource so it's retained
        dataSource.tableView = tableView
        dataSource.panel = panel
        objc_setAssociatedObject(panel, &WorktreeAssocKeys.dataSource, dataSource, .OBJC_ASSOCIATION_RETAIN)

        panel.contentView = contentView
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    private static func formatDuration(since start: Date) -> String {
        let elapsed = Int(Date().timeIntervalSince(start))
        if elapsed < 60 { return "\(elapsed)s" }
        if elapsed < 3600 { return "\(elapsed / 60)m" }
        let h = elapsed / 3600
        let m = (elapsed % 3600) / 60
        return "\(h)h \(m)m"
    }

    /// The name after the Git chip's separator, or in the directory slot when
    /// there is no chip: the user's name, then the agent's, then the
    /// worktree's or the directory's. It never falls back to the focused
    /// pane's terminal title, which changes with every command.
    static func titlebarStableName(
        customTitle: String?,
        agentTitle: String?,
        worktreeName: String?,
        directory: String
    ) -> String {
        for candidate in [customTitle, agentTitle, worktreeName] {
            let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { return trimmed }
        }
        return (directory as NSString).lastPathComponent
    }

    /// What the Git chip shows after its separator, and what the directory
    /// slot beside it shows. Without a chip the name takes the directory
    /// slot. A worktree's directory stays hidden beside the chip (its name is
    /// internal), and a directory equal to the name is shown once.
    static func titlebarNameLabels(
        chipShown: Bool,
        name: String,
        directory: String,
        isWorktree: Bool
    ) -> (chipName: String, directoryLabel: String) {
        guard chipShown else { return ("", name) }
        let besideChip = isWorktree || directory == name ? "" : directory
        return (name, besideChip)
    }

    private func updateTitlebarText() {
        // Snapshot every @Published / KeyPath we read up front so the
        // hot path does ONE pass over the workspace's published state
        // instead of dispatching through `swift_getAtKeyPath` /
        // `Published.subscript.getter` for each access — that pattern
        // was the sampler-visible culprit in the App Hang reports
        // (TERM-MESH-1K, 1N) where titlebar updates landed during
        // foreground/background churn.
        let updateStart = CFAbsoluteTimeGetCurrent()
        guard let selectedId = tabManager.selectedTabId,
              let tab = tabManager.tabs.first(where: { $0.id == selectedId }) else {
            titlebarGitFallbackGeneration &+= 1
            if !titlebarText.isEmpty { titlebarText = "" }
            if !titlebarGitBranch.isEmpty { titlebarGitBranch = "" }
            if !titlebarStableName.isEmpty { titlebarStableName = "" }
            if titlebarHasWorktree { titlebarHasWorktree = false }
            if titlebarIsWorktree { titlebarIsWorktree = false }
            if !titlebarDirBasename.isEmpty { titlebarDirBasename = "" }
            if titlebarHostKey != nil { titlebarHostKey = nil }
            if !titlebarHostStats.isEmpty { titlebarHostStats = [] }
            if titlebarRemote != nil { titlebarRemote = nil }
            if !titlebarPorts.isEmpty { titlebarPorts = [] }
            if titlebarSessionStart != nil { titlebarSessionStart = nil }
            if titlebarTag != nil { titlebarTag = nil }
            return
        }
        // One-pass snapshot of the published fields that drive the
        // titlebar. Holding values in locals avoids re-entering each
        // KeyPath getter under `swift_beginAccess` for diff
        // comparisons later in this function.
        let snapTitle = tab.title
        let focusedPanelId = tab.focusedPanelId
        let branchState = tab.gitBranch
        let snapPanelDirs = tab.panelDirectories
        let snapTTYNames = tab.surfaceTTYNames
        let snapCurrentDir = tab.currentDirectory
        let snapWorktreeName = tab.worktreeName
        let snapIsInsideWorktree = tab.isInsideWorktree
        let snapHostKey = tab.dominantRemoteHostKey
        let snapCustomTitle = tab.customTitle
        let snapAgentTitle = tab.agentTitle
        let snapListeningPorts = tab.listeningPorts
        let snapCreatedAt = tab.createdAt
        #if DEBUG
        let snapPanelBranches = tab.panelGitBranches
        #endif

        let title = snapTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if titlebarText != title {
            titlebarText = title
        }
        // Git branch — prefer focused panel's reported branch; fall back to git query
        let focusedDir = focusedPanelId.flatMap { snapPanelDirs[$0] } ?? snapCurrentDir
        let focusedTTY: String? = focusedPanelId.flatMap { snapTTYNames[$0] }
        let hasPanelDir = focusedPanelId != nil && snapPanelDirs[focusedPanelId!] != nil
        #if DEBUG
        if !hasPanelDir || (branchState?.branch ?? "") != titlebarGitBranch {
            dlog("titlebar.update focusedPanel=\(focusedPanelId?.uuidString.prefix(8) ?? "nil") gitBranch=\(branchState?.branch ?? "nil") panelBranches=\(snapPanelBranches.mapValues { $0.branch }) currentDir=\(snapCurrentDir) focusedDir=\(focusedDir) tty=\(focusedTTY ?? "nil") hasPanelDir=\(hasPanelDir) worktreeName=\(snapWorktreeName ?? "nil") hostKey=\(snapHostKey?.description ?? "nil")")
        }
        #endif
        let remoteContext: TitlebarRemoteContext? = focusedPanelId.flatMap { panelId in
            guard let hostKey = (tab.panels[panelId] as? TerminalPanel)?.remoteHostKey else { return nil }
            let location = tab.remotePaneLocations[panelId]
            return TitlebarRemoteContext(
                hostKey: hostKey,
                directory: location.map { ($0.directory as NSString).lastPathComponent } ?? "",
                branch: location?.branch ?? ""
            )
        }
        if titlebarRemote != remoteContext { titlebarRemote = remoteContext }
        if remoteContext != nil, let focusedPanelId {
            tab.scheduleRemotePaneLocationRefresh(panelId: focusedPanelId, reason: .shownInTitlebar)
        }
        if remoteContext != nil {
            // The local lookup would answer for this Mac, and a late answer
            // would overwrite the remote state; outdate any in flight.
            titlebarGitFallbackGeneration &+= 1
        } else if let bs = branchState {
            titlebarGitFallbackGeneration &+= 1
            let branch = bs.branch
            if titlebarGitBranch != branch { titlebarGitBranch = branch }
            let dirty = bs.isDirty
            if titlebarGitDirty != dirty { titlebarGitDirty = dirty }
            let dirtyCount = bs.dirtyFileCount ?? 0
            if titlebarGitDirtyCount != dirtyCount { titlebarGitDirtyCount = dirtyCount }
            if titlebarIsWorktree { titlebarIsWorktree = false }
        } else {
            // Fallback: resolve CWD from TTY if panelDirectories has no entry, then run git
            titlebarGitFallbackGeneration &+= 1
            let fallbackGeneration = titlebarGitFallbackGeneration
            let resolveDir = focusedDir
            let needsTTYResolve = !hasPanelDir && focusedTTY != nil
            let ttyForResolve = focusedTTY
            DispatchQueue.global(qos: .utility).async {
                let dir: String
                if needsTTYResolve, let tty = ttyForResolve,
                   let ttyCwd = Self.queryCWDFromTTY(tty), !ttyCwd.isEmpty {
                    dir = ttyCwd
                } else {
                    dir = resolveDir
                }
                guard !dir.isEmpty else { return }
                Self.titlebarGitSnapshotCache.resolve(directory: dir, load: {
                    let snapshot = Self.queryGitBranch(in: dir)
                    #if DEBUG
                    dlog("titlebar.gitFallback dir=\(dir) branch=\(snapshot.branch) dirty=\(snapshot.isDirty) count=\(snapshot.dirtyCount) isWorktree=\(snapshot.isWorktree) viaTTY=\(needsTTYResolve)")
                    #endif
                    return snapshot
                }) { snapshot in
                    DispatchQueue.main.async {
                        guard self.titlebarGitFallbackGeneration == fallbackGeneration,
                              self.tabManager.selectedTabId == selectedId,
                              let selectedTab = self.tabManager.tabs.first(where: { $0.id == selectedId }),
                              selectedTab.focusedPanelId == focusedPanelId,
                              (focusedPanelId.flatMap { selectedTab.panelDirectories[$0] } ?? selectedTab.currentDirectory) == focusedDir else {
                            return
                        }
                        if self.titlebarGitBranch != snapshot.branch { self.titlebarGitBranch = snapshot.branch }
                        if self.titlebarGitDirty != snapshot.isDirty { self.titlebarGitDirty = snapshot.isDirty }
                        if self.titlebarGitDirtyCount != snapshot.dirtyCount { self.titlebarGitDirtyCount = snapshot.dirtyCount }
                        if self.titlebarIsWorktree != snapshot.isWorktree { self.titlebarIsWorktree = snapshot.isWorktree }
                    }
                }
            }
        }
        let hasWorktree = (snapWorktreeName != nil && !snapWorktreeName!.isEmpty)
            || snapIsInsideWorktree
        if titlebarHasWorktree != hasWorktree { titlebarHasWorktree = hasWorktree }
        let stableName = Self.titlebarStableName(
            customTitle: snapCustomTitle,
            agentTitle: snapAgentTitle,
            worktreeName: snapWorktreeName,
            directory: snapCurrentDir
        )
        if titlebarStableName != stableName { titlebarStableName = stableName }
        let dirBase = (snapCurrentDir as NSString).lastPathComponent
        if titlebarDirBasename != dirBase { titlebarDirBasename = dirBase }

        // Remote pane host chip — "keys go to a remote host" signal,
        // same identity color as the sidebar row and the tab's host chip.
        if titlebarHostKey != snapHostKey { titlebarHostKey = snapHostKey }

        // How loaded that host is. A dictionary lookup of an
        // already-formatted string; the store returns nothing once a
        // sample ages out, so a dead link empties the field rather than
        // freezing on its last reading.
        let hostStats = snapHostKey.flatMap { PeerHostStatsStore.shared.stats(for: $0)?.groups } ?? []
        if titlebarHostStats != hostStats { titlebarHostStats = hostStats }

        // Listening ports
        let ports = snapListeningPorts
        if titlebarPorts != ports { titlebarPorts = ports }

        // Session time
        if titlebarSessionStart != snapCreatedAt { titlebarSessionStart = snapCreatedAt }

        // Tag
        let snapTag = tab.tag
        if titlebarTag != snapTag { titlebarTag = snapTag }

        // Dashboard port
        let dashPort: Int? = daemonService?.isDashboardEnabled == true ? daemonService?.dashboardPort : nil
        if titlebarDashboardPort != dashPort { titlebarDashboardPort = dashPort }

        // Worktree count — re-use the snapshot directory; don't go
        // back through the @Published getter on a background queue.
        let daemon = self.daemonService
        let cwdForWorktree = snapCurrentDir
        DispatchQueue.global(qos: .utility).async {
            Self.titlebarWorktreeCountCache.resolve(directory: cwdForWorktree, load: {
                guard let repoPath = daemon?.findGitRoot(from: cwdForWorktree), !repoPath.isEmpty else {
                    return 0
                }
                return daemon?.listWorktrees(repoPath: repoPath).count ?? 0
            }) { count in
                DispatchQueue.main.async {
                    guard self.tabManager.selectedTabId == selectedId,
                          self.tabManager.selectedWorkspace?.currentDirectory == cwdForWorktree else {
                        return
                    }
                    if self.titlebarWorktreeCount != count { self.titlebarWorktreeCount = count }
                }
            }
        }

        // Breadcrumb only when the synchronous body went slow enough
        // to be sampler-visible (>50ms). Routine fast updates emit no
        // breadcrumb so the 100-entry ring buffer stays useful for
        // user-action context rather than getting flooded by the 3s
        // periodic refresh.
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - updateStart) * 1000
        if elapsedMs > 50 {
            sentryBreadcrumb(
                "titlebar.update.slow",
                category: "ui",
                data: [
                    "elapsed_ms": Int(elapsedMs),
                    "has_worktree": hasWorktree,
                    "branch_present": branchState != nil
                ]
            )
        }
    }

    private static func queryGitBranch(in directory: String) -> TitlebarGitSnapshot {
        let statusProcess = Process()
        statusProcess.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        statusProcess.arguments = ["status", "--porcelain=v2", "--branch"]
        statusProcess.currentDirectoryURL = URL(fileURLWithPath: directory)
        let statusPipe = Pipe()
        statusProcess.standardOutput = statusPipe
        statusProcess.standardError = FileHandle.nullDevice
        do {
            try statusProcess.run()
        } catch { return TitlebarGitSnapshot(branch: "", isDirty: false, dirtyCount: 0, isWorktree: false) }
        let statusData = statusPipe.fileHandleForReading.readDataToEndOfFile()
        statusProcess.waitUntilExit()
        guard statusProcess.terminationStatus == 0,
              let status = parseTitlebarGitStatusPorcelainV2(String(data: statusData, encoding: .utf8) ?? "") else {
            return TitlebarGitSnapshot(branch: "", isDirty: false, dirtyCount: 0, isWorktree: false)
        }

        // Detect worktree: git-dir != git-common-dir means we're in a worktree
        var isWorktree = false
        let gitDirProcess = Process()
        gitDirProcess.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        gitDirProcess.arguments = ["rev-parse", "--git-dir", "--git-common-dir"]
        gitDirProcess.currentDirectoryURL = URL(fileURLWithPath: directory)
        let gitDirPipe = Pipe()
        gitDirProcess.standardOutput = gitDirPipe
        gitDirProcess.standardError = FileHandle.nullDevice
        do {
            try gitDirProcess.run()
            gitDirProcess.waitUntilExit()
            let gitDirData = gitDirPipe.fileHandleForReading.readDataToEndOfFile()
            let lines = (String(data: gitDirData, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "\n")
            if lines.count >= 2 {
                let gitDir = lines[0].trimmingCharacters(in: .whitespaces)
                let commonDir = lines[1].trimmingCharacters(in: .whitespaces)
                isWorktree = gitDir != commonDir
            }
        } catch {}

        return TitlebarGitSnapshot(
            branch: status.branch,
            isDirty: status.dirtyCount > 0,
            dirtyCount: status.dirtyCount,
            isWorktree: isWorktree
        )
    }

    /// Resolve the CWD of the foreground process on a given TTY.
    /// Runs `ps` to find PIDs, then `lsof` to get the CWD of the last (deepest) process.
    private static func queryCWDFromTTY(_ tty: String) -> String? {
        // 1. Get all PIDs on this TTY
        let psProcess = Process()
        psProcess.executableURL = URL(fileURLWithPath: "/bin/ps")
        psProcess.arguments = ["-t", tty, "-o", "pid="]
        let psPipe = Pipe()
        psProcess.standardOutput = psPipe
        psProcess.standardError = FileHandle.nullDevice
        do { try psProcess.run(); psProcess.waitUntilExit() } catch { return nil }
        let psData = psPipe.fileHandleForReading.readDataToEndOfFile()
        let psOutput = String(data: psData, encoding: .utf8) ?? ""
        let pids = psOutput.split(separator: "\n")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !pids.isEmpty else { return nil }

        // 2. Get CWD of all PIDs via lsof, take the last one (deepest child)
        let pidsCsv = pids.map(String.init).joined(separator: ",")
        let lsofProcess = Process()
        lsofProcess.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsofProcess.arguments = ["-a", "-d", "cwd", "-p", pidsCsv, "-Fn"]
        let lsofPipe = Pipe()
        lsofProcess.standardOutput = lsofPipe
        lsofProcess.standardError = FileHandle.nullDevice
        do { try lsofProcess.run(); lsofProcess.waitUntilExit() } catch { return nil }
        let lsofData = lsofPipe.fileHandleForReading.readDataToEndOfFile()
        let lsofOutput = String(data: lsofData, encoding: .utf8) ?? ""

        // Parse lsof -Fn: lines starting with 'n' contain the path
        var lastCwd: String?
        for line in lsofOutput.split(separator: "\n") {
            if line.hasPrefix("n") {
                lastCwd = String(line.dropFirst())
            }
        }
        return lastCwd
    }

    private func scheduleTitlebarTextRefresh() {
        titlebarTextUpdateCoalescer.signal {
            updateTitlebarText()
        }
    }

    private func scheduleTitlebarThemeRefresh(
        reason: String,
        backgroundEventId: UInt64? = nil,
        backgroundSource: String? = nil,
        notificationPayloadHex: String? = nil
    ) {
        let previousGeneration = titlebarThemeGeneration
        titlebarThemeGeneration &+= 1
        configProvider?.logBackgroundIfEnabled(
            "titlebar theme refresh scheduled reason=\(reason) event=\(backgroundEventId.map(String.init) ?? "nil") source=\(backgroundSource ?? "nil") payload=\(notificationPayloadHex ?? "nil") previousGeneration=\(previousGeneration) generation=\(titlebarThemeGeneration) appBg=\(configProvider?.defaultBackgroundColor.hexString() ?? "nil") appOpacity=\(String(format: "%.3f", configProvider?.defaultBackgroundOpacity ?? 0))"
        )
    }

    private func scheduleTitlebarThemeRefreshFromWorkspace(
        workspaceId: UUID,
        reason: String,
        backgroundEventId: UInt64?,
        backgroundSource: String?,
        notificationPayloadHex: String?
    ) {
        guard tabManager.selectedTabId == workspaceId else {
            configProvider?.logBackgroundIfEnabled(
                "titlebar theme refresh skipped workspace=\(workspaceId.uuidString) selected=\(tabManager.selectedTabId?.uuidString ?? "nil") reason=\(reason)"
            )
            return
        }

        scheduleTitlebarThemeRefresh(
            reason: reason,
            backgroundEventId: backgroundEventId,
            backgroundSource: backgroundSource,
            notificationPayloadHex: notificationPayloadHex
        )
    }

    private var focusedDirectory: String? {
        guard let selectedId = tabManager.selectedTabId,
              let tab = tabManager.tabs.first(where: { $0.id == selectedId }) else {
            return nil
        }
        // Use focused panel's directory if available
        if let focusedPanelId = tab.focusedPanelId,
           let panelDir = tab.panelDirectories[focusedPanelId] {
            let trimmed = panelDir.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        let dir = tab.currentDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return dir.isEmpty ? nil : dir
    }

    @ViewBuilder
    private var contentAndSidebarLayout: some View {
        if sidebarBlendMode == SidebarBlendModeOption.withinWindow.rawValue {
            // Overlay mode: terminal extends full width, sidebar on top
            // This allows withinWindow blur to see the terminal content
            ZStack(alignment: .leading) {
                terminalContentWithReviewBoard
                    .padding(.leading, sidebarState.isVisible ? sidebarWidth : 0)
                if sidebarState.isVisible {
                    sidebarView
                }
            }
            .overlay(alignment: .leading) {
                if sidebarState.isVisible {
                    sidebarResizerOverlay
                        .zIndex(1000)
                }
            }
            .onPreferenceChange(SidebarOverlayWidthPreferenceKey.self) { width in
                guard width > 0 else { return }
                clampSidebarWidthIfNeeded(availableWidth: width)
            }
        } else {
            // Standard HStack mode for behindWindow blur
            HStack(spacing: 0) {
                if sidebarState.isVisible {
                    sidebarView
                }
                terminalContentWithReviewBoard
            }
            .overlay(alignment: .leading) {
                if sidebarState.isVisible {
                    sidebarResizerOverlay
                        .zIndex(1000)
                }
            }
            .onPreferenceChange(SidebarOverlayWidthPreferenceKey.self) { width in
                guard width > 0 else { return }
                clampSidebarWidthIfNeeded(availableWidth: width)
            }
        }
    }

    var body: some View {
        var view = AnyView(
            VStack(spacing: 0) {
                contentAndSidebarLayout
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .overlay(alignment: .topLeading) {
                        if isFullScreen && sidebarState.isVisible {
                            fullscreenControls
                                .padding(.leading, 10)
                                .padding(.top, 4)
                        }
                    }
                // Status bar removed — version now shown in titlebar right info.
            }
            .frame(minWidth: 800, minHeight: 600)
                .background(Color.clear)
                .sheet(isPresented: Binding(
                    get: { !hideWelcomeScreen },
                    set: { if !$0 { hideWelcomeScreen = true } }
                )) {
                    WelcomeView(onGetStarted: {
                        hideWelcomeScreen = true
                    })
                    .frame(width: 560, height: 560)
                }
        )

        view = AnyView(view.onAppear {
            tabManager.applyWindowBackgroundForSelectedTab()
            reconcileMountedWorkspaceIds()
            previousSelectedWorkspaceId = tabManager.selectedTabId
            installSidebarResizerPointerMonitorIfNeeded()
            if selectedTabIds.isEmpty, let selectedId = tabManager.selectedTabId {
                selectedTabIds = [selectedId]
                lastSidebarSelectionIndex = tabManager.tabs.firstIndex { $0.id == selectedId }
            }
            updateTitlebarText()
            reviewBoardWidth = ReviewBoardSettings.loadWidth()
            let coordinator = reviewBoardCoordinator ?? ReviewBoardCoordinatorService.shared
            coordinator.startIfNeeded()
            ClaudeTranscriptBackgroundWatcher.shared.startIfNeeded()
            CodexPaneBackgroundWatcher.shared.startIfNeeded()
            CursorPaneBackgroundWatcher.shared.startIfNeeded()
            AgyPaneBackgroundWatcher.shared.startIfNeeded()
            RemoteClaudePaneBackgroundWatcher.shared.startIfNeeded()
            RemoteAgentPaneBackgroundWatcher.shared.startIfNeeded()
            reviewBoardViewModel.setPresented(isReviewBoardShowing)
            reviewBoardViewModel.setSnapshotProvider {
                coordinator.providerSnapshot()
            }
            // The reviewer's name is what the coordinator records on the merge
            // queue entry, and it has no notion of accounts — the login name
            // is the only thing here that identifies a person.
            let reviewer = NSUserName()
            reviewBoardViewModel.setActions(ReviewBoardActions(
                review: { await coordinator.review(task: $0) },
                approve: { try await coordinator.approve($0, reviewer: reviewer) },
                reject: { try await coordinator.reject($0, reviewer: reviewer, reason: $1) }
            ))
            let manager = tabManager
            reviewBoardViewModel.setActiveTeamProvider { [weak manager] in
                guard let manager else { return nil }
                return Self.reviewBoardTeamName(forWorkspace: manager.selectedTabId)
            }
            reviewBoardViewModel.setActiveTeam(Self.reviewBoardTeamName(forWorkspace: manager.selectedTabId))
            reviewBoardViewModel.setTerminalPaneProvider { [weak manager] scope in
                guard let manager else { return [] }
                return Self.reviewBoardTerminalPanes(manager: manager, scope: scope)
            }
            reviewBoardViewModel.setRemoteContextProvider { [weak manager] in
                guard let manager else { return nil }
                return Self.reviewBoardRemoteContext(forWorkspace: manager.selectedTabId)
            }
            reviewBoardViewModel.refreshIfPresented()
        })

        view = AnyView(view.onChange(of: tabManager.selectedTabId) { _, newValue in
#if DEBUG
            if let snapshot = tabManager.debugCurrentWorkspaceSwitchSnapshot() {
                let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
                dlog(
                    "ws.view.selectedChange id=\(snapshot.id) dt=\(debugMsText(dtMs)) selected=\(debugShortWorkspaceId(newValue))"
                )
            } else {
                dlog("ws.view.selectedChange id=none selected=\(debugShortWorkspaceId(newValue))")
            }
#endif
            tabManager.applyWindowBackgroundForSelectedTab()
            startWorkspaceHandoffIfNeeded(newSelectedId: newValue)
            reconcileMountedWorkspaceIds(selectedId: newValue)
            // The board's work-distribution section edits one Project, so it
            // follows the workspace on screen rather than guessing from a task
            // list that is empty exactly when the setting matters most.
            reviewBoardViewModel.setActiveTeam(Self.reviewBoardTeamName(forWorkspace: newValue))
            reviewBoardViewModel.workspaceSelectionDidChange()
            guard let newValue else { return }
            if selectedTabIds.count <= 1 {
                selectedTabIds = [newValue]
                lastSidebarSelectionIndex = tabManager.tabs.firstIndex { $0.id == newValue }
            }
            updateTitlebarText()
        })

        view = AnyView(view.onChange(of: tabManager.isWorkspaceCycleHot) { _, _ in
#if DEBUG
            if let snapshot = tabManager.debugCurrentWorkspaceSwitchSnapshot() {
                let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
                dlog(
                    "ws.view.hotChange id=\(snapshot.id) dt=\(debugMsText(dtMs)) hot=\(tabManager.isWorkspaceCycleHot ? 1 : 0)"
                )
            } else {
                dlog("ws.view.hotChange id=none hot=\(tabManager.isWorkspaceCycleHot ? 1 : 0)")
            }
#endif
            reconcileMountedWorkspaceIds()
        })

        view = AnyView(view.onChange(of: retiringWorkspaceId) { _, _ in
            reconcileMountedWorkspaceIds()
        })

        // A peer-created workspace is pinned from outside the view, so nothing
        // else in this body would notice it needs mounting.
        view = AnyView(view.onChange(of: tabManager.surfaceRealizationPins) { _, _ in
            reconcileMountedWorkspaceIds()
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .ghosttyDidSetTitle)) { notification in
            guard let tabId = notification.userInfo?[GhosttyNotificationKey.tabId] as? UUID,
                  tabId == tabManager.selectedTabId else { return }
            scheduleTitlebarTextRefresh()
        })

        // The titlebar's own tick skips an inactive app, and a remote host
        // answers on its own schedule; redraw when it does.
        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .remotePaneLocationDidChange)) { notification in
            guard (notification.object as? Workspace)?.id == tabManager.selectedTabId else { return }
            scheduleTitlebarTextRefresh()
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .ghosttyDidFocusTab)) { _ in
            sidebarSelectionState.selection = .tabs
            scheduleTitlebarTextRefresh()
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .ghosttyDidFocusSurface)) { notification in
            guard let tabId = notification.userInfo?[GhosttyNotificationKey.tabId] as? UUID,
                  tabId == tabManager.selectedTabId else { return }
            completeWorkspaceHandoffIfNeeded(focusedTabId: tabId, reason: "focus")
            scheduleTitlebarTextRefresh()
        })

        // Periodically refresh titlebar git branch + directory (3s interval).
        //
        // Skip when the app isn't active — the titlebar isn't visible
        // and TimerPublisher firing into a background app while
        // foreground/background transitions churn SwiftUI was the root
        // cause of the App Hang sentry events (TERM-MESH-1K, 1N): the
        // 3s tick walked the selected workspace's @Published keypaths
        // (gitBranch, worktreeName, …) on the main thread while the
        // OS was already serializing access via swift_beginAccess /
        // AccessSet, pushing the sampler past the 2000ms hang
        // threshold. Routing through `scheduleTitlebarTextRefresh()`
        // also coalesces with focus / selectTab / ghosttyDidSetTitle
        // pushes so the periodic tick is a no-op when nothing changed.
        view = AnyView(view.onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
            guard NSApp?.isActive == true else {
                sentryBreadcrumb("titlebar.update.skip",
                                 category: "ui",
                                 data: ["reason": "app-inactive"])
                return
            }
            scheduleTitlebarTextRefresh()
        })

        view = AnyView(view.onChange(of: titlebarThemeGeneration) { [configProvider] oldValue, newValue in
            configProvider?.logBackgroundIfEnabled(
                "titlebar theme refresh applied oldGeneration=\(oldValue) generation=\(newValue) appBg=\(configProvider?.defaultBackgroundColor.hexString() ?? "nil") appOpacity=\(String(format: "%.3f", configProvider?.defaultBackgroundOpacity ?? 0))"
            )
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .ghosttyDidBecomeFirstResponderSurface)) { notification in
            guard let tabId = notification.userInfo?[GhosttyNotificationKey.tabId] as? UUID,
                  tabId == tabManager.selectedTabId else { return }
            completeWorkspaceHandoffIfNeeded(focusedTabId: tabId, reason: "first_responder")
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .browserDidBecomeFirstResponderWebView)) { notification in
            guard let webView = notification.object as? WKWebView,
                  let selectedTabId = tabManager.selectedTabId,
                  let selectedWorkspace = tabManager.selectedWorkspace,
                  let focusedPanelId = selectedWorkspace.focusedPanelId,
                  let focusedBrowser = selectedWorkspace.browserPanel(for: focusedPanelId),
                  focusedBrowser.webView === webView else { return }
            completeWorkspaceHandoffIfNeeded(focusedTabId: selectedTabId, reason: "browser_first_responder")
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .browserDidFocusAddressBar)) { notification in
            guard let panelId = notification.object as? UUID,
                  let selectedTabId = tabManager.selectedTabId,
                  let selectedWorkspace = tabManager.selectedWorkspace,
                  selectedWorkspace.focusedPanelId == panelId,
                  selectedWorkspace.browserPanel(for: panelId) != nil else { return }
            completeWorkspaceHandoffIfNeeded(focusedTabId: selectedTabId, reason: "browser_address_bar")
        })

        // Keyed on the id list because `Workspace` is not Equatable — and because
        // membership plus order is all this closure reacts to. Unlike the former
        // `$tabs` publisher, which fired in `willSet` and left `tabManager.tabs`
        // holding the old array, `onChange` runs after the mutation, so the
        // reconcile no longer has to be handed the new array explicitly.
        //
        // `initial: true` reproduces the value the `@Published` publisher emitted
        // to every new subscriber. `onAppear` covers the reconcile and the empty
        // seed, but not the two cleanups below it — filtering ids of workspaces
        // that went away, and clamping a now out-of-range sidebar index — so on a
        // re-appear those would otherwise stay stale until the next tabs change.
        view = AnyView(view.onChange(of: tabManager.tabs.map(\.id), initial: true) { _, tabIds in
            let existingIds = Set(tabIds)
            if let retiringWorkspaceId, !existingIds.contains(retiringWorkspaceId) {
                self.retiringWorkspaceId = nil
                workspaceHandoffFallbackTask?.cancel()
                workspaceHandoffFallbackTask = nil
            }
            if let previousSelectedWorkspaceId, !existingIds.contains(previousSelectedWorkspaceId) {
                self.previousSelectedWorkspaceId = tabManager.selectedTabId
            }
            reconcileMountedWorkspaceIds()
            selectedTabIds = selectedTabIds.filter { existingIds.contains($0) }
            if selectedTabIds.isEmpty, let selectedId = tabManager.selectedTabId {
                selectedTabIds = [selectedId]
            }
            if let lastIndex = lastSidebarSelectionIndex, lastIndex >= tabIds.count {
                if let selectedId = tabManager.selectedTabId {
                    lastSidebarSelectionIndex = tabIds.firstIndex(of: selectedId)
                } else {
                    lastSidebarSelectionIndex = nil
                }
            }
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: SidebarDragLifecycleNotification.stateDidChange)) { notification in
            let tabId = SidebarDragLifecycleNotification.tabId(from: notification)
            sidebarDraggedTabId = tabId
#if DEBUG
            dlog(
                "sidebar.dragState.content tab=\(debugShortWorkspaceId(tabId)) " +
                "reason=\(SidebarDragLifecycleNotification.reason(from: notification))"
            )
#endif
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPaletteToggleRequested)) { notification in
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            toggleCommandPalette()
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPaletteRequested)) { notification in
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            openCommandPaletteCommands()
        })

        // Debug/e2e probe: set the palette query programmatically. Synthetic
        // debug.type cannot reach the palette's SwiftUI field (it inserts into
        // the window's AppKit first responder, which stays on the terminal),
        // so socket-driven tests exercise the real filter pipeline through the
        // same binding the user's typing feeds.
        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPaletteSetQueryRequested)) { notification in
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            guard isCommandPalettePresented else { return }
            commandPaletteQuery = (notification.userInfo?["query"] as? String) ?? ""
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPaletteSwitcherRequested)) { notification in
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            openCommandPaletteSwitcher()
            if isCommandPalettePresented,
               let scope = notification.userInfo?[SidebarDetachedShellsBanner.hostScopeKey] as? String {
                setCommandPaletteSwitcherHostScope(scope)
            }
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPalettePeersRequested)) { notification in
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            openCommandPalettePeers()
        })

        // Republish the palette when peer state moves under it.
        //
        // Deliberately unguarded. Gating this on "the palette is open showing
        // peers" is self-defeating: the closure captures whatever this body
        // last saw, and the case that needs the bump is exactly the one where
        // the body has not re-run — so the guard reads a stale `false`,
        // returns early, and nothing ever re-renders to refresh the guard. A
        // counter increment is cheap, and peer state moves rarely (connect,
        // disconnect, roster arrival), so the unconditional version costs
        // little and cannot deadlock itself.
        view = AnyView(view.onReceive(RemoteHostStore.shared.objectWillChange) { _ in
            peerStoreRevision &+= 1
            // objectWillChange fires before the store changes; read it after.
            DispatchQueue.main.async {
                CommandPaletteAgentDirectory.shared.update(hosts: Self.commandPaletteAgentHostSnapshots())
            }
        })
        // Opening the palette reads the local agents itself; this only keeps
        // an open palette current, and `$teams` fires before the change lands.
        view = AnyView(view.onReceive(TeamOrchestrator.shared.$teams) { _ in
            guard isCommandPalettePresented else { return }
            DispatchQueue.main.async { CommandPaletteAgentDirectory.shared.refreshLocal() }
        })
        view = AnyView(view.onReceive(CommandPaletteAgentDirectory.shared.$revision) { _ in
            peerStoreRevision &+= 1
        })
        view = AnyView(view.onReceive(DetachedShellStore.shared.$groups) { _ in
            peerStoreRevision &+= 1
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .reviewBoardTaskSelected)) { notification in
            reviewBoardViewModel.refresh()
            if let taskID = notification.userInfo?["task_id"] as? String {
                reviewBoardViewModel.selectTask(id: ReviewBoardText.safeIdentifier(taskID))
            }
            if isReviewBoardEnabled {
                isReviewBoardClosed = false
            }
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .reviewBoardToggleRequested)) { notification in
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: notification.object as? NSWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            toggleReviewBoard()
        })

        #if DEBUG
        // Windows start with the board closed, so the socket that picks a tab
        // has to open it first; the panel takes the tab on the next request.
        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .debugReviewBoardSelectTab)) { _ in
            if isReviewBoardEnabled {
                isReviewBoardClosed = false
            }
        })
        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .debugReviewBoardClose)) { _ in
            isReviewBoardClosed = true
        })
        #endif

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .reviewBoardSnapshotDidChange)) { _ in
            reviewBoardViewModel.refreshIfPresented()
        })

        view = AnyView(view.onChange(of: isReviewBoardEnabled) { _ in
            (reviewBoardCoordinator ?? ReviewBoardCoordinatorService.shared).startIfNeeded()
            reviewBoardViewModel.refreshIfPresented()
        })

        view = AnyView(view.onChange(of: isReviewBoardShowing) { _, showing in
            reviewBoardViewModel.setPresented(showing)
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .worktreeWorkspaceRequested)) { notification in
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            createWorktreeWorkspace()
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPaletteRenameTabRequested)) { notification in
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            openCommandPaletteRenameTabInput()
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPaletteSwitcherKey)) { notification in
            guard isCommandPalettePresented else { return }
            guard let request = notification.userInfo?["request"] as? CommandPaletteSwitcherKeyRequest else { return }
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: notification.object as? NSWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            let result: BackportKeyPressResult
            switch request.key {
            case .left: result = handleCommandPaletteSwitcherHorizontalKey(forward: false)
            case .right: result = handleCommandPaletteSwitcherHorizontalKey(forward: true)
            case .deleteBackward: result = handleCommandPaletteSwitcherDeleteKey()
            case .bringHere: result = handleCommandPaletteBringHereKey()
            }
            request.handled = result == .handled
        })
        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPaletteMoveSelection)) { notification in
            guard isCommandPalettePresented else { return }
            guard case .commands = commandPaletteMode else { return }
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            guard let delta = notification.userInfo?["delta"] as? Int, delta != 0 else { return }
            moveCommandPaletteSelection(by: delta)
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPaletteRenameInputInteractionRequested)) { notification in
            guard isCommandPalettePresented else { return }
            guard case .renameInput = commandPaletteMode else { return }
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            handleCommandPaletteRenameInputInteraction()
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: .commandPaletteRenameInputDeleteBackwardRequested)) { notification in
            guard isCommandPalettePresented else { return }
            guard case .renameInput = commandPaletteMode else { return }
            let requestedWindow = notification.object as? NSWindow
            guard Self.shouldHandleCommandPaletteRequest(
                observedWindow: observedWindow,
                requestedWindow: requestedWindow,
                keyWindow: NSApp.keyWindow,
                mainWindow: NSApp.mainWindow
            ) else { return }
            _ = handleCommandPaletteRenameDeleteBackward(modifiers: [])
        })

        view = AnyView(view.background(WindowAccessor(dedupeByWindow: false) { window in
            MainActor.assumeIsolated {
                let overlayController = commandPaletteWindowOverlayController(for: window)
                _ = peerStoreRevision  // read so this closure re-runs when peer state moves
                overlayController.update(rootView: AnyView(commandPaletteOverlay), isVisible: isCommandPalettePresented)
            }
        }))

        view = AnyView(view.onChange(of: bgGlassTintHex) { _, _ in
            updateWindowGlassTint()
        })

        view = AnyView(view.onChange(of: bgGlassTintOpacity) { _, _ in
            updateWindowGlassTint()
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { notification in
            guard let window = notification.object as? NSWindow,
                  window === observedWindow else { return }
            isFullScreen = true
            setTitlebarControlsHidden(true, in: window)
            AppDelegate.shared?.fullscreenControlsViewModel = fullscreenControlsViewModel
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { notification in
            guard let window = notification.object as? NSWindow,
                  window === observedWindow else { return }
            isFullScreen = false
            setTitlebarControlsHidden(false, in: window)
            AppDelegate.shared?.fullscreenControlsViewModel = nil
        })

        view = AnyView(view.onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { notification in
            guard let window = notification.object as? NSWindow,
                  window === observedWindow else { return }
            clampSidebarWidthIfNeeded(availableWidth: window.contentView?.bounds.width ?? window.contentLayoutRect.width)
            updateSidebarResizerBandState()
        })

        view = AnyView(view.onChange(of: sidebarWidth) { _, _ in
            updateSidebarResizerBandState()
        })

        view = AnyView(view.onChange(of: sidebarState.isVisible) { _, _ in
            updateSidebarResizerBandState()
        })

        view = AnyView(view.onChange(of: panePaddingX) { _, _ in
            // Ghostty owns the side padding. It applies a new value to
            // terminals created after the reload; open ones keep theirs.
            GhosttyApp.shared.reloadConfiguration(source: "settings.panePaddingSides")
        })

        view = AnyView(view.onChange(of: panePaddingTop) { _, _ in
            for workspace in tabManager.tabs { workspace.applyPanePadding() }
        })

        view = AnyView(view.onChange(of: panePaddingBottom) { _, _ in
            for workspace in tabManager.tabs { workspace.applyPanePadding() }
        })

        view = AnyView(view.onChange(of: paneCardGap) { _, _ in
            let gap = PaneGapSettings.clamped(paneCardGap)
            for workspace in tabManager.tabs {
                workspace.applyCardGap(gap)
            }
        })

        view = AnyView(view.onChange(of: paneFocusedTitleBold) { _, _ in
            for workspace in tabManager.tabs {
                workspace.applyFocusedTitleEmphasis(paneFocusedTitleBold)
            }
        })

        view = AnyView(view.onChange(of: paneFocusedTopHighlight) { _, _ in
            for workspace in tabManager.tabs {
                workspace.applyFocusedTopHighlight(paneFocusedTopHighlight)
            }
        })

        view = AnyView(view.onChange(of: paneTransitionAnimations) { _, _ in
            for workspace in tabManager.tabs {
                workspace.applyPaneTransitionAnimations(paneTransitionAnimations)
            }
        })

        view = AnyView(view.onChange(of: paneTransitionAnimationDuration) { _, _ in
            let duration = PaneTransitionAnimationSettings.clampedDuration(paneTransitionAnimationDuration)
            for workspace in tabManager.tabs {
                workspace.applyPaneTransitionDuration(duration)
            }
        })

        view = AnyView(view.ignoresSafeArea())

        view = AnyView(view.onDisappear {
            removeSidebarResizerPointerMonitor()
            reviewBoardViewModel.setPresented(false)
        })

        view = AnyView(view.background(WindowAccessor { [sidebarBlendMode, bgGlassEnabled, bgGlassTintHex, bgGlassTintOpacity] window in
            window.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
            window.titlebarAppearsTransparent = true
            // Do not make the entire background draggable; it interferes with drag gestures
            // like sidebar tab reordering in multi-window mode.
            window.isMovableByWindowBackground = false
            // Let the system titlebar handle window dragging (Warp-style flush layout).
            window.isMovable = true
            window.styleMask.insert(.fullSizeContentView)

            // Prevent NSHostingView from shrinking the window when appearance
            // changes (dark/light toggle). macOS 13+ default sizingOptions include
            // .preferredContentSize which causes the hosting view to report
            // preferred size (800×600) during re-layout, shrinking the window.
            if #available(macOS 13.0, *) {
                (window.contentView as? HostingViewSizingControl)?.disableSizingOptions()
            }
            window.minSize = NSSize(width: 800, height: 600)

            // Track this window for fullscreen notifications
            if observedWindow !== window {
                DispatchQueue.main.async {
                    observedWindow = window
                    isFullScreen = window.styleMask.contains(.fullScreen)
                    clampSidebarWidthIfNeeded(availableWidth: window.contentView?.bounds.width ?? window.contentLayoutRect.width)
                    syncCommandPaletteDebugStateForObservedWindow()
                    installSidebarResizerPointerMonitorIfNeeded()
                    updateSidebarResizerBandState()
                }
            }

            // Keep content below the titlebar so drags on Bonsplit's tab bar don't
            // get interpreted as window drags.
            let computedTitlebarHeight = window.frame.height - window.contentLayoutRect.height
            let nextPadding = max(28, min(72, computedTitlebarHeight))
            if abs(titlebarPadding - nextPadding) > 0.5 {
                DispatchQueue.main.async {
                    titlebarPadding = nextPadding
                }
            }
#if DEBUG
            if termMeshEnv("UI_TEST_MODE") == "1" {
                UpdateLogStore.shared.append("ui test window accessor: id=\(windowIdentifier) visible=\(window.isVisible)")
            }
#endif
            // Background glass: skip on macOS 26+ where NSGlassEffectView can cause blank
            // or incorrectly tinted SwiftUI content. Keep native window rendering there so
            // Ghostty theme colors remain authoritative.
            if sidebarBlendMode == SidebarBlendModeOption.behindWindow.rawValue
                && bgGlassEnabled
                && !WindowGlassEffect.isAvailable {
                window.isOpaque = false
                window.backgroundColor = .clear
                // Configure contentView and all subviews for transparency
                if let contentView = window.contentView {
                    contentView.wantsLayer = true
                    contentView.layer?.backgroundColor = NSColor.clear.cgColor
                    contentView.layer?.isOpaque = false
                    // Make SwiftUI hosting view transparent
                    for subview in contentView.subviews {
                        subview.wantsLayer = true
                        subview.layer?.backgroundColor = NSColor.clear.cgColor
                        subview.layer?.isOpaque = false
                    }
                }
                // Apply liquid glass effect to the window with tint from settings
                let tintColor = (NSColor(hex: bgGlassTintHex) ?? .black).withAlphaComponent(bgGlassTintOpacity)
                WindowGlassEffect.apply(to: window, tintColor: tintColor)
            }
            AppDelegate.shared?.attachUpdateAccessory(to: window)
            AppDelegate.shared?.applyWindowDecorations(to: window)
            AppDelegate.shared?.registerMainWindow(
                window,
                windowId: windowId,
                tabManager: tabManager,
                sidebarState: sidebarState,
                sidebarSelectionState: sidebarSelectionState
            )
            installFileDropOverlay(on: window, tabManager: tabManager)
        }))

        return view
    }

    private func reconcileMountedWorkspaceIds(tabs: [Workspace]? = nil, selectedId: UUID? = nil) {
        let currentTabs = tabs ?? tabManager.tabs
        let orderedTabIds = currentTabs.map { $0.id }
        let effectiveSelectedId = selectedId ?? tabManager.selectedTabId
        let handoffPinnedIds = retiringWorkspaceId.map { Set([ $0 ]) } ?? []
        // Realization pins ride the same retention slot as a handoff pin, but
        // they are not a handoff: `shouldKeepHandoffPair` must keep reading
        // only the retiring workspace, or a peer creating a workspace mid-cycle
        // would silently change the cycling mount budget.
        let pinnedIds = handoffPinnedIds.union(tabManager.surfaceRealizationPins)
        let isCycleHot = tabManager.isWorkspaceCycleHot
        let shouldKeepHandoffPair = isCycleHot && !handoffPinnedIds.isEmpty
        let baseMaxMounted = shouldKeepHandoffPair
            ? WorkspaceMountPolicy.maxMountedWorkspacesDuringCycle
            : WorkspaceMountPolicy.maxMountedWorkspaces
        let selectedCount = effectiveSelectedId == nil ? 0 : 1
        let maxMounted = max(baseMaxMounted, selectedCount + pinnedIds.count)
        let previousMountedIds = mountedWorkspaceIds
        mountedWorkspaceIds = WorkspaceMountPolicy.nextMountedWorkspaceIds(
            current: mountedWorkspaceIds,
            selected: effectiveSelectedId,
            pinnedIds: pinnedIds,
            orderedTabIds: orderedTabIds,
            isCycleHot: isCycleHot,
            maxMounted: maxMounted
        )
        if mountedWorkspaceIds.count != previousMountedIds.count {
            LayoutHangDiagnostics.noteMountedWorkspaceCount(mountedWorkspaceIds.count, for: tabManager)
        }
#if DEBUG
        if mountedWorkspaceIds != previousMountedIds {
            let added = mountedWorkspaceIds.filter { !previousMountedIds.contains($0) }
            let removed = previousMountedIds.filter { !mountedWorkspaceIds.contains($0) }
            if let snapshot = tabManager.debugCurrentWorkspaceSwitchSnapshot() {
                let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
                dlog(
                    "ws.mount.reconcile id=\(snapshot.id) dt=\(debugMsText(dtMs)) hot=\(isCycleHot ? 1 : 0) " +
                    "selected=\(debugShortWorkspaceId(effectiveSelectedId)) " +
                    "mounted=\(debugShortWorkspaceIds(mountedWorkspaceIds)) " +
                    "added=\(debugShortWorkspaceIds(added)) removed=\(debugShortWorkspaceIds(removed))"
                )
            } else {
                dlog(
                    "ws.mount.reconcile id=none hot=\(isCycleHot ? 1 : 0) selected=\(debugShortWorkspaceId(effectiveSelectedId)) " +
                    "mounted=\(debugShortWorkspaceIds(mountedWorkspaceIds))"
                )
            }
        }
#endif
    }

    private func addTab() {
        tabManager.addTab()
        sidebarSelectionState.selection = .tabs
    }

    private func updateWindowGlassTint() {
        // Find this view's main window by identifier (keyWindow might be a debug panel/settings).
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == windowIdentifier }) else { return }
        let tintColor = (NSColor(hex: bgGlassTintHex) ?? .black).withAlphaComponent(bgGlassTintOpacity)
        WindowGlassEffect.updateTint(to: window, color: tintColor)
    }

    private func setTitlebarControlsHidden(_ hidden: Bool, in window: NSWindow) {
        let controlsId = NSUserInterfaceItemIdentifier("term-mesh.titlebarControls")
        for accessory in window.titlebarAccessoryViewControllers {
            if accessory.view.identifier == controlsId {
                accessory.isHidden = hidden
                accessory.view.alphaValue = hidden ? 0 : 1
            }
        }
    }

    private func startWorkspaceHandoffIfNeeded(newSelectedId: UUID?) {
        let oldSelectedId = previousSelectedWorkspaceId
        previousSelectedWorkspaceId = newSelectedId

        guard let oldSelectedId, let newSelectedId, oldSelectedId != newSelectedId else {
            tabManager.completePendingWorkspaceUnfocus(reason: "no_handoff")
            retiringWorkspaceId = nil
            workspaceHandoffFallbackTask?.cancel()
            workspaceHandoffFallbackTask = nil
            return
        }

        if let oldWorkspace = tabManager.tabs.first(where: { $0.id == oldSelectedId }),
           let newWorkspace = tabManager.tabs.first(where: { $0.id == newSelectedId }),
           WorkspaceHandoffPolicy.canTransitionImmediately(
               oldSelectedId: oldSelectedId,
               newSelectedId: newSelectedId,
               mountedIds: Set(mountedWorkspaceIds),
               oldIsTerminalOnly: !oldWorkspace.panels.isEmpty &&
                   oldWorkspace.panels.values.allSatisfy { $0 is TerminalPanel },
               newIsTerminalOnly: !newWorkspace.panels.isEmpty &&
                   newWorkspace.panels.values.allSatisfy { $0 is TerminalPanel },
               newRendererReady: newWorkspace.panels.values.allSatisfy { panel in
                   (panel as? TerminalPanel)?.surface.isRendererReadyForImmediateVisibility == true
               },
               oldIsPeerMirror: oldWorkspace.isPeerMirror,
               newIsPeerMirror: newWorkspace.isPeerMirror
           ) {
            workspaceHandoffGeneration &+= 1
            workspaceHandoffFallbackTask?.cancel()
            workspaceHandoffFallbackTask = nil
            // Portal terminals live outside the SwiftUI subtree. Hide the old workspace
            // synchronously so the already-mounted target can become the sole visible tree
            // in this update without waiting for a second handoff-completion render.
            oldWorkspace.hideAllTerminalPortalViews()
            retiringWorkspaceId = nil
            tabManager.completePendingWorkspaceUnfocus(reason: "warm_immediate")
#if DEBUG
            dlog(
                "ws.handoff.immediate old=\(debugShortWorkspaceId(oldSelectedId)) " +
                "new=\(debugShortWorkspaceId(newSelectedId))"
            )
#endif
            return
        }

        workspaceHandoffGeneration &+= 1
        let generation = workspaceHandoffGeneration
        retiringWorkspaceId = oldSelectedId
        workspaceHandoffFallbackTask?.cancel()

#if DEBUG
        if let snapshot = tabManager.debugCurrentWorkspaceSwitchSnapshot() {
            let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
            dlog(
                "ws.handoff.start id=\(snapshot.id) dt=\(debugMsText(dtMs)) old=\(debugShortWorkspaceId(oldSelectedId)) " +
                "new=\(debugShortWorkspaceId(newSelectedId))"
            )
        } else {
            dlog(
                "ws.handoff.start id=none old=\(debugShortWorkspaceId(oldSelectedId)) new=\(debugShortWorkspaceId(newSelectedId))"
            )
        }
#endif

        workspaceHandoffFallbackTask = Task { [generation] in
            do {
                try await Task.sleep(nanoseconds: 150_000_000)
            } catch {
                return
            }
            await MainActor.run {
                guard workspaceHandoffGeneration == generation else { return }
                completeWorkspaceHandoff(reason: "timeout")
            }
        }
    }

    private func completeWorkspaceHandoffIfNeeded(focusedTabId: UUID, reason: String) {
        guard focusedTabId == tabManager.selectedTabId else { return }
        guard retiringWorkspaceId != nil else { return }
        completeWorkspaceHandoff(reason: reason)
    }

    private func completeWorkspaceHandoff(reason: String) {
        workspaceHandoffFallbackTask?.cancel()
        workspaceHandoffFallbackTask = nil
        let retiring = retiringWorkspaceId

        // Hide terminal portal views for the retiring workspace BEFORE clearing
        // retiringWorkspaceId. Once cleared, reconcileMountedWorkspaceIds unmounts
        // the workspace — but dismantleNSView intentionally doesn't hide portal views
        // (to avoid blackouts during transient bonsplit dismantles). Hiding here
        // prevents stale portal-hosted terminals from covering browser panes.
        if let retiring, let workspace = tabManager.tabs.first(where: { $0.id == retiring }) {
            workspace.hideAllTerminalPortalViews()
        }

        retiringWorkspaceId = nil
        tabManager.completePendingWorkspaceUnfocus(reason: reason)
#if DEBUG
        if let snapshot = tabManager.debugCurrentWorkspaceSwitchSnapshot() {
            let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
            dlog(
                "ws.handoff.complete id=\(snapshot.id) dt=\(debugMsText(dtMs)) reason=\(reason) retiring=\(debugShortWorkspaceId(retiring))"
            )
        } else {
            dlog("ws.handoff.complete id=none reason=\(reason) retiring=\(debugShortWorkspaceId(retiring))")
        }
#endif
    }

    private var commandPaletteOverlay: some View {
        GeometryReader { proxy in
            let maxAllowedWidth = max(340, proxy.size.width - 260)
            let previewFits = maxAllowedWidth >= CommandPaletteSwitcherMetrics.previewWidth
            let targetWidth = min(commandPalettePreferredWidth, maxAllowedWidth)

            ZStack(alignment: .top) {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        dismissCommandPalette()
                    }

                VStack(spacing: 0) {
                    switch commandPaletteMode {
                    case .commands:
                        commandPaletteCommandListView
                    case .renameInput(let target):
                        commandPaletteRenameInputView(target: target)
                    case let .renameConfirm(target, proposedName):
                        commandPaletteRenameConfirmView(target: target, proposedName: proposedName)
                    }
                }
                .frame(width: targetWidth)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor).opacity(0.98))
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.28), radius: 18, x: 0, y: 8)
                .padding(.top, 40)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { commandPalettePreviewFits = previewFits }
            .onChange(of: previewFits) { _, fits in commandPalettePreviewFits = fits }
        }
        .onExitCommand {
            dismissCommandPalette()
        }
        .zIndex(2000)
    }

    private var commandPaletteCommandListView: some View {
        let entries = isCommandPalettePresented ? commandPaletteEntries : []
        let visibleResults = commandPaletteSearchResults(entries: entries)
        let switcherState = commandPaletteUsesSwitcherView
            ? commandPaletteSwitcherViewState(entries: entries, results: visibleResults)
            : nil
        let selectedIndex = commandPaletteSelectedIndex(resultCount: visibleResults.count)
        let commandPaletteListMaxHeight: CGFloat = 450
        let commandPaletteRowHeight: CGFloat = 24
        let commandPaletteEmptyStateHeight: CGFloat = 44
        let commandPaletteListContentHeight = visibleResults.isEmpty
            ? commandPaletteEmptyStateHeight
            : CGFloat(visibleResults.count) * commandPaletteRowHeight
        let commandPaletteListHeight = min(commandPaletteListMaxHeight, commandPaletteListContentHeight)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                if let switcherState,
                   switcherState.style != .hostScopes,
                   let scope = commandPaletteSwitcherHostScope,
                   let host = switcherState.allHosts.first(where: { $0.key == scope }) {
                    CommandPaletteScopeChip(host: host) {
                        setCommandPaletteSwitcherHostScope(nil)
                    }
                }
                TextField(commandPaletteSearchPlaceholder, text: $commandPaletteQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .regular))
                    .tint(.white)
                    .focused($isCommandPaletteSearchFocused)
                    .onSubmit {
                        runSelectedCommandPaletteResult(visibleResults: visibleResults)
                    }
                    .backport.onKeyPress(.downArrow) { _ in
                        moveCommandPaletteSelection(by: 1)
                        return .handled
                    }
                    .backport.onKeyPress(.upArrow) { _ in
                        moveCommandPaletteSelection(by: -1)
                        return .handled
                    }
                    .backport.onKeyPress("n") { modifiers in
                        handleCommandPaletteControlNavigationKey(modifiers: modifiers, delta: 1)
                    }
                    .backport.onKeyPress("p") { modifiers in
                        handleCommandPaletteControlNavigationKey(modifiers: modifiers, delta: -1)
                    }
                    .backport.onKeyPress("j") { modifiers in
                        handleCommandPaletteControlNavigationKey(modifiers: modifiers, delta: 1)
                    }
                    .backport.onKeyPress("k") { modifiers in
                        handleCommandPaletteControlNavigationKey(modifiers: modifiers, delta: -1)
                    }
                    .backport.onKeyPress(.tab) { modifiers in
                        handleCommandPaletteSwitcherTabKey(backward: modifiers.contains(.shift))
                    }
                    .backport.onKeyPress(KeyEquivalent("\u{19}")) { _ in
                        handleCommandPaletteSwitcherTabKey(backward: true)
                    }

                if let switcherState, switcherState.allHosts.count > 1, switcherState.style != .hostScopes {
                    CommandPaletteGroupingToggle(grouping: commandPaletteSwitcherGrouping) { grouping in
                        setCommandPaletteSwitcherGrouping(grouping)
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 46)

            if let switcherState, switcherState.style == .hostScopes {
                Divider()
                CommandPaletteHostScopeBar(
                    hosts: switcherState.allHosts,
                    paneCounts: switcherState.paneCountsByHost,
                    totalPanes: switcherState.paneCountsByHost.values.reduce(0, +),
                    scope: commandPaletteSwitcherHostScope
                ) { scope in
                    setCommandPaletteSwitcherHostScope(scope)
                }
            }

            Divider()

            if let switcherState {
                commandPaletteSwitcherList(switcherState)
            } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if visibleResults.isEmpty {
                        Text(commandPaletteEmptyStateText)
                            .font(.system(size: 13, weight: .regular))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(Array(visibleResults.enumerated()), id: \.element.id) { index, result in
                            let isSelected = index == selectedIndex
                            let isHovered = commandPaletteHoveredResultIndex == index
                            let rowBackground: Color = isSelected
                                ? Color.accentColor.opacity(0.12)
                                : (isHovered ? Color.primary.opacity(0.08) : .clear)

                            Button {
                                runCommandPaletteCommand(result.command)
                            } label: {
                                HStack(spacing: 8) {
                                    if let leading = result.command.leadingIcon {
                                        // Fixed 11pt box so titles stay on one
                                        // left edge whether the glyph is a
                                        // symbol or a spinner mid-connect.
                                        Group {
                                            switch leading.kind {
                                            case .progress:
                                                ProgressView()
                                                    .controlSize(.mini)
                                            case .symbol(let name):
                                                Image(systemName: name)
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(leading.tint ?? .secondary)
                                            }
                                        }
                                        .frame(width: 11, height: 11)
                                        .help(leading.help ?? "")
                                    }

                                    commandPaletteHighlightedTitleText(
                                        result.command.title,
                                        matchedIndices: result.titleMatchIndices
                                    )
                                        .font(.system(size: 13, weight: .regular))
                                        .lineLimit(1)
                                    Spacer()

                                    if let count = result.command.trailingCount {
                                        Text(count)
                                            .font(.system(size: 11, weight: .regular))
                                            .monospacedDigit()
                                            .foregroundStyle(.tertiary)
                                    }

                                    if let trailingLabel = commandPaletteTrailingLabel(for: result.command) {
                                        switch trailingLabel.style {
                                        case .shortcut:
                                            Text(trailingLabel.text)
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                        case .kind:
                                            Text(trailingLabel.text)
                                                .font(.system(size: 11, weight: .regular))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(rowBackground)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(index)
                            .onHover { hovering in
                                if hovering {
                                    commandPaletteHoveredResultIndex = index
                                } else if commandPaletteHoveredResultIndex == index {
                                    commandPaletteHoveredResultIndex = nil
                                }
                            }
                        }
                    }
                }
                .scrollTargetLayout()
                // Force a fresh row tree per query so rendered labels/actions stay in lockstep.
                //
                // The peer revision is part of the identity for the same
                // reason the query is: peer rows change underneath a query
                // that never moves. A host finishing its connection replaces
                // its single "connecting" row with one row per workspace, and
                // without this the old row's view survived the swap — leaving
                // a spinner turning forever next to workspaces that had
                // already arrived.
                .id("\(commandPaletteQuery)#\(peerStoreRevision)")
            }
            .frame(height: commandPaletteListHeight)
            .scrollPosition(
                id: Binding(
                    get: { commandPaletteScrollTargetIndex },
                    // Ignore passive readback so manual scrolling doesn't mutate selection-follow state.
                    set: { _ in }
                ),
                anchor: commandPaletteScrollTargetAnchor
            )
            .onChange(of: commandPaletteSelectedResultIndex) { _ in
                updateCommandPaletteScrollTarget(resultCount: visibleResults.count, animated: true)
            }
            }

            Divider()

            CommandPaletteFooter(
                hints: commandPaletteFooterHints(switcherState: switcherState),
                trailing: commandPaletteFooterCount(switcherState: switcherState, resultCount: visibleResults.count)
            )

            // Keep Esc-to-close behavior without showing a close button.
            Button(action: { dismissCommandPalette() }) {
                EmptyView()
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        .onAppear {
            commandPaletteHoveredResultIndex = nil
            updateCommandPaletteScrollTarget(resultCount: visibleResults.count, animated: false)
            resetCommandPaletteSearchFocus()
        }
        .onChange(of: commandPaletteQuery) { _ in
            commandPaletteSelectedResultIndex = 0
            resetCommandPaletteSwitcherNavigation()
            commandPaletteHoveredResultIndex = nil
            commandPaletteScrollTargetIndex = nil
            commandPaletteScrollTargetAnchor = nil
            syncCommandPaletteDebugStateForObservedWindow()
        }
        .onChange(of: visibleResults.count) { _ in
            commandPaletteSelectedResultIndex = commandPaletteSelectedIndex(resultCount: visibleResults.count)
            updateCommandPaletteScrollTarget(resultCount: visibleResults.count, animated: false)
            if let hoveredIndex = commandPaletteHoveredResultIndex, hoveredIndex >= visibleResults.count {
                commandPaletteHoveredResultIndex = nil
            }
            syncCommandPaletteDebugStateForObservedWindow()
        }
        .onChange(of: commandPaletteSelectedResultIndex) { _ in
            syncCommandPaletteDebugStateForObservedWindow()
        }
        // Watches the flag rather than the mode: CommandPaletteMode carries
        // associated values and is not Equatable, and this is the transition
        // that matters — text held for a mode that owns the query is not text
        // for one that does not. Dropping it here keeps it from surfacing in
        // the search query after a rename ends.
        .onChange(of: commandPaletteAcceptsAbsorbedInput) { _ in
            AppDelegate.shared?.clearCommandPalettePendingInput()
            syncCommandPaletteDebugStateForObservedWindow()
        }
    }

    private func commandPaletteRenameInputView(target: CommandPaletteRenameTarget) -> some View {
        VStack(spacing: 0) {
            TextField(target.placeholder, text: $commandPaletteRenameDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .regular))
                .tint(.white)
                .focused($isCommandPaletteRenameFocused)
                .backport.onKeyPress(.delete) { modifiers in
                    handleCommandPaletteRenameDeleteBackward(modifiers: modifiers)
                }
                .onSubmit {
                    continueRenameFlow(target: target)
                }
                .onTapGesture {
                    handleCommandPaletteRenameInputInteraction()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)

            Divider()

            Text("Enter a \(renameTargetNoun(target)) name. Press Enter to rename, Escape to cancel.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)

            Button(action: {
                continueRenameFlow(target: target)
            }) {
                EmptyView()
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        .onAppear {
            resetCommandPaletteRenameFocus()
        }
    }

    private func commandPaletteRenameConfirmView(
        target: CommandPaletteRenameTarget,
        proposedName: String
    ) -> some View {
        let trimmedName = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextName = trimmedName.isEmpty ? "(clear custom name)" : trimmedName

        return VStack(spacing: 0) {
            Text(nextName)
                .font(.system(size: 13, weight: .regular))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)

            Divider()

            Text("Press Enter to apply this \(renameTargetNoun(target)) name, or Escape to cancel.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)

            Button(action: {
                applyRenameFlow(target: target, proposedName: proposedName)
            }) {
                EmptyView()
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    private func renameTargetNoun(_ target: CommandPaletteRenameTarget) -> String {
        switch target.kind {
        case .workspace:
            return "workspace"
        case .tab:
            return "tab"
        }
    }

    private var commandPaletteListScope: CommandPaletteListScope {
        if commandPaletteQuery.hasPrefix(Self.commandPaletteCommandsPrefix) {
            return .commands
        }
        if commandPaletteQuery.hasPrefix(Self.commandPaletteRemoteShellsPrefix) {
            return .remoteShells
        }
        if commandPaletteQuery.hasPrefix(Self.commandPalettePeersPrefix) {
            return .peers
        }
        return .switcher
    }

    private var commandPaletteSearchPlaceholder: String {
        switch commandPaletteListScope {
        case .commands:
            return "Type a command"
        case .switcher:
            if commandPaletteUsesSwitcherView,
               let scope = commandPaletteSwitcherHostScope {
                return scope == CommandPaletteSwitcherHost.localKey ? "Search This Mac" : "Search this host"
            }
            return commandPaletteUsesSwitcherView
                ? "Search workspaces, panes, hosts, folders, branches"
                : "Search workspaces and tabs"
        case .peers:
            return "Search peer workspaces"
        case .remoteShells:
            return LanguageSettings.localized("Search remote shells")
        }
    }

    private var commandPaletteEmptyStateText: String {
        switch commandPaletteListScope {
        case .commands:
            return "No commands match your search."
        case .switcher:
            return "No workspaces or tabs match your search."
        case .peers:
            return "No peer workspaces match your search."
        case .remoteShells:
            return LanguageSettings.localized("No remote shells match your search.")
        }
    }

    private var commandPaletteQueryForMatching: String {
        switch commandPaletteListScope {
        case .commands:
            let suffix = String(commandPaletteQuery.dropFirst(Self.commandPaletteCommandsPrefix.count))
            return suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        case .switcher:
            return commandPaletteQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        case .peers:
            let suffix = String(commandPaletteQuery.dropFirst(Self.commandPalettePeersPrefix.count))
            return suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        case .remoteShells:
            return commandPaletteQuery.dropFirst(Self.commandPaletteRemoteShellsPrefix.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private var commandPaletteEntries: [CommandPaletteCommand] {
        switch commandPaletteListScope {
        case .commands:
            return commandPaletteCommands()
        case .switcher:
            return commandPaletteSwitcherEntries()
        case .peers:
            return commandPalettePeerEntries()
        case .remoteShells:
            return commandPaletteRemoteShellEntries()
        }
    }

    private var commandPaletteResults: [CommandPaletteSearchResult] {
        guard isCommandPalettePresented else { return [] }
        return commandPaletteSearchResults(entries: commandPaletteEntries)
    }

    private func commandPaletteSearchResults(entries: [CommandPaletteCommand]) -> [CommandPaletteSearchResult] {
        guard isCommandPalettePresented else { return [] }
        let query = commandPaletteQueryForMatching
        let queryIsEmpty = query.isEmpty

        let results: [CommandPaletteSearchResult] = queryIsEmpty
            ? entries.map { entry in
                CommandPaletteSearchResult(
                    command: entry,
                    score: commandPaletteHistoryBoost(for: entry.id, queryIsEmpty: true),
                    titleMatchIndices: []
                )
            }
            : entries.compactMap { entry in
                guard let fuzzyScore = CommandPaletteFuzzyMatcher.score(query: query, candidates: entry.searchableTexts) else {
                    return nil
                }
                return CommandPaletteSearchResult(
                    command: entry,
                    score: fuzzyScore + commandPaletteHistoryBoost(for: entry.id, queryIsEmpty: false),
                    titleMatchIndices: CommandPaletteFuzzyMatcher.matchCharacterIndices(
                        query: query,
                        candidate: entry.title
                    )
                )
            }

        return results
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if lhs.command.rank != rhs.command.rank { return lhs.command.rank < rhs.command.rank }
                return lhs.command.title.localizedCaseInsensitiveCompare(rhs.command.title) == .orderedAscending
            }
    }

    private func commandPaletteHighlightedTitleText(_ title: String, matchedIndices: Set<Int>) -> Text {
        guard !matchedIndices.isEmpty else {
            return Text(title).foregroundColor(.primary)
        }

        let chars = Array(title)
        var index = 0
        var result = Text("")

        while index < chars.count {
            let isMatched = matchedIndices.contains(index)
            var end = index + 1
            while end < chars.count, matchedIndices.contains(end) == isMatched {
                end += 1
            }

            let segment = String(chars[index..<end])
            if isMatched {
                result = result + Text(segment).foregroundColor(.blue)
            } else {
                result = result + Text(segment).foregroundColor(.primary)
            }
            index = end
        }

        return result
    }

    private func commandPaletteTrailingLabel(for command: CommandPaletteCommand) -> CommandPaletteTrailingLabel? {
        if let shortcutHint = command.shortcutHint {
            return CommandPaletteTrailingLabel(text: shortcutHint, style: .shortcut)
        }

        if commandPaletteListScope == .peers {
            if command.id.hasPrefix("peer.connect.") {
                return CommandPaletteTrailingLabel(text: "Connect", style: .kind)
            }
            if command.id.hasPrefix("peer.workspace.") {
                return CommandPaletteTrailingLabel(text: "Mirror", style: .kind)
            }
            // No badge while connecting or waiting on a roster: the leading
            // spinner/glyph already says what is going on, and a second label
            // repeating it just adds noise to a row nobody can act on.
            return nil
        }

        guard commandPaletteListScope == .switcher else { return nil }
        if command.id.hasPrefix(CommandPaletteSwitcherModel.agentCommandPrefix) {
            let reach = commandPaletteAgentPlacement().paneless
                .first { CommandPaletteSwitcherModel.agentCommandId($0.key) == command.id }?.agent.reach
            // A trailing label is drawn as a plain string, so it is looked up here.
            return CommandPaletteTrailingLabel(text: LanguageSettings.localized(reach?.label ?? "Agent"), style: .kind)
        }
        if command.id.hasPrefix(CommandPaletteSwitcherModel.remoteWorkspacePrefix)
            || command.id.hasPrefix(CommandPaletteSwitcherModel.remoteSurfacePrefix) {
            return CommandPaletteTrailingLabel(text: "Remote", style: .kind)
        }
        if command.id.hasPrefix(CommandPaletteSwitcherModel.detachedGroupPrefix)
            || command.id.hasPrefix(CommandPaletteSwitcherModel.detachedShellPrefix) {
            return CommandPaletteTrailingLabel(text: LanguageSettings.localized("Detached"), style: .kind)
        }
        if command.id.hasPrefix("switcher.workspace.") {
            return CommandPaletteTrailingLabel(text: "Workspace", style: .kind)
        }
        if command.id.hasPrefix("switcher.surface.") {
            return CommandPaletteTrailingLabel(text: "Surface", style: .kind)
        }
        return nil
    }

    private func commandPaletteRemoteShellEntries() -> [CommandPaletteCommand] {
        var openShells = Set<RelayLocalSurfaceViews.Key>()
        for context in commandPaletteSwitcherWindowContexts() {
            for workspace in context.tabManager.tabs {
                for panel in workspace.panels.values {
                    guard let session = (panel as? TerminalPanel)?.peerPaneSession,
                          !session.relaySession.hostInstanceID.isEmpty else { continue }
                    openShells.insert(.init(
                        hostInstanceID: session.relaySession.hostInstanceID,
                        surfaceID: session.originSurface.surfaceID
                    ))
                }
            }
        }
        return RemoteHostStore.shared.peerListHosts.flatMap { host in
            PaletteRemoteShell.rows(for: host, isThisMac: false).compactMap { shell -> CommandPaletteCommand? in
                guard !openShells.contains(.init(
                    hostInstanceID: shell.hostInstanceID, surfaceID: shell.surfaceID
                )) else { return nil }
                return CommandPaletteCommand(
                    id: "remote-shell.\(shell.id)", rank: 0, title: shell.title,
                    subtitle: "\(shell.hostTitle) · \(shell.workspaceTitle)",
                    shortcutHint: nil, keywords: [], dismissOnRun: true,
                    action: { Task { await PeerClientCoordinator.shared.openPaletteRemoteShell(shell) } }
                )
            }
        }
    }

    /// Peer workspaces, most-recently-connected host first.
    ///
    /// The sidebar deliberately sorts hosts by name so rows don't shuffle
    /// under the cursor on every reconnect. A palette has the opposite need:
    /// it is opened to go somewhere, and the place you want is usually the
    /// place you were last. `lastConnectedAt` is already recorded on every
    /// successful connect (`PeerHostProfileStore.recordConnection`) and was,
    /// until now, only read to break ties when deduping profiles.
    ///
    /// Hosts that aren't connected still get a row. Requiring the user to
    /// connect in the sidebar first and only then reach for the palette would
    /// defeat the point, so their row connects and leaves it at that — the
    /// workspace roster isn't known until the connection lands, so there is
    /// nothing to mirror yet.
    private func commandPalettePeerEntries() -> [CommandPaletteCommand] {
        let store = RemoteHostStore.shared
        let lastConnected = Dictionary(
            PeerHostProfileStore.shared.profiles.compactMap { profile -> (UUID, Date)? in
                guard let at = profile.lastConnectedAt else { return nil }
                return (profile.id, at)
            },
            uniquingKeysWith: { latest, _ in latest }
        )

        // `.distantPast` for a host that has never connected: it sorts to the
        // bottom of its band rather than jumping the queue on a nil.
        let hosts = store.sortedHosts.sorted { lhs, rhs in
            let lhsAt = lhs.profileID.flatMap { lastConnected[$0] } ?? .distantPast
            let rhsAt = rhs.profileID.flatMap { lastConnected[$0] } ?? .distantPast
            if lhsAt != rhsAt { return lhsAt > rhsAt }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        var entries: [CommandPaletteCommand] = []
        var nextRank = 0

        if commandPaletteQueryForMatching.isEmpty {
            entries.append(CommandPaletteCommand(
                id: "peer.remote-shells", rank: Int.max,
                title: LanguageSettings.localized("Remote Shells"),
                subtitle: "@@", shortcutHint: nil, keywords: [], dismissOnRun: false,
                action: { commandPaletteQuery = Self.commandPaletteRemoteShellsPrefix }
            ))
        }

        for host in hosts {
            let hostName = host.displayName
            let tint = host.colorHex.flatMap { NSColor(hex: $0) }.map { Color(nsColor: $0) }

            // Connecting: a placeholder rather than nothing, so the row the
            // user just picked doesn't vanish and leave the palette looking
            // like it swallowed the keystroke. The spinner is the message —
            // a static "Connecting" badge read as a label, not as progress.
            if host.connectionState == .connecting {
                entries.append(
                    CommandPaletteCommand(
                        id: "peer.connecting.\(host.id)",
                        rank: nextRank,
                        title: hostName,
                        subtitle: "Connecting…",
                        shortcutHint: nil,
                        keywords: ["peer", "host", hostName],
                        dismissOnRun: false,
                        action: {},
                        leadingIcon: CommandPaletteLeadingIcon(kind: .progress)
                    )
                )
                nextRank += 1
                continue
            }

            guard host.isConnected else {
                let failureReason: String? = {
                    if case .failed(let reason) = host.connectionState { return reason }
                    return nil
                }()
                entries.append(
                    CommandPaletteCommand(
                        id: "peer.connect.\(host.id)",
                        rank: nextRank,
                        title: hostName,
                        subtitle: failureReason.map { "Failed — \($0). Open to retry" }
                            ?? "Not connected — open to connect",
                        shortcutHint: nil,
                        keywords: ["peer", "host", "connect", hostName],
                        dismissOnRun: false,
                        action: {
                            RemoteHostStore.shared.connectSavedHost(host)
                            // Stay open and narrow to this host. Connecting is
                            // never the goal in itself — the goal is a
                            // workspace on the far side — and dismissing here
                            // forced a second ⌘⇧O to see the roster that the
                            // connect had just fetched. Narrowing also means
                            // the rows that replace this one are already the
                            // only rows on screen.
                            commandPaletteQuery =
                                Self.commandPalettePeersPrefix + hostName + " "
                        },
                        leadingIcon: failureReason.map {
                            // Reason has no room in a one-line row, so it
                            // rides the tooltip — same as the sidebar.
                            CommandPaletteLeadingIcon(
                                kind: .symbol("exclamationmark.triangle"),
                                tint: .red,
                                help: $0
                            )
                        } ?? CommandPaletteLeadingIcon(
                            kind: .symbol(host.symbolName ?? "network.slash"),
                            tint: .secondary.opacity(0.4)
                        )
                    )
                )
                nextRank += 1
                continue
            }

            // Connected but the roster hasn't arrived (or the host genuinely
            // has none): again, say so rather than dropping the host out of
            // the list entirely.
            if host.workspaces.isEmpty {
                entries.append(
                    CommandPaletteCommand(
                        id: "peer.empty.\(host.id)",
                        rank: nextRank,
                        title: hostName,
                        subtitle: "Connected — no workspaces listed yet",
                        shortcutHint: nil,
                        keywords: ["peer", "host", hostName],
                        dismissOnRun: false,
                        action: {},
                        leadingIcon: CommandPaletteLeadingIcon(
                            kind: .symbol(host.symbolName ?? "network"),
                            tint: tint
                        )
                    )
                )
                nextRank += 1
                continue
            }

            for workspace in host.workspaces {
                let paneCount = workspace.paneCount
                entries.append(
                    CommandPaletteCommand(
                        id: "peer.workspace.\(host.id).\(workspace.id.map { String(format: "%02x", $0) }.joined())",
                        rank: nextRank,
                        title: "\(hostName) › \(workspace.title)",
                        subtitle: paneCount == 1 ? "1 pane" : "\(paneCount) panes",
                        shortcutHint: nil,
                        keywords: ["peer", "remote", "workspace", "mirror", hostName, workspace.title],
                        dismissOnRun: true,
                        action: {
                            RemoteHostStore.shared.openWorkspaceAsMirror(workspace, host: host, live: true)
                        },
                        // The host's own symbol + color, so a row is traceable
                        // back to the sidebar entry it came from at a glance.
                        leadingIcon: CommandPaletteLeadingIcon(
                            kind: .symbol(host.symbolName ?? "network"),
                            tint: tint
                        ),
                        trailingCount: "\(paneCount)p"
                    )
                )
                nextRank += 1
            }
        }

        return entries
    }

    private func commandPaletteSwitcherEntries() -> [CommandPaletteCommand] {
        let placement = commandPaletteAgentPlacement()
        let agentsByPanel = placement.byPanel
        let windowContexts = commandPaletteSwitcherWindowContexts()
        guard !windowContexts.isEmpty else { return [] }

        var entries: [CommandPaletteCommand] = []
        let estimatedCount = windowContexts.reduce(0) { partial, context in
            partial + max(1, context.tabManager.tabs.count) * 4
        }
        entries.reserveCapacity(estimatedCount)
        var nextRank = 0

        for context in windowContexts {
            var workspaces = context.tabManager.tabs
            guard !workspaces.isEmpty else { continue }

            let selectedWorkspaceId = context.selectedWorkspaceId ?? context.tabManager.selectedTabId
            if let selectedWorkspaceId,
               let selectedIndex = workspaces.firstIndex(where: { $0.id == selectedWorkspaceId }) {
                let selectedWorkspace = workspaces.remove(at: selectedIndex)
                workspaces.insert(selectedWorkspace, at: 0)
            }

            let windowId = context.windowId
            let windowTabManager = context.tabManager
            let windowKeywords = commandPaletteWindowKeywords(windowLabel: context.windowLabel)
            for workspace in workspaces {
                let workspaceName = workspaceDisplayName(workspace)
                let workspaceCommandId = "switcher.workspace.\(workspace.id.uuidString.lowercased())"
                let workspaceKeywords = CommandPaletteSwitcherSearchIndexer.keywords(
                    baseKeywords: [
                        "workspace",
                        "switch",
                        "go",
                        "open",
                        workspaceName
                    ] + windowKeywords,
                    metadata: commandPaletteWorkspaceSearchMetadata(for: workspace),
                    detail: .workspace
                )
                let workspaceId = workspace.id
                entries.append(
                    CommandPaletteCommand(
                        id: workspaceCommandId,
                        rank: nextRank,
                        title: workspaceName,
                        subtitle: commandPaletteSwitcherSubtitle(base: "Workspace", windowLabel: context.windowLabel),
                        shortcutHint: nil,
                        keywords: workspaceKeywords,
                        dismissOnRun: true,
                        action: {
                            focusCommandPaletteSwitcherTarget(
                                windowId: windowId,
                                tabManager: windowTabManager,
                                workspaceId: workspaceId,
                                panelId: nil
                            )
                        }
                    )
                )
                nextRank += 1

                var orderedPanelIds = workspace.sidebarOrderedPanelIds()
                if let focusedPanelId = workspace.focusedPanelId,
                   let focusedIndex = orderedPanelIds.firstIndex(of: focusedPanelId) {
                    orderedPanelIds.remove(at: focusedIndex)
                    orderedPanelIds.insert(focusedPanelId, at: 0)
                }

                for panelId in orderedPanelIds {
                    guard let panel = workspace.panels[panelId] else { continue }
                    let panelTitle = panelDisplayName(workspace: workspace, panelId: panelId, fallback: panel.displayTitle)
                    let typeLabel: String = (panel.panelType == .browser) ? "Browser" : "Terminal"
                    let panelKeywords = CommandPaletteSwitcherSearchIndexer.keywords(
                        baseKeywords: [
                            "tab",
                            "surface",
                            "panel",
                            "switch",
                            "go",
                            workspaceName,
                            panelTitle,
                            typeLabel.lowercased()
                        ] + windowKeywords + CommandPaletteSwitcherModel.agentKeywords(agentsByPanel[panelId]),
                        metadata: commandPalettePanelSearchMetadata(in: workspace, panelId: panelId)
                    )
                    entries.append(
                        CommandPaletteCommand(
                            id: "switcher.surface.\(workspace.id.uuidString.lowercased()).\(panelId.uuidString.lowercased())",
                            rank: nextRank,
                            title: panelTitle,
                            subtitle: commandPaletteSwitcherSubtitle(
                                base: "\(typeLabel) • \(workspaceName)",
                                windowLabel: context.windowLabel
                            ),
                            shortcutHint: nil,
                            keywords: panelKeywords,
                            dismissOnRun: true,
                            action: {
                                focusCommandPaletteSwitcherTarget(
                                    windowId: windowId,
                                    tabManager: windowTabManager,
                                    workspaceId: workspaceId,
                                    panelId: panelId
                                )
                            }
                        )
                    )
                    nextRank += 1
                }
            }
        }

        for source in commandPaletteRemoteWorkspaceSources() {
            let workspaceName = source.title.isEmpty ? "Workspace" : source.title
            let hostName = source.host.label
            let hostID = source.hostID
            let workspaceID = source.workspaceID
            entries.append(
                CommandPaletteCommand(
                    id: CommandPaletteSwitcherModel.remoteWorkspaceCommandId(hostID: hostID, workspaceID: workspaceID),
                    rank: nextRank,
                    title: "\(hostName) › \(workspaceName)",
                    subtitle: "Workspace • \(hostName)",
                    shortcutHint: nil,
                    keywords: ["workspace", "remote", "peer", "mirror", "switch", "go", workspaceName, hostName],
                    dismissOnRun: true,
                    action: {
                        Self.openCommandPaletteRemoteWorkspace(hostID: hostID, workspaceID: workspaceID)
                    }
                )
            )
            nextRank += 1
            for pane in source.panes {
                let surfaceID = pane.surfaceID
                entries.append(
                    CommandPaletteCommand(
                        id: CommandPaletteSwitcherModel.remoteSurfaceCommandId(
                            hostID: hostID, workspaceID: workspaceID, surfaceID: surfaceID
                        ),
                        rank: nextRank,
                        title: pane.title,
                        subtitle: "Terminal • \(hostName) › \(workspaceName)",
                        shortcutHint: nil,
                        keywords: ["tab", "surface", "panel", "terminal", "remote", "peer", "switch", "go",
                                   workspaceName, hostName, pane.title] + [pane.directory].compactMap { $0 },
                        dismissOnRun: true,
                        action: {
                            Self.openCommandPaletteRemotePane(hostID: hostID, workspaceID: workspaceID, surfaceID: surfaceID)
                        }
                    )
                )
                nextRank += 1
            }
        }

        for group in DetachedShellStore.shared.groups {
            let groupID = group.id
            let restoreTitle = LanguageSettings.localized("Restore as workspace")
            entries.append(
                CommandPaletteCommand(
                    id: CommandPaletteSwitcherModel.detachedGroupCommandId(groupID: groupID),
                    rank: nextRank,
                    title: group.title,
                    subtitle: "\(restoreTitle) • \(group.shells.count)",
                    shortcutHint: nil,
                    keywords: ["detached", "restore", "recover", "lost", "session", group.title, group.directory],
                    // Idle prompts are restored one at a time: the group holds
                    // every shell left at a prompt, which is no workspace.
                    dismissOnRun: group.kind != .idle,
                    action: {
                        guard let group = DetachedShellStore.shared.group(id: groupID), group.kind != .idle else {
                            NSSound.beep()
                            return
                        }
                        DetachedShellRecovery.restore(group, in: tabManager)
                    }
                )
            )
            nextRank += 1
            for shell in group.shells {
                let key = shell.key
                entries.append(
                    CommandPaletteCommand(
                        id: CommandPaletteSwitcherModel.detachedShellCommandId(key: key),
                        rank: nextRank,
                        title: shell.foreground ?? "Terminal",
                        subtitle: "\(restoreTitle) • \(group.title)",
                        shortcutHint: nil,
                        keywords: ["detached", "restore", "recover", "shell", group.title, shell.cwd]
                            + [shell.foreground].compactMap { $0 },
                        dismissOnRun: true,
                        action: {
                            guard let group = DetachedShellStore.shared.group(id: groupID),
                                  let target = DetachedShellRecovery.restoreTarget(
                                      key: key, in: group,
                                      homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
                                  ) else { return }
                            DetachedShellRecovery.restore(target, in: tabManager)
                        }
                    )
                )
                nextRank += 1
            }
        }

        // An agent with no pane here has nothing to open: the row is there to
        // be found, and choosing it leaves the palette open.
        for paneless in placement.paneless {
            let agent = paneless.agent
            entries.append(
                CommandPaletteCommand(
                    id: CommandPaletteSwitcherModel.agentCommandId(paneless.key),
                    rank: nextRank,
                    title: agent.name,
                    subtitle: "Agent • \(paneless.host.label)",
                    shortcutHint: nil,
                    keywords: ["remote", "peer", paneless.host.label] + CommandPaletteSwitcherModel.agentKeywords(agent),
                    dismissOnRun: false,
                    action: { NSSound.beep() }
                )
            )
            nextRank += 1
        }

        return entries
    }

    /// Workspaces on connected hosts that no local workspace mirrors yet. A
    /// mirrored one is already listed as a local workspace, so it is left
    /// out here. Disconnected hosts are left out too: their panes are not
    /// known until a connection lands, and the `@` list connects them.
    private func commandPaletteRemoteWorkspaceSources() -> [CommandPaletteRemoteWorkspaceSource] {
        let coordinator = PeerClientCoordinator.shared
        var sources: [CommandPaletteRemoteWorkspaceSource] = []
        for host in RemoteHostStore.shared.sortedHosts where host.isConnected {
            let spec = host.paneHostSpec
            guard !spec.targetsThisMac else { continue }
            let switcherHost = Self.commandPaletteSwitcherHost(for: spec.hostKey)
            for workspace in host.workspaces
            where coordinator.mirroredWorkspace(forHostKey: spec.hostKey, hostWorkspaceID: workspace.id) == nil {
                let panes = workspace.panes.filter { !$0.id.isEmpty }.map {
                    CommandPaletteRemotePaneSource(
                        surfaceID: $0.id,
                        title: $0.title,
                        directory: $0.workingDirectoryPath
                    )
                }
                guard !panes.isEmpty else { continue }
                sources.append(
                    CommandPaletteRemoteWorkspaceSource(
                        hostID: host.id,
                        host: switcherHost,
                        workspaceID: workspace.id,
                        title: workspace.title,
                        panes: panes
                    )
                )
            }
        }
        return sources
    }

    /// The host entry and workspace a remote palette row named, if the host
    /// is still connected and still lists that workspace.
    private static func commandPaletteRemoteWorkspace(
        hostID: String,
        workspaceID: Data
    ) -> (host: HostEntry, workspace: WorkspaceSummary)? {
        guard let host = RemoteHostStore.shared.sortedHosts.first(where: { $0.id == hostID }),
              host.isConnected,
              let workspace = host.workspaces.first(where: { $0.id == workspaceID })
        else { return nil }
        return (host, workspace)
    }

    private static func openCommandPaletteRemoteWorkspace(hostID: String, workspaceID: Data) {
        guard let target = commandPaletteRemoteWorkspace(hostID: hostID, workspaceID: workspaceID) else {
            NSSound.beep()
            return
        }
        RemoteHostStore.shared.openWorkspaceAsMirror(target.workspace, host: target.host, live: true)
    }

    private static func openCommandPaletteRemotePane(hostID: String, workspaceID: Data, surfaceID: Data) {
        guard let target = commandPaletteRemoteWorkspace(hostID: hostID, workspaceID: workspaceID) else {
            NSSound.beep()
            return
        }
        let spec = target.host.paneHostSpec
        Task {
            await PeerClientCoordinator.shared.openRemoteWorkspaceMirrorFocusing(
                spec: spec, workspaceID: workspaceID, surfaceID: surfaceID
            )
        }
    }

    private var commandPaletteSwitcherConfiguredStyle: CommandPaletteSwitcherStyle {
        CommandPaletteSwitcherStyle(rawValue: commandPaletteSwitcherStyleRaw) ?? CommandPaletteSwitcherSettings.defaultStyle
    }

    private var commandPaletteSwitcherStyle: CommandPaletteSwitcherStyle {
        let style = commandPaletteSwitcherConfiguredStyle
        return style == .preview && !commandPalettePreviewFits ? .tree : style
    }

    private var commandPaletteSwitcherGrouping: CommandPaletteSwitcherGrouping {
        CommandPaletteSwitcherGrouping(rawValue: commandPaletteSwitcherGroupingRaw) ?? CommandPaletteSwitcherSettings.defaultGrouping
    }

    private var commandPaletteUsesSwitcherView: Bool {
        guard isCommandPalettePresented, case .commands = commandPaletteMode else { return false }
        return commandPaletteListScope == .switcher && commandPaletteSwitcherStyle != .classic
    }

    private var commandPalettePreferredWidth: CGFloat {
        guard commandPaletteUsesSwitcherView else { return 560 }
        return commandPaletteSwitcherStyle == .preview
            ? CommandPaletteSwitcherMetrics.previewWidth
            : CommandPaletteSwitcherMetrics.standardWidth
    }

    private func commandPaletteSwitcherViewState(
        entries: [CommandPaletteCommand]? = nil,
        results: [CommandPaletteSearchResult]? = nil
    ) -> CommandPaletteSwitcherViewState {
        let entries = entries ?? commandPaletteEntries
        let results = results ?? commandPaletteSearchResults(entries: entries)
        let query = commandPaletteQueryForMatching
        let style = commandPaletteSwitcherStyle
        let workspaceInputs = commandPaletteSwitcherWorkspaceInputs()
        let groups = CommandPaletteSwitcherModel.groups(
            workspaces: workspaceInputs,
            rankedCommandIds: results.map(\.command.id),
            queryIsEmpty: query.isEmpty,
            homeDirectory: NSHomeDirectory()
        )
        let hosts = CommandPaletteSwitcherModel.hosts(in: workspaceInputs)
        let scope = commandPaletteSwitcherHostScope
        let byHost = commandPaletteSwitcherGrouping == .host && scope == nil && hosts.count > 1 && style != .hostScopes
        let hostsMatchingQuery = byHost ? CommandPaletteSwitcherModel.hostsMatching(query: query, hosts: hosts) : []
        let options = CommandPaletteSwitcherRowOptions(
            style: style,
            grouping: byHost ? .host : .workspace,
            hostScope: scope,
            queryIsEmpty: query.isEmpty,
            expandedWorkspaces: commandPaletteSwitcherExpanded,
            collapsedHosts: commandPaletteSwitcherCollapsedHosts,
            hostsMatchingQuery: hostsMatchingQuery
        )
        let rows = CommandPaletteSwitcherModel.rows(groups: groups, hosts: hosts, options: options)
        let selectedRowId: String? = {
            if let current = commandPaletteSwitcherSelectedRowId,
               rows.contains(where: { $0.id == current && $0.isSelectable }) {
                return current
            }
            return CommandPaletteSwitcherModel.initialSelection(
                rows: rows,
                groups: groups,
                topCommandId: query.isEmpty ? nil : results.first?.command.id,
                hostsMatchingQuery: hostsMatchingQuery
            )
        }()
        var paneCounts: [String: Int] = [:]
        for workspace in workspaceInputs {
            paneCounts[CommandPaletteSwitcherModel.workspaceHost(of: workspace).key, default: 0] += workspace.panes.filter { !$0.isPaneless }.count
        }
        var commandsById: [String: CommandPaletteCommand] = [:]
        for entry in entries {
            commandsById[entry.id] = entry
        }
        return CommandPaletteSwitcherViewState(
            style: style,
            query: query,
            groups: groups,
            allHosts: hosts,
            rows: rows,
            showsWorkspaceHost: !byHost && scope == nil && hosts.count > 1,
            selectedRowId: selectedRowId,
            paneCursors: commandPaletteSwitcherPaneCursorsResolved(groups: groups),
            paneCountsByHost: paneCounts,
            commandsById: commandsById,
            results: results
        )
    }

    private func commandPaletteSwitcherPaneCursorsResolved(groups: [CommandPaletteSwitcherGroup]) -> [UUID: Int] {
        var cursors: [UUID: Int] = [:]
        for group in groups {
            cursors[group.id] = commandPaletteSwitcherPaneCursor[group.id] ?? CommandPaletteSwitcherModel.defaultPaneCursor(for: group)
        }
        return cursors
    }

    private func commandPaletteSwitcherCommandId(
        for row: CommandPaletteSwitcherRow,
        in state: CommandPaletteSwitcherViewState
    ) -> String? {
        switch row.kind {
        case .host, .groupHeader:
            return nil
        case let .workspace(groupIndex):
            let group = state.groups[groupIndex]
            if state.style == .layoutMap,
               let cursor = state.paneCursors[group.id],
               group.panes.indices.contains(cursor) {
                return group.panes[cursor].commandId
            }
            return group.commandId
        case let .wholeWorkspace(groupIndex):
            return state.groups[groupIndex].commandId
        case let .pane(groupIndex, paneIndex):
            return state.groups[groupIndex].panes[paneIndex].commandId
        }
    }

    /// Where each team agent runs, read from `CommandPaletteAgentDirectory`.
    /// Building the palette asks nothing of `TeamOrchestrator` or of any
    /// host: the directory refreshes on its own triggers.
    private func commandPaletteAgentPlacement() -> (
        byPanel: [UUID: CommandPaletteSwitcherAgent], paneless: [CommandPalettePanelessAgent]
    ) {
        var roster: [CommandPaletteRosterAgent] = []
        var hosts: [String: CommandPaletteSwitcherHost] = [:]
        // A Mac that serves peers from its app runs team surfaces on its
        // session owner, so a team pane's lease names that endpoint and not
        // the host's serving socket.
        var paletteKeys: [PeerPaneHostKey: String] = [:]
        for host in RemoteHostStore.shared.sortedHosts where host.isConnected {
            let spec = host.paneHostSpec
            // A loopback host's teams are this Mac's own, already listed locally.
            guard !spec.targetsLocalPeerServer else { continue }
            let switcherHost = Self.commandPaletteSwitcherHost(for: spec.hostKey)
            hosts[switcherHost.key] = switcherHost
            paletteKeys[spec.hostKey] = switcherHost.key
            if let teamKey = host.teamHostSpec?.hostKey, paletteKeys[teamKey] == nil {
                paletteKeys[teamKey] = switcherHost.key
            }
            roster += Self.commandPaletteRosterAgents(host.teams, hostKey: switcherHost.key)
        }
        var surfacePanels: [CommandPaletteSurfaceKey: UUID] = [:]
        var livePanels = Set<UUID>()
        for context in commandPaletteSwitcherWindowContexts() {
            for workspace in context.tabManager.tabs {
                let mirrorKey = workspace.peerMirror?.lease.key
                for (panelId, panel) in workspace.panels {
                    livePanels.insert(panelId)
                    guard let hostKey = (panel as? TerminalPanel)?.remoteHostKey
                            ?? workspace.remoteAgentPaneSessions[panelId]?.lease.key
                            ?? mirrorKey,
                          let surfaceID = workspace.peerSurfaceID(forPanelID: panelId) else { continue }
                    let paletteKey = paletteKeys[hostKey] ?? Self.commandPaletteSwitcherHost(for: hostKey).key
                    let key = CommandPaletteSurfaceKey(hostKey: paletteKey, surfaceID: surfaceID)
                    if surfacePanels[key] == nil { surfacePanels[key] = panelId }
                }
            }
        }
        for (key, panelId) in CommandPaletteSwitcherModel.remoteSurfacePanels(commandPaletteRemoteWorkspaceSources())
        where surfacePanels[key] == nil {
            surfacePanels[key] = panelId
        }
        let directory = CommandPaletteAgentDirectory.shared
        // A closed pane's id stays in the team until the team notices; the
        // agent is then listed without a pane instead of under no row at all.
        var local = directory.local
        local.panels = local.panels.filter { livePanels.contains($0.value) }
        return CommandPaletteSwitcherModel.placeAgents(
            local: local,
            roster: roster,
            remoteRecipients: directory.remoteRecipients,
            surfacePanels: surfacePanels,
            hosts: hosts
        )
    }

    private static func commandPaletteRosterAgents(
        _ teams: [RemoteTeamSummary], hostKey: String
    ) -> [CommandPaletteRosterAgent] {
        teams.flatMap { team -> [CommandPaletteRosterAgent] in
            var agents: [CommandPaletteRosterAgent] = []
            if !team.leaderSurfaceID.isEmpty {
                agents.append(CommandPaletteRosterAgent(
                    hostKey: hostKey,
                    teamName: team.name,
                    agentID: team.leaderSurfaceID.map { String(format: "%02x", $0) }.joined(),
                    name: "leader",
                    provider: team.leaderCLI.isEmpty ? "unknown" : team.leaderCLI,
                    isLeader: true,
                    surfaceID: team.leaderSurfaceID
                ))
            }
            agents += team.members.map { member in
                CommandPaletteRosterAgent(
                    hostKey: hostKey,
                    teamName: team.name,
                    agentID: member.agentInstanceID,
                    name: member.name,
                    provider: member.cli.isEmpty ? "unknown" : member.cli,
                    isLeader: false,
                    surfaceID: member.surfaceID.isEmpty ? nil : member.surfaceID
                )
            }
            return agents
        }
    }

    /// The connected hosts whose teams the directory asks about, with what
    /// would make it ask again.
    static func commandPaletteAgentHostSnapshots() -> [CommandPaletteAgentHostSnapshot] {
        RemoteHostStore.shared.sortedHosts.compactMap { host in
            let spec = host.paneHostSpec
            // nil until the handshake says where team work runs.
            guard host.isConnected, !spec.targetsLocalPeerServer, let teamHost = host.teamHostSpec else { return nil }
            let teams = host.teams.sorted { $0.name < $1.name }
            return CommandPaletteAgentHostSnapshot(
                teamHost: teamHost,
                paletteHostKey: commandPaletteSwitcherHost(for: spec.hostKey).key,
                teams: teams.map { CommandPaletteAgentHostSnapshot.Team(name: $0.name, projectID: $0.projectID) },
                signature: teams.map { team in
                    ([team.name, team.leaderSurfaceID.base64EncodedString()] + team.members.map(\.agentInstanceID).sorted())
                        .joined(separator: "/")
                }
            )
        }
    }

    /// This Mac's team agents, from the same rows `team.recipients` answers
    /// with. It reads session and inbox state on the main actor, so the
    /// directory calls it when the palette opens or a team changes.
    static func commandPaletteLocalAgents() -> CommandPaletteLocalAgents {
        let orchestrator = TeamOrchestrator.shared
        var local = CommandPaletteLocalAgents()
        for team in orchestrator.teams.values.sorted(by: { $0.id < $1.id }) {
            // The display host in a row is unused here; an empty name skips
            // resolving this Mac's host name.
            guard let rows = orchestrator.meshRecipients(teamName: team.id, projectID: nil, hostname: "") else { continue }
            local.recipients += rows.compactMap { CommandPaletteAgentRecipient(row: $0) }
            for agent in team.agents {
                if let panelId = agent.panelId {
                    local.panels[CommandPaletteAgentKey(teamName: team.id, agentID: agent.agentInstanceId)] = panelId
                }
            }
            local.panels[CommandPaletteAgentKey(teamName: team.id, agentID: team.leaderPanelId.uuidString)] = team.leaderPanelId
        }
        return local
    }

    /// Asks one host for the recipients of each of its teams over a single
    /// session, one call after another. A team the host refuses or does not
    /// answer for in time is left out, and the palette shows its roster.
    static func commandPaletteFetchRemoteRecipients(
        _ snapshot: CommandPaletteAgentHostSnapshot
    ) async -> [String: [CommandPaletteAgentRecipient]] {
        guard let lease = try? await PeerPaneHostRegistry.shared.acquire(snapshot.teamHost) else { return [:] }
        defer { PeerPaneHostRegistry.shared.release(lease) }
        guard let connection = try? await PeerRelaySession.connect(hostSockPath: lease.hostSockPath) else { return [:] }
        defer { Task { await connection.cancel() } }
        // An app host answers a peer's team call through a bridge that holds
        // its main thread while the lookup waits for that same thread; read
        // from the code, not measured, that would freeze the host's window
        // until the call times out. Only a daemon is asked; an app host's
        // agents keep their roster rows.
        guard !RemoteHostStore.looksLikeGUIPeerHost(connection.hostCapabilities) else { return [:] }
        var answered: [String: [CommandPaletteAgentRecipient]] = [:]
        teams: for team in snapshot.teams {
            // The host disconnected or changed; its answer would be dropped.
            if Task.isCancelled { break }
            // A daemon finds a team by name only when it runs the team itself;
            // a Project it shows is found by its id.
            let selectors: [[String: String]] = [["team_name": team.name]]
                + (team.projectID.isEmpty ? [] : [["project_id": team.projectID]])
            for selector in selectors {
                guard let params = try? JSONSerialization.data(withJSONObject: selector),
                      let json = String(data: params, encoding: .utf8) else { continue }
                // A host without `team.call.v1` throws, and so does a timed-out
                // read, which leaves the session unusable for the next call.
                guard let response = try? await connection.session.callTeam(
                    method: "team.recipients", paramsJSON: json, timeoutSeconds: 3
                ) else { break teams }
                guard response.ok,
                      let data = response.resultJson.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = object["recipients"] as? [[String: Any]] else { continue }
                answered[team.name] = rows.compactMap {
                    CommandPaletteAgentRecipient(row: $0, hostKey: snapshot.paletteHostKey)
                }
                continue teams
            }
        }
        return answered
    }

    private func commandPaletteSwitcherWorkspaceInputs() -> [CommandPaletteSwitcherWorkspaceInput] {
        let placement = commandPaletteAgentPlacement()
        let agentsByPanel = placement.byPanel
        var inputs: [CommandPaletteSwitcherWorkspaceInput] = []
        for context in commandPaletteSwitcherWindowContexts() {
            var workspaces = context.tabManager.tabs
            let selectedWorkspaceId = context.selectedWorkspaceId ?? context.tabManager.selectedTabId
            if let selectedWorkspaceId,
               let selectedIndex = workspaces.firstIndex(where: { $0.id == selectedWorkspaceId }) {
                workspaces.insert(workspaces.remove(at: selectedIndex), at: 0)
            }
            for workspace in workspaces {
                let workspaceKey = workspace.id.uuidString.lowercased()
                let mirrorHost = workspace.peerMirror.map { Self.commandPaletteSwitcherHost(for: $0.lease.key) }
                let panes = workspace.sidebarOrderedPanelIds().compactMap { panelId -> CommandPaletteSwitcherPaneInput? in
                    guard let panel = workspace.panels[panelId] else { return nil }
                    let host = (panel as? TerminalPanel)?.remoteHostKey.map(Self.commandPaletteSwitcherHost(for:))
                        ?? mirrorHost
                        ?? .local
                    let metadata = commandPalettePanelSearchMetadata(in: workspace, panelId: panelId)
                    return CommandPaletteSwitcherPaneInput(
                        panelId: panelId,
                        commandId: "switcher.surface.\(workspaceKey).\(panelId.uuidString.lowercased())",
                        title: panelDisplayName(workspace: workspace, panelId: panelId, fallback: panel.displayTitle),
                        directory: metadata.directories.first,
                        branch: metadata.branches.first,
                        ports: metadata.ports,
                        host: host,
                        isBrowser: panel.panelType == .browser,
                        agent: agentsByPanel[panelId]
                    )
                }
                inputs.append(
                    CommandPaletteSwitcherWorkspaceInput(
                        workspaceId: workspace.id,
                        commandId: "switcher.workspace.\(workspaceKey)",
                        name: workspaceDisplayName(workspace),
                        isCurrent: context.windowId == windowId && workspace.id == selectedWorkspaceId,
                        windowLabel: context.windowLabel,
                        mirrorHost: mirrorHost,
                        panes: panes,
                        layout: Self.commandPaletteSwitcherLayoutNode(workspace.bonsplitController.treeSnapshot(), in: workspace),
                        focusedPanelId: workspace.focusedPanelId
                    )
                )
            }
        }
        inputs += CommandPaletteSwitcherModel.remoteWorkspaceInputs(commandPaletteRemoteWorkspaceSources())
        inputs += CommandPaletteSwitcherModel.detachedInputs(
            DetachedShellStore.shared.groups,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        )
        inputs += CommandPaletteSwitcherModel.panelessAgentInputs(
            placement.paneless,
            groupName: LanguageSettings.localized("Agents without a pane")
        )
        return inputs
    }

    private static func commandPaletteSwitcherHost(for key: PeerPaneHostKey) -> CommandPaletteSwitcherHost {
        CommandPaletteSwitcherHost(key: key.description, label: PeerHostProfileStore.shared.displayLabel(for: key))
    }

    private static func commandPaletteSwitcherLayoutNode(
        _ node: ExternalTreeNode,
        in workspace: Workspace
    ) -> CommandPaletteSwitcherLayoutNode {
        switch node {
        case let .pane(pane):
            let panelId: (String) -> UUID? = { tabId in
                UUID(uuidString: tabId).flatMap { workspace.panelIdFromSurfaceId(TabID(uuid: $0)) }
            }
            return .pane(
                panelIds: pane.tabs.compactMap { panelId($0.id) },
                selectedPanelId: pane.selectedTabId.flatMap(panelId)
            )
        case let .split(split):
            return .split(
                sideBySide: split.orientation == SplitOrientation.horizontal.rawValue,
                position: split.dividerPosition,
                first: commandPaletteSwitcherLayoutNode(split.first, in: workspace),
                second: commandPaletteSwitcherLayoutNode(split.second, in: workspace)
            )
        }
    }

    private func commandPaletteSwitcherList(_ state: CommandPaletteSwitcherViewState) -> some View {
        let contentHeight = state.rows.reduce(CommandPaletteSwitcherMetrics.listVerticalPadding * 2) {
            $0 + CommandPaletteSwitcherMetrics.height(of: $1, style: state.style)
        }
        let emptyHeight: CGFloat = 44
        let previewMinHeight: CGFloat = 340
        let listHeight: CGFloat = {
            let base = state.rows.isEmpty ? emptyHeight : min(CommandPaletteSwitcherMetrics.listMaxHeight, contentHeight)
            return state.style == .preview ? max(base, previewMinHeight) : base
        }()
        let list = ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if state.rows.isEmpty {
                        Text(commandPaletteSwitcherEmptyText(state))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    } else {
                        ForEach(state.rows) { row in
                            CommandPaletteSwitcherRowView(
                                row: row,
                                groups: state.groups,
                                hosts: state.allHosts,
                                style: state.style,
                                isSelected: row.id == state.selectedRowId,
                                query: state.query,
                                showsWorkspaceHost: state.showsWorkspaceHost,
                                paneCursor: row.group.flatMap { state.paneCursors[state.groups[$0].id] } ?? -1
                            )
                            .id(row.id)
                            .onTapGesture {
                                guard row.isSelectable else { return }
                                commandPaletteSwitcherSelectedRowId = row.id
                                activateCommandPaletteSwitcherRow(row, in: state)
                            }
                        }
                    }
                }
                .padding(.vertical, CommandPaletteSwitcherMetrics.listVerticalPadding)
            }
            .frame(height: listHeight)
            .onChange(of: state.selectedRowId) { _, selected in
                guard let selected else { return }
                withAnimation(.easeOut(duration: 0.1)) {
                    proxy.scrollTo(selected)
                }
            }
        }
        return Group {
            if state.style == .preview {
                HStack(spacing: 0) {
                    list.frame(width: CommandPaletteSwitcherMetrics.previewListWidth)
                    Divider()
                    CommandPaletteSwitcherPreviewPane(
                        row: state.selectedRow,
                        groups: state.groups,
                        query: state.query,
                        onSelectPane: { pane in
                            guard let command = state.commandsById[pane.commandId] else {
                                NSSound.beep()
                                return
                            }
                            runCommandPaletteCommand(command)
                        }
                    )
                }
                .frame(height: max(listHeight, CommandPaletteSwitcherMetrics.previewMinHeight))
            } else {
                list
            }
        }
    }

    private func commandPaletteSwitcherEmptyText(_ state: CommandPaletteSwitcherViewState) -> String {
        if let scope = commandPaletteSwitcherHostScope,
           let host = state.allHosts.first(where: { $0.key == scope }) {
            return "Nothing on \(host.label) matches your search."
        }
        return "No workspace or pane matches your search."
    }

    private func commandPaletteFooterHints(switcherState: CommandPaletteSwitcherViewState?) -> [CommandPaletteFooterHint] {
        guard let switcherState else {
            let runLabel = commandPaletteListScope == .commands ? "Run" : "Open"
            return [
                CommandPaletteFooterHint(keys: ["↑", "↓"], label: "Move"),
                CommandPaletteFooterHint(keys: ["↵"], label: runLabel),
                CommandPaletteFooterHint(keys: ["esc"], label: "Close")
            ]
        }
        var hints: [CommandPaletteFooterHint]
        switch switcherState.style {
        case .layoutMap:
            hints = [
                CommandPaletteFooterHint(keys: ["↑", "↓"], label: "Workspace"),
                CommandPaletteFooterHint(keys: ["←", "→"], label: "Pane"),
                CommandPaletteFooterHint(keys: ["↵"], label: "Switch")
            ]
        case .hostScopes:
            hints = [
                CommandPaletteFooterHint(keys: ["↑", "↓"], label: "Move"),
                CommandPaletteFooterHint(keys: ["←", "→"], label: "Fold"),
                CommandPaletteFooterHint(keys: ["↵"], label: "Switch")
            ]
        case .tree, .preview, .classic:
            hints = [
                CommandPaletteFooterHint(keys: ["↑", "↓"], label: "Move"),
                CommandPaletteFooterHint(keys: ["↵"], label: "Switch")
            ]
        }
        // A detached shell has nowhere to switch to: Return restores it.
        if let group = switcherState.selectedRow?.group, switcherState.groups[group].isDetached,
           let index = hints.firstIndex(where: { $0.keys == ["↵"] }) {
            hints[index] = CommandPaletteFooterHint(keys: ["↵"], label: "Restore")
        }
        if let action = commandPaletteBringHereAction(in: switcherState) {
            hints.append(CommandPaletteFooterHint(keys: ["⌥", "↵"], label: action.footerLabel))
        }
        if commandPaletteSwitcherHostScope != nil, switcherState.style != .hostScopes {
            hints.append(CommandPaletteFooterHint(keys: ["⌫"], label: "All hosts"))
        }
        return hints
    }

    private func commandPaletteFooterCount(switcherState: CommandPaletteSwitcherViewState?, resultCount: Int) -> Text {
        guard let switcherState else {
            return resultCount == 1 ? Text("\(resultCount) result") : Text("\(resultCount) results")
        }
        // Agents without a pane are neither a workspace nor a pane.
        let shownGroups = Set(switcherState.rows.compactMap(\.group)).map { switcherState.groups[$0] }
            .filter { !$0.isAgentDirectory }
        let workspaces = shownGroups.count
        let panes = shownGroups.reduce(0) { total, group in
            let showsAll = switcherState.query.isEmpty || group.workspaceMatches
            return total + (showsAll ? group.panes.count : group.matchedPanes.count)
        }
        return (workspaces == 1 ? Text("\(workspaces) workspace") : Text("\(workspaces) workspaces"))
            + Text(verbatim: " · ")
            + (panes == 1 ? Text("\(panes) pane") : Text("\(panes) panes"))
    }

    private func resetCommandPaletteSwitcherNavigation() {
        commandPaletteSwitcherSelectedRowId = nil
        commandPaletteSwitcherPaneCursor = [:]
        commandPaletteSwitcherExpanded = [:]
        commandPaletteSwitcherCollapsedHosts = []
    }

    private func setCommandPaletteSwitcherHostScope(_ scope: String?) {
        commandPaletteSwitcherHostScope = scope
        resetCommandPaletteSwitcherNavigation()
        resetCommandPaletteSearchFocus()
        syncCommandPaletteDebugStateForObservedWindow()
    }

    private func setCommandPaletteSwitcherGrouping(_ grouping: CommandPaletteSwitcherGrouping) {
        commandPaletteSwitcherGroupingRaw = grouping.rawValue
        commandPaletteSwitcherSelectedRowId = nil
        resetCommandPaletteSearchFocus()
        syncCommandPaletteDebugStateForObservedWindow()
    }

    private func activateCommandPaletteSwitcherRow(
        _ row: CommandPaletteSwitcherRow,
        in state: CommandPaletteSwitcherViewState
    ) {
        if case let .host(host) = row.kind {
            if !commandPaletteQuery.isEmpty {
                commandPaletteQuery = ""
            }
            setCommandPaletteSwitcherHostScope(host.key)
            return
        }
        guard let commandId = commandPaletteSwitcherCommandId(for: row, in: state),
              let command = state.commandsById[commandId] else {
            NSSound.beep()
            return
        }
        runCommandPaletteCommand(command)
    }

    private func moveCommandPaletteSwitcherSelection(by delta: Int) {
        let state = commandPaletteSwitcherViewState()
        guard let next = CommandPaletteSwitcherModel.move(
            selection: state.selectedRowId,
            by: delta,
            in: state.rows,
            wraps: false
        ) else {
            commandPaletteNavigationIgnoredEmptyCount += 1
            syncCommandPaletteDebugStateForObservedWindow()
            NSSound.beep()
            return
        }
        commandPaletteSwitcherSelectedRowId = next
        syncCommandPaletteDebugStateForObservedWindow()
    }

    private var commandPaletteSearchHasMarkedText: Bool {
        ((observedWindow ?? NSApp.keyWindow)?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
    }

    private var commandPaletteSearchCaretAtEnd: Bool {
        guard let editor = (observedWindow ?? NSApp.keyWindow)?.firstResponder as? NSTextView else { return true }
        guard !editor.hasMarkedText() else { return false }
        let range = editor.selectedRange()
        return range.length == 0 && range.location == (editor.string as NSString).length
    }

    private func handleCommandPaletteSwitcherHorizontalKey(forward: Bool) -> BackportKeyPressResult {
        guard commandPaletteUsesSwitcherView else { return .ignored }
        let style = commandPaletteSwitcherStyle
        guard style == .layoutMap || style == .hostScopes else { return .ignored }
        guard commandPaletteSearchCaretAtEnd else { return .ignored }
        let state = commandPaletteSwitcherViewState()
        guard let row = state.selectedRow else { return .ignored }

        switch (style, row.kind) {
        case let (.layoutMap, .workspace(groupIndex)):
            let group = state.groups[groupIndex]
            guard group.panes.count > 1 else { return .handled }
            let cursor = state.paneCursors[group.id] ?? -1
            commandPaletteSwitcherPaneCursor[group.id] = CommandPaletteSwitcherModel.cyclePaneCursor(
                cursor,
                paneCount: group.panes.count,
                forward: forward
            )
        case let (.hostScopes, .host(host)):
            guard commandPaletteQuery.isEmpty else { return .handled }
            if forward {
                commandPaletteSwitcherCollapsedHosts.remove(host.key)
            } else {
                commandPaletteSwitcherCollapsedHosts.insert(host.key)
            }
        case let (.hostScopes, .workspace(groupIndex)):
            commandPaletteSwitcherExpanded[state.groups[groupIndex].id] = forward
        case let (.hostScopes, .pane(groupIndex, _)):
            guard !forward else { return .handled }
            let group = state.groups[groupIndex]
            commandPaletteSwitcherExpanded[group.id] = false
            commandPaletteSwitcherSelectedRowId = "ws:\(group.id.uuidString)"
        default:
            return .ignored
        }
        syncCommandPaletteDebugStateForObservedWindow()
        return .handled
    }

    private func handleCommandPaletteSwitcherTabKey(backward: Bool) -> BackportKeyPressResult {
        guard commandPaletteUsesSwitcherView, commandPaletteSwitcherStyle == .hostScopes else { return .ignored }
        let hosts = commandPaletteSwitcherViewState().allHosts
        let scopes: [String?] = [nil] + hosts.map(\.key)
        let current = scopes.firstIndex(of: commandPaletteSwitcherHostScope) ?? 0
        let next = (current + (backward ? scopes.count - 1 : 1)) % scopes.count
        setCommandPaletteSwitcherHostScope(scopes[next])
        return .handled
    }

    private func handleCommandPaletteSwitcherDeleteKey() -> BackportKeyPressResult {
        guard commandPaletteUsesSwitcherView,
              !commandPaletteSearchHasMarkedText,
              commandPaletteQuery.isEmpty,
              commandPaletteSwitcherHostScope != nil else { return .ignored }
        setCommandPaletteSwitcherHostScope(nil)
        return .handled
    }

    private func commandPaletteBringHereAction(
        in state: CommandPaletteSwitcherViewState
    ) -> CommandPaletteBringHereAction? {
        let commandId = state.selectedRow.flatMap { commandPaletteSwitcherCommandId(for: $0, in: state) }
        return CommandPaletteSwitcherModel.bringHereAction(
            source: commandId.flatMap(commandPaletteBringHereSource(commandId:)),
            destinationIsMirror: tabManager.selectedWorkspace.map(\.isPeerMirror),
            destinationAcceptsAddedPanes: tabManager.selectedWorkspace?.peerMirror?.acceptsAddedPanes ?? false
        )
    }

    private func commandPaletteBringHereSource(commandId: String) -> CommandPaletteBringHereSource? {
        if let key = CommandPaletteSwitcherModel.detachedShellKey(commandId: commandId) {
            return DetachedShellStore.shared.shell(key: key) == nil ? nil : .detachedShell
        }
        if let remote = CommandPaletteSwitcherModel.remoteSurfaceTarget(commandId: commandId) {
            let listed = Self.commandPaletteRemoteWorkspace(hostID: remote.hostID, workspaceID: remote.workspaceID)?
                .workspace.panes.contains { $0.id == remote.surfaceID } ?? false
            return .hostPane(listed: listed)
        }
        guard let target = CommandPaletteSwitcherModel.surfaceTarget(commandId: commandId),
              let manager = AppDelegate.shared?.tabManagerFor(tabId: target.workspaceId) ?? Optional(tabManager),
              let source = manager.tabs.first(where: { $0.id == target.workspaceId }),
              let panel = source.panels[target.panelId] else { return nil }
        return .workspacePane(
            isInDestination: source.id == tabManager.selectedWorkspace?.id,
            isRelayViewer: (panel as? TerminalPanel)?.copyableRelaySession != nil,
            sourceIsMirror: source.isPeerMirror,
            hasAddableOrigin: tabManager.selectedWorkspace?.isPeerMirror == true
                && AddOriginPaneSource.origin(ofPanel: target.panelId, in: source) != nil
        )
    }

    // Option+Return: reuse the tab-drop path (Workspace.bringPanelHere) to move the
    // selected pane into this window's selected workspace as a split. Always handled
    // so the key never reaches the text field or the plain-Return activation.
    private func handleCommandPaletteBringHereKey() -> BackportKeyPressResult {
        guard isCommandPalettePresented,
              case .commands = commandPaletteMode,
              commandPaletteListScope == .switcher,
              !commandPaletteSearchHasMarkedText else { return .ignored }

        let commandId: String?
        if commandPaletteUsesSwitcherView {
            let state = commandPaletteSwitcherViewState()
            commandId = state.selectedRow.flatMap { commandPaletteSwitcherCommandId(for: $0, in: state) }
        } else {
            let results = Array(commandPaletteResults)
            commandId = results.isEmpty
                ? nil
                : results[commandPaletteSelectedIndex(resultCount: results.count)].command.id
        }

        // A shell the daemon runs that no pane shows: show it in a tab here.
        if let commandId,
           let key = CommandPaletteSwitcherModel.detachedShellKey(commandId: commandId) {
            guard let destination = tabManager.selectedWorkspace,
                  destination.peerMirror == nil,
                  let shell = DetachedShellStore.shared.shell(key: key) else {
                NSSound.beep()
                return .handled
            }
            DetachedShellRecovery.attach(shell, to: destination)
            recordCommandPaletteUsage(commandId)
            dismissCommandPalette(restoreFocus: false)
            return .handled
        }

        // A pane on a host workspace that no local workspace mirrors: attach
        // it beside the focused pane here, leaving the host layout alone.
        if let commandId,
           let remote = CommandPaletteSwitcherModel.remoteSurfaceTarget(commandId: commandId) {
            guard let destination = tabManager.selectedWorkspace,
                  destination.peerMirror == nil,
                  let target = Self.commandPaletteRemoteWorkspace(hostID: remote.hostID, workspaceID: remote.workspaceID),
                  let pane = target.workspace.panes.first(where: { $0.id == remote.surfaceID }) else {
                NSSound.beep()
                return .handled
            }
            RemoteHostStore.shared.openPaneInCurrentWorkspace(pane, workspace: target.workspace, host: target.host)
            recordCommandPaletteUsage(commandId)
            dismissCommandPalette(restoreFocus: false)
            return .handled
        }

        guard let commandId,
              let target = CommandPaletteSwitcherModel.surfaceTarget(commandId: commandId),
              let destination = tabManager.selectedWorkspace,
              let sourceManager = AppDelegate.shared?.tabManagerFor(tabId: target.workspaceId) ?? Optional(tabManager),
              let source = sourceManager.tabs.first(where: { $0.id == target.workspaceId }),
              source.id != destination.id,
              destination.bringPanelHere(from: source, panelId: target.panelId) else {
            NSSound.beep()
            return .handled
        }
        recordCommandPaletteUsage(commandId)
        dismissCommandPalette(restoreFocus: false)
        return .handled
    }

    private func commandPaletteSwitcherWindowContexts() -> [CommandPaletteSwitcherWindowContext] {
        let fallback = CommandPaletteSwitcherWindowContext(
            windowId: windowId,
            tabManager: tabManager,
            selectedWorkspaceId: tabManager.selectedTabId,
            windowLabel: nil
        )

        guard let appDelegate = AppDelegate.shared else { return [fallback] }
        let summaries = appDelegate.listMainWindowSummaries()
        guard !summaries.isEmpty else { return [fallback] }

        let orderedSummaries = summaries.sorted { lhs, rhs in
            let lhsIsCurrent = lhs.windowId == windowId
            let rhsIsCurrent = rhs.windowId == windowId
            if lhsIsCurrent != rhsIsCurrent { return lhsIsCurrent }
            if lhs.isKeyWindow != rhs.isKeyWindow { return lhs.isKeyWindow }
            if lhs.isVisible != rhs.isVisible { return lhs.isVisible }
            return lhs.windowId.uuidString < rhs.windowId.uuidString
        }

        var windowLabelById: [UUID: String] = [:]
        if orderedSummaries.count > 1 {
            for (index, summary) in orderedSummaries.enumerated() where summary.windowId != windowId {
                windowLabelById[summary.windowId] = "Window \(index + 1)"
            }
        }

        var contexts: [CommandPaletteSwitcherWindowContext] = []
        var seenWindowIds: Set<UUID> = []
        for summary in orderedSummaries {
            guard let manager = appDelegate.tabManagerFor(windowId: summary.windowId) else { continue }
            guard seenWindowIds.insert(summary.windowId).inserted else { continue }
            contexts.append(
                CommandPaletteSwitcherWindowContext(
                    windowId: summary.windowId,
                    tabManager: manager,
                    selectedWorkspaceId: summary.selectedWorkspaceId,
                    windowLabel: windowLabelById[summary.windowId]
                )
            )
        }

        if contexts.isEmpty {
            return [fallback]
        }
        return contexts
    }

    private func commandPaletteSwitcherSubtitle(base: String, windowLabel: String?) -> String {
        guard let windowLabel else { return base }
        return "\(base) • \(windowLabel)"
    }

    private func commandPaletteWindowKeywords(windowLabel: String?) -> [String] {
        guard let windowLabel else { return [] }
        return ["window", windowLabel.lowercased()]
    }

    private func focusCommandPaletteSwitcherTarget(
        windowId: UUID,
        tabManager: TabManager,
        workspaceId: UUID,
        panelId: UUID?
    ) {
        _ = AppDelegate.shared?.focusMainWindow(windowId: windowId)
        if let panelId {
            tabManager.focusTab(workspaceId, surfaceId: panelId, suppressFlash: true)
        } else {
            tabManager.focusTab(workspaceId, suppressFlash: true)
        }
    }

    private func commandPaletteWorkspaceSearchMetadata(for workspace: Workspace) -> CommandPaletteSwitcherSearchMetadata {
        // Keep workspace rows coarse so surface rows win for directory/branch-specific queries.
        let directories = [workspace.currentDirectory]
        let branches = [workspace.gitBranch?.branch].compactMap { $0 }
        let ports = workspace.listeningPorts
        return CommandPaletteSwitcherSearchMetadata(
            directories: directories,
            branches: branches,
            ports: ports
        )
    }

    private func commandPalettePanelSearchMetadata(in workspace: Workspace, panelId: UUID) -> CommandPaletteSwitcherSearchMetadata {
        var directories: [String] = []
        if let directory = workspace.panelDirectories[panelId] {
            directories.append(directory)
        } else if workspace.focusedPanelId == panelId {
            directories.append(workspace.currentDirectory)
        }

        var branches: [String] = []
        if let branch = workspace.panelGitBranches[panelId]?.branch {
            branches.append(branch)
        } else if workspace.focusedPanelId == panelId, let branch = workspace.gitBranch?.branch {
            branches.append(branch)
        }

        var ports = workspace.surfaceListeningPorts[panelId] ?? []
        if ports.isEmpty, workspace.panels.count == 1 {
            ports = workspace.listeningPorts
        }

        return CommandPaletteSwitcherSearchMetadata(
            directories: directories,
            branches: branches,
            ports: ports
        )
    }

    private func commandPaletteCommands() -> [CommandPaletteCommand] {
        let context = commandPaletteContextSnapshot()
        let contributions = commandPaletteCommandContributions()
        var handlerRegistry = CommandPaletteHandlerRegistry()
        registerCommandPaletteHandlers(&handlerRegistry)

        var commands: [CommandPaletteCommand] = []
        commands.reserveCapacity(contributions.count)
        var nextRank = 0

        for contribution in contributions {
            guard contribution.when(context), contribution.enablement(context) else { continue }
            guard let action = handlerRegistry.handler(for: contribution.commandId) else {
                assertionFailure("No command palette handler registered for \(contribution.commandId)")
                continue
            }
            commands.append(
                CommandPaletteCommand(
                    id: contribution.commandId,
                    rank: nextRank,
                    title: contribution.title(context),
                    subtitle: contribution.subtitle(context),
                    shortcutHint: commandPaletteShortcutHint(for: contribution, context: context),
                    keywords: contribution.keywords,
                    dismissOnRun: contribution.dismissOnRun,
                    action: action
                )
            )
            nextRank += 1
        }

        return commands
    }

    private func commandPaletteShortcutHint(
        for contribution: CommandPaletteCommandContribution,
        context: CommandPaletteContextSnapshot
    ) -> String? {
        // Preserve browser reload semantics for Cmd+R when a browser tab is focused.
        if contribution.commandId == "palette.renameTab",
           context.bool(CommandPaletteContextKeys.panelIsBrowser) {
            return nil
        }
        if let action = commandPaletteShortcutAction(for: contribution.commandId) {
            return KeyboardShortcutSettings.shortcut(for: action).displayString
        }
        if let staticShortcut = commandPaletteStaticShortcutHint(for: contribution.commandId) {
            return staticShortcut
        }
        return contribution.shortcutHint
    }

    private func commandPaletteShortcutAction(for commandId: String) -> KeyboardShortcutSettings.Action? {
        switch commandId {
        case "palette.newWorkspace":
            return .newTab
        case "palette.newWindow":
            return .newWindow
        case "palette.newTerminalTab":
            return .newSurface
        case "palette.newBrowserTab":
            return .openBrowser
        case "palette.closeWindow":
            return .closeWindow
        case "palette.toggleSidebar":
            return .toggleSidebar
        case "palette.showNotifications":
            return .showNotifications
        case "palette.jumpUnread":
            return .jumpToUnread
        case "palette.renameTab":
            return .renameTab
        case "palette.renameWorkspace":
            return .renameWorkspace
        case "palette.nextWorkspace":
            return .nextSidebarTab
        case "palette.previousWorkspace":
            return .prevSidebarTab
        case "palette.nextTabInPane":
            return .nextSurface
        case "palette.previousTabInPane":
            return .prevSurface
        case "palette.browserToggleDevTools":
            return .toggleBrowserDeveloperTools
        case "palette.browserConsole":
            return .showBrowserJavaScriptConsole
        case "palette.browserSplitRight", "palette.terminalSplitBrowserRight":
            return .splitBrowserRight
        case "palette.browserSplitDown", "palette.terminalSplitBrowserDown":
            return .splitBrowserDown
        case "palette.terminalSplitRight":
            return .splitRight
        case "palette.terminalSplitDown":
            return .splitDown
        default:
            return nil
        }
    }

    private func commandPaletteStaticShortcutHint(for commandId: String) -> String? {
        switch commandId {
        case "palette.closeTab":
            return "⌘W"
        case "palette.closeWorkspace":
            return "⌘⇧W"
        case "palette.reopenClosedBrowserTab":
            return "⌘⇧T"
        case "palette.openSettings":
            return "⌘,"
        case "palette.browserBack":
            return "⌘["
        case "palette.browserForward":
            return "⌘]"
        case "palette.browserReload":
            return "⌘R"
        case "palette.browserFocusAddressBar":
            return "⌘L"
        case "palette.browserZoomIn":
            return "⌘="
        case "palette.browserZoomOut":
            return "⌘-"
        case "palette.browserZoomReset":
            return "⌘0"
        case "palette.terminalFind":
            return "⌘F"
        case "palette.terminalFindNext":
            return "⌘G"
        case "palette.terminalFindPrevious":
            return "⌘⇧G"
        case "palette.terminalHideFind":
            return "⌘⇧F"
        case "palette.terminalUseSelectionForFind":
            return "⌘E"
        default:
            return nil
        }
    }

    private func commandPaletteContextSnapshot() -> CommandPaletteContextSnapshot {
        var snapshot = CommandPaletteContextSnapshot()

        if let workspace = tabManager.selectedWorkspace {
            snapshot.setBool(CommandPaletteContextKeys.hasWorkspace, true)
            snapshot.setString(CommandPaletteContextKeys.workspaceName, workspaceDisplayName(workspace))
            snapshot.setBool(CommandPaletteContextKeys.workspaceHasCustomName, workspace.hasAssignedName)
            snapshot.setBool(CommandPaletteContextKeys.workspaceShouldPin, !workspace.isPinned)
            if case .on = TeamOrchestrator.shared.workspaceTeamSwitchState(workspaceId: workspace.id) {
                snapshot.setBool(CommandPaletteContextKeys.workspaceTeamSwitchOn, true)
            }
        }

        if let panelContext = focusedPanelContext {
            let workspace = panelContext.workspace
            let panelId = panelContext.panelId
            let panelIsTerminal = panelContext.panel.panelType == .terminal
            snapshot.setBool(CommandPaletteContextKeys.hasFocusedPanel, true)
            snapshot.setString(
                CommandPaletteContextKeys.panelName,
                panelDisplayName(workspace: workspace, panelId: panelId, fallback: panelContext.panel.displayTitle)
            )
            snapshot.setBool(CommandPaletteContextKeys.panelIsBrowser, panelContext.panel.panelType == .browser)
            snapshot.setBool(CommandPaletteContextKeys.panelIsTerminal, panelIsTerminal)
            snapshot.setBool(CommandPaletteContextKeys.panelHasCustomName, workspace.panelCustomTitles[panelId] != nil)
            snapshot.setBool(CommandPaletteContextKeys.panelShouldPin, !workspace.isPanelPinned(panelId))
            let hasUnread = workspace.manualUnreadPanelIds.contains(panelId)
                || notificationStore.hasUnreadNotification(forTabId: workspace.id, surfaceId: panelId)
            snapshot.setBool(CommandPaletteContextKeys.panelHasUnread, hasUnread)

            if panelIsTerminal {
                let availableTargets = TerminalDirectoryOpenTarget.cachedLiveAvailableTargets
                for target in TerminalDirectoryOpenTarget.commandPaletteShortcutTargets {
                    snapshot.setBool(
                        CommandPaletteContextKeys.terminalOpenTargetAvailable(target),
                        availableTargets.contains(target)
                    )
                }
            }
        }

        if case .updateAvailable = updateViewModel.effectiveState {
            snapshot.setBool(CommandPaletteContextKeys.updateHasAvailable, true)
        }

        return snapshot
    }

    private func commandPaletteCommandContributions() -> [CommandPaletteCommandContribution] {
        func constant(_ value: String) -> (CommandPaletteContextSnapshot) -> String {
            { _ in value }
        }

        func workspaceSubtitle(_ context: CommandPaletteContextSnapshot) -> String {
            let name = context.string(CommandPaletteContextKeys.workspaceName) ?? "Workspace"
            return "Workspace • \(name)"
        }

        func panelSubtitle(_ context: CommandPaletteContextSnapshot) -> String {
            let name = context.string(CommandPaletteContextKeys.panelName) ?? "Tab"
            return "Tab • \(name)"
        }

        func browserPanelSubtitle(_ context: CommandPaletteContextSnapshot) -> String {
            let name = context.string(CommandPaletteContextKeys.panelName) ?? "Tab"
            return "Browser • \(name)"
        }

        func terminalPanelSubtitle(_ context: CommandPaletteContextSnapshot) -> String {
            let name = context.string(CommandPaletteContextKeys.panelName) ?? "Tab"
            return "Terminal • \(name)"
        }

        var contributions: [CommandPaletteCommandContribution] = []

        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.newWorkspace",
                title: constant("New Workspace"),
                subtitle: constant("Workspace"),
                keywords: ["create", "new", "workspace"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.newWindow",
                title: constant("New Window"),
                subtitle: constant("Window"),
                keywords: ["create", "new", "window"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.newTerminalTab",
                title: constant("New Tab (Terminal)"),
                subtitle: constant("Tab"),
                shortcutHint: "⌘T",
                keywords: ["new", "terminal", "tab"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.newBrowserTab",
                title: constant("New Tab (Browser)"),
                subtitle: constant("Tab"),
                shortcutHint: "⌘⇧L",
                keywords: ["new", "browser", "tab", "web"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.closeTab",
                title: constant("Close Tab"),
                subtitle: constant("Tab"),
                shortcutHint: "⌘W",
                keywords: ["close", "tab"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.closeWorkspace",
                title: constant("Close Workspace"),
                subtitle: constant("Workspace"),
                shortcutHint: "⌘⇧W",
                keywords: ["close", "workspace"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.closeWindow",
                title: constant("Close Window"),
                subtitle: constant("Window"),
                keywords: ["close", "window"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.reopenClosedBrowserTab",
                title: constant("Reopen Closed Browser Tab"),
                subtitle: constant("Browser"),
                shortcutHint: "⌘⇧T",
                keywords: ["reopen", "closed", "browser"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.toggleSidebar",
                title: constant("Toggle Sidebar"),
                subtitle: constant("Layout"),
                keywords: ["toggle", "sidebar", "layout"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.showNotifications",
                title: constant("Show Notifications"),
                subtitle: constant("Notifications"),
                keywords: ["notifications", "inbox"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.jumpUnread",
                title: constant("Jump to Latest Unread"),
                subtitle: constant("Notifications"),
                keywords: ["jump", "unread", "notification"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.openSettings",
                title: constant("Open Settings"),
                subtitle: constant("Global"),
                shortcutHint: "⌘,",
                keywords: ["settings", "preferences"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.checkForUpdates",
                title: constant("Check for Updates"),
                subtitle: constant("Global"),
                keywords: ["update", "upgrade", "release"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.applyUpdateIfAvailable",
                title: constant("Apply Update (If Available)"),
                subtitle: constant("Global"),
                keywords: ["apply", "install", "update", "available"],
                when: { $0.bool(CommandPaletteContextKeys.updateHasAvailable) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.attemptUpdate",
                title: constant("Attempt Update"),
                subtitle: constant("Global"),
                keywords: ["attempt", "check", "update", "upgrade", "release"]
            )
        )

        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.renameWorkspace",
                title: constant("Rename Workspace…"),
                subtitle: workspaceSubtitle,
                keywords: ["rename", "workspace", "title"],
                dismissOnRun: false,
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.setWorkspaceTag",
                title: constant("Set Workspace Tag…"),
                subtitle: workspaceSubtitle,
                keywords: ["tag", "bookmark", "label", "workspace"],
                dismissOnRun: false,
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.clearWorkspaceTag",
                title: constant("Clear Workspace Tag"),
                subtitle: workspaceSubtitle,
                keywords: ["tag", "bookmark", "clear", "remove"],
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.listWorktrees",
                title: constant("List Worktrees"),
                subtitle: workspaceSubtitle,
                keywords: ["worktree", "list", "git", "branch"],
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.cleanupWorktrees",
                title: constant("Cleanup Stale Worktrees"),
                subtitle: workspaceSubtitle,
                keywords: ["worktree", "cleanup", "clean", "remove", "stale"],
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.openWorktreeDir",
                title: constant("Open Worktree Directory"),
                subtitle: constant("Open in Finder"),
                keywords: ["worktree", "directory", "open", "finder"],
                when: { _ in true }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.newWorktreeWorkspace",
                title: constant("New Worktree Workspace"),
                subtitle: workspaceSubtitle,
                shortcutHint: "⌘⌥⇧N",
                keywords: ["worktree", "new", "workspace", "branch", "git", "sandbox", "isolate"],
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.clearWorkspaceName",
                title: constant("Clear Workspace Name"),
                subtitle: workspaceSubtitle,
                keywords: ["clear", "workspace", "name"],
                when: {
                    $0.bool(CommandPaletteContextKeys.hasWorkspace)
                        && $0.bool(CommandPaletteContextKeys.workspaceHasCustomName)
                }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.toggleWorkspacePin",
                title: { context in
                    context.bool(CommandPaletteContextKeys.workspaceShouldPin) ? "Pin Workspace" : "Unpin Workspace"
                },
                subtitle: workspaceSubtitle,
                keywords: ["workspace", "pin", "pinned"],
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.nextWorkspace",
                title: constant("Next Workspace"),
                subtitle: constant("Workspace Navigation"),
                keywords: ["next", "workspace", "navigate"],
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.previousWorkspace",
                title: constant("Previous Workspace"),
                subtitle: constant("Workspace Navigation"),
                keywords: ["previous", "workspace", "navigate"],
                when: { $0.bool(CommandPaletteContextKeys.hasWorkspace) }
            )
        )

        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.renameTab",
                title: constant("Rename Tab…"),
                subtitle: panelSubtitle,
                keywords: ["rename", "tab", "title"],
                dismissOnRun: false,
                when: { $0.bool(CommandPaletteContextKeys.hasFocusedPanel) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.clearTabName",
                title: constant("Clear Tab Name"),
                subtitle: panelSubtitle,
                keywords: ["clear", "tab", "name"],
                when: {
                    $0.bool(CommandPaletteContextKeys.hasFocusedPanel)
                        && $0.bool(CommandPaletteContextKeys.panelHasCustomName)
                }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.toggleTabPin",
                title: { context in
                    context.bool(CommandPaletteContextKeys.panelShouldPin) ? "Pin Tab" : "Unpin Tab"
                },
                subtitle: panelSubtitle,
                keywords: ["tab", "pin", "pinned"],
                when: { $0.bool(CommandPaletteContextKeys.hasFocusedPanel) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.toggleTabUnread",
                title: { context in
                    context.bool(CommandPaletteContextKeys.panelHasUnread) ? "Mark Tab as Read" : "Mark Tab as Unread"
                },
                subtitle: panelSubtitle,
                keywords: ["tab", "read", "unread", "notification"],
                when: { $0.bool(CommandPaletteContextKeys.hasFocusedPanel) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.nextTabInPane",
                title: constant("Next Tab in Pane"),
                subtitle: constant("Tab Navigation"),
                keywords: ["next", "tab", "pane"],
                when: { $0.bool(CommandPaletteContextKeys.hasFocusedPanel) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.previousTabInPane",
                title: constant("Previous Tab in Pane"),
                subtitle: constant("Tab Navigation"),
                keywords: ["previous", "tab", "pane"],
                when: { $0.bool(CommandPaletteContextKeys.hasFocusedPanel) }
            )
        )

        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserBack",
                title: constant("Back"),
                subtitle: browserPanelSubtitle,
                shortcutHint: "⌘[",
                keywords: ["browser", "back", "history"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserForward",
                title: constant("Forward"),
                subtitle: browserPanelSubtitle,
                shortcutHint: "⌘]",
                keywords: ["browser", "forward", "history"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserReload",
                title: constant("Reload Page"),
                subtitle: browserPanelSubtitle,
                shortcutHint: "⌘R",
                keywords: ["browser", "reload", "refresh"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserOpenDefault",
                title: constant("Open Current Page in Default Browser"),
                subtitle: browserPanelSubtitle,
                keywords: ["open", "default", "external", "browser"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserFocusAddressBar",
                title: constant("Focus Address Bar"),
                subtitle: browserPanelSubtitle,
                shortcutHint: "⌘L",
                keywords: ["browser", "address", "omnibar", "url"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserToggleDevTools",
                title: constant("Toggle Developer Tools"),
                subtitle: browserPanelSubtitle,
                keywords: ["browser", "devtools", "inspector"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserConsole",
                title: constant("Show JavaScript Console"),
                subtitle: browserPanelSubtitle,
                keywords: ["browser", "console", "javascript"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserZoomIn",
                title: constant("Zoom In"),
                subtitle: browserPanelSubtitle,
                keywords: ["browser", "zoom", "in"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserZoomOut",
                title: constant("Zoom Out"),
                subtitle: browserPanelSubtitle,
                keywords: ["browser", "zoom", "out"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserZoomReset",
                title: constant("Actual Size"),
                subtitle: browserPanelSubtitle,
                keywords: ["browser", "zoom", "reset", "actual size"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserClearHistory",
                title: constant("Clear Browser History"),
                subtitle: constant("Browser"),
                keywords: ["browser", "history", "clear"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.openDashboard",
                title: constant("Open Dashboard"),
                subtitle: constant("Term-Mesh"),
                shortcutHint: "⌘⇧D",
                keywords: ["dashboard", "monitor", "heatmap", "resources", "term-mesh"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserSplitRight",
                title: constant("Split Browser Right"),
                subtitle: constant("Browser Layout"),
                keywords: ["browser", "split", "right"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserSplitDown",
                title: constant("Split Browser Down"),
                subtitle: constant("Browser Layout"),
                keywords: ["browser", "split", "down"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.browserDuplicateRight",
                title: constant("Duplicate Browser to the Right"),
                subtitle: constant("Browser Layout"),
                keywords: ["browser", "duplicate", "clone", "split"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsBrowser) }
            )
        )

        for target in TerminalDirectoryOpenTarget.commandPaletteShortcutTargets {
            contributions.append(
                CommandPaletteCommandContribution(
                    commandId: target.commandPaletteCommandId,
                    title: constant(target.commandPaletteTitle),
                    subtitle: terminalPanelSubtitle,
                    keywords: target.commandPaletteKeywords,
                    when: { context in
                        context.bool(CommandPaletteContextKeys.panelIsTerminal)
                            && context.bool(CommandPaletteContextKeys.terminalOpenTargetAvailable(target))
                    }
                )
            )
        }
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalFind",
                title: constant("Find…"),
                subtitle: terminalPanelSubtitle,
                shortcutHint: "⌘F",
                keywords: ["terminal", "find", "search"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalFindNext",
                title: constant("Find Next"),
                subtitle: terminalPanelSubtitle,
                shortcutHint: "⌘G",
                keywords: ["terminal", "find", "next", "search"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalFindPrevious",
                title: constant("Find Previous"),
                subtitle: terminalPanelSubtitle,
                shortcutHint: "⌘⇧G",
                keywords: ["terminal", "find", "previous", "search"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalHideFind",
                title: constant("Hide Find Bar"),
                subtitle: terminalPanelSubtitle,
                shortcutHint: "⌘⇧F",
                keywords: ["terminal", "hide", "find", "search"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalRebuildRenderer",
                title: constant("Rebuild Terminal Renderer"),
                subtitle: terminalPanelSubtitle,
                shortcutHint: nil,
                keywords: ["terminal", "rebuild", "renderer", "blank", "stuck", "frozen", "redraw", "repair"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalUseSelectionForFind",
                title: constant("Use Selection for Find"),
                subtitle: terminalPanelSubtitle,
                keywords: ["terminal", "selection", "find"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalSplitRight",
                title: constant("Split Right"),
                subtitle: constant("Terminal Layout"),
                keywords: ["terminal", "split", "right"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalSplitDown",
                title: constant("Split Down"),
                subtitle: constant("Terminal Layout"),
                keywords: ["terminal", "split", "down"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalSplitBrowserRight",
                title: constant("Split Browser Right"),
                subtitle: constant("Terminal Layout"),
                keywords: ["terminal", "split", "browser", "right"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.terminalSplitBrowserDown",
                title: constant("Split Browser Down"),
                subtitle: constant("Terminal Layout"),
                keywords: ["terminal", "split", "browser", "down"],
                when: { $0.bool(CommandPaletteContextKeys.panelIsTerminal) }
            )
        )

        // --- Dev Workflow Commands ---
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.copyGitBranch",
                title: constant("Copy Git Branch"),
                subtitle: constant("Dev"),
                keywords: ["git", "branch", "copy", "clipboard"],
                when: { _ in
                    tabManager.selectedWorkspace?.gitBranch != nil
                }
            )
        )

        // --- Agent Team Commands ---
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.newAgentTeam",
                title: constant("New Agent Team…"),
                subtitle: constant("Team"),
                shortcutHint: "⌘⌥T",
                keywords: ["agent", "team", "create", "multi", "orchestrate", "claude"]
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.destroyTeam",
                title: constant("Destroy Agent Team"),
                subtitle: constant("Team"),
                keywords: ["agent", "team", "destroy", "stop", "kill", "close"],
                when: { _ in !TeamOrchestrator.shared.teams.isEmpty }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.broadcastToTeam",
                title: constant("Broadcast to All Agents"),
                subtitle: constant("Team"),
                keywords: ["agent", "team", "broadcast", "send", "all", "message"],
                when: { _ in !TeamOrchestrator.shared.teams.isEmpty }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.recycleAllAgents",
                title: constant("Recycle All Agents…"),
                subtitle: constant("Team"),
                keywords: ["agent", "team", "recycle", "restart", "hard", "reset", "transcript"],
                when: { _ in !TeamOrchestrator.shared.teams.isEmpty }
            )
        )
        // P0-5: Watch commands (team must exist; PRD P1 lists these)
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.configureWatch",
                title: constant("Configure Watch…"),
                subtitle: constant("Watch"),
                keywords: ["watch", "drift", "oversight", "monitor", "configure", "spec", "watcher"],
                when: { _ in !TeamOrchestrator.shared.teams.isEmpty }
            )
        )
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.stopWatch",
                title: constant("Stop Watch"),
                subtitle: constant("Watch"),
                keywords: ["watch", "drift", "oversight", "stop", "off", "disable"],
                when: { _ in !TeamOrchestrator.shared.teams.isEmpty }
            )
        )
        // R4: run one immediate check (watch.trigger_now). Only shown when watch is enabled
        // for at least one team (synchronous check via daemon rpcCallRaw is not used here to
        // avoid blocking; the handler provides feedback if watch is off/rejected).
        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.runWatchNow",
                title: constant("Run Watch Check Now"),
                subtitle: constant("Watch"),
                keywords: ["watch", "drift", "oversight", "run", "now", "trigger", "check"],
                when: { _ in !TeamOrchestrator.shared.teams.isEmpty }
            )
        )

        contributions.append(
            CommandPaletteCommandContribution(
                commandId: "palette.sendTask",
                title: constant(String(localized: "Send Task")),
                subtitle: workspaceSubtitle,
                keywords: ["send", "task", "delegate", "team", "assign", "dispatch"],
                when: { $0.bool(CommandPaletteContextKeys.workspaceTeamSwitchOn) }
            )
        )

        return contributions
    }

    private func registerCommandPaletteHandlers(_ registry: inout CommandPaletteHandlerRegistry) {
        registry.register(commandId: "palette.newWorkspace") {
            tabManager.addTab()
        }
        registry.register(commandId: "palette.newWindow") {
            AppDelegate.shared?.openNewMainWindow(nil)
        }
        registry.register(commandId: "palette.newTerminalTab") {
            tabManager.newSurface()
        }
        registry.register(commandId: "palette.newBrowserTab") {
            _ = tabManager.openBrowser()
        }
        registry.register(commandId: "palette.closeTab") {
            tabManager.closeCurrentPanelWithConfirmation()
        }
        registry.register(commandId: "palette.closeWorkspace") {
            tabManager.closeCurrentWorkspaceWithConfirmation()
        }
        registry.register(commandId: "palette.closeWindow") {
            guard let window = observedWindow ?? NSApp.keyWindow ?? NSApp.mainWindow else {
                NSSound.beep()
                return
            }
            window.performClose(nil)
        }
        registry.register(commandId: "palette.reopenClosedBrowserTab") {
            _ = tabManager.reopenMostRecentlyClosedBrowserPanel()
        }
        registry.register(commandId: "palette.toggleSidebar") {
            sidebarState.toggle()
        }
        registry.register(commandId: "palette.showNotifications") {
            AppDelegate.shared?.toggleNotificationsPopover(animated: false)
        }
        registry.register(commandId: "palette.jumpUnread") {
            AppDelegate.shared?.jumpToLatestUnread()
        }
        registry.register(commandId: "palette.openSettings") {
            SettingsWindowController.shared.show(navigateTo: nil)
        }
        registry.register(commandId: "palette.checkForUpdates") {
            AppDelegate.shared?.checkForUpdates(nil)
        }
        registry.register(commandId: "palette.applyUpdateIfAvailable") {
            AppDelegate.shared?.applyUpdateIfAvailable(nil)
        }
        registry.register(commandId: "palette.attemptUpdate") {
            AppDelegate.shared?.attemptUpdate(nil)
        }

        registry.register(commandId: "palette.renameWorkspace") {
            beginRenameWorkspaceFlow()
        }
        registry.register(commandId: "palette.clearWorkspaceName") {
            guard let workspace = tabManager.selectedWorkspace else {
                NSSound.beep()
                return
            }
            tabManager.clearCustomTitle(tabId: workspace.id)
        }
        registry.register(commandId: "palette.setWorkspaceTag") {
            guard let workspace = tabManager.selectedWorkspace else {
                NSSound.beep()
                return
            }
            Self.showWorkspaceTagPrompt(for: workspace)
        }
        registry.register(commandId: "palette.clearWorkspaceTag") {
            guard let workspace = tabManager.selectedWorkspace else {
                NSSound.beep()
                return
            }
            workspace.tag = nil
        }
        registry.register(commandId: "palette.listWorktrees") { [daemon = self.daemonService] in
            guard let workspace = tabManager.selectedWorkspace else {
                NSSound.beep()
                return
            }
            let dir = workspace.currentDirectory
            DispatchQueue.global(qos: .userInitiated).async {
                guard let repoPath = daemon?.findGitRoot(from: dir), !repoPath.isEmpty else {
                    DispatchQueue.main.async { NSSound.beep() }
                    return
                }
                let worktrees = daemon?.listWorktrees(repoPath: repoPath) ?? []
                DispatchQueue.main.async {
                    Self.showWorktreeManager(worktrees: worktrees, repoPath: repoPath)
                }
            }
        }
        registry.register(commandId: "palette.cleanupWorktrees") { [daemon = self.daemonService] in
            guard let workspace = tabManager.selectedWorkspace else {
                NSSound.beep()
                return
            }
            let dir = workspace.currentDirectory
            DispatchQueue.global(qos: .userInitiated).async {
                guard let repoPath = daemon?.findGitRoot(from: dir), !repoPath.isEmpty else {
                    DispatchQueue.main.async { NSSound.beep() }
                    return
                }
                let result = daemon?.cleanupStaleWorktrees(repoPath: repoPath) ?? (removed: 0, skippedDirty: 0)
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "Worktree Cleanup"
                    if result.removed > 0 && result.skippedDirty > 0 {
                        alert.informativeText = "Removed \(result.removed) stale worktree(s).\nSkipped \(result.skippedDirty) with uncommitted changes."
                    } else if result.removed > 0 {
                        alert.informativeText = "Removed \(result.removed) stale worktree(s)."
                    } else if result.skippedDirty > 0 {
                        alert.informativeText = "No clean stale worktrees to remove.\nSkipped \(result.skippedDirty) with uncommitted changes."
                    } else {
                        alert.informativeText = "No stale worktrees to clean up."
                    }
                    alert.addButton(withTitle: "OK")
                    alert.presentAsSheet()
                }
            }
        }
        registry.register(commandId: "palette.openWorktreeDir") { [daemon = self.daemonService] in
            let path = daemon?.worktreeBaseDir ?? ""
            let url = URL(fileURLWithPath: path)
            // Create directory if it doesn't exist
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            NSWorkspace.shared.open(url)
        }
        registry.register(commandId: "palette.newWorktreeWorkspace") {
            createWorktreeWorkspace()
        }
        registry.register(commandId: "palette.toggleWorkspacePin") {
            guard let workspace = tabManager.selectedWorkspace else {
                NSSound.beep()
                return
            }
            tabManager.setPinned(workspace, pinned: !workspace.isPinned)
        }
        registry.register(commandId: "palette.nextWorkspace") {
            tabManager.selectNextTab()
        }
        registry.register(commandId: "palette.previousWorkspace") {
            tabManager.selectPreviousTab()
        }

        registry.register(commandId: "palette.renameTab") {
            beginRenameTabFlow()
        }
        registry.register(commandId: "palette.clearTabName") {
            guard let panelContext = focusedPanelContext else {
                NSSound.beep()
                return
            }
            panelContext.workspace.setPanelCustomTitle(panelId: panelContext.panelId, title: nil)
        }
        registry.register(commandId: "palette.toggleTabPin") {
            guard let panelContext = focusedPanelContext else {
                NSSound.beep()
                return
            }
            panelContext.workspace.setPanelPinned(
                panelId: panelContext.panelId,
                pinned: !panelContext.workspace.isPanelPinned(panelContext.panelId)
            )
        }
        registry.register(commandId: "palette.toggleTabUnread") {
            guard let panelContext = focusedPanelContext else {
                NSSound.beep()
                return
            }
            let hasUnread = panelContext.workspace.manualUnreadPanelIds.contains(panelContext.panelId)
                || notificationStore.hasUnreadNotification(forTabId: panelContext.workspace.id, surfaceId: panelContext.panelId)
            if hasUnread {
                panelContext.workspace.markPanelRead(panelContext.panelId)
            } else {
                panelContext.workspace.markPanelUnread(panelContext.panelId)
            }
        }
        registry.register(commandId: "palette.nextTabInPane") {
            tabManager.selectNextSurface()
        }
        registry.register(commandId: "palette.previousTabInPane") {
            tabManager.selectPreviousSurface()
        }

        registry.register(commandId: "palette.browserBack") {
            tabManager.focusedBrowserPanel?.goBack()
        }
        registry.register(commandId: "palette.browserForward") {
            tabManager.focusedBrowserPanel?.goForward()
        }
        registry.register(commandId: "palette.browserReload") {
            tabManager.focusedBrowserPanel?.reload()
        }
        registry.register(commandId: "palette.browserOpenDefault") {
            if !openFocusedBrowserInDefaultBrowser() {
                NSSound.beep()
            }
        }
        registry.register(commandId: "palette.browserFocusAddressBar") {
            if !focusFocusedBrowserAddressBar() {
                NSSound.beep()
            }
        }
        registry.register(commandId: "palette.browserToggleDevTools") {
            if !tabManager.toggleDeveloperToolsFocusedBrowser() {
                NSSound.beep()
            }
        }
        registry.register(commandId: "palette.browserConsole") {
            if !tabManager.showJavaScriptConsoleFocusedBrowser() {
                NSSound.beep()
            }
        }
        registry.register(commandId: "palette.browserZoomIn") {
            if !tabManager.zoomInFocusedBrowser() {
                NSSound.beep()
            }
        }
        registry.register(commandId: "palette.browserZoomOut") {
            if !tabManager.zoomOutFocusedBrowser() {
                NSSound.beep()
            }
        }
        registry.register(commandId: "palette.browserZoomReset") {
            if !tabManager.resetZoomFocusedBrowser() {
                NSSound.beep()
            }
        }
        registry.register(commandId: "palette.browserClearHistory") {
            browserHistory?.clearHistory()
        }
        registry.register(commandId: "palette.openDashboard") {
            let port = ProcessInfo.processInfo.environment["TERM_MESH_HTTP_ADDR"]
                .flatMap { $0.split(separator: ":").last.map(String.init) } ?? "9876"
            if let url = URL(string: "http://localhost:\(port)") {
                _ = tabManager.createBrowserSplit(direction: .right, url: url)
            }
        }
        registry.register(commandId: "palette.browserSplitRight") {
            _ = tabManager.createBrowserSplit(direction: .right)
        }
        registry.register(commandId: "palette.browserSplitDown") {
            _ = tabManager.createBrowserSplit(direction: .down)
        }
        registry.register(commandId: "palette.browserDuplicateRight") {
            let url = tabManager.focusedBrowserPanel?.preferredURLStringForOmnibar().flatMap(URL.init(string:))
            _ = tabManager.createBrowserSplit(direction: .right, url: url)
        }

        for target in TerminalDirectoryOpenTarget.commandPaletteShortcutTargets {
            registry.register(commandId: target.commandPaletteCommandId) {
                if !openFocusedDirectory(in: target) {
                    NSSound.beep()
                }
            }
        }
        registry.register(commandId: "palette.terminalFind") {
            tabManager.startSearch()
        }
        registry.register(commandId: "palette.terminalFindNext") {
            tabManager.findNext()
        }
        registry.register(commandId: "palette.terminalFindPrevious") {
            tabManager.findPrevious()
        }
        registry.register(commandId: "palette.terminalHideFind") {
            tabManager.hideFind()
        }
        registry.register(commandId: "palette.terminalRebuildRenderer") {
            if !tabManager.rebuildFocusedTerminalRenderer() {
                NSSound.beep()
            }
        }
        registry.register(commandId: "palette.terminalUseSelectionForFind") {
            tabManager.searchSelection()
        }
        registry.register(commandId: "palette.terminalSplitRight") {
            tabManager.createSplit(direction: .right)
        }
        registry.register(commandId: "palette.terminalSplitDown") {
            tabManager.createSplit(direction: .down)
        }
        registry.register(commandId: "palette.terminalSplitBrowserRight") {
            _ = tabManager.createBrowserSplit(direction: .right)
        }
        registry.register(commandId: "palette.terminalSplitBrowserDown") {
            _ = tabManager.createBrowserSplit(direction: .down)
        }

        // --- Dev Workflow Commands ---
        registry.register(commandId: "palette.copyGitBranch") {
            if let branch = tabManager.selectedWorkspace?.gitBranch?.branch {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(branch, forType: .string)
            }
        }

        // --- Agent Team Commands ---
        registry.register(commandId: "palette.newAgentTeam") {
            MainWindowPresentationRouter.post(
                name: .teamCreationRequested,
                windowID: windowId
            )
        }
        registry.register(commandId: "palette.destroyTeam") {
            let teams = TeamOrchestrator.shared.teams
            guard let firstTeam = teams.keys.sorted().first else { return }
            _ = TeamOrchestrator.shared.destroyTeam(name: firstTeam, tabManager: tabManager)
        }
        registry.register(commandId: "palette.broadcastToTeam") {
            // Broadcast is handled via the leader REPL or socket API;
            // from palette we focus the leader workspace for the first active team.
            let teams = TeamOrchestrator.shared.teams
            guard let firstTeam = teams.values.sorted(by: { $0.createdAt < $1.createdAt }).first else { return }
            if let workspace = tabManager.tabs.first(where: { $0.id == firstTeam.workspaceId }) {
                tabManager.selectTab(workspace)
            }
        }
        registry.register(commandId: "palette.recycleAllAgents") {
            let teams = TeamOrchestrator.shared.teams
            guard let teamName = teams.keys.sorted().first,
                  let team = teams[teamName] else { return }
            let agentCount = team.agents.count
            let alert = NSAlert()
            alert.messageText = "Recycle all agents in \"\(teamName)\"?"
            alert.informativeText = "\(agentCount) agent pane\(agentCount == 1 ? "" : "s") will be hard-restarted — full transcripts discarded. Agents with active tasks will be skipped."
            alert.addButton(withTitle: "Recycle")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            if alert.runModal() == .alertFirstButtonReturn {
                TeamOrchestrator.shared.recycleAllAgents(teamName: teamName, force: false)
            }
        }
        // P0-5: Watch handlers
        registry.register(commandId: "palette.configureWatch") {
            let teams = TeamOrchestrator.shared.teams
            guard let teamName = teams.keys.sorted().first,
                  let team = teams[teamName] else { return }
            MainWindowPresentationRouter.post(
                name: .watchConfigRequested,
                windowID: windowId,
                userInfo: [
                    "teamName": teamName,
                    "workingDirectory": team.workingDirectory,
                ]
            )
        }
        registry.register(commandId: "palette.stopWatch") {
            let teams = TeamOrchestrator.shared.teams
            guard let teamName = teams.keys.sorted().first else { return }
            let params: [String: Any] = ["team_id": teamName]
            _ = TermMeshDaemon.shared.rpcCallRaw(method: "watch.off", params: params)
        }
        // R4: immediately trigger one check cycle for the first active team
        registry.register(commandId: "palette.sendTask") {
            guard let workspaceId = tabManager.selectedWorkspace?.id,
                  SendTaskSheet.paletteRequest(workspaceId: workspaceId, windowID: windowId) else {
                NSSound.beep()
                return
            }
        }
        registry.register(commandId: "palette.runWatchNow") {
            let teams = TeamOrchestrator.shared.teams
            guard let teamName = teams.keys.sorted().first else { return }
            let params: [String: Any] = ["team_id": teamName]
            DispatchQueue.global(qos: .userInitiated).async {
                let raw = TermMeshDaemon.shared.rpcCallRaw(method: "watch.trigger_now", params: params)
                DispatchQueue.main.async {
                    guard let raw,
                          let data = raw.data(using: .utf8),
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else {
                        let a = NSAlert()
                        a.messageText = "Watch check failed"
                        a.informativeText = "Could not reach the daemon"
                        a.alertStyle = .warning
                        a.runModal()
                        return
                    }
                    if (json["status"] as? String) == "rejected" {
                        let reason = json["reason"] as? String ?? "in-flight or disabled"
                        let a = NSAlert()
                        a.messageText = "Watch check skipped"
                        a.informativeText = reason.prefix(1).uppercased() + reason.dropFirst()
                        a.alertStyle = .informational
                        a.runModal()
                    }
                    // status == "ok": silent success
                }
            }
        }
    }

    private var focusedPanelContext: (workspace: Workspace, panelId: UUID, panel: any Panel)? {
        guard let workspace = tabManager.selectedWorkspace,
              let panelId = workspace.focusedPanelId,
              let panel = workspace.panels[panelId] else {
            return nil
        }
        return (workspace, panelId, panel)
    }

    private func workspaceDisplayName(_ workspace: Workspace) -> String {
        let custom = workspace.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !custom.isEmpty {
            return custom
        }
        let title = workspace.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = title.isEmpty ? "Workspace" : title
        if workspace.worktreeName != nil {
            return "🔀 " + base
        }
        return base
    }

    private func panelDisplayName(workspace: Workspace, panelId: UUID, fallback: String) -> String {
        let title = workspace.panelTitle(panelId: panelId)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty {
            return title
        }
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedFallback.isEmpty ? "Tab" : trimmedFallback
    }

    private func commandPaletteSelectedIndex(resultCount: Int) -> Int {
        guard resultCount > 0 else { return 0 }
        return min(max(commandPaletteSelectedResultIndex, 0), resultCount - 1)
    }

    static func commandPaletteScrollPositionAnchor(
        selectedIndex: Int,
        resultCount: Int
    ) -> UnitPoint? {
        guard resultCount > 0 else { return nil }
        if selectedIndex <= 0 {
            return UnitPoint.top
        }
        if selectedIndex >= resultCount - 1 {
            return UnitPoint.bottom
        }
        return nil
    }

    private func updateCommandPaletteScrollTarget(resultCount: Int, animated: Bool) {
        guard resultCount > 0 else {
            commandPaletteScrollTargetIndex = nil
            commandPaletteScrollTargetAnchor = nil
            return
        }

        let selectedIndex = commandPaletteSelectedIndex(resultCount: resultCount)
        commandPaletteScrollTargetAnchor = Self.commandPaletteScrollPositionAnchor(
            selectedIndex: selectedIndex,
            resultCount: resultCount
        )

        let assignTarget = {
            commandPaletteScrollTargetIndex = selectedIndex
        }
        if animated {
            withAnimation(.easeOut(duration: 0.1)) {
                assignTarget()
            }
        } else {
            assignTarget()
        }
    }

    private func moveCommandPaletteSelection(by delta: Int) {
        if commandPaletteUsesSwitcherView {
            moveCommandPaletteSwitcherSelection(by: delta)
            return
        }
        let count = commandPaletteResults.count
        guard count > 0 else {
            // Record the drop: from the outside this is identical to a key
            // that never reached a handler, and the two have different causes.
            commandPaletteNavigationIgnoredEmptyCount += 1
            syncCommandPaletteDebugStateForObservedWindow()
            NSSound.beep()
            return
        }
        let current = commandPaletteSelectedIndex(resultCount: count)
        commandPaletteSelectedResultIndex = min(max(current + delta, 0), count - 1)
        syncCommandPaletteDebugStateForObservedWindow()
    }

    private func handleCommandPaletteControlNavigationKey(
        modifiers: EventModifiers,
        delta: Int
    ) -> BackportKeyPressResult {
        let accepted = modifiers.contains(.control)
            && !modifiers.contains(.command)
            && !modifiers.contains(.shift)
            && !modifiers.contains(.option)
        AppDelegate.shared?.noteCommandPaletteNavigationKeyPress(
            eventModifiersRaw: Int(modifiers.rawValue),
            accepted: accepted
        )
        guard accepted else {
            return .ignored
        }
        moveCommandPaletteSelection(by: delta)
        return .handled
    }

    static func commandPaletteShouldPopRenameInputOnDelete(
        renameDraft: String,
        modifiers: EventModifiers
    ) -> Bool {
        let blockedModifiers: EventModifiers = [.command, .control, .option, .shift]
        guard modifiers.intersection(blockedModifiers).isEmpty else { return false }
        return renameDraft.isEmpty
    }

    private func handleCommandPaletteRenameDeleteBackward(
        modifiers: EventModifiers
    ) -> BackportKeyPressResult {
        guard case .renameInput = commandPaletteMode else { return .ignored }
        let blockedModifiers: EventModifiers = [.command, .control, .option, .shift]
        guard modifiers.intersection(blockedModifiers).isEmpty else { return .ignored }

        if Self.commandPaletteShouldPopRenameInputOnDelete(
            renameDraft: commandPaletteRenameDraft,
            modifiers: modifiers
        ) {
            commandPaletteMode = .commands
            resetCommandPaletteSearchFocus()
            syncCommandPaletteDebugStateForObservedWindow()
            return .handled
        }

        if let window = observedWindow ?? NSApp.keyWindow ?? NSApp.mainWindow,
           let editor = window.firstResponder as? NSTextView,
           editor.isFieldEditor {
            editor.deleteBackward(nil)
            commandPaletteRenameDraft = editor.string
        } else if !commandPaletteRenameDraft.isEmpty {
            commandPaletteRenameDraft.removeLast()
        }

        syncCommandPaletteDebugStateForObservedWindow()
        return .handled
    }

    private func runSelectedCommandPaletteResult(visibleResults: [CommandPaletteSearchResult]? = nil) {
        if commandPaletteUsesSwitcherView {
            let state = commandPaletteSwitcherViewState(results: visibleResults)
            guard let row = state.selectedRow else {
                NSSound.beep()
                return
            }
            activateCommandPaletteSwitcherRow(row, in: state)
            return
        }
        let visibleResults = visibleResults ?? Array(commandPaletteResults)
        guard !visibleResults.isEmpty else {
            NSSound.beep()
            return
        }
        let index = commandPaletteSelectedIndex(resultCount: visibleResults.count)
        runCommandPaletteCommand(visibleResults[index].command)
    }

    private func runCommandPaletteCommand(_ command: CommandPaletteCommand) {
        recordCommandPaletteUsage(command.id)
        command.action()
        if command.dismissOnRun {
            dismissCommandPalette(restoreFocus: false)
        }
    }

    private func toggleCommandPalette() {
        if isCommandPalettePresented {
            dismissCommandPalette()
        } else {
            presentCommandPalette(initialQuery: Self.commandPaletteCommandsPrefix)
        }
    }

    private func openCommandPaletteCommands() {
        toggleCommandPalette(initialQuery: Self.commandPaletteCommandsPrefix)
    }

    private func openCommandPaletteSwitcher() {
        toggleCommandPalette(initialQuery: "")
    }

    private func openCommandPalettePeers() {
        toggleCommandPalette(initialQuery: Self.commandPalettePeersPrefix)
    }

    private func toggleCommandPalette(initialQuery: String) {
        if isCommandPalettePresented {
            dismissCommandPalette()
        } else {
            presentCommandPalette(initialQuery: initialQuery)
        }
    }

    private func openCommandPaletteRenameTabInput() {
        if !isCommandPalettePresented {
            presentCommandPalette(initialQuery: Self.commandPaletteCommandsPrefix)
        }
        beginRenameTabFlow()
    }

    static func shouldHandleCommandPaletteRequest(
        observedWindow: NSWindow?,
        requestedWindow: NSWindow?,
        keyWindow: NSWindow?,
        mainWindow: NSWindow?
    ) -> Bool {
        guard let observedWindow else { return false }
        if let requestedWindow {
            return requestedWindow === observedWindow
        }
        if let keyWindow {
            return keyWindow === observedWindow
        }
        if let mainWindow {
            return mainWindow === observedWindow
        }
        return false
    }

    private func syncCommandPaletteDebugStateForObservedWindow() {
        guard let window = observedWindow ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        AppDelegate.shared?.setCommandPaletteVisible(isCommandPalettePresented, for: window)
        // Evaluated once and passed down: `commandPaletteResults` rebuilds the
        // command registry, fuzzy-scores it and sorts, with no cache, and this
        // runs on the palette-open path whose latency the focus work exists to
        // cut.
        let entries = isCommandPalettePresented ? commandPaletteEntries : []
        let results = commandPaletteSearchResults(entries: entries)
        let switcherState = commandPaletteUsesSwitcherView
            ? commandPaletteSwitcherViewState(entries: entries, results: results)
            : nil
        let selectedIndex: Int
        if let switcherState {
            let commandId = switcherState.selectedRow.flatMap { commandPaletteSwitcherCommandId(for: $0, in: switcherState) }
            selectedIndex = results.firstIndex { $0.command.id == commandId } ?? 0
        } else {
            selectedIndex = isCommandPalettePresented ? commandPaletteSelectedIndex(resultCount: results.count) : 0
        }
        AppDelegate.shared?.setCommandPaletteSelectionIndex(selectedIndex, for: window)
        var snapshot = commandPaletteDebugSnapshot(results: results)
        snapshot.switcher = switcherState.map(commandPaletteSwitcherDebugState)
        AppDelegate.shared?.setCommandPaletteSnapshot(snapshot, for: window)
    }

    private func commandPaletteSwitcherDebugState(_ state: CommandPaletteSwitcherViewState) -> CommandPaletteDebugSwitcherState {
        let rows = state.rows.map { row -> CommandPaletteDebugSwitcherRow in
            let kind: String
            let title: String
            var paneCursor: Int?
            switch row.kind {
            case let .host(host):
                kind = "host"
                title = host.label
            case let .groupHeader(group):
                kind = "group_header"
                title = state.groups[group].name
            case let .workspace(group):
                kind = "workspace"
                title = state.groups[group].name
                if state.style == .layoutMap {
                    paneCursor = state.paneCursors[state.groups[group].id]
                }
            case let .wholeWorkspace(group):
                kind = "whole_workspace"
                title = state.groups[group].name
            case let .pane(group, pane):
                kind = "pane"
                title = state.groups[group].panes[pane].label
            }
            return CommandPaletteDebugSwitcherRow(
                id: row.id,
                kind: kind,
                title: title,
                commandId: commandPaletteSwitcherCommandId(for: row, in: state),
                paneCursor: paneCursor
            )
        }
        return CommandPaletteDebugSwitcherState(
            style: state.style.rawValue,
            grouping: commandPaletteSwitcherGrouping.rawValue,
            hostScope: commandPaletteSwitcherHostScope,
            selectedRowId: state.selectedRowId,
            selectedCommandId: state.selectedRow.flatMap { commandPaletteSwitcherCommandId(for: $0, in: state) },
            previewPanelId: state.style == .preview
                ? state.selectedRow.flatMap { CommandPaletteSwitcherModel.previewPaneId(for: $0.kind, in: state.groups) }
                : nil,
            rows: rows
        )
    }

    private func commandPaletteDebugSnapshot(
        results: [CommandPaletteSearchResult]
    ) -> CommandPaletteDebugSnapshot {
        guard isCommandPalettePresented else { return .empty }

        let mode: String
        switch commandPaletteMode {
        case .commands:
            mode = commandPaletteListScope.rawValue
        case .renameInput:
            mode = "rename_input"
        case .renameConfirm:
            mode = "rename_confirm"
        }

        let rows = Array(results.prefix(CommandPaletteDebugSnapshot.maxResults)).map { result in
            CommandPaletteDebugResultRow(
                commandId: result.command.id,
                title: result.command.title,
                shortcutHint: result.command.shortcutHint,
                trailingLabel: commandPaletteTrailingLabel(for: result.command)?.text,
                score: result.score
            )
        }

        return CommandPaletteDebugSnapshot(
            query: commandPaletteQueryForMatching,
            mode: mode,
            results: rows,
            searchFocused: isCommandPaletteSearchFocused,
            renameFocused: isCommandPaletteRenameFocused,
            navigationIgnoredEmptyCount: commandPaletteNavigationIgnoredEmptyCount,
            acceptsAbsorbedInput: commandPaletteAcceptsAbsorbedInput
        )
    }

    /// Held keystrokes are only ever applied to the search query, so nothing
    /// may be held in a mode that does not own it.
    private var commandPaletteAcceptsAbsorbedInput: Bool {
        guard isCommandPalettePresented else { return false }
        if case .commands = commandPaletteMode { return true }
        return false
    }

    private func presentCommandPalette(initialQuery: String) {
        if let panelContext = focusedPanelContext {
            commandPaletteRestoreFocusTarget = CommandPaletteRestoreFocusTarget(
                workspaceId: panelContext.workspace.id,
                panelId: panelContext.panelId
            )
        } else {
            commandPaletteRestoreFocusTarget = nil
        }
        let agentDirectory = CommandPaletteAgentDirectory.shared
        agentDirectory.refreshLocal()
        agentDirectory.update(hosts: Self.commandPaletteAgentHostSnapshots())
        Task { await DetachedShellStore.shared.refresh(withScreen: true) }
        isCommandPalettePresented = true
        // Nothing from a previous open may leak into this query, and the drop
        // counter reports on this open, not on the window's whole lifetime.
        AppDelegate.shared?.clearCommandPalettePendingInput()
        commandPaletteNavigationIgnoredEmptyCount = 0
        refreshCommandPaletteUsageHistory()
        resetCommandPaletteListState(initialQuery: initialQuery)
    }

    private func resetCommandPaletteListState(initialQuery: String) {
        commandPaletteMode = .commands
        commandPaletteQuery = initialQuery
        commandPaletteRenameDraft = ""
        commandPaletteSelectedResultIndex = 0
        commandPaletteHoveredResultIndex = nil
        commandPaletteScrollTargetIndex = nil
        commandPaletteScrollTargetAnchor = nil
        resetCommandPaletteSearchFocus()
        syncCommandPaletteDebugStateForObservedWindow()
    }

    private func dismissCommandPalette(restoreFocus: Bool = true) {
        let focusTarget = commandPaletteRestoreFocusTarget
        isCommandPalettePresented = false
        // Anything still held for a palette that is closing is discarded, not
        // applied to whatever opens next.
        AppDelegate.shared?.clearCommandPalettePendingInput()
        commandPaletteMode = .commands
        commandPaletteQuery = ""
        commandPaletteRenameDraft = ""
        commandPaletteSelectedResultIndex = 0
        resetCommandPaletteSwitcherNavigation()
        commandPaletteSwitcherHostScope = nil
        CommandPaletteTerminalPreviewLoader.shared.reset()
        commandPaletteHoveredResultIndex = nil
        commandPaletteScrollTargetIndex = nil
        commandPaletteScrollTargetAnchor = nil
        isCommandPaletteSearchFocused = false
        isCommandPaletteRenameFocused = false
        commandPaletteRestoreFocusTarget = nil
        if let window = observedWindow {
            _ = window.makeFirstResponder(nil)
        }
        syncCommandPaletteDebugStateForObservedWindow()

        guard restoreFocus, let focusTarget else { return }
        restoreCommandPaletteFocus(target: focusTarget, attemptsRemaining: 6)
    }

    private func restoreCommandPaletteFocus(
        target: CommandPaletteRestoreFocusTarget,
        attemptsRemaining: Int
    ) {
        guard !isCommandPalettePresented else { return }
        guard tabManager.tabs.contains(where: { $0.id == target.workspaceId }) else { return }

        if let window = observedWindow, !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
        tabManager.focusTab(target.workspaceId, surfaceId: target.panelId, suppressFlash: true)

        guard attemptsRemaining > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            guard !isCommandPalettePresented else { return }
            if let context = focusedPanelContext,
               context.workspace.id == target.workspaceId,
               context.panelId == target.panelId {
                return
            }
            restoreCommandPaletteFocus(target: target, attemptsRemaining: attemptsRemaining - 1)
        }
    }

    private func resetCommandPaletteSearchFocus() {
        applyCommandPaletteInputFocusPolicy(.search)
    }

    private func resetCommandPaletteRenameFocus() {
        applyCommandPaletteInputFocusPolicy(commandPaletteRenameInputFocusPolicy())
    }

    private func handleCommandPaletteRenameInputInteraction() {
        guard isCommandPalettePresented else { return }
        guard case .renameInput = commandPaletteMode else { return }
        applyCommandPaletteInputFocusPolicy(commandPaletteRenameInputFocusPolicy())
    }

    private func commandPaletteRenameInputFocusPolicy() -> CommandPaletteInputFocusPolicy {
        let selectAllOnFocus = CommandPaletteRenameSelectionSettings.selectAllOnFocusEnabled()
        let selectionBehavior: CommandPaletteTextSelectionBehavior = selectAllOnFocus
            ? .selectAll
            : .caretAtEnd
        return CommandPaletteInputFocusPolicy(
            focusTarget: .rename,
            selectionBehavior: selectionBehavior
        )
    }

    private func applyCommandPaletteInputFocusPolicy(_ policy: CommandPaletteInputFocusPolicy) {
        // Set the focus target synchronously. Deferring it to the next run
        // loop pass leaves the palette on screen while input still goes to
        // whatever held focus before it opened, which drops both typing and
        // the navigation keys — every one of them is an onKeyPress on the
        // search field. A FocusState value that is already set when the
        // focused field appears is applied as the field appears, so there is
        // nothing here that has to wait for the view.
        switch policy.focusTarget {
        case .search:
            isCommandPaletteRenameFocused = false
            isCommandPaletteSearchFocused = true
        case .rename:
            isCommandPaletteSearchFocused = false
            isCommandPaletteRenameFocused = true
        }
        // The selection does need the field editor, which does not exist
        // until the field is on screen; this call retries until it does.
        applyCommandPaletteTextSelection(policy.selectionBehavior)
        syncCommandPaletteDebugStateForObservedWindow()
    }

    private func applyCommandPaletteTextSelection(
        _ behavior: CommandPaletteTextSelectionBehavior,
        attemptsRemaining: Int = 20
    ) {
        guard isCommandPalettePresented else { return }
        switch behavior {
        case .selectAll:
            guard case .renameInput = commandPaletteMode else { return }
        case .caretAtEnd:
            switch commandPaletteMode {
            case .commands, .renameInput:
                break
            case .renameConfirm:
                return
            }
        }
        guard let window = observedWindow ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }

        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            // The palette now owns input; anything typed while it did not is
            // waiting to be applied. Do it before placing the caret, and let
            // the next attempt position that caret against the text the
            // binding produces — the editor still holds the pre-flush string.
            if commandPaletteAcceptsAbsorbedInput,
               let pending = AppDelegate.shared?.takeCommandPalettePendingInput(),
               !pending.isEmpty {
                commandPaletteQuery += pending
                if attemptsRemaining > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                        applyCommandPaletteTextSelection(
                            behavior,
                            attemptsRemaining: attemptsRemaining - 1
                        )
                    }
                }
                return
            }
            let length = (editor.string as NSString).length
            switch behavior {
            case .selectAll:
                editor.setSelectedRange(NSRange(location: 0, length: length))
            case .caretAtEnd:
                editor.setSelectedRange(NSRange(location: length, length: 0))
            }
            return
        }

        guard attemptsRemaining > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            applyCommandPaletteTextSelection(behavior, attemptsRemaining: attemptsRemaining - 1)
        }
    }

    private func refreshCommandPaletteUsageHistory() {
        commandPaletteUsageHistoryByCommandId = loadCommandPaletteUsageHistory()
    }

    private func loadCommandPaletteUsageHistory() -> [String: CommandPaletteUsageEntry] {
        guard let data = UserDefaults.standard.data(forKey: Self.commandPaletteUsageDefaultsKey) else {
            return [:]
        }
        return (try? JSONDecoder().decode([String: CommandPaletteUsageEntry].self, from: data)) ?? [:]
    }

    private func persistCommandPaletteUsageHistory(_ history: [String: CommandPaletteUsageEntry]) {
        guard let data = try? JSONEncoder().encode(history) else { return }
        UserDefaults.standard.set(data, forKey: Self.commandPaletteUsageDefaultsKey)
    }

    private func recordCommandPaletteUsage(_ commandId: String) {
        var history = commandPaletteUsageHistoryByCommandId
        var entry = history[commandId] ?? CommandPaletteUsageEntry(useCount: 0, lastUsedAt: 0)
        entry.useCount += 1
        entry.lastUsedAt = Date().timeIntervalSince1970
        history[commandId] = entry
        commandPaletteUsageHistoryByCommandId = history
        persistCommandPaletteUsageHistory(history)
    }

    private func commandPaletteHistoryBoost(for commandId: String, queryIsEmpty: Bool) -> Int {
        guard let entry = commandPaletteUsageHistoryByCommandId[commandId] else { return 0 }

        let now = Date().timeIntervalSince1970
        let ageDays = max(0, now - entry.lastUsedAt) / 86_400
        let recencyBoost = max(0, 320 - Int(ageDays * 20))
        let countBoost = min(180, entry.useCount * 12)
        let totalBoost = recencyBoost + countBoost

        return queryIsEmpty ? totalBoost : max(0, totalBoost / 3)
    }

    private func beginRenameWorkspaceFlow() {
        guard let workspace = tabManager.selectedWorkspace else {
            NSSound.beep()
            return
        }
        let target = CommandPaletteRenameTarget(
            kind: .workspace(workspaceId: workspace.id),
            currentName: workspaceDisplayName(workspace)
        )
        startRenameFlow(target)
    }

    private func beginRenameTabFlow() {
        guard let panelContext = focusedPanelContext else {
            NSSound.beep()
            return
        }
        let panelName = panelDisplayName(
            workspace: panelContext.workspace,
            panelId: panelContext.panelId,
            fallback: panelContext.panel.displayTitle
        )
        let target = CommandPaletteRenameTarget(
            kind: .tab(workspaceId: panelContext.workspace.id, panelId: panelContext.panelId),
            currentName: panelName
        )
        startRenameFlow(target)
    }

    private func startRenameFlow(_ target: CommandPaletteRenameTarget) {
        commandPaletteRenameDraft = target.currentName
        commandPaletteMode = .renameInput(target)
        resetCommandPaletteRenameFocus()
        syncCommandPaletteDebugStateForObservedWindow()
    }

    private func continueRenameFlow(target: CommandPaletteRenameTarget) {
        guard case .renameInput(let activeTarget) = commandPaletteMode,
              activeTarget == target else { return }
        applyRenameFlow(target: target, proposedName: commandPaletteRenameDraft)
    }

    private func applyRenameFlow(target: CommandPaletteRenameTarget, proposedName: String) {
        let trimmedName = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedName: String? = trimmedName.isEmpty ? nil : trimmedName

        switch target.kind {
        case .workspace(let workspaceId):
            tabManager.setCustomTitle(tabId: workspaceId, title: normalizedName)
        case .tab(let workspaceId, let panelId):
            guard let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else {
                NSSound.beep()
                return
            }
            workspace.setPanelCustomTitle(panelId: panelId, title: normalizedName)
        }

        dismissCommandPalette()
    }

    private func focusFocusedBrowserAddressBar() -> Bool {
        guard let panel = tabManager.focusedBrowserPanel else { return false }
        _ = panel.requestAddressBarFocus()
        NotificationCenter.default.post(name: .browserFocusAddressBar, object: panel.id)
        return true
    }

    private func openFocusedBrowserInDefaultBrowser() -> Bool {
        guard let panel = tabManager.focusedBrowserPanel,
              let rawURL = panel.preferredURLStringForOmnibar(),
              let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    private func openFocusedDirectory(in target: TerminalDirectoryOpenTarget) -> Bool {
        guard let directoryURL = focusedTerminalDirectoryURL() else { return false }
        return openFocusedDirectory(directoryURL, in: target)
    }

    private func openFocusedDirectory(_ directoryURL: URL, in target: TerminalDirectoryOpenTarget) -> Bool {
        switch target {
        case .finder:
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directoryURL.path)
            return true
        default:
            guard let applicationURL = target.applicationURL() else { return false }
            let configuration = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([directoryURL], withApplicationAt: applicationURL, configuration: configuration)
            return true
        }
    }

    private func focusedTerminalDirectoryURL() -> URL? {
        guard let workspace = tabManager.selectedWorkspace else { return nil }
        let rawDirectory: String = {
            if let focusedPanelId = workspace.focusedPanelId,
               let directory = workspace.panelDirectories[focusedPanelId] {
                return directory
            }
            return workspace.currentDirectory
        }()
        let trimmed = rawDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard FileManager.default.fileExists(atPath: trimmed) else { return nil }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

#if DEBUG
    private func debugShortWorkspaceId(_ id: UUID?) -> String {
        guard let id else { return "nil" }
        return String(id.uuidString.prefix(5))
    }

    private func debugShortWorkspaceIds(_ ids: [UUID]) -> String {
        if ids.isEmpty { return "[]" }
        return "[" + ids.map { String($0.uuidString.prefix(5)) }.joined(separator: ",") + "]"
    }

    private func debugMsText(_ ms: Double) -> String {
        String(format: "%.2fms", ms)
    }
#endif
}

private struct SidebarOverlayWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// The titlebar's Review Board toggle.
///
/// Its own view so the ⌘-hold hint can keep a key monitor whose lifetime is
/// the button's, instead of adding a third one to `ContentView`. The left-hand
/// titlebar accessory shows the same kind of hint for its own buttons; this
/// one lives in the custom strip, which that accessory cannot reach.
private struct ReviewBoardTitlebarToggle: View {
    let isShowing: Bool
    let inactiveColor: Color
    let onToggle: () -> Void

    @StateObject private var commandKeyMonitor = SidebarCommandKeyMonitor()
    @AppStorage(ShortcutHintDebugSettings.alwaysShowHintsKey)
    private var alwaysShowShortcutHints = ShortcutHintDebugSettings.defaultAlwaysShowHints

    private var showsHint: Bool {
        alwaysShowShortcutHints || commandKeyMonitor.isCommandPressed
    }

    private var helpText: String {
        let shortcut = ReviewBoardSettings.toggleShortcutDisplay
        return isShowing ? "Hide Review Board (\(shortcut))" : "Show Review Board (\(shortcut))"
    }

    var body: some View {
        Button(action: onToggle) {
            Image(systemName: isShowing ? "sidebar.right" : "sidebar.squares.right")
                .font(.system(size: 11))
                .foregroundColor(isShowing ? .accentColor.opacity(0.9) : inactiveColor)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityIdentifier("titlebar.reviewBoardToggle")
        .overlay(alignment: .top) {
            if showsHint {
                Text(ReviewBoardSettings.toggleShortcutDisplay)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundColor(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(ShortcutHintPillBackground())
                    .offset(y: 15)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("titlebarShortcutHint.toggleReviewBoard")
            }
        }
        .animation(.easeInOut(duration: 0.14), value: showsHint)
        .background(
            WindowAccessor { window in
                commandKeyMonitor.setHostWindow(window)
            }
            .frame(width: 0, height: 0)
        )
        .onAppear { commandKeyMonitor.start() }
        .onDisappear { commandKeyMonitor.stop() }
    }
}

/// The white chip or capsule the titlebar groups sit in, drawn with the same
/// card colors as the panes below so the strip reads as part of that surface.
struct TitlebarRemoteContext: Equatable {
    let hostKey: PeerPaneHostKey
    /// Last path component of the remote shell's directory; empty when unknown.
    let directory: String
    /// Empty when the host reports none: not a git checkout, or an old daemon.
    let branch: String
}

private struct TitlebarChipBackground: ViewModifier {
    enum Shape {
        case rounded
        case capsule
    }

    private static let height: CGFloat = 22
    private static let horizontalPadding: CGFloat = 8
    private static let cornerRadius: CGFloat = 7

    let appearance: BonsplitConfiguration.Appearance
    let shape: Shape
    /// A remote host's color, washed over the chip so it reads as that host.
    var tint: Color? = nil

    func body(content: Content) -> some View {
        let base = Color(nsColor: BonsplitCardPalette.cardBackground(for: appearance))
        let fill: AnyShapeStyle = tint.map { AnyShapeStyle($0.opacity(0.16)) } ?? AnyShapeStyle(base)
        let border = tint.map { $0.opacity(0.45) }
            ?? Color(nsColor: BonsplitCardPalette.cardBorder(for: appearance, isFocused: false))
        content
            .padding(.horizontal, Self.horizontalPadding)
            .frame(height: Self.height)
            .background {
                switch shape {
                case .rounded:
                    RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous).fill(fill)
                        .overlay(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous).strokeBorder(border))
                case .capsule:
                    Capsule().fill(fill).overlay(Capsule().strokeBorder(border))
                }
            }
    }
}

private extension NSColor {
    var isLightForTitlebar: Bool {
        let color = usingColorSpace(.sRGB) ?? self
        let luminance = 0.299 * color.redComponent + 0.587 * color.greenComponent + 0.114 * color.blueComponent
        return luminance > 0.5
    }
}


private struct CommandPaletteSwitcherViewState {
    let style: CommandPaletteSwitcherStyle
    let query: String
    let groups: [CommandPaletteSwitcherGroup]
    let allHosts: [CommandPaletteSwitcherHost]
    let rows: [CommandPaletteSwitcherRow]
    let showsWorkspaceHost: Bool
    let selectedRowId: String?
    let paneCursors: [UUID: Int]
    let paneCountsByHost: [String: Int]
    let commandsById: [String: CommandPaletteCommand]
    let results: [CommandPaletteSearchResult]

    var selectedRow: CommandPaletteSwitcherRow? {
        rows.first { $0.id == selectedRowId }
    }
}

extension CommandPaletteAgentDirectory {
    static let shared = CommandPaletteAgentDirectory(
        readLocal: { ContentView.commandPaletteLocalAgents() },
        fetchRemote: { await ContentView.commandPaletteFetchRemoteRecipients($0) }
    )
}
