import Foundation
import SwiftUI
import AppKit
import Bonsplit
import Combine
import CoreText


/// Workspace represents a sidebar tab.
/// Each workspace contains one BonsplitController that manages split panes and nested surfaces.
///
/// **Observation.** `@Observable`, not `ObservableObject`. Every workspace stays
/// mounted — inactive ones are kept in a ZStack so their terminals survive a tab
/// switch — so with ten workspaces open, an `objectWillChange` from any one of
/// twenty-two `@Published` properties dirtied every view watching it, in every
/// workspace, whether or not it drew the thing that changed.
///
/// The rule is the same one `AgentSession` follows: **a stored property is
/// observed only if a view body reads it.** Bookkeeping, caches, callbacks and
/// close-path state are `@ObservationIgnored`. Two of those exclusions are
/// load-bearing rather than tidy:
///
/// - The lazily-filled caches below must stay out of observation because they
///   are written *during* body evaluation. A view that mutates observed state
///   while being evaluated is the AttributeGraph hazard this whole change
///   exists to avoid. Their freshness is carried by version counters instead.
/// - `processTitle` / `surfaceTTYNames` / `manualUnreadMarkedAt` were
///   deliberately never `@Published`: terminal titles change continuously, and
///   publishing them woke every sidebar subscriber. Making them observed now
///   would undo that.
@Observable @MainActor
final class Workspace: Identifiable {
    let id: UUID
    @ObservationIgnored lazy var retrievalStore = WorkspaceRetrievalStore(workspaceID: id)
    var title: String
    var customTitle: String?
    /// A name an agent gave this workspace (`workspace.rename` with
    /// `source: "agent"`). It ranks below `customTitle`, so a name the user
    /// typed always wins, and above the focused pane's terminal title, so the
    /// agent's name is not replaced by every title the pane sets.
    var agentTitle: String?
    var claudeAutoNameEnabled = false
    private(set) var claudeAutoNameAttempted = false
    var isPinned: Bool = false
    var customColor: String?  // hex string, e.g. "#C0392B"
    /// Injected config provider (defaults to singleton for backward compatibility).
    @ObservationIgnored var configProvider: any GhosttyConfigProvider = GhosttyApp.shared

    var currentDirectory: String {
        didSet {
            invalidateSidebarBranchDirectoryEntriesCache()
            // `TabManager` used to reach this through
            // `$currentDirectory.dropFirst().removeDuplicates()`, which
            // `@Observable` has no equivalent for. The two operators it relied
            // on are reproduced here: `didSet` never runs for the value set in
            // `init`, and the comparison stands in for `removeDuplicates`.
            if oldValue != currentDirectory { onCurrentDirectoryChange?() }
        }
    }

    /// Called after `currentDirectory` actually changes. One subscriber
    /// (`TabManager`, to schedule a session save), so a callback rather than a
    /// publisher — the same shape `AgentSession.onBusyChanged` uses.
    @ObservationIgnored var onCurrentDirectoryChange: (() -> Void)?

    /// Timestamp when this workspace was created (for session duration display)
    let createdAt: Date = Date()

    /// User-assigned tag/bookmark displayed in the titlebar
    var tag: String?

    /// Ordinal for TERMMESH_PORT range assignment (monotonically increasing per app session)
    @ObservationIgnored var portOrdinal: Int = 0

    /// term-mesh: Worktree metadata for auto-cleanup on tab close.
    var worktreeName: String?
    @ObservationIgnored var worktreeRepoPath: String?
    /// Detected at runtime: true if currentDirectory is inside a git worktree (`.git` is a file, not a directory).
    var isInsideWorktree: Bool = false

    /// The bonsplit controller managing the split panes for this workspace
    let bonsplitController: BonsplitController
    /// Read by the pane header on every draw, so it is a plain reference to the
    /// one app-wide mirror rather than per-workspace state to keep in sync.
    @ObservationIgnored var remoteExposureStore: RemoteExposureStore = .shared
    /// Which of this workspace's panels the header last drew as exposed.
    ///
    /// Kept so a registry change redraws only the headers whose answer moved.
    /// Without it the choice is between redrawing every pane on any change and
    /// not redrawing at all.
    private var drawnExposedPanelIds: Set<UUID> = []
    private var exposureObserver: AnyCancellable?

    /// Mapping from bonsplit TabID to our Panel instances
    var panels: [UUID: any Panel] = [:] {
        didSet {
            invalidateSidebarBranchDirectoryEntriesCache()
            invalidateDominantRemoteHostKeyCache()
            if oldValue.count != panels.count {
                panelsCountSubject.send(panels.count)
            }
            reconcileRemoteAgentPaneSessions()
        }
    }

    /// Peer sessions bound to AgentPanel panes, keyed by panel id.
    ///
    /// A remote TERMINAL pane carries its `PeerPaneSession` on the
    /// `TerminalPanel` itself and tears it down in `close()`. `AgentPanel`
    /// deliberately knows nothing about transports — the same session
    /// object serves a local process pipe and a peer relay — so the
    /// workspace keeps the binding and reconciles it against `panels`:
    /// the screen is the record, the same reasoning `SessionHostPanes`
    /// runs on. Read by `SessionHostPanes.shownSurfaceIDs()`.
    @ObservationIgnored private(set) var remoteAgentPaneSessions: [UUID: PeerPaneSession] = [:]
    /// How the remote shell of a terminal relay pane ended, as its host
    /// reported (`SurfaceExited`), and the notice the pane shows. Kept until
    /// the pane closes; for socket tests and the pane status.
    struct RemotePaneExit: Equatable {
        let exitCode: Int32
        let signal: Int32
        let reason: String
        let notice: String
    }
    @ObservationIgnored private(set) var remotePaneExits: [UUID: RemotePaneExit] = [:]

    /// What a terminal relay pane says once its remote shell exited. A
    /// signal wins over the exit code, which a killed process does not set.
    /// The code is shown only when the host knows it (`reason == "exited"`):
    /// a Mac app host reports `unknown`, because its shells run under
    /// `login`, which hides their status.
    nonisolated static func remoteShellExitNotice(exitCode: Int32, signal: Int32, reason: String) -> String {
        if signal != 0 {
            return String(format: LanguageSettings.localized("Remote shell ended by signal %d"), Int(signal))
        }
        guard reason == "exited" else {
            return LanguageSettings.localized("Remote shell exited")
        }
        return String(format: LanguageSettings.localized("Remote shell exited (exit code %d)"), Int(exitCode))
    }
    /// How each remote agent pane holds its surface. Missing means `.owned`.
    /// A `.linked` pane is an extra view opened by "Link to Workspace"; the
    /// original view keeps the surface's close and exit duties.
    @ObservationIgnored private(set) var remoteAgentPaneBindingRoles: [UUID: PaneBindingRole] = [:]
    @ObservationIgnored private(set) var isApplyingProjectPresentationLayout = false
    #if DEBUG
    @ObservationIgnored var debugProjectLayoutSurfaceIDs: [UUID: Data] = [:]
    #endif

    /// Panel-count changes for the UI-test harnesses, which wait on a pane
    /// closing from outside SwiftUI.
    ///
    /// `CurrentValueSubject`, not `PassthroughSubject`, and that is the whole
    /// point: the `$panels` publisher this replaces delivered the current value
    /// on subscribe, so a harness that attached *after* the close it was
    /// waiting for still resolved immediately. With a passthrough it would wait
    /// for a second change that never comes and fail on its 8-second timeout.
    @ObservationIgnored private(set) lazy var panelsCountSubject =
        CurrentValueSubject<Int, Never>(panels.count)

    /// Subscriptions for panel updates (e.g., browser title changes)
    @ObservationIgnored var panelSubscriptions: [UUID: AnyCancellable] = [:]

    /// When true, suppresses auto-creation in didSplitPane (programmatic splits handle their own panels)
    @ObservationIgnored var isProgrammaticSplit = false

    /// Last terminal panel used as an inheritance source (typically last focused terminal).
    @ObservationIgnored var lastTerminalConfigInheritancePanelId: UUID?
    /// Last known terminal font points from inheritance sources. Used as fallback when
    /// no live terminal surface is currently available.
    @ObservationIgnored var lastTerminalConfigInheritanceFontPoints: Float?
    /// Per-panel inherited zoom lineage. Descendants reuse this root value unless
    /// a panel is explicitly re-zoomed by the user.
    @ObservationIgnored var terminalInheritanceFontPointsByPanelId: [UUID: Float] = [:]

    /// Callback used by TabManager to capture recently closed browser panels for Cmd+Shift+T restore.
    @ObservationIgnored var onClosedBrowserPanel: ((ClosedBrowserPanelRestoreSnapshot) -> Void)?

    /// The pane zoom transition waiting for bonsplit's settle signal.
    @ObservationIgnored private var zoomTransitionPaneId: PaneID?
    @ObservationIgnored private var zoomTransitionGeneration = 0
    /// Terminals a zoom slide keeps at its end size until it settles.
    @ObservationIgnored private var zoomHeldTerminalIds: Set<UUID> = []

    /// The pane a sliding zoom-out is shrinking back into place. Its siblings'
    /// cards stay hidden until it lands, so their terminals do too.
    private(set) var zoomOutLandingPaneId: PaneID?

    // MARK: - Pane Zoom

    /// Whether any pane is currently zoomed (delegates to bonsplit's native zoom).
    var isPaneZoomed: Bool { bonsplitController.isSplitZoomed }

    /// Toggle zoom on the focused pane. If already zoomed, restores original layout.
    func togglePaneZoom() {
        let wasZoomed = isPaneZoomed
        let previouslyZoomedPaneId = bonsplitController.zoomedPaneId
        bonsplitController.togglePaneZoom()
        let isZoomed = isPaneZoomed

        if isZoomed, let zoomedPaneId = bonsplitController.zoomedPaneId {
            // Hide terminal portal views in non-zoomed panes so Metal/IOSurface
            // content doesn't render above the zoomed browser pane. Portal hosts
            // live in the window content view, outside Bonsplit's hierarchy, so
            // Bonsplit hiding the pane doesn't hide the Metal surface.
            // Bonsplit tab ids and panel ids are distinct UUID namespaces — map
            // through surfaceIdToPanelId or the zoomed pane's own terminal gets
            // hidden too and must win a SwiftUI rebind race to come back.
            let zoomedPanelIds = Set(
                bonsplitController.tabs(inPane: zoomedPaneId).compactMap { panelIdFromSurfaceId($0.id) }
            )
            for (_, panel) in panels {
                guard let terminal = panel as? TerminalPanel else { continue }
                if !zoomedPanelIds.contains(terminal.id) {
                    terminal.hostedView.setVisibleInUI(false)
                    TerminalWindowPortalRegistry.hideHostedView(terminal.hostedView)
                }
            }
        } else if wasZoomed && !isZoomed {
            // Restore portal visibility for all terminal panels after zoom exit.
            // A sliding zoom-out keeps the siblings' cards hidden until the pane
            // lands; their terminals wait for the same moment (`zoomSlideDidSettle`).
            if zoomSlidesAnimate, let previouslyZoomedPaneId {
                zoomOutLandingPaneId = previouslyZoomedPaneId
            } else {
                revealAllTerminals()
            }
        }

        // Zoom toggles don't mutate the split tree, so bonsplit emits no
        // didChangeGeometry — run the reconcile safety net explicitly so a
        // dropped anchor-geometry callback can't leave a stale-size surface.
        scheduleTerminalGeometryReconcile()

        if wasZoomed != isZoomed {
            if let paneId = bonsplitController.zoomedPaneId ?? bonsplitController.focusedPaneId {
                startZoomTransition(in: paneId)
            } else {
                zoomSlideDidSettle()
            }
        }

        // No manual announcement here any more. Zoom state lives in
        // `bonsplitController.zoomedPaneId`, which is itself `@Observable`, and
        // the two views that show it — the titlebar indicator and the pane
        // chrome — reach it through `isPaneZoomed`. Under `ObservableObject`
        // that read was invisible to this object, so the toggle had to announce
        // itself by hand; observation now follows the property across the
        // boundary.
    }


    // Closing tabs mutates split layout immediately; terminal views handle their own AppKit
    // layout/size synchronization.

    /// The currently focused pane's panel ID
    var focusedPanelId: UUID? {
        guard let paneId = bonsplitController.focusedPaneId,
              let tab = bonsplitController.selectedTab(inPane: paneId) else {
            return nil
        }
        return panelIdFromSurfaceId(tab.id)
    }

    /// The currently focused terminal panel (if any)
    var focusedTerminalPanel: TerminalPanel? {
        guard let panelId = focusedPanelId,
              let panel = panels[panelId] as? TerminalPanel else {
            return nil
        }
        return panel
    }

    /// Published directory for each panel
    var panelDirectories: [UUID: String] = [:] {
        didSet { invalidateSidebarBranchDirectoryEntriesCache() }
    }
    var panelTitles: [UUID: String] = [:]
    var panelCustomTitles: [UUID: String] = [:]
    var pinnedPanelIds: Set<UUID> = []
    var manualUnreadPanelIds: Set<UUID> = []
    @ObservationIgnored var manualUnreadMarkedAt: [UUID: Date] = [:]
    nonisolated static let manualUnreadFocusGraceInterval: TimeInterval = 0.2
    nonisolated static let manualUnreadClearDelayAfterFocusFlash: TimeInterval = 0.2
    var statusEntries: [String: SidebarStatusEntry] = [:]
    /// OSC 7501 reports keyed by panel. Kept apart from `statusEntries`, which
    /// the Claude hooks own per workspace, so neither source overwrites the other.
    var panelProgramStatuses: [UUID: SurfaceProgramStatus] = [:]
    var logEntries: [SidebarLogEntry] = []
    var progress: SidebarProgressState?
    var gitBranch: SidebarGitBranchState? {
        didSet { invalidateSidebarBranchDirectoryEntriesCache() }
    }
    var panelGitBranches: [UUID: SidebarGitBranchState] = [:] {
        didSet { invalidateSidebarBranchDirectoryEntriesCache() }
    }
    @ObservationIgnored private var sidebarBranchDirectoryEntriesCache: [SidebarBranchOrdering.BranchDirectoryEntry]?
    @ObservationIgnored private var sidebarBranchDirectoryDisplayLinesCache: [Bool: [SidebarBranchOrdering.BranchDirectoryDisplayLine]] = [:]
    @ObservationIgnored private(set) var sidebarBranchDirectoryEntriesComputationCount = 0
    @ObservationIgnored private(set) var sidebarBranchDirectoryDisplayLinesComputationCount = 0
    /// Outer optional tracks whether a value has been computed; the inner
    /// optional caches the common local-workspace result (`nil`) as well.
    /// Freshness tokens for the two lazily-filled caches above.
    ///
    /// The caches are `@ObservationIgnored` because they are written during
    /// body evaluation, which means a cache *hit* reads nothing observed and
    /// leaves the view with no dependency to invalidate. These counters are the
    /// dependency: each accessor reads one before consulting its cache, and
    /// each `invalidate…` advances it. Bumped only from `didSet` — the model
    /// path — never from the fill path.
    private(set) var sidebarBranchDataVersion = 0
    private(set) var dominantRemoteHostDataVersion = 0

    @ObservationIgnored private var dominantRemoteHostKeyCache: PeerPaneHostKey??
    @ObservationIgnored private var dominantRemoteHostKeyCachedFocusedPanelId: UUID?
    @ObservationIgnored private(set) var dominantRemoteHostKeyComputationCount = 0
    /// Where each remote pane's shell is on its host, keyed by panel.
    ///
    /// Kept apart from `panelDirectories` on purpose: focusing a pane copies
    /// that map into `currentDirectory`, which new splits and the titlebar's
    /// `git` lookup read as a path on this Mac.
    var remotePaneLocations: [UUID: RemotePaneLocation] = [:]
    @ObservationIgnored var remotePaneLocationRefreshes: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var remotePaneLocationRefreshAgain: Set<UUID> = []
    @ObservationIgnored var remotePaneLocationLastQuery: [UUID: ContinuousClock.Instant] = [:]
    var surfaceListeningPorts: [UUID: [Int]] = [:]
    var listeningPorts: [Int] = []
    @ObservationIgnored var surfaceTTYNames: [UUID: String] = [:]
    var shellIntegrationHealth: [UUID: ShellIntegrationHealth] = [:]

    var focusedSurfaceId: UUID? { focusedPanelId }
    var surfaceDirectories: [UUID: String] {
        get { panelDirectories }
        set { panelDirectories = newValue }
    }

    /// Deliberately unobserved. A terminal rewrites its title on every prompt
    /// and every command; publishing that stream woke every sidebar subscriber
    /// for a string most of them do not draw.
    @ObservationIgnored var processTitle: String

    enum SurfaceKind {
        static let terminal = "terminal"
        static let browser = "browser"
        static let agent = "agent"
    }

    // MARK: - Initialization

    static func currentSplitButtonTooltips() -> BonsplitConfiguration.SplitButtonTooltips {
        BonsplitConfiguration.SplitButtonTooltips(
            newTerminal: KeyboardShortcutSettings.Action.newSurface.tooltip("New Terminal"),
            newBrowser: KeyboardShortcutSettings.Action.openBrowser.tooltip("New Browser"),
            splitRight: KeyboardShortcutSettings.Action.splitRight.tooltip("Split Right"),
            splitDown: KeyboardShortcutSettings.Action.splitDown.tooltip("Split Down")
        )
    }

    static func bonsplitAppearance(from config: GhosttyConfig) -> BonsplitConfiguration.Appearance {
        let chromeColors = resolvedChromeColors(from: config)
        return BonsplitConfiguration.Appearance(
            splitButtonTooltips: Self.currentSplitButtonTooltips(),
            animationDuration: PaneTransitionAnimationSettings.duration,
            enableAnimations: PaneTransitionAnimationSettings.isEnabled,
            chromeColors: chromeColors,
            cardGap: PaneGapSettings.current,
            emphasizesFocusedTabTitle: PaneFocusEmphasisSettings.isTitleEnabled,
            showsFocusedTopHighlight: PaneFocusEmphasisSettings.isTopHighlightEnabled
        )
    }

    nonisolated static func resolvedChromeColors(
        from config: GhosttyConfig
    ) -> BonsplitConfiguration.Appearance.ChromeColors {
        .init(
            backgroundHex: config.backgroundColor.hexString(),
            borderHex: config.splitDividerColor?.hexString()
        )
    }

    nonisolated static func resolvedChromeColors(
        from backgroundColor: NSColor
    ) -> BonsplitConfiguration.Appearance.ChromeColors {
        var config = GhosttyConfig()
        config.backgroundColor = backgroundColor
        return resolvedChromeColors(from: config)
    }

    static func bonsplitAppearance(from backgroundColor: NSColor) -> BonsplitConfiguration.Appearance {
        let chromeColors = resolvedChromeColors(from: backgroundColor)
        return BonsplitConfiguration.Appearance(
            splitButtonTooltips: Self.currentSplitButtonTooltips(),
            animationDuration: PaneTransitionAnimationSettings.duration,
            enableAnimations: PaneTransitionAnimationSettings.isEnabled,
            chromeColors: chromeColors,
            cardGap: PaneGapSettings.current,
            emphasizesFocusedTabTitle: PaneFocusEmphasisSettings.isTitleEnabled,
            showsFocusedTopHighlight: PaneFocusEmphasisSettings.isTopHighlightEnabled
        )
    }

    /// Re-lays out every terminal so a new pane padding shows at once.
    func applyPanePadding() {
        for panel in panels.values {
            (panel as? TerminalPanel)?.hostedView.needsLayout = true
        }
    }

    func applyCardGap(_ gap: CGFloat) {
        guard bonsplitController.configuration.appearance.cardGap != gap else { return }
        bonsplitController.configuration.appearance.cardGap = gap
    }

    func applyFocusedTitleEmphasis(_ enabled: Bool) {
        guard bonsplitController.configuration.appearance.emphasizesFocusedTabTitle != enabled else { return }
        bonsplitController.configuration.appearance.emphasizesFocusedTabTitle = enabled
    }

    func applyFocusedTopHighlight(_ enabled: Bool) {
        guard bonsplitController.configuration.appearance.showsFocusedTopHighlight != enabled else { return }
        bonsplitController.configuration.appearance.showsFocusedTopHighlight = enabled
    }

    func applyPaneTransitionAnimations(_ enabled: Bool) {
        guard bonsplitController.configuration.appearance.enableAnimations != enabled else { return }
        bonsplitController.configuration.appearance.enableAnimations = enabled
    }

    func applyPaneTransitionDuration(_ duration: Double) {
        guard bonsplitController.configuration.appearance.animationDuration != duration else { return }
        bonsplitController.configuration.appearance.animationDuration = duration
    }

    /// Glows the terminal shown in `paneId` once its slide has stopped, and
    /// hides the unread-notification rings of the other terminals until the
    /// glow ends so only the transitioning pane is outlined.
    ///
    /// Resolved on the next main-loop turn: a keyboard split attaches its
    /// terminal after bonsplit reports the new pane.
    func playPaneTransitionGlow(in paneId: PaneID, afterSlide: Bool) {
        let appearance = bonsplitController.configuration.appearance
        guard appearance.enableAnimations else { return }
        let slides = afterSlide && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let delay = slides ? appearance.animationDuration : 0
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let tab = self.bonsplitController.selectedTab(inPane: paneId),
                  let panelId = self.panelIdFromSurfaceId(tab.id),
                  let terminal = self.panels[panelId] as? TerminalPanel else { return }
            terminal.hostedView.playTransitionGlow(delay: delay)
            #if DEBUG
            dlog("pane.transitionGlow panel=\(panelId.uuidString.prefix(5)) mirror=\(self.isPeerMirror ? 1 : 0)")
            #endif
            let hold = delay + CardRingView.transitionGlowDuration
            for case let other as TerminalPanel in self.panels.values where other !== terminal {
                other.hostedView.holdNotificationRing(for: hold)
            }
        }
    }

    /// The longest a zoom waits for bonsplit's settle signal: one lost with a
    /// split view torn down mid-slide must not leave the siblings hidden. Well
    /// above the slide itself, which a busy main thread can stretch past half
    /// a second.
    private static let zoomSettleTimeout: TimeInterval = 2.0

    /// Glows the pane in `paneId` once bonsplit reports every level of its zoom
    /// slide stopped. With `once`, the terminal already has its end size
    /// (`holdZoomedTerminals`); with `everyFrame` it is resized with the pane
    /// on every frame of the slide.
    private func startZoomTransition(in paneId: PaneID) {
        guard zoomSlidesAnimate else {
            playPaneTransitionGlow(in: paneId, afterSlide: false)
            return
        }
        zoomTransitionPaneId = paneId
        zoomTransitionGeneration &+= 1
        let generation = zoomTransitionGeneration
        // A toggle that slid nothing never settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.zoomSettleTimeout) { [weak self] in
            guard let self, self.zoomTransitionGeneration == generation else { return }
            self.zoomSlideDidSettle()
        }
    }

    /// Matches the condition under which bonsplit slides a zoom.
    private var zoomSlidesAnimate: Bool {
        bonsplitController.configuration.appearance.enableAnimations
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func revealAllTerminals() {
        for (_, panel) in panels {
            guard let terminal = panel as? TerminalPanel else { continue }
            terminal.hostedView.setVisibleInUI(true)
        }
    }

    /// Gives the sliding pane's terminals the size the slide ends at, so the
    /// text re-wraps once and the program in it gets one SIGWINCH instead of
    /// one per frame. Resizing on every frame dropped about one frame in six
    /// at 120 Hz in a nested pane, and a program that draws its own screen,
    /// such as Claude Code, could not keep up and changed all at once at the
    /// end. `zoomSlideDidSettle` lets go.
    private func holdZoomedTerminals(in paneId: PaneID, from start: CGSize, to end: CGSize) {
        guard PaneTransitionAnimationSettings.terminalContent == .once else { return }
        let panelIds = Set(bonsplitController.tabs(inPane: paneId).compactMap { panelIdFromSurfaceId($0.id) })
        for case let terminal as TerminalPanel in panels.values
        where panelIds.contains(terminal.id) && terminal.hostedView.window != nil {
            let current = terminal.hostedView.bounds.size
            terminal.hostedView.holdTerminalSize(forHostedSize: NSSize(
                width: current.width + end.width - start.width,
                height: current.height + end.height - start.height
            ))
            zoomHeldTerminalIds.insert(terminal.id)
        }
#if DEBUG
        dlog("zoom.hold pane=\(paneId.id.uuidString.prefix(5)) terminals=\(zoomHeldTerminalIds.count)")
#endif
    }

    /// Runs while bonsplit has the split laid out at the end of its entry
    /// slide. Each terminal keeps that size until the slide settles.
    private func holdTerminalSizesForSplitEntry() {
        let terminals = panels.values.compactMap { $0 as? TerminalPanel }
        if let window = terminals.lazy.compactMap({ $0.hostedView.window }).first {
            TerminalWindowPortalRegistry.synchronizeAllHostedViewsNow(in: window)
        }
        for terminal in terminals where terminal.hostedView.window != nil {
            terminal.hostedView.holdTerminalSizeForTransition()
        }
        splitEntryHoldGeneration &+= 1
        let generation = splitEntryHoldGeneration
#if DEBUG
        dlog("split.entry.hold terminals=\(terminals.count) generation=\(generation)")
#endif
        // A split view torn down mid-slide never reports the end of its
        // slide, and a held terminal would keep a size its pane no longer has.
        let fallbackDelay = PaneTransitionAnimationSettings.duration + Self.splitEntryHoldFallbackMargin
        DispatchQueue.main.asyncAfter(deadline: .now() + fallbackDelay) { [weak self] in
            guard let self, self.splitEntryHoldGeneration == generation else { return }
            self.releaseTerminalSizesAfterSplitEntry()
        }
    }

    /// The hold put the terminals at the slide's end frames. Move them back
    /// with the panes before a frame draws them there.
    private func followSplitEntrySlideStart() {
        let window = panels.values.lazy
            .compactMap { ($0 as? TerminalPanel)?.hostedView.window }
            .first
        guard let window else { return }
        TerminalWindowPortalRegistry.synchronizeAllHostedViewsNow(in: window)
    }

    private static let splitEntryHoldFallbackMargin: TimeInterval = 0.5

    private func releaseTerminalSizesAfterSplitEntry() {
        splitEntryHoldGeneration &+= 1
#if DEBUG
        dlog("split.entry.release generation=\(splitEntryHoldGeneration)")
#endif
        let terminals = panels.values.compactMap { $0 as? TerminalPanel }
        // The portal follows a pane a turn late; see `zoomSlideDidSettle`.
        if let window = terminals.lazy.compactMap({ $0.hostedView.window }).first {
            TerminalWindowPortalRegistry.synchronizeAllHostedViewsNow(in: window)
        }
        for terminal in terminals {
            terminal.hostedView.releaseTerminalSizeHold()
        }
    }

    private func zoomSlideDidSettle() {
#if DEBUG
        dlog("zoom.settle pane=\(zoomTransitionPaneId.map { String($0.id.uuidString.prefix(5)) } ?? "nil")")
#endif
        zoomTransitionGeneration &+= 1
        if !zoomHeldTerminalIds.isEmpty {
            let held = panels.values.compactMap { $0 as? TerminalPanel }.filter { zoomHeldTerminalIds.contains($0.id) }
            // The portal follows the card a turn late. Released against a
            // frame the slide already left, a terminal took that stale size
            // for one frame and then the real one: two SIGWINCHes.
            if let window = held.lazy.compactMap({ $0.hostedView.window }).first {
                TerminalWindowPortalRegistry.synchronizeAllHostedViewsNow(in: window)
            }
            for terminal in held {
                terminal.hostedView.releaseTerminalSizeHold()
            }
            zoomHeldTerminalIds.removeAll()
        }
        if zoomOutLandingPaneId != nil {
            zoomOutLandingPaneId = nil
            // A toggle back into zoom before landing already re-hid the siblings.
            if !isPaneZoomed { revealAllTerminals() }
        }
        if let paneId = zoomTransitionPaneId {
            zoomTransitionPaneId = nil
            playPaneTransitionGlow(in: paneId, afterSlide: false)
        }
    }

    func applyGhosttyChrome(from config: GhosttyConfig, reason: String = "unspecified") {
        applyGhosttyChrome(colors: Self.resolvedChromeColors(from: config), reason: reason)
    }

    func applyGhosttyChrome(backgroundColor: NSColor, reason: String = "unspecified") {
        applyGhosttyChrome(colors: Self.resolvedChromeColors(from: backgroundColor), reason: reason)
    }

    private func applyGhosttyChrome(
        colors nextChromeColors: BonsplitConfiguration.Appearance.ChromeColors,
        reason: String
    ) {
        let currentChromeColors = bonsplitController.configuration.appearance.chromeColors
        let isNoOp = currentChromeColors.backgroundHex == nextChromeColors.backgroundHex &&
            currentChromeColors.borderHex == nextChromeColors.borderHex

        configProvider.logBackgroundIfEnabled(
            "theme apply workspace=\(id.uuidString) reason=\(reason) currentBg=\(currentChromeColors.backgroundHex ?? "nil") nextBg=\(nextChromeColors.backgroundHex ?? "nil") currentBorder=\(currentChromeColors.borderHex ?? "nil") nextBorder=\(nextChromeColors.borderHex ?? "nil") noop=\(isNoOp)"
        )

        if isNoOp {
            return
        }
        bonsplitController.configuration.appearance.chromeColors = nextChromeColors
        DispatchQueue.main.async {
            TerminalWindowPortalRegistry.refreshDividerOverlays()
        }
        configProvider.logBackgroundIfEnabled(
            "theme applied workspace=\(id.uuidString) reason=\(reason) resultingBg=\(bonsplitController.configuration.appearance.chromeColors.backgroundHex ?? "nil") resultingBorder=\(bonsplitController.configuration.appearance.chromeColors.borderHex ?? "nil")"
        )
    }

    init(
        id: UUID = UUID(),
        title: String = "Terminal",
        workingDirectory: String? = nil,
        portOrdinal: Int = 0,
        configTemplate: ghostty_surface_config_s? = nil,
        command: String? = nil,
        environment: [String: String] = [:],
        manualIO: RelayManualIO? = nil
    ) {
        // Installs the reconnect observer and retries durable peer-agent
        // tombstones restored from a previous app run.
        _ = PendingPeerAgentSurfaceCleanupStore.shared
        // Session restore passes the saved identity so UUID-keyed sidecar
        // state survives a relaunch.
        self.id = id
        self.portOrdinal = portOrdinal
        self.processTitle = title
        self.title = title
        self.customTitle = nil

        let trimmedWorkingDirectory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasWorkingDirectory = !trimmedWorkingDirectory.isEmpty
        let effectiveDirectory = hasWorkingDirectory
            ? trimmedWorkingDirectory
            : FileManager.default.homeDirectoryForCurrentUser.path
        self.currentDirectory = effectiveDirectory
        self.isInsideWorktree = Self.detectWorktree(in: effectiveDirectory)

        // Configure bonsplit with keepAllAlive to preserve terminal state
        // and keep split entry instantaneous.
        // Avoid re-reading/parsing Ghostty config on every new workspace; this hot path
        // runs for socket/CLI workspace creation and can cause visible typing lag.
        let appearance = Self.bonsplitAppearance(from: configProvider.defaultBackgroundColor)
        let config = BonsplitConfiguration(
            allowSplits: true,
            allowCloseTabs: true,
            allowCloseLastPane: false,
            allowTabReordering: true,
            allowCrossPaneTabMove: true,
            autoCloseEmptyPanes: true,
            contentViewLifecycle: .keepAllAlive,
            newTabPosition: .current,
            appearance: appearance
        )
        self.bonsplitController = BonsplitController(configuration: config)

        // Remove the default "Welcome" tab that bonsplit creates
        let welcomeTabIds = bonsplitController.allTabIds

        // Create initial terminal panel
        let terminalPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_TAB,
            configTemplate: configTemplate,
            workingDirectory: hasWorkingDirectory ? trimmedWorkingDirectory : nil,
            portOrdinal: portOrdinal,
            command: command,
            environment: environment,
            manualIO: manualIO
        )
        panels[terminalPanel.id] = terminalPanel
        panelTitles[terminalPanel.id] = terminalPanel.displayTitle
        seedTerminalInheritanceFontPoints(panelId: terminalPanel.id, configTemplate: configTemplate)

        // Create initial tab in bonsplit and store the mapping
        var initialTabId: TabID?
        if let tabId = bonsplitController.createTab(
            title: title,
            icon: "terminal.fill",
            kind: SurfaceKind.terminal,
            isDirty: false,
            isPinned: false
        ) {
            surfaceIdToPanelId[tabId] = terminalPanel.id
            // Property observers do not run inside `init`; the first tab
            // gets its lifetime chip here instead.
            let firstPanelID = terminalPanel.id
            DispatchQueue.main.async { [weak self] in self?.syncHostBadgeForPanel(firstPanelID) }
            initialTabId = tabId
        }

        // Close the default Welcome tab(s)
        for welcomeTabId in welcomeTabIds {
            bonsplitController.closeTab(welcomeTabId)
        }

        // Set ourselves as delegate
        bonsplitController.delegate = self
        bonsplitController.interceptTabSplit = { [weak self] tab, target, orientation, first in
            guard let self, self.mirrorForwardsLocalActions else { return false }
            if let source = self.panelIdFromSurfaceId(tab) {
                self.forwardMirrorDrop(source: source, target: target, orientation: orientation, first: first)
            }
            return true
        }
        bonsplitController.onExternalTabDrop = { [weak self] request in
            self?.handleExternalTabDrop(request) ?? false
        }
        bonsplitController.onTabDragEnded = { [weak self] end in
            self?.tearOffTabIfDroppedOutside(end)
        }
        bonsplitController.tabDragPreviewImage = { [weak self] tabId, isOutsideAppWindows in
            self?.dragPreviewImage(forTab: tabId, showsTearOffBadge: isOutsideAppWindows)
        }
        bonsplitController.onZoomSlideSettled = { [weak self] in
            self?.zoomSlideDidSettle()
        }
        bonsplitController.onZoomSlideTarget = { [weak self] paneId, start, end in
            self?.holdZoomedTerminals(in: paneId, from: start, to: end)
        }
        bonsplitController.shouldHoldContentDuringSplitEntry = {
            PaneTransitionAnimationSettings.terminalContent == .once
        }
        bonsplitController.onSplitEntryTargetLaidOut = { [weak self] in
            self?.holdTerminalSizesForSplitEntry()
        }
        bonsplitController.onSplitEntrySlideStarted = { [weak self] in
            self?.followSplitEntrySlideStart()
        }
        bonsplitController.onSplitEntrySettled = { [weak self] in
            self?.releaseTerminalSizesAfterSplitEntry()
        }
        configurePaneHeaderActions()
        observeRemoteExposures()

        // Ensure bonsplit has a focused pane and our didSelectTab handler runs for the
        // initial terminal. bonsplit's createTab selects internally but does not emit
        // didSelectTab, and focusedPaneId can otherwise be nil until user interaction.
        if let initialTabId {
            // Focus the pane containing the initial tab (or the first pane as fallback).
            let paneToFocus: PaneID? = {
                for paneId in bonsplitController.allPaneIds {
                    if bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == initialTabId }) {
                        return paneId
                    }
                }
                return bonsplitController.allPaneIds.first
            }()
            if let paneToFocus {
                bonsplitController.focusPane(paneToFocus)
            }
            bonsplitController.selectTab(initialTabId)
        }
    }

    /// Keep the header in step with a registry this app did not change.
    ///
    /// `/rc on` in a pane, an exposure that reached its TTL, another window's
    /// toggle: all of them move the registry without going through this
    /// workspace. The refresh is coalesced in the store and runs on app
    /// activation rather than on a timer, because the registry only changes
    /// when someone does something.
    private func observeRemoteExposures() {
        exposureObserver = remoteExposureStore.$exposures
            .sink { [weak self] exposures in
                guard let self else { return }
                let exposed = Set(
                    exposures.values
                        .filter { $0.expiresAt > Date().timeIntervalSince1970 }
                        .compactMap { UUID(uuidString: $0.surfaceID) }
                        .filter { self.panels[$0] != nil }
                )
                let changed = exposed.symmetricDifference(self.drawnExposedPanelIds)
                guard !changed.isEmpty else { return }
                self.drawnExposedPanelIds = exposed
                for panelId in changed {
                    guard let tabId = self.surfaceIdFromPanelId(panelId) else { continue }
                    self.bonsplitController.invalidatePaneHeaderActions(forTab: tabId)
                }
            }
        remoteExposureStore.startMonitoring()
    }

    private func configurePaneHeaderActions() {
        // Runs inside a SwiftUI view body, once per header draw. Everything
        // here is a dictionary lookup or a walk of one team's agents; nothing
        // does I/O, allocates a spec, or touches the daemon. The exposure
        // action reads a cached map and never asks the registry.
        bonsplitController.paneHeaderActions = { [weak self] _, selectedTabId in
            guard let self,
                  let selectedTabId,
                  let panelId = self.panelIdFromSurfaceId(selectedTabId),
                  let panel = self.panels[panelId] else {
                return []
            }
            var actions: [BonsplitController.PaneHeaderAction] = []
            if let exposure = self.mobileExposureAction(
                panelId: panelId, panel: panel, tabId: selectedTabId
            ) {
                actions.append(exposure)
            }
            actions.append(contentsOf: self.agentRestartActions(panelId: panelId, panel: panel))
            return actions
        }
        // A cached lookup: the badge is computed off the draw by
        // `TeamOrchestrator.refreshWorkspaceTeamSwitches`.
        bonsplitController.paneHeaderBadge = { [weak self] _, selectedTabId in
            guard let self,
                  let selectedTabId,
                  let panelId = self.panelIdFromSurfaceId(selectedTabId),
                  let badge = TeamOrchestrator.shared.workspaceTeamBadge(forPanelId: panelId) else {
                return nil
            }
            return Self.paneHeaderBadge(for: badge)
        }
    }

    static func paneHeaderBadge(for badge: WorkspaceTeamPaneBadge) -> BonsplitController.PaneHeaderBadge {
        let tone: BonsplitController.PaneHeaderBadge.Tone
        switch badge {
        case .working: tone = .active
        case .waiting: tone = .neutral
        case .blocked: tone = .attention
        case .done: tone = .success
        }
        return .init(text: badge.label, help: badge.help, tone: tone)
    }

    /// The restart button, unchanged; it stays specific to team agents.
    private func agentRestartActions(
        panelId: UUID,
        panel: any Panel
    ) -> [BonsplitController.PaneHeaderAction] {
        guard let agent = TeamOrchestrator.shared.agentIdentity(forPanelId: panelId),
              let presentation = Self.agentRestartPresentation(
                  panelType: panel.panelType,
                  agentName: agent.agentName
              ) else {
            return []
        }

        // Click = hard restart (close + respawn); Option-click = soft (ETX +
        // retype). Interactive CLIs (claude/codex/gemini) swallow Ctrl-C so
        // soft restart is effectively useless against the stuck-pane scenario
        // that drives almost every ↻ press — hard is the safer default.
        //
        // Modifier read via NSEvent.currentEvent (the actual mouse-down event)
        // rather than NSEvent.modifierFlags (process-global, can be stale by
        // the time the SwiftUI Button closure fires).
        return [
            BonsplitController.PaneHeaderAction(
                id: "agent-restart-\(panelId.uuidString)",
                systemImage: "arrow.clockwise",
                help: presentation.help,
                accessibilityLabel: presentation.accessibilityLabel,
                action: {
                    let optionHeld =
                        NSApp.currentEvent?.modifierFlags.contains(.option)
                        ?? NSEvent.modifierFlags.contains(.option)
                    let useSoftRestart = optionHeld && presentation.allowsSoftRestart
                    #if DEBUG
                    dlog("[team.restart] header.click team=\(agent.teamName) agent=\(agent.agentName) panelType=\(panel.panelType.rawValue) optionHeld=\(optionHeld) mode=\(useSoftRestart ? "soft" : "hard")")
                    #endif
                    if useSoftRestart {
                        TeamOrchestrator.shared.restartAgentPane(panelId: panelId)
                    } else {
                        // panelId-keyed so duplicate-named agents (e.g. two
                        // `executor` panes) resolve to the exact pane the
                        // user clicked rather than the first by name.
                        Task { @MainActor in
                            let result = await TeamOrchestrator.shared.restartAgentPaneHard(
                                panelId: panelId
                            )
                            if case .failure(let error) = result {
                                RemoteWorkLog.error(
                                    "Could not restart \(agent.agentName): \(error.message)"
                                )
                            }
                        }
                    }
                }
            )
        ]
    }

    /// The mobile exposure toggle, or nil for a pane that cannot be exposed.
    ///
    /// Cheap by construction: one dictionary lookup in the store plus the same
    /// team walk the restart action already does. The `EnableSpec` is built in
    /// the action, not here, so a pane that is never clicked never pays for it.
    private func mobileExposureAction(
        panelId: UUID,
        panel: any Panel,
        tabId: TabID
    ) -> BonsplitController.PaneHeaderAction? {
        guard panel.panelType != .browser else { return nil }
        let surfaceID = panelId.uuidString
        let presentation = Self.mobileExposurePresentation(
            isExposed: remoteExposureStore.isExposed(surfaceID)
        )
        let title = bonsplitController.tab(tabId)?.title ?? ""
        return BonsplitController.PaneHeaderAction(
            id: "mobile-exposure-\(panelId.uuidString)",
            systemImage: presentation.systemImage,
            help: presentation.help,
            accessibilityLabel: presentation.accessibilityLabel,
            action: { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    await self.toggleMobileExposure(
                        panelId: panelId, panel: panel, tabId: tabId, title: title,
                        shouldExpose: presentation.shouldExpose
                    )
                }
            }
        )
    }

    struct MobileExposurePresentation: Equatable {
        let shouldExpose: Bool
        let systemImage: String
        let help: String
        let accessibilityLabel: String
    }

    nonisolated static func mobileExposurePresentation(
        isExposed: Bool
    ) -> MobileExposurePresentation {
        MobileExposurePresentation(
            shouldExpose: !isExposed,
            systemImage: isExposed ? "iphone.radiowaves.left.and.right" : "iphone",
            help: isExposed
                ? "Stop showing this pane on the mobile page"
                : "Show this pane on the mobile page",
            accessibilityLabel: isExposed
                ? "Stop mobile remote control for this pane"
                : "Start mobile remote control for this pane"
        )
    }

    nonisolated static func mobileExposureCWD(
        panelDirectory: String?,
        workspaceDirectory: String
    ) -> String {
        guard let panelDirectory, !panelDirectory.isEmpty else { return workspaceDirectory }
        return panelDirectory
    }

    private func toggleMobileExposure(
        panelId: UUID,
        panel: any Panel,
        tabId: TabID,
        title: String,
        shouldExpose: Bool
    ) async {
        let surfaceID = panelId.uuidString
        defer { bonsplitController.invalidatePaneHeaderActions(forTab: tabId) }

        // With every pane shown, the button picks the exceptions.
        if MobilePaneSync.shared.isEnabled {
            let stableKey = mobileStableKey(panelId: panelId)
            if shouldExpose {
                await MobilePaneSync.shared.show(surfaceID: surfaceID, stableKey: stableKey)
            } else if case .failure(let error) = await MobilePaneSync.shared.hide(
                surfaceID: surfaceID, stableKey: stableKey
            ) {
                RemoteWorkLog.error("Could not hide this pane from the mobile page: \(error)")
            }
            return
        }

        if !shouldExpose {
            if case .failure(let error) = await remoteExposureStore.unexpose(surfaceID) {
                RemoteWorkLog.error("Could not stop mobile remote control: \(error)")
            }
            return
        }
        guard let spec = mobileEnableSpec(
            panelId: panelId, panel: panel, title: title,
            ttlSeconds: MobileRemoteControlSettings.ttlSeconds(),
            appSocket: TerminalController.shared.socketPath
        ) else { return }

        switch await remoteExposureStore.expose(spec) {
        case .success(let result):
            // Registered and reachable are different outcomes, and the daemon
            // is the one that knows which happened.
            if let url = result.url, result.isReachable {
                RemoteWorkLog.info("Mobile remote control: \(url)")
            } else {
                RemoteWorkLog.error(
                    "Mobile remote control registered but unreachable"
                        + (result.listenerError.map { ": \($0)" } ?? "")
                        + " — enable the listener in Settings > Mobile Remote Control."
                )
            }
        case .failure(let error):
            RemoteWorkLog.error("Could not start mobile remote control: \(error)")
        }
    }

    func mobileEnableSpec(
        panelId: UUID,
        panel: any Panel,
        title: String,
        ttlSeconds: Int,
        appSocket: String
    ) -> [String: Any]? {
        let identity = mobilePaneIdentity(panelId: panelId, panel: panel, title: title)
        return RemoteExposureStore.enableSpec(
            for: identity,
            appSocket: appSocket,
            keys: MobileRemoteControlSettings.keysPolicy(),
            ttlSeconds: ttlSeconds,
            owner: NSUserName(),
            leaderRequestToken: identity.leaderTeamName.map {
                TeamDataStore.shared.prepareLeaderRequestToken(teamName: $0)
            }
        )
    }

    /// What the app knows about this pane, for the daemon's `EnableSpec`.
    private func mobilePaneIdentity(
        panelId: UUID,
        panel: any Panel,
        title: String
    ) -> RemoteExposureStore.PaneIdentity {
        var identity = RemoteExposureStore.PaneIdentity(
            surfaceID: panelId.uuidString,
            panelType: panel.panelType,
            title: title,
            cwd: Self.mobileExposureCWD(
                panelDirectory: panelDirectories[panelId],
                workspaceDirectory: currentDirectory
            )
        )
        if let terminal = terminalPanel(for: panelId), let hostKey = terminal.remoteHostKey {
            identity.isRemotePane = true
            identity.relayHost = PeerHostProfileStore.shared.displayLabel(for: hostKey)
            identity.isThisMac = PeerHostProfileStore.isThisMac(hostKey)
            identity.originSurface = mobileOriginSurface(panelId: panelId) ?? ""
        }
        identity.hasCustomTitle = panelCustomTitles[panelId] != nil
        identity.agentCLI = terminalPanel(for: panelId)?.agentCLI?.rawValue
            ?? (panel as? AgentPanel)?.cli
            ?? ""
        if let teamName = TeamOrchestrator.shared.teamName(containingPanelId: panelId),
           let team = TeamOrchestrator.shared.teams[teamName] {
            if team.leaderPanelId == panelId {
                identity.leaderTeamName = teamName
            }
            if let agent = team.agents.first(where: { $0.panelId == panelId }) {
                identity.agentTeamName = teamName
                identity.agentName = agent.name
                identity.agentCLI = agent.cli
            }
        }
        return identity
    }

    /// Closing a local pane must remove its mobile target while the app socket
    /// is still alive. Best effort and non-blocking: panel teardown never waits
    /// for the daemon.
    func unexposeForClosingPanel(_ panelId: UUID) {
        Task { @MainActor [remoteExposureStore] in
            _ = await remoteExposureStore.unexpose(panelId.uuidString)
        }
    }

    struct AgentRestartPresentation: Equatable {
        let help: String
        let accessibilityLabel: String
        let allowsSoftRestart: Bool
    }

    /// Keep the pane-local context reset available when an agent moves from a
    /// terminal-backed panel to the native renderer. Browser panes can never be
    /// agents, while terminal panes retain their Option-click recovery shortcut.
    static func agentRestartPresentation(
        panelType: PanelType,
        agentName: String
    ) -> AgentRestartPresentation? {
        switch panelType {
        case .terminal:
            return AgentRestartPresentation(
                help: "Restart \(agentName) agent — clears conversation context (⌥-click: soft restart)",
                accessibilityLabel: "Restart \(agentName) agent and clear conversation context",
                allowsSoftRestart: true
            )
        case .agent:
            return AgentRestartPresentation(
                help: "Restart \(agentName) agent — clears conversation context",
                accessibilityLabel: "Restart \(agentName) agent and clear conversation context",
                allowsSoftRestart: false
            )
        case .browser:
            return nil
        }
    }

    func refreshSplitButtonTooltips() {
        let tooltips = Self.currentSplitButtonTooltips()
        var configuration = bonsplitController.configuration
        guard configuration.appearance.splitButtonTooltips != tooltips else { return }
        configuration.appearance.splitButtonTooltips = tooltips
        bonsplitController.configuration = configuration
    }

    // MARK: - Surface ID to Panel ID Mapping

    /// Mapping from bonsplit TabID (surface ID) to panel UUID
    @ObservationIgnored var surfaceIdToPanelId: [TabID: UUID] = [:] {
        didSet {
            // Every way a tab comes to show a panel ends here, so this is
            // where its lifetime chip is derived. Deferred: a pane waiting for
            // its daemon shell gets its key right after its tab.
            let added = surfaceIdToPanelId.filter { oldValue[$0.key] != $0.value }.map(\.value)
            guard !added.isEmpty else { return }
            DispatchQueue.main.async { [weak self] in
                for panelID in added { self?.syncHostBadgeForPanel(panelID) }
            }
        }
    }

    /// Tab IDs that are allowed to close even if they would normally require confirmation.
    /// This is used by app-level confirmation prompts (e.g., Cmd+W "Close Tab?") so the
    /// Bonsplit delegate doesn't block the close after the user already confirmed.
    @ObservationIgnored var forceCloseTabIds: Set<TabID> = []

    /// Tab IDs that are currently showing (or about to show) a close confirmation prompt.
    /// Prevents repeated close gestures (e.g., middle-click spam) from stacking dialogs.
    @ObservationIgnored var pendingCloseConfirmTabIds: Set<TabID> = []

    /// Deterministic tab selection to apply after a tab closes.
    /// Keyed by the closing tab ID, value is the tab ID we want to select next.
    @ObservationIgnored var postCloseSelectTabId: [TabID: TabID] = [:]
    /// Panel IDs that were in a pane when a pane-close operation was approved.
    /// Bonsplit pane-close does not emit per-tab didClose callbacks.
    @ObservationIgnored var pendingPaneClosePanelIds: [UUID: [UUID]] = [:]
    @ObservationIgnored var pendingClosedBrowserRestoreSnapshots: [TabID: ClosedBrowserPanelRestoreSnapshot] = [:]
    /// Bumped on every split entry hold and release, so a fallback release
    /// scheduled for an earlier slide leaves a later one alone.
    @ObservationIgnored var splitEntryHoldGeneration: UInt64 = 0
    @ObservationIgnored var isApplyingTabSelection = false
    @ObservationIgnored var pendingTabSelection: (tabId: TabID, pane: PaneID)?
    /// The panel the last tab selection focused. Bonsplit moves its focused
    /// pane before it reports the change, so `focusedPanelId` already names the
    /// new panel by then and cannot say where the cursor jump starts.
    @ObservationIgnored var cursorJumpLastFocusedPanelId: UUID?
    /// Panes in the order they last took focus, most recent first, so the
    /// team sheet can offer the agent pane the user was working in.
    @ObservationIgnored var recentlyFocusedPanelIds: [UUID] = []
    @ObservationIgnored var isReconcilingFocusState = false
    @ObservationIgnored var focusReconcileScheduled = false
    @ObservationIgnored var geometryReconcileScheduled = false
    @ObservationIgnored var geometryReconcileNeedsViewReattach = false
    @ObservationIgnored var isNormalizingPinnedTabOrder = false
    @ObservationIgnored var pendingNonFocusSplitFocusReassert: PendingNonFocusSplitFocusReassert?
    @ObservationIgnored var nonFocusSplitFocusReassertGeneration: UInt64 = 0

    struct PendingNonFocusSplitFocusReassert {
        let generation: UInt64
        let preferredPanelId: UUID
        let splitPanelId: UUID
    }

    struct DetachedSurfaceTransfer {
        let panelId: UUID
        let panel: any Panel
        let title: String
        let icon: String?
        let iconImageData: Data?
        let kind: String?
        let isLoading: Bool
        let isPinned: Bool
        let directory: String?
        let cachedTitle: String?
        let customTitle: String?
        let manuallyUnread: Bool
        /// A remote AgentPanel's peer session rides the transfer, because
        /// the binding lives on the workspace rather than the panel (see
        /// `remoteAgentPaneSessions`). Defaulted so the delegate's
        /// construction site — which never detaches one mid-flight —
        /// stays as it is; `detachSurface` fills it in on the way out.
        var remoteAgentSession: PeerPaneSession? = nil
        var remoteAgentBindingRole: PaneBindingRole = .owned
    }

    @ObservationIgnored var detachingTabIds: Set<TabID> = []
    @ObservationIgnored var pendingDetachedSurfaces: [TabID: DetachedSurfaceTransfer] = [:]

    func panelIdFromSurfaceId(_ surfaceId: TabID) -> UUID? {
        surfaceIdToPanelId[surfaceId]
    }

    func surfaceIdFromPanelId(_ panelId: UUID) -> TabID? {
        surfaceIdToPanelId.first { $0.value == panelId }?.key
    }


    /// Puts each terminal's foreground-app icon on its tab, and takes it off
    /// once the app is gone. Only tabs whose app changed are touched.
    func applyTerminalAgents(_ agents: [UUID: TerminalAgentCLI]) {
        for (panelId, panel) in panels {
            // A remote pane's CLI runs on its host; this Mac's daemon only
            // ever sees the relay there and would clear what the host sent.
            guard let terminal = panel as? TerminalPanel, terminal.remoteHostKey == nil else { continue }
            setAgentCLI(agents[panelId], for: terminal, panelId: panelId)
        }
    }

    /// The logo for a remote pane's agent CLI, as its host reports it.
    func applyRemoteAgentCLI(_ cli: TerminalAgentCLI?, panelId: UUID) {
        guard let terminal = panels[panelId] as? TerminalPanel else { return }
        setAgentCLI(cli, for: terminal, panelId: panelId)
    }

    private func setAgentCLI(_ cli: TerminalAgentCLI?, for terminal: TerminalPanel, panelId: UUID) {
        guard terminal.agentCLI != cli else { return }
        terminal.agentCLI = cli
        let tabId = surfaceIdFromPanelId(panelId)
        #if DEBUG
        dlog("tab.agentIcon panel=\(panelId.uuidString.prefix(5)) cli=\(cli?.rawValue ?? "none") tab=\(tabId == nil ? 0 : 1)")
        #endif
        guard let tabId else { return }
        bonsplitController.updateTab(
            tabId,
            icon: .some(cli?.symbolName ?? terminal.displayIcon),
            iconImageData: .some(cli?.iconPNGData)
        )
    }

    func installBrowserPanelSubscription(_ browserPanel: BrowserPanel) {
        let subscription = Publishers.CombineLatest3(
            browserPanel.$pageTitle.removeDuplicates(),
            browserPanel.$isLoading.removeDuplicates(),
            browserPanel.$faviconPNGData.removeDuplicates(by: { $0 == $1 })
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self, weak browserPanel] _, isLoading, favicon in
            guard let self = self,
                  let browserPanel = browserPanel,
                  let tabId = self.surfaceIdFromPanelId(browserPanel.id) else { return }
            guard let existing = self.bonsplitController.tab(tabId) else { return }

            let nextTitle = browserPanel.displayTitle
            if self.panelTitles[browserPanel.id] != nextTitle {
                self.panelTitles[browserPanel.id] = nextTitle
            }
            let resolvedTitle = self.resolvedPanelTitle(panelId: browserPanel.id, fallback: nextTitle)
            let titleUpdate: String? = existing.title == resolvedTitle ? nil : resolvedTitle
            let faviconUpdate: Data?? = existing.iconImageData == favicon ? nil : .some(favicon)
            let loadingUpdate: Bool? = existing.isLoading == isLoading ? nil : isLoading

            guard titleUpdate != nil || faviconUpdate != nil || loadingUpdate != nil else { return }
            self.bonsplitController.updateTab(
                tabId,
                title: titleUpdate,
                iconImageData: faviconUpdate,
                hasCustomTitle: self.panelCustomTitles[browserPanel.id] != nil,
                isLoading: loadingUpdate
            )
        }
        panelSubscriptions[browserPanel.id] = subscription
    }
    // MARK: - Panel Access

    func panel(for surfaceId: TabID) -> (any Panel)? {
        guard let panelId = panelIdFromSurfaceId(surfaceId) else { return nil }
        return panels[panelId]
    }

    func terminalPanel(for panelId: UUID) -> TerminalPanel? {
        panels[panelId] as? TerminalPanel
    }

    func browserPanel(for panelId: UUID) -> BrowserPanel? {
        panels[panelId] as? BrowserPanel
    }

    func surfaceKind(for panel: any Panel) -> String {
        switch panel.panelType {
        case .terminal:
            return SurfaceKind.terminal
        case .browser:
            return SurfaceKind.browser
        case .agent:
            return SurfaceKind.agent
        }
    }

    func resolvedPanelTitle(panelId: UUID, fallback: String) -> String {
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = trimmedFallback.isEmpty ? "Tab" : trimmedFallback
        let base: String
        if let custom = panelCustomTitles[panelId]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            base = custom
        } else {
            base = fallbackTitle
        }
        // Remote panes carry a host chip in the tab title so mixed
        // workspaces stay legible even for non-focused panes (Phase 1
        // remote pane primitive, always-on signal). Remote agent panes get
        // the same chip: a Project member is named after its role alone.
        let hostKey = (panels[panelId] as? TerminalPanel)?.remoteHostKey
            ?? remoteAgentPaneSessions[panelId]?.lease.key
        // This Mac's own daemon pane gets no host chip: a tab without one
        // is read as local, and its badge already says it outlives the app.
        if let hostKey, !PeerHostProfileStore.isThisMac(hostKey) {
            return Self.titleWithRemoteHost(
                base,
                hostLabel: PeerHostProfileStore.shared.displayLabel(for: hostKey)
            )
        }
        return base
    }

    /// `base` with the ` ⌁ <host>` chip, unless it already names the host:
    /// either chip form, or the `<name> @<host>` title a remote agent pane is
    /// given when it opens.
    nonisolated static func titleWithRemoteHost(_ base: String, hostLabel: String) -> String {
        guard !hostLabel.isEmpty,
              !base.hasSuffix(" ⌁ \(hostLabel)"),
              !base.hasSuffix(" @\(hostLabel)")
        else { return base }
        return "\(base) ⌁ \(hostLabel)"
    }

    func syncPinnedStateForTab(_ tabId: TabID, panelId: UUID) {
        let isPinned = pinnedPanelIds.contains(panelId)
        if let panel = panels[panelId] {
            bonsplitController.updateTab(
                tabId,
                kind: .some(surfaceKind(for: panel)),
                isPinned: isPinned
            )
        } else {
            bonsplitController.updateTab(tabId, isPinned: isPinned)
        }
    }

    func hasUnreadNotification(panelId: UUID) -> Bool {
        AppDelegate.shared?.notificationStore?.hasUnreadNotification(forTabId: id, surfaceId: panelId) ?? false
    }

    /// Shows the host a remote terminal runs on as a chip in its tab, and
    /// removes it from a local one. The one place the badge is derived, so
    /// every path that (re)creates a tab for an existing panel calls this.
    func syncHostBadgeForPanel(_ panelId: UUID) {
        guard let tabId = surfaceIdFromPanelId(panelId) else { return }
        let terminal = panels[panelId] as? TerminalPanel
        var badge = terminal?.remoteHostKey.map {
            Self.tabHostBadge(for: $0, keepsRunningAfterQuit: terminal?.daemonOwnedSurfaceSpec != nil)
        }
        if badge == nil, let terminal,
           Self.showsEndsWithAppBadge(
               daemonOwned: terminal.daemonOwnedSurfaceSpec != nil,
               remoteOrigin: terminal.isRemoteOrigin,
               newTerminalsRunInDaemon: DaemonOwnedPanes.applies(to: self)
           ) {
            badge = Self.endsWithAppBadge()
        }
        bonsplitController.updateTab(tabId, hostBadge: .some(badge))
    }

    /// The chip of a shell the app runs itself, where a terminal opened now
    /// would run in the daemon: the one tab there that ends with the app.
    static let endsWithAppLabel = "Ends when the app quits"

    nonisolated static func showsEndsWithAppBadge(
        daemonOwned: Bool, remoteOrigin: Bool, newTerminalsRunInDaemon: Bool
    ) -> Bool {
        newTerminalsRunInDaemon && !daemonOwned && !remoteOrigin
    }

    static func endsWithAppBadge() -> TabHostBadge {
        TabHostBadge(
            label: LanguageSettings.localized(endsWithAppLabel),
            red: 0.55, green: 0.55, blue: 0.55,
            tintsTab: false
        )
    }

    /// The chip of a shell the user opened on this machine's daemon says what
    /// sets it apart from the other tabs: it outlives the app. The daemon's
    /// socket name, the label of any other direct host, says nothing there.
    static let keepsRunningAfterQuitLabel = "Keeps running after quit"

    static func tabHostBadge(for hostKey: PeerPaneHostKey, keepsRunningAfterQuit: Bool = false) -> TabHostBadge {
        let hostColor = PeerHostAccent.paneColor(for: hostKey)
        let color = hostColor.usingColorSpace(.sRGB) ?? hostColor
        return TabHostBadge(
            label: keepsRunningAfterQuit
                ? LanguageSettings.localized(keepsRunningAfterQuitLabel)
                : PeerHostProfileStore.shared.displayLabel(for: hostKey),
            red: Double(color.redComponent),
            green: Double(color.greenComponent),
            blue: Double(color.blueComponent),
            tintsTab: !keepsRunningAfterQuit
        )
    }

    func syncUnreadBadgeStateForPanel(_ panelId: UUID) {
        guard let tabId = surfaceIdFromPanelId(panelId) else { return }
        let shouldShowUnread = Self.shouldShowUnreadIndicator(
            hasUnreadNotification: hasUnreadNotification(panelId: panelId),
            isManuallyUnread: manualUnreadPanelIds.contains(panelId)
        )
        if let existing = bonsplitController.tab(tabId), existing.showsNotificationBadge == shouldShowUnread {
            return
        }
        bonsplitController.updateTab(tabId, showsNotificationBadge: shouldShowUnread)
    }

    func normalizePinnedTabs(in paneId: PaneID) {
        guard !isNormalizingPinnedTabOrder else { return }
        isNormalizingPinnedTabOrder = true
        defer { isNormalizingPinnedTabOrder = false }

        let tabs = bonsplitController.tabs(inPane: paneId)
        let pinnedTabs = tabs.filter { tab in
            guard let panelId = panelIdFromSurfaceId(tab.id) else { return false }
            return pinnedPanelIds.contains(panelId)
        }
        let unpinnedTabs = tabs.filter { tab in
            guard let panelId = panelIdFromSurfaceId(tab.id) else { return true }
            return !pinnedPanelIds.contains(panelId)
        }
        let desiredOrder = pinnedTabs + unpinnedTabs

        for (index, desiredTab) in desiredOrder.enumerated() {
            let currentTabs = bonsplitController.tabs(inPane: paneId)
            guard let currentIndex = currentTabs.firstIndex(where: { $0.id == desiredTab.id }) else { continue }
            if currentIndex != index {
                _ = bonsplitController.reorderTab(desiredTab.id, toIndex: index)
            }
        }
    }

    func insertionIndexToRight(of anchorTabId: TabID, inPane paneId: PaneID) -> Int {
        let tabs = bonsplitController.tabs(inPane: paneId)
        guard let anchorIndex = tabs.firstIndex(where: { $0.id == anchorTabId }) else { return tabs.count }
        let pinnedCount = tabs.reduce(into: 0) { count, tab in
            if let panelId = panelIdFromSurfaceId(tab.id), pinnedPanelIds.contains(panelId) {
                count += 1
            }
        }
        let rawTarget = min(anchorIndex + 1, tabs.count)
        return max(rawTarget, pinnedCount)
    }

    func setPanelCustomTitle(panelId: UUID, title: String?) {
        guard panels[panelId] != nil else { return }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let previous = panelCustomTitles[panelId]
        if trimmed.isEmpty {
            guard previous != nil else { return }
            panelCustomTitles.removeValue(forKey: panelId)
        } else {
            guard previous != trimmed else { return }
            panelCustomTitles[panelId] = trimmed
        }

        guard let panel = panels[panelId], let tabId = surfaceIdFromPanelId(panelId) else { return }
        let baseTitle = panelTitles[panelId] ?? panel.displayTitle
        bonsplitController.updateTab(
            tabId,
            title: resolvedPanelTitle(panelId: panelId, fallback: baseTitle),
            hasCustomTitle: panelCustomTitles[panelId] != nil
        )
    }

    func isPanelPinned(_ panelId: UUID) -> Bool {
        pinnedPanelIds.contains(panelId)
    }

    func panelKind(panelId: UUID) -> String? {
        guard let panel = panels[panelId] else { return nil }
        return surfaceKind(for: panel)
    }

    func panelTitle(panelId: UUID) -> String? {
        guard let panel = panels[panelId] else { return nil }
        let fallback = panelTitles[panelId] ?? panel.displayTitle
        return resolvedPanelTitle(panelId: panelId, fallback: fallback)
    }

    func setPanelPinned(panelId: UUID, pinned: Bool) {
        guard panels[panelId] != nil else { return }
        let wasPinned = pinnedPanelIds.contains(panelId)
        guard wasPinned != pinned else { return }
        if pinned {
            pinnedPanelIds.insert(panelId)
        } else {
            pinnedPanelIds.remove(panelId)
        }

        guard let tabId = surfaceIdFromPanelId(panelId),
              let paneId = paneId(forPanelId: panelId) else { return }
        bonsplitController.updateTab(tabId, isPinned: pinned)
        normalizePinnedTabs(in: paneId)
    }

    func markPanelUnread(_ panelId: UUID) {
        guard panels[panelId] != nil else { return }
        guard manualUnreadPanelIds.insert(panelId).inserted else { return }
        manualUnreadMarkedAt[panelId] = Date()
        syncUnreadBadgeStateForPanel(panelId)
    }

    func markPanelRead(_ panelId: UUID) {
        guard panels[panelId] != nil else { return }
        AppDelegate.shared?.notificationStore?.markRead(forTabId: id, surfaceId: panelId)
        clearManualUnread(panelId: panelId)
    }

    func clearManualUnread(panelId: UUID) {
        let didRemoveUnread = manualUnreadPanelIds.remove(panelId) != nil
        manualUnreadMarkedAt.removeValue(forKey: panelId)
        guard didRemoveUnread else { return }
        syncUnreadBadgeStateForPanel(panelId)
    }

    static func shouldClearManualUnread(
        previousFocusedPanelId: UUID?,
        nextFocusedPanelId: UUID,
        isManuallyUnread: Bool,
        markedAt: Date?,
        now: Date = Date(),
        sameTabGraceInterval: TimeInterval = manualUnreadFocusGraceInterval
    ) -> Bool {
        guard isManuallyUnread else { return false }

        if let previousFocusedPanelId, previousFocusedPanelId != nextFocusedPanelId {
            return true
        }

        guard let markedAt else { return true }
        return now.timeIntervalSince(markedAt) >= sameTabGraceInterval
    }

    static func shouldShowUnreadIndicator(hasUnreadNotification: Bool, isManuallyUnread: Bool) -> Bool {
        hasUnreadNotification || isManuallyUnread
    }

    // MARK: - Title Management

    var hasCustomTitle: Bool {
        let trimmed = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !trimmed.isEmpty
    }

    var hasAssignedName: Bool {
        hasCustomTitle || agentTitle != nil
    }

    var canAutoNameFromClaude: Bool {
        claudeAutoNameEnabled && !claudeAutoNameAttempted && !hasAssignedName
    }

    nonisolated static func isClaudeAutoName(_ title: String) -> Bool {
        let words = title.split(separator: "-", omittingEmptySubsequences: false)
        return title.utf8.count <= 64 && (2...4).contains(words.count) && words.allSatisfy { word in
            !word.isEmpty && word.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
        }
    }

    func restoreClaudeAutoName(enabled: Bool, attempted: Bool) {
        claudeAutoNameEnabled = enabled
        claudeAutoNameAttempted = attempted
    }

    func applyClaudeAutoName(_ title: String) -> Bool {
        guard claudeAutoNameEnabled, !claudeAutoNameAttempted, Self.isClaudeAutoName(title) else {
            return false
        }
        claudeAutoNameAttempted = true
        guard !hasAssignedName else { return false }
        setAgentTitle(title)
        return true
    }

    private var resolvedTitle: String {
        customTitle ?? agentTitle ?? processTitle
    }

    func applyProcessTitle(_ title: String) {
        processTitle = title
        guard customTitle == nil, agentTitle == nil else { return }
        self.title = title
    }

    func setCustomColor(_ hex: String?) {
        customColor = hex
    }

    func setCustomTitle(_ title: String?) {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        customTitle = trimmed.isEmpty ? nil : trimmed
        self.title = resolvedTitle
    }

    func setAgentTitle(_ title: String?) {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        agentTitle = trimmed.isEmpty ? nil : trimmed
        self.title = resolvedTitle
    }

    // MARK: - Directory Updates

    func updatePanelDirectory(panelId: UUID, directory: String) {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        #if DEBUG
        let oldPanelDir = panelDirectories[panelId] ?? "(nil)"
        let isFocused = panelId == focusedPanelId
        dlog("workspace.updatePanelDir panel=\(panelId.uuidString.prefix(8)) dir=\(trimmed) oldDir=\(oldPanelDir) isFocused=\(isFocused) currentDir=\(currentDirectory)")
        #endif
        if panelDirectories[panelId] != trimmed {
            panelDirectories[panelId] = trimmed
            // A peer viewer's sidebar shows the folder of each pane's selected
            // tab from this host's workspace list, which is re-sent only on a
            // layout change. Another tab's folder is not on the wire.
            if isSelectedTabInItsPane(panelId) {
                postPeerLayoutChange()
            }
        }
        // Update current directory if this is the focused panel
        if panelId == focusedPanelId, currentDirectory != trimmed {
            #if DEBUG
            dlog("workspace.currentDir.changed from=\(currentDirectory) to=\(trimmed)")
            #endif
            currentDirectory = trimmed
            // Re-detect worktree when directory changes
            let wt = Self.detectWorktree(in: trimmed)
            if isInsideWorktree != wt { isInsideWorktree = wt }
        }
    }

    private func isSelectedTabInItsPane(_ panelId: UUID) -> Bool {
        guard let tabId = surfaceIdFromPanelId(panelId),
              let pane = paneId(forPanelId: panelId)
        else { return false }
        return bonsplitController.selectedTab(inPane: pane)?.id == tabId
    }

    /// Detect if a directory is inside a git worktree.
    /// In a worktree, `.git` is a file (containing `gitdir: ...`) instead of a directory.
    static func detectWorktree(in directory: String) -> Bool {
        let gitPath = (directory as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDir) {
            return !isDir.boolValue  // .git is a file → worktree
        }
        // Walk up to find .git
        var current = directory
        while current != "/" && !current.isEmpty {
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
            let parentGit = (current as NSString).appendingPathComponent(".git")
            if FileManager.default.fileExists(atPath: parentGit, isDirectory: &isDir) {
                return !isDir.boolValue
            }
        }
        return false
    }

    func updatePanelGitBranch(panelId: UUID, branch: String, isDirty: Bool, dirtyFileCount: Int? = nil) {
        let state = SidebarGitBranchState(branch: branch, isDirty: isDirty, dirtyFileCount: dirtyFileCount)
        let existing = panelGitBranches[panelId]
        if existing?.branch != branch || existing?.isDirty != isDirty || existing?.dirtyFileCount != dirtyFileCount {
            panelGitBranches[panelId] = state
        }
        if panelId == focusedPanelId {
            gitBranch = state
        }
        NotificationCenter.default.post(name: .ghosttyDidUpdateGitBranch, object: nil)
    }

    func recordShellIntegrationEvent(_ signal: ShellIntegrationSignal, panelId: UUID) {
        if shellIntegrationHealth[panelId] == nil {
            shellIntegrationHealth[panelId] = ShellIntegrationHealth(createdAt: Date())
        }
        shellIntegrationHealth[panelId]?.record(signal)
    }

    func applyProgramStatus(_ report: ProgramStatusReport, panelId: UUID) {
        guard panels[panelId] != nil,
              let next = ProgramStatusReducer.applying(
                report,
                surfaceId: panelId,
                to: panelProgramStatuses
              ) else { return }
        panelProgramStatuses = next
    }

    var dominantProgramStatus: SurfaceProgramStatus? {
        ProgramStatusReducer.dominant(panelProgramStatuses, liveSurfaceIds: Set(panels.keys))
    }

    func clearPanelGitBranch(panelId: UUID) {
        panelGitBranches.removeValue(forKey: panelId)
        if panelId == focusedPanelId {
            gitBranch = nil
        }
        NotificationCenter.default.post(name: .ghosttyDidUpdateGitBranch, object: nil)
    }

    @discardableResult
    func updatePanelTitle(panelId: UUID, title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var didMutate = false

        if panelTitles[panelId] != trimmed {
            panelTitles[panelId] = trimmed
            didMutate = true
        }

        // Update bonsplit tab title only when this panel's title changed.
        if didMutate,
           let tabId = surfaceIdFromPanelId(panelId),
           let panel = panels[panelId] {
            let baseTitle = panelTitles[panelId] ?? panel.displayTitle
            let resolvedTitle = resolvedPanelTitle(panelId: panelId, fallback: baseTitle)
            bonsplitController.updateTab(
                tabId,
                title: resolvedTitle,
                hasCustomTitle: panelCustomTitles[panelId] != nil
            )
        }

        // If this is the only panel and no assigned name, update workspace title
        if panels.count == 1, customTitle == nil {
            if agentTitle == nil, self.title != trimmed {
                self.title = trimmed
                didMutate = true
            }
            if processTitle != trimmed {
                processTitle = trimmed
            }
        }

        return didMutate
    }

    func pruneSurfaceMetadata(validSurfaceIds: Set<UUID>) {
        panelDirectories = panelDirectories.filter { validSurfaceIds.contains($0.key) }
        panelTitles = panelTitles.filter { validSurfaceIds.contains($0.key) }
        panelCustomTitles = panelCustomTitles.filter { validSurfaceIds.contains($0.key) }
        pinnedPanelIds = pinnedPanelIds.filter { validSurfaceIds.contains($0) }
        manualUnreadPanelIds = manualUnreadPanelIds.filter { validSurfaceIds.contains($0) }
        panelGitBranches = panelGitBranches.filter { validSurfaceIds.contains($0.key) }
        manualUnreadMarkedAt = manualUnreadMarkedAt.filter { validSurfaceIds.contains($0.key) }
        surfaceListeningPorts = surfaceListeningPorts.filter { validSurfaceIds.contains($0.key) }
        surfaceTTYNames = surfaceTTYNames.filter { validSurfaceIds.contains($0.key) }
        shellIntegrationHealth = shellIntegrationHealth.filter { validSurfaceIds.contains($0.key) }
        recomputeListeningPorts()
    }

    func recomputeListeningPorts() {
        let unique = Set(surfaceListeningPorts.values.flatMap { $0 })
        let next = unique.sorted()
        if listeningPorts != next {
            listeningPorts = next
        }
    }

    func sidebarOrderedPanelIds() -> [UUID] {
        let paneTabs: [String: [UUID]] = Dictionary(
            uniqueKeysWithValues: bonsplitController.allPaneIds.map { paneId in
                let panelIds = bonsplitController
                    .tabs(inPane: paneId)
                    .compactMap { panelIdFromSurfaceId($0.id) }
                return (paneId.id.uuidString, panelIds)
            }
        )

        let fallbackPanelIds = panels.keys.sorted { $0.uuidString < $1.uuidString }
        let tree = bonsplitController.treeSnapshot()
        return SidebarBranchOrdering.orderedPanelIds(
            tree: tree,
            paneTabs: paneTabs,
            fallbackPanelIds: fallbackPanelIds
        )
    }

    func sidebarGitBranchesInDisplayOrder() -> [SidebarGitBranchState] {
        SidebarBranchOrdering
            .orderedUniqueBranches(
                orderedPanelIds: sidebarOrderedPanelIds(),
                panelBranches: panelGitBranches,
                fallbackBranch: gitBranch
            )
            .map { SidebarGitBranchState(branch: $0.name, isDirty: $0.isDirty) }
    }

    func sidebarBranchDirectoryEntriesInDisplayOrder() -> [SidebarBranchOrdering.BranchDirectoryEntry] {
        // Register the dependency before the cache can short-circuit it.
        //
        // The cache itself is `@ObservationIgnored` — it has to be, because it
        // is filled during body evaluation. But that means a *hit* reads no
        // observed property at all, so a row drawn from a warm cache would
        // record no dependency and never redraw again: change the branch, the
        // `didSet` empties the cache, and nothing asks for it a second time.
        // This read is the dependency, and `invalidate…` below advances it.
        _ = sidebarBranchDataVersion
        if let sidebarBranchDirectoryEntriesCache {
            return sidebarBranchDirectoryEntriesCache
        }

        let entries = SidebarBranchOrdering.orderedUniqueBranchDirectoryEntries(
            orderedPanelIds: sidebarOrderedPanelIds(),
            panelBranches: panelGitBranches,
            panelDirectories: panelDirectories,
            defaultDirectory: currentDirectory,
            fallbackBranch: gitBranch
        )
        sidebarBranchDirectoryEntriesCache = entries
        sidebarBranchDirectoryEntriesComputationCount += 1
        return entries
    }

    func sidebarBranchDirectoryDisplayLines(
        showGitBranch: Bool
    ) -> [SidebarBranchOrdering.BranchDirectoryDisplayLine] {
        // Same reason as above: a cache hit must still leave a dependency.
        _ = sidebarBranchDataVersion
        if let cached = sidebarBranchDirectoryDisplayLinesCache[showGitBranch] {
            return cached
        }

        let lines = SidebarBranchOrdering.branchDirectoryDisplayLines(
            entries: sidebarBranchDirectoryEntriesInDisplayOrder(),
            showGitBranch: showGitBranch,
            homeDirectory: Self.sidebarHomeDirectory
        )
        sidebarBranchDirectoryDisplayLinesCache[showGitBranch] = lines
        sidebarBranchDirectoryDisplayLinesComputationCount += 1
        return lines
    }

    func invalidateSidebarBranchDirectoryEntriesCache() {
        sidebarBranchDirectoryEntriesCache = nil
        sidebarBranchDirectoryDisplayLinesCache.removeAll(keepingCapacity: true)
        // The observed half of the invalidation. Callers all reach here from a
        // `didSet` — the model path — which is the only place it is safe to
        // write an observed property. Never bump this while filling a cache:
        // that path runs inside body evaluation.
        sidebarBranchDataVersion &+= 1
    }

    private static let sidebarHomeDirectory = FileManager.default.homeDirectoryForCurrentUser.path

    // MARK: - Panel Operations

    func seedTerminalInheritanceFontPoints(
        panelId: UUID,
        configTemplate: ghostty_surface_config_s?
    ) {
        guard let fontPoints = configTemplate?.font_size, fontPoints > 0 else { return }
        terminalInheritanceFontPointsByPanelId[panelId] = fontPoints
        lastTerminalConfigInheritanceFontPoints = fontPoints
    }

    func resolvedTerminalInheritanceFontPoints(
        for terminalPanel: TerminalPanel,
        sourceSurface: ghostty_surface_t,
        inheritedConfig: ghostty_surface_config_s
    ) -> Float? {
        let runtimePoints = termMeshCurrentSurfaceFontSizePoints(sourceSurface)
        if let rooted = terminalInheritanceFontPointsByPanelId[terminalPanel.id], rooted > 0 {
            if let runtimePoints, abs(runtimePoints - rooted) > 0.05 {
                // Runtime zoom changed after lineage was seeded (manual zoom on descendant);
                // treat runtime as the new root for future descendants.
                return runtimePoints
            }
            return rooted
        }
        if inheritedConfig.font_size > 0 {
            return inheritedConfig.font_size
        }
        return runtimePoints
    }

    func rememberTerminalConfigInheritanceSource(_ terminalPanel: TerminalPanel) {
        lastTerminalConfigInheritancePanelId = terminalPanel.id
        if let sourceSurface = terminalPanel.surface.surface,
           let runtimePoints = termMeshCurrentSurfaceFontSizePoints(sourceSurface) {
            let existing = terminalInheritanceFontPointsByPanelId[terminalPanel.id]
            if existing == nil || abs((existing ?? runtimePoints) - runtimePoints) > 0.05 {
                terminalInheritanceFontPointsByPanelId[terminalPanel.id] = runtimePoints
            }
            lastTerminalConfigInheritanceFontPoints =
                terminalInheritanceFontPointsByPanelId[terminalPanel.id] ?? runtimePoints
        }
    }

    func lastRememberedTerminalPanelForConfigInheritance() -> TerminalPanel? {
        guard let panelId = lastTerminalConfigInheritancePanelId else { return nil }
        return terminalPanel(for: panelId)
    }

    func lastRememberedTerminalFontPointsForConfigInheritance() -> Float? {
        lastTerminalConfigInheritanceFontPoints
    }

    /// Candidate terminal panels used as the source when creating inherited Ghostty config.
    /// Preference order:
    /// 1) explicitly preferred terminal panel (when the caller has one),
    /// 2) selected terminal in the target pane,
    /// 3) currently focused terminal in the workspace,
    /// 4) last remembered terminal source,
    /// 5) first terminal tab in the target pane,
    /// 6) deterministic workspace fallback.
    func terminalPanelConfigInheritanceCandidates(
        preferredPanelId: UUID? = nil,
        inPane preferredPaneId: PaneID? = nil
    ) -> [TerminalPanel] {
        var candidates: [TerminalPanel] = []
        var seen: Set<UUID> = []

        func appendCandidate(_ panel: TerminalPanel?) {
            guard let panel, seen.insert(panel.id).inserted else { return }
            candidates.append(panel)
        }

        if let preferredPanelId,
           let terminalPanel = terminalPanel(for: preferredPanelId) {
            appendCandidate(terminalPanel)
        }

        if let preferredPaneId,
           let selectedSurfaceId = bonsplitController.selectedTab(inPane: preferredPaneId)?.id,
           let selectedPanelId = panelIdFromSurfaceId(selectedSurfaceId),
           let selectedTerminalPanel = terminalPanel(for: selectedPanelId) {
            appendCandidate(selectedTerminalPanel)
        }

        if let focusedTerminalPanel {
            appendCandidate(focusedTerminalPanel)
        }

        if let rememberedTerminalPanel = lastRememberedTerminalPanelForConfigInheritance() {
            appendCandidate(rememberedTerminalPanel)
        }

        if let preferredPaneId {
            for tab in bonsplitController.tabs(inPane: preferredPaneId) {
                guard let panelId = panelIdFromSurfaceId(tab.id),
                      let terminalPanel = terminalPanel(for: panelId) else { continue }
                appendCandidate(terminalPanel)
            }
        }

        for terminalPanel in panels.values
            .compactMap({ $0 as? TerminalPanel })
            .sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            appendCandidate(terminalPanel)
        }

        return candidates
    }

    /// Picks the first terminal panel candidate used as the inheritance source.
    func terminalPanelForConfigInheritance(
        preferredPanelId: UUID? = nil,
        inPane preferredPaneId: PaneID? = nil
    ) -> TerminalPanel? {
        terminalPanelConfigInheritanceCandidates(
            preferredPanelId: preferredPanelId,
            inPane: preferredPaneId
        ).first
    }

    func inheritedTerminalConfig(
        preferredPanelId: UUID? = nil,
        inPane preferredPaneId: PaneID? = nil
    ) -> ghostty_surface_config_s? {
        // Walk candidates in priority order and use the first panel with a live surface.
        // This avoids returning nil when the top candidate exists but is not attached yet.
        for terminalPanel in terminalPanelConfigInheritanceCandidates(
            preferredPanelId: preferredPanelId,
            inPane: preferredPaneId
        ) {
            guard let sourceSurface = terminalPanel.surface.surface else { continue }
            var config = termMeshInheritedSurfaceConfig(
                sourceSurface: sourceSurface,
                context: GHOSTTY_SURFACE_CONTEXT_SPLIT
            )
            if let rootedFontPoints = resolvedTerminalInheritanceFontPoints(
                for: terminalPanel,
                sourceSurface: sourceSurface,
                inheritedConfig: config
            ), rootedFontPoints > 0 {
                config.font_size = rootedFontPoints
                terminalInheritanceFontPointsByPanelId[terminalPanel.id] = rootedFontPoints
            }
            rememberTerminalConfigInheritanceSource(terminalPanel)
            if config.font_size > 0 {
                lastTerminalConfigInheritanceFontPoints = config.font_size
            }
            return config
        }

        if let fallbackFontPoints = lastTerminalConfigInheritanceFontPoints {
            var config = ghostty_surface_config_new()
            config.font_size = fallbackFontPoints
#if DEBUG
            dlog(
                "zoom.inherit fallback=lastKnownFont context=split font=\(String(format: "%.2f", fallbackFontPoints))"
            )
#endif
            return config
        }

        return nil
    }

    /// Create a new split with a terminal panel
    @discardableResult
    func newTerminalSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        focus: Bool = true,
        skipEqualization: Bool = false,
        workingDirectory: String? = nil,
        command: String? = nil,
        environment: [String: String] = [:],
        manualIO: RelayManualIO? = nil
    ) -> TerminalPanel? {
        // Live mirror: the host owns the layout — forward the split and
        // create nothing locally (the host's layout push materializes
        // the new pane). Gated at ENTRY, before any panel exists, so no
        // surface can leak on the forwarded path.
        if mirrorForwardsLocalActions {
            peerMirror?.forwardSplit(panelId: panelId, orientation: orientation, focus: focus)
            return nil
        }
        // Find the pane containing the source panel
        guard let sourceTabId = surfaceIdFromPanelId(panelId) else { return nil }
        var sourcePaneId: PaneID?
        for paneId in bonsplitController.allPaneIds {
            let tabs = bonsplitController.tabs(inPane: paneId)
            if tabs.contains(where: { $0.id == sourceTabId }) {
                sourcePaneId = paneId
                break
            }
        }

        guard let paneId = sourcePaneId else { return nil }
        let inheritedConfig = inheritedTerminalConfig(preferredPanelId: panelId, inPane: paneId)

        // Create the new terminal panel.
        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: inheritedConfig,
            workingDirectory: workingDirectory,
            portOrdinal: portOrdinal,
            command: command,
            environment: environment,
            manualIO: manualIO
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        // Seed panel directory from workingDirectory so titlebar shows correct branch
        // before shell integration reports via OSC 7.
        if let wd = workingDirectory, !wd.isEmpty {
            panelDirectories[newPanel.id] = wd
        }
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        // Pre-generate the bonsplit tab ID so we can install the panel mapping before bonsplit
        // mutates layout state (avoids transient "Empty Panel" flashes during split).
        let newTab = Bonsplit.Tab(
            title: newPanel.displayTitle,
            icon: newPanel.displayIcon,
            kind: SurfaceKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false
        )
        surfaceIdToPanelId[newTab.id] = newPanel.id
        let previousFocusedPanelId = focusedPanelId

        // Capture the source terminal's hosted view before bonsplit mutates focusedPaneId,
        // so we can hand it to focusPanel as the "move focus FROM" view.
        let previousHostedView = focusedTerminalPanel?.hostedView

        // Create the split with the new tab already present in the new pane.
        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newTab, insertFirst: insertFirst) != nil else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            surfaceIdToPanelId.removeValue(forKey: newTab.id)
            terminalInheritanceFontPointsByPanelId.removeValue(forKey: newPanel.id)
            return nil
        }

#if DEBUG
        dlog("split.created pane=\(paneId.id.uuidString.prefix(5)) orientation=\(orientation)")
#endif

        // Equalize divider positions so all panes in the same orientation chain
        // get equal space (e.g., 3 horizontal panes → 33:33:33 instead of 50:25:25).
        if !skipEqualization {
            equalizeSplitDividers()
        }

        // Suppress the old view's becomeFirstResponder side-effects during SwiftUI reparenting.
        // Without this, reparenting triggers onFocus + ghostty_surface_set_focus on the old view,
        // stealing focus from the new panel and creating model/surface divergence.
        if focus {
            previousHostedView?.suppressReparentFocus()
            focusPanel(newPanel.id, previousHostedView: previousHostedView)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                previousHostedView?.clearSuppressReparentFocus()
            }
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: newPanel.id,
                previousHostedView: previousHostedView
            )
        }

        return newPanel
    }

    // MARK: - Session Restore Split

    /// Create a terminal split targeting a specific bonsplit PaneID.
    /// Used during session restore to rebuild saved split layouts.
    /// Returns the new pane ID, or nil if the split failed.
    @discardableResult
    func restoreSplitTerminal(
        at paneId: PaneID,
        orientation: SplitOrientation,
        directory: String
    ) -> PaneID? {
        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: nil,
            workingDirectory: directory,
            portOrdinal: portOrdinal
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        // Seed panel directory so titlebar/branch render the restored cwd before
        // shell integration reports via OSC 7.
        if !directory.isEmpty {
            panelDirectories[newPanel.id] = directory
        }

        let newTab = Bonsplit.Tab(
            title: newPanel.displayTitle,
            icon: newPanel.displayIcon,
            kind: SurfaceKind.terminal,
            isDirty: false,
            isPinned: false
        )
        surfaceIdToPanelId[newTab.id] = newPanel.id

        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard let newPaneId = bonsplitController.splitPane(paneId, orientation: orientation, withTab: newTab, insertFirst: false) else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            surfaceIdToPanelId.removeValue(forKey: newTab.id)
            panelDirectories.removeValue(forKey: newPanel.id)
            return nil
        }
        return newPaneId
    }

    // MARK: - Split Equalization

    /// Equalize divider positions so the panes that line up in a row or a
    /// column get equal space (e.g., 3 horizontal panes → 33:33:33).
    private func equalizeSplitDividers() {
        let tree = bonsplitController.treeSnapshot()
        let updates = Self.equalizedDividerPositions(tree)
        for (splitId, position) in updates {
            bonsplitController.setDividerPosition(position, forSplit: splitId)
        }
    }

    /// Even out a plain workspace again after a pane closes, so the panes left
    /// in that row or column share it. A team or a Project lays out its own
    /// panes (the leader keeps half), and a mirror shows the host's dividers.
    func equalizeSplitsAfterPaneClose() {
        let teamNames = TeamOrchestrator.shared.teams.values
            .filter { $0.workspaceId == id || $0.leaderWorkspaceId == id }
            .map(\.id)
        guard Self.equalizesAfterPaneClose(isPeerMirror: isPeerMirror, teamNames: teamNames) else { return }
        equalizeSplitDividers()
    }

    /// The workspace team switch (`ws-` teams) adopts the panes as they are,
    /// so it does not count as a team that owns the layout.
    nonisolated static func equalizesAfterPaneClose(isPeerMirror: Bool, teamNames: [String]) -> Bool {
        !isPeerMirror && teamNames.allSatisfy { $0.hasPrefix("ws-") }
    }

    nonisolated static func equalizedDividerPositions(_ node: ExternalTreeNode) -> [(UUID, CGFloat)] {
        guard case .split(let split) = node else { return [] }
        var updates: [(UUID, CGFloat)] = []

        let firstLeaves = paneSpan(split.first, orientation: split.orientation)
        let secondLeaves = paneSpan(split.second, orientation: split.orientation)
        let total = firstLeaves + secondLeaves

        if total > 1, let splitId = UUID(uuidString: split.id) {
            let newPosition = CGFloat(firstLeaves) / CGFloat(total)
            updates.append((splitId, newPosition))
        }

        updates += equalizedDividerPositions(split.first)
        updates += equalizedDividerPositions(split.second)
        return updates
    }

    /// How many panes `node` lines up along `orientation`. A split the other
    /// way counts as its wider side, so A | (B C over D E) gives B and C the
    /// same width as A instead of half of it.
    private nonisolated static func paneSpan(_ node: ExternalTreeNode, orientation: String) -> Int {
        switch node {
        case .pane:
            return 1
        case .split(let split):
            let first = paneSpan(split.first, orientation: orientation)
            let second = paneSpan(split.second, orientation: orientation)
            return split.orientation == orientation ? first + second : max(first, second)
        }
    }

    /// Create a new surface (nested tab) in the specified pane with a terminal panel.
    /// - Parameter focus: nil = focus only if the target pane is already focused (default UI behavior),
    ///                    true = force focus/selection of the new surface,
    ///                    false = never focus (used for internal placeholder repair paths).
    @discardableResult
    func newTerminalSurface(inPane paneId: PaneID, focus: Bool? = nil) -> TerminalPanel? {
        // Live mirror: forward as a host-side new-tab (keyed by the
        // pane's selected panel), create nothing locally.
        if mirrorForwardsLocalActions {
            if let peerMirror {
                if let tab = bonsplitController.selectedTab(inPane: paneId),
                   let panelId = panelIdFromSurfaceId(tab.id)
                {
                    peerMirror.forwardNewTab(panelId: panelId)
                } else if peerMirror.remoteLayoutIsEmpty {
                    peerMirror.forwardNewTabForEmptyWorkspace()
                }
            }
            return nil
        }
        let shouldFocusNewTab = focus ?? (bonsplitController.focusedPaneId == paneId)

        let inheritedConfig = inheritedTerminalConfig(inPane: paneId)

        // Create new terminal panel
        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: inheritedConfig,
            portOrdinal: portOrdinal
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        // Create tab in bonsplit
        guard let newTabId = bonsplitController.createTab(
            title: newPanel.displayTitle,
            icon: newPanel.displayIcon,
            kind: SurfaceKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false,
            inPane: paneId
        ) else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            terminalInheritanceFontPointsByPanelId.removeValue(forKey: newPanel.id)
            return nil
        }

        surfaceIdToPanelId[newTabId] = newPanel.id

        // bonsplit's createTab may not reliably emit didSelectTab, and its internal selection
        // updates can be deferred. Force a deterministic selection + focus path so the new
        // surface becomes interactive immediately (no "frozen until pane switch" state).
        if shouldFocusNewTab {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newTabId)
            newPanel.focus()
            applyTabSelection(tabId: newTabId, inPane: paneId)
        }
        return newPanel
    }

    /// Phase 2B reconciler helper: a remote-pane tab (relay command/env)
    /// added to an EXISTING pane without splitting — the reconciler
    /// places it via `splitPane(movingTab:)` afterwards. Mirrors
    /// `newTerminalSurface(inPane:)`'s panel bookkeeping; never focuses.
    func newRemoteTerminalTab(
        inPane paneId: PaneID,
        command: String?,
        environment: [String: String],
        manualIO: RelayManualIO? = nil
    ) -> TerminalPanel? {
        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: inheritedTerminalConfig(inPane: paneId),
            portOrdinal: portOrdinal,
            command: command,
            environment: environment,
            manualIO: manualIO
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle

        guard let newTabId = bonsplitController.createTab(
            title: newPanel.displayTitle,
            icon: newPanel.displayIcon,
            kind: SurfaceKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false,
            inPane: paneId
        ) else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            newPanel.close()
            return nil
        }
        surfaceIdToPanelId[newTabId] = newPanel.id
        return newPanel
    }

    /// Create a new browser panel split
    @discardableResult
    func newBrowserSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        url: URL? = nil,
        focus: Bool = true
    ) -> BrowserPanel? {
        // Live mirror: the host has no browser surfaces — refuse.
        if mirrorForwardsLocalActions { NSSound.beep(); return nil }
        // Find the pane containing the source panel
        guard let sourceTabId = surfaceIdFromPanelId(panelId) else { return nil }
        var sourcePaneId: PaneID?
        for paneId in bonsplitController.allPaneIds {
            let tabs = bonsplitController.tabs(inPane: paneId)
            if tabs.contains(where: { $0.id == sourceTabId }) {
                sourcePaneId = paneId
                break
            }
        }

        guard let paneId = sourcePaneId else { return nil }

        // Create browser panel
        let browserPanel = BrowserPanel(workspaceId: id, initialURL: url)
        panels[browserPanel.id] = browserPanel
        panelTitles[browserPanel.id] = browserPanel.displayTitle

        // Pre-generate the bonsplit tab ID so the mapping exists before the split lands.
        let newTab = Bonsplit.Tab(
            title: browserPanel.displayTitle,
            icon: browserPanel.displayIcon,
            kind: SurfaceKind.browser,
            isDirty: browserPanel.isDirty,
            isLoading: browserPanel.isLoading,
            isPinned: false
        )
        surfaceIdToPanelId[newTab.id] = browserPanel.id
        let previousFocusedPanelId = focusedPanelId

        // Create the split with the browser tab already present.
        // Mark this split as programmatic so didSplitPane doesn't auto-create a terminal.
        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newTab, insertFirst: insertFirst) != nil else {
            surfaceIdToPanelId.removeValue(forKey: newTab.id)
            panels.removeValue(forKey: browserPanel.id)
            panelTitles.removeValue(forKey: browserPanel.id)
            return nil
        }

        // See newTerminalSplit: suppress old view's becomeFirstResponder during reparenting.
        let previousHostedView = focusedTerminalPanel?.hostedView
        if focus {
            previousHostedView?.suppressReparentFocus()
            focusPanel(browserPanel.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                previousHostedView?.clearSuppressReparentFocus()
            }
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: browserPanel.id,
                previousHostedView: previousHostedView
            )
        }

        installBrowserPanelSubscription(browserPanel)

        return browserPanel
    }

    /// Split off a pane that holds an agent directly, with no terminal in it.
    ///
    /// Deliberately the browser path with the browser parts removed: the split
    /// tree only needs a panel and a tab kind, which is the point — a pane's
    /// content has never been the tree's business.
    func newAgentSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        agentName: String,
        teamName: String,
        workingDirectory: String,
        cli: String = "claude",
        color: String = "",
        focus: Bool = false
    ) -> AgentPanel? {
        guard let sourceTabId = surfaceIdFromPanelId(panelId) else { return nil }
        var sourcePaneId: PaneID?
        for paneId in bonsplitController.allPaneIds
        where bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == sourceTabId }) {
            sourcePaneId = paneId
            break
        }
        guard let paneId = sourcePaneId else { return nil }

        let agentPanel = AgentPanel(agentName: agentName, teamName: teamName,
                                    workingDirectory: workingDirectory,
                                    cli: cli, color: color)
        agentPanel.onClose = { [weak agentPanel] in
            guard let id = agentPanel?.id else { return }
            AgentEnvironmentComparisonStore.removeNative(teamName: teamName, id: id)
        }
        agentPanel.session.onDiagnostic = { [weak agentPanel] severity, detail in
            let title = agentPanel?.title ?? agentName
            let message = "Native agent \(severity == .error ? "error" : "warning"): "
                + "\(title) [\(cli)] — \(detail)"
            switch severity {
            case .warning:
                RemoteWorkLog.warning(message)
            case .error:
                RemoteWorkLog.error(message)
            }
        }
        agentPanel.session.onEnvironmentSummary = { [weak agentPanel] environment in
            let title = agentPanel?.title ?? agentName
            RemoteWorkLog.info(
                "Native environment: \(title) [\(cli)] — \(environment.liveActivityText)"
            )
            AgentEnvironmentComparisonStore.recordNative(
                environment,
                teamName: teamName,
                id: agentPanel?.id ?? UUID()
            ) { [weak agentPanel] mismatch in
                agentPanel?.session.setEnvironmentMismatch(mismatch)
                if let mismatch {
                    RemoteWorkLog.warning("\(mismatch) — team=\(teamName), agent=\(agentName)")
                }
            }
        }
        panels[agentPanel.id] = agentPanel
        panelTitles[agentPanel.id] = agentPanel.displayTitle

        let newTab = Bonsplit.Tab(
            title: agentPanel.displayTitle,
            icon: agentPanel.displayIcon,
            kind: SurfaceKind.agent,
            isDirty: false,
            isLoading: false,
            isPinned: false
        )
        surfaceIdToPanelId[newTab.id] = agentPanel.id
        let previousFocusedPanelId = focusedPanelId

        // Programmatic, so didSplitPane does not also conjure a terminal.
        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation,
                                           withTab: newTab, insertFirst: insertFirst) != nil else {
            surfaceIdToPanelId.removeValue(forKey: newTab.id)
            panels.removeValue(forKey: agentPanel.id)
            panelTitles.removeValue(forKey: agentPanel.id)
            return nil
        }

        let previousHostedView = focusedTerminalPanel?.hostedView
        if focus {
            previousHostedView?.suppressReparentFocus()
            focusPanel(agentPanel.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                previousHostedView?.clearSuppressReparentFocus()
            }
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: agentPanel.id,
                previousHostedView: previousHostedView
            )
        }
        return agentPanel
    }

    func agentPanel(for panelId: UUID) -> AgentPanel? {
        panels[panelId] as? AgentPanel
    }

    /// Whether a peer-owned AgentPanel can accept a turn right now.
    ///
    /// A roster entry and an AgentPanel are not enough: after a viewer swap the
    /// pane can remain in the workspace while its peer transport has ended.
    /// Keep the session lookup here because this workspace owns that binding.
    func peerAgentPanelIsLive(_ panelId: UUID) -> Bool {
        guard agentPanel(for: panelId) != nil,
              let session = remoteAgentPaneSessions[panelId]
        else { return false }
        // Native AgentPanels call PeerPaneSession.start() directly because no
        // Ghostty relay helper exists to drive startRelayIfNeeded(). Their
        // relayStartupState therefore remains pending by design; the live
        // transport is the authoritative state for this rendering path.
        return !session.isTorndown && session.relayLiveness == .live
    }

    /// Create a new browser surface in the specified pane.
    /// - Parameter focus: nil = focus only if the target pane is already focused (default UI behavior),
    ///                    true = force focus/selection of the new surface,
    ///                    false = never focus (used for internal placeholder repair paths).
    @discardableResult
    func newBrowserSurface(
        inPane paneId: PaneID,
        url: URL? = nil,
        focus: Bool? = nil,
        insertAtEnd: Bool = false,
        bypassInsecureHTTPHostOnce: String? = nil
    ) -> BrowserPanel? {
        // Live mirror: the host has no browser surfaces — refuse.
        if mirrorForwardsLocalActions { NSSound.beep(); return nil }
        let shouldFocusNewTab = focus ?? (bonsplitController.focusedPaneId == paneId)

        let browserPanel = BrowserPanel(
            workspaceId: id,
            initialURL: url,
            bypassInsecureHTTPHostOnce: bypassInsecureHTTPHostOnce
        )
        panels[browserPanel.id] = browserPanel
        panelTitles[browserPanel.id] = browserPanel.displayTitle

        guard let newTabId = bonsplitController.createTab(
            title: browserPanel.displayTitle,
            icon: browserPanel.displayIcon,
            kind: SurfaceKind.browser,
            isDirty: browserPanel.isDirty,
            isLoading: browserPanel.isLoading,
            isPinned: false,
            inPane: paneId
        ) else {
            panels.removeValue(forKey: browserPanel.id)
            panelTitles.removeValue(forKey: browserPanel.id)
            return nil
        }

        surfaceIdToPanelId[newTabId] = browserPanel.id

        // Keyboard/browser-open paths want "new tab at end" regardless of global new-tab placement.
        if insertAtEnd {
            let targetIndex = max(0, bonsplitController.tabs(inPane: paneId).count - 1)
            _ = bonsplitController.reorderTab(newTabId, toIndex: targetIndex)
        }

        // Match terminal behavior: enforce deterministic selection + focus.
        if shouldFocusNewTab {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newTabId)
            browserPanel.focus()
            applyTabSelection(tabId: newTabId, inPane: paneId)
        }

        installBrowserPanelSubscription(browserPanel)

        return browserPanel
    }

    /// Close a panel.
    /// Returns true when a bonsplit tab close request was issued.
    func closePanel(_ panelId: UUID, force: Bool = false) -> Bool {
        // Live mirror: every close of a mirror pane — socket force-closes
        // included — forwards to the host; the layout push performs the
        // removal. The reconciler's own closes run under
        // isApplyingRemoteLayout and pass through (with force, so no confirm
        // gating). A ghost closes here without confirmation instead: see
        // `PeerWorkspaceMirrorController.forwardsClose`.
        var force = force
        if mirrorForwardsLocalActions, let peerMirror {
            if peerMirror.forwardsClose(panelId: panelId) {
                peerMirror.forwardClose(panelId: panelId)
                return false
            }
            if peerMirror.isGhost(panelId: panelId) {
                force = true
            }
        }
        if let tabId = surfaceIdFromPanelId(panelId) {
            if force {
                forceCloseTabIds.insert(tabId)
            }
            // Close the tab in bonsplit (this triggers delegate callback)
            return bonsplitController.closeTab(tabId)
        }

        // Mapping can transiently drift during split-tree mutations. If the target panel is
        // currently focused, close whichever tab bonsplit marks selected in that focused pane.
        guard focusedPanelId == panelId,
              let focusedPane = bonsplitController.focusedPaneId,
              let selected = bonsplitController.selectedTab(inPane: focusedPane) else {
            return false
        }

        if force {
            forceCloseTabIds.insert(selected.id)
        }
        return bonsplitController.closeTab(selected.id)
    }

    /// Remove a panel created inside a transaction that failed before commit.
    /// Unlike `closePanel`, this cannot be vetoed by mirror/pin/confirmation
    /// policy: the panel was never user-owned state. The Bonsplit did-close
    /// callback remains the single cleanup funnel for all workspace maps.
    @discardableResult
    func discardPanelForRollback(_ panelId: UUID) -> Bool {
        guard let tabId = surfaceIdFromPanelId(panelId) else {
            if let session = remoteAgentPaneSessions.removeValue(forKey: panelId) {
                session.relaySession.onPtyData = nil
                session.teardown()
            }
            panels.removeValue(forKey: panelId)?.close()
            panelTitles.removeValue(forKey: panelId)
            return false
        }
        return bonsplitController.forceCloseTab(tabId)
    }

    func paneId(forPanelId panelId: UUID) -> PaneID? {
        guard let tabId = surfaceIdFromPanelId(panelId) else { return nil }
        return bonsplitController.allPaneIds.first { paneId in
            bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == tabId })
        }
    }

    func indexInPane(forPanelId panelId: UUID) -> Int? {
        guard let tabId = surfaceIdFromPanelId(panelId),
              let paneId = paneId(forPanelId: panelId) else { return nil }
        return bonsplitController.tabs(inPane: paneId).firstIndex(where: { $0.id == tabId })
    }

    /// Local panel currently consuming one exact peer surface. Used by the
    /// session-host reconciler to repair panes opened in an unrelated Project
    /// workspace by older builds without tearing down the live session.
    func panelID(forPeerSurfaceID surfaceID: Data) -> UUID? {
        #if DEBUG
        if let panelID = debugProjectLayoutSurfaceIDs.first(where: { $0.value == surfaceID })?.key {
            return panelID
        }
        #endif
        for (panelID, panel) in panels {
            if let terminal = panel as? TerminalPanel,
               terminal.peerPaneSession?.originSurface.surfaceID == surfaceID {
                return panelID
            }
            if remoteAgentPaneSessions[panelID]?.originSurface.surfaceID == surfaceID {
                return panelID
            }
        }
        return nil
    }

    func peerSurfaceID(forPanelID panelID: UUID) -> Data? {
        #if DEBUG
        if let surfaceID = debugProjectLayoutSurfaceIDs[panelID] { return surfaceID }
        #endif
        if let terminal = panels[panelID] as? TerminalPanel,
           let surfaceID = terminal.peerPaneSession?.originSurface.surfaceID {
            return surfaceID
        }
        return remoteAgentPaneSessions[panelID]?.originSurface.surfaceID
    }

    func projectPresentationLayoutSnapshot(
        projectID: String
    ) -> ProjectPresentationLayoutSnapshot? {
        let surfaceIDByTabID = Dictionary(uniqueKeysWithValues: surfaceIdToPanelId.compactMap {
            tabID, panelID -> (String, Data)? in
            guard let surfaceID = peerSurfaceID(forPanelID: panelID) else { return nil }
            return (tabID.uuid.uuidString, surfaceID)
        })
        let focusedSurfaceID = focusedPanelId.flatMap(peerSurfaceID(forPanelID:))
        return ProjectPresentationLayoutSnapshot.capture(
            projectID: projectID,
            tree: bonsplitController.treeSnapshot(),
            surfaceIDByTabID: surfaceIDByTabID,
            focusedSurfaceID: focusedSurfaceID
        )
    }

    func withProjectPresentationLayoutPersistenceSuppressed<T>(
        _ body: () throws -> T
    ) rethrows -> T {
        let wasApplying = isApplyingProjectPresentationLayout
        isApplyingProjectPresentationLayout = true
        defer { isApplyingProjectPresentationLayout = wasApplying }
        return try body()
    }

    /// Rebuild the Bonsplit tree around already-attached remote panels. The
    /// sidecar is accepted only when it describes exactly the live surface set
    /// and one surface per leaf; otherwise the caller keeps the safe balanced
    /// fallback rather than partially applying stale geometry.
    func applyProjectPresentationLayout(
        _ snapshot: ProjectPresentationLayoutSnapshot,
        restoreFocus: Bool
    ) -> Bool {
        let liveSurfaceIDs = Set(panels.keys.compactMap(peerSurfaceID(forPanelID:)))
        guard snapshot.canApply(to: liveSurfaceIDs) else { return false }
        let placementBySurfaceID: [Data: (panelID: UUID, tabID: TabID)] = Dictionary(
            uniqueKeysWithValues: snapshot.root.surfaceIDs.compactMap { surfaceID in
                guard let panelID = panelID(forPeerSurfaceID: surfaceID),
                      let tabID = surfaceIdFromPanelId(panelID),
                      paneId(forPanelId: panelID) != nil else { return nil }
                return (surfaceID, (panelID, tabID))
            }
        )
        guard placementBySurfaceID.count == liveSurfaceIDs.count else { return false }

        let wasApplying = isApplyingProjectPresentationLayout
        isApplyingProjectPresentationLayout = true
        defer { isApplyingProjectPresentationLayout = wasApplying }

        func externalTree(
            _ node: ProjectPresentationLayoutSnapshot.Node
        ) -> ExternalTreeNode? {
            switch node {
            case .pane(let pane):
                guard let placement = placementBySurfaceID[pane.surfaceID] else { return nil }
                let tabID = placement.tabID
                let title = panels[placement.panelID]?.displayTitle ?? "Pane"
                return .pane(ExternalPaneNode(
                    id: UUID().uuidString,
                    frame: PixelRect(x: 0, y: 0, width: 0, height: 0),
                    tabs: [ExternalTab(id: tabID.uuid.uuidString, title: title)],
                    selectedTabId: tabID.uuid.uuidString
                ))

            case .split(let savedOrientation, let divider, let first, let second):
                guard let firstTree = externalTree(first),
                      let secondTree = externalTree(second) else { return nil }
                return .split(ExternalSplitNode(
                    id: UUID().uuidString,
                    orientation: savedOrientation.rawValue,
                    dividerPosition: max(
                        ProjectPresentationLayoutSnapshot.minimumDividerPosition,
                        min(ProjectPresentationLayoutSnapshot.maximumDividerPosition, divider)
                    ),
                    first: firstTree,
                    second: secondTree
                ))
            }
        }

        guard let tree = externalTree(snapshot.root) else { return false }
        let focusedTabID = restoreFocus
            ? snapshot.focusedSurfaceID.flatMap { placementBySurfaceID[$0]?.tabID }
            : nil
        guard bonsplitController.applyExternalTreeAtomically(
            tree, focusedTabId: focusedTabID
        ) else { return false }
        if restoreFocus,
           let pane = bonsplitController.focusedPaneId,
           let tab = bonsplitController.selectedTab(inPane: pane) {
            applyTabSelection(tabId: tab.id, inPane: pane)
        }
        return true
    }

    /// Rebuild the safe default Project topology around already-attached panes:
    /// leader on the left, and agents in equal-width columns with equal-height
    /// rows. This is the fallback when no durable layout can be applied.
    func applyCanonicalProjectPresentationGrid(
        leaderPanelID: UUID,
        agentPanelIDs: [UUID],
        columnCount requestedColumnCount: Int,
        focusedSurfaceID: Data?,
        restoreFocus: Bool
    ) -> Bool {
        func paneNode(panelID: UUID) -> ExternalTreeNode? {
            guard let tabID = surfaceIdFromPanelId(panelID),
                  paneId(forPanelId: panelID) != nil
            else { return nil }
            let title = panels[panelID]?.displayTitle ?? "Pane"
            return .pane(ExternalPaneNode(
                id: UUID().uuidString,
                frame: PixelRect(x: 0, y: 0, width: 0, height: 0),
                tabs: [ExternalTab(id: tabID.uuid.uuidString, title: title)],
                selectedTabId: tabID.uuid.uuidString
            ))
        }

        func joined(_ nodes: ArraySlice<ExternalTreeNode>, orientation: String) -> ExternalTreeNode? {
            guard let first = nodes.first else { return nil }
            guard nodes.count > 1, let rest = joined(nodes.dropFirst(), orientation: orientation) else {
                return first
            }
            return .split(ExternalSplitNode(
                id: UUID().uuidString,
                orientation: orientation,
                dividerPosition: 1.0 / Double(nodes.count),
                first: first,
                second: rest
            ))
        }

        guard let leader = paneNode(panelID: leaderPanelID) else { return false }
        let tree: ExternalTreeNode
        if agentPanelIDs.isEmpty {
            tree = leader
        } else {
            let columnCount = max(1, min(requestedColumnCount, agentPanelIDs.count))
            var columns: [[ExternalTreeNode]] = Array(repeating: [], count: columnCount)
            for (index, panelID) in agentPanelIDs.enumerated() {
                guard let node = paneNode(panelID: panelID) else { return false }
                columns[index % columnCount].append(node)
            }
            let columnNodes = columns.compactMap { joined($0[...], orientation: "vertical") }
            guard columnNodes.count == columnCount,
                  let agentGrid = joined(columnNodes[...], orientation: "horizontal")
            else { return false }
            tree = .split(ExternalSplitNode(
                id: UUID().uuidString,
                orientation: "horizontal",
                dividerPosition: 0.5,
                first: leader,
                second: agentGrid
            ))
        }
        let focusedTabID = restoreFocus
            ? focusedSurfaceID.flatMap(panelID(forPeerSurfaceID:)).flatMap(surfaceIdFromPanelId)
            : nil
        guard bonsplitController.applyExternalTreeAtomically(
            tree, focusedTabId: focusedTabID
        ) else { return false }
        if restoreFocus,
           let pane = bonsplitController.focusedPaneId,
           let tab = bonsplitController.selectedTab(inPane: pane) {
            applyTabSelection(tabId: tab.id, inPane: pane)
        }
        return true
    }

    /// Returns the nearest right-side sibling pane for browser placement.
    /// The search is local to the source pane's ancestry in the split tree:
    /// use the closest horizontal ancestor where the source is in the first (left) branch.
    func preferredBrowserTargetPane(fromPanelId panelId: UUID) -> PaneID? {
        guard let sourcePane = paneId(forPanelId: panelId) else { return nil }
        let sourcePaneId = sourcePane.id.uuidString
        let tree = bonsplitController.treeSnapshot()
        guard let path = browserPathToPane(targetPaneId: sourcePaneId, node: tree) else { return nil }

        let layout = bonsplitController.layoutSnapshot()
        let paneFrameById = Dictionary(uniqueKeysWithValues: layout.panes.map { ($0.paneId, $0.frame) })
        let sourceFrame = paneFrameById[sourcePaneId]
        let sourceCenterY = sourceFrame.map { $0.y + ($0.height * 0.5) } ?? 0
        let sourceRightX = sourceFrame.map { $0.x + $0.width } ?? 0

        for crumb in path {
            guard crumb.split.orientation == "horizontal", crumb.branch == .first else { continue }
            var candidateNodes: [ExternalPaneNode] = []
            browserCollectPaneNodes(node: crumb.split.second, into: &candidateNodes)
            if candidateNodes.isEmpty { continue }

            let sorted = candidateNodes.sorted { lhs, rhs in
                let lhsDy = abs((lhs.frame.y + (lhs.frame.height * 0.5)) - sourceCenterY)
                let rhsDy = abs((rhs.frame.y + (rhs.frame.height * 0.5)) - sourceCenterY)
                if lhsDy != rhsDy { return lhsDy < rhsDy }

                let lhsDx = abs(lhs.frame.x - sourceRightX)
                let rhsDx = abs(rhs.frame.x - sourceRightX)
                if lhsDx != rhsDx { return lhsDx < rhsDx }

                if lhs.frame.x != rhs.frame.x { return lhs.frame.x < rhs.frame.x }
                return lhs.id < rhs.id
            }

            for candidate in sorted {
                guard let candidateUUID = UUID(uuidString: candidate.id),
                      candidateUUID != sourcePane.id,
                      let pane = bonsplitController.allPaneIds.first(where: { $0.id == candidateUUID }) else {
                    continue
                }
                return pane
            }
        }

        return nil
    }

    enum BrowserPaneBranch {
        case first
        case second
    }

    struct BrowserPaneBreadcrumb {
        let split: ExternalSplitNode
        let branch: BrowserPaneBranch
    }

    func browserPathToPane(targetPaneId: String, node: ExternalTreeNode) -> [BrowserPaneBreadcrumb]? {
        switch node {
        case .pane(let paneNode):
            return paneNode.id == targetPaneId ? [] : nil
        case .split(let splitNode):
            if var path = browserPathToPane(targetPaneId: targetPaneId, node: splitNode.first) {
                path.append(BrowserPaneBreadcrumb(split: splitNode, branch: .first))
                return path
            }
            if var path = browserPathToPane(targetPaneId: targetPaneId, node: splitNode.second) {
                path.append(BrowserPaneBreadcrumb(split: splitNode, branch: .second))
                return path
            }
            return nil
        }
    }

    func browserCollectPaneNodes(node: ExternalTreeNode, into output: inout [ExternalPaneNode]) {
        switch node {
        case .pane(let paneNode):
            output.append(paneNode)
        case .split(let splitNode):
            browserCollectPaneNodes(node: splitNode.first, into: &output)
            browserCollectPaneNodes(node: splitNode.second, into: &output)
        }
    }

    struct BrowserCloseFallbackPlan {
        let orientation: SplitOrientation
        let insertFirst: Bool
        let anchorPaneId: UUID?
    }

    func stageClosedBrowserRestoreSnapshotIfNeeded(for tab: Bonsplit.Tab, inPane pane: PaneID) {
        guard let panelId = panelIdFromSurfaceId(tab.id),
              let browserPanel = browserPanel(for: panelId),
              let tabIndex = bonsplitController.tabs(inPane: pane).firstIndex(where: { $0.id == tab.id }) else {
            pendingClosedBrowserRestoreSnapshots.removeValue(forKey: tab.id)
            return
        }

        let fallbackPlan = browserCloseFallbackPlan(
            forPaneId: pane.id.uuidString,
            in: bonsplitController.treeSnapshot()
        )
        let resolvedURL = browserPanel.currentURL
            ?? browserPanel.webView.url
            ?? browserPanel.preferredURLStringForOmnibar().flatMap(URL.init(string:))

        pendingClosedBrowserRestoreSnapshots[tab.id] = ClosedBrowserPanelRestoreSnapshot(
            workspaceId: id,
            url: resolvedURL,
            originalPaneId: pane.id,
            originalTabIndex: tabIndex,
            fallbackSplitOrientation: fallbackPlan?.orientation,
            fallbackSplitInsertFirst: fallbackPlan?.insertFirst ?? false,
            fallbackAnchorPaneId: fallbackPlan?.anchorPaneId
        )
    }

    func clearStagedClosedBrowserRestoreSnapshot(for tabId: TabID) {
        pendingClosedBrowserRestoreSnapshots.removeValue(forKey: tabId)
    }

    func browserCloseFallbackPlan(
        forPaneId targetPaneId: String,
        in node: ExternalTreeNode
    ) -> BrowserCloseFallbackPlan? {
        switch node {
        case .pane:
            return nil
        case .split(let splitNode):
            if case .pane(let firstPane) = splitNode.first, firstPane.id == targetPaneId {
                return BrowserCloseFallbackPlan(
                    orientation: splitNode.orientation.lowercased() == "vertical" ? .vertical : .horizontal,
                    insertFirst: true,
                    anchorPaneId: browserNearestPaneId(
                        in: splitNode.second,
                        targetCenter: browserPaneCenter(firstPane)
                    )
                )
            }

            if case .pane(let secondPane) = splitNode.second, secondPane.id == targetPaneId {
                return BrowserCloseFallbackPlan(
                    orientation: splitNode.orientation.lowercased() == "vertical" ? .vertical : .horizontal,
                    insertFirst: false,
                    anchorPaneId: browserNearestPaneId(
                        in: splitNode.first,
                        targetCenter: browserPaneCenter(secondPane)
                    )
                )
            }

            if let nested = browserCloseFallbackPlan(forPaneId: targetPaneId, in: splitNode.first) {
                return nested
            }
            return browserCloseFallbackPlan(forPaneId: targetPaneId, in: splitNode.second)
        }
    }

    func browserPaneCenter(_ pane: ExternalPaneNode) -> (x: Double, y: Double) {
        (
            x: pane.frame.x + (pane.frame.width * 0.5),
            y: pane.frame.y + (pane.frame.height * 0.5)
        )
    }

    func browserNearestPaneId(
        in node: ExternalTreeNode,
        targetCenter: (x: Double, y: Double)?
    ) -> UUID? {
        var panes: [ExternalPaneNode] = []
        browserCollectPaneNodes(node: node, into: &panes)
        guard !panes.isEmpty else { return nil }

        let bestPane: ExternalPaneNode?
        if let targetCenter {
            bestPane = panes.min { lhs, rhs in
                let lhsCenter = browserPaneCenter(lhs)
                let rhsCenter = browserPaneCenter(rhs)
                let lhsDistance = pow(lhsCenter.x - targetCenter.x, 2) + pow(lhsCenter.y - targetCenter.y, 2)
                let rhsDistance = pow(rhsCenter.x - targetCenter.x, 2) + pow(rhsCenter.y - targetCenter.y, 2)
                if lhsDistance != rhsDistance {
                    return lhsDistance < rhsDistance
                }
                return lhs.id < rhs.id
            }
        } else {
            bestPane = panes.first
        }

        guard let bestPane else { return nil }
        return UUID(uuidString: bestPane.id)
    }

    @discardableResult
    func moveSurface(panelId: UUID, toPane paneId: PaneID, atIndex index: Int? = nil, focus: Bool = true) -> Bool {
        // Live mirror: layout is host-owned — no local pane moves.
        if mirrorForwardsLocalActions { return false }
        guard let tabId = surfaceIdFromPanelId(panelId) else { return false }
        guard bonsplitController.allPaneIds.contains(paneId) else { return false }
        guard bonsplitController.moveTab(tabId, toPane: paneId, atIndex: index) else { return false }

        if focus {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(tabId)
            focusPanel(panelId)
        } else {
            scheduleFocusReconcile()
        }
        scheduleTerminalGeometryReconcile()
        return true
    }

    @discardableResult
    func reorderSurface(panelId: UUID, toIndex index: Int) -> Bool {
        // Live mirror: single-tab panes; reorder is meaningless and the
        // layout is host-owned.
        if mirrorForwardsLocalActions { return false }
        guard let tabId = surfaceIdFromPanelId(panelId) else { return false }
        guard bonsplitController.reorderTab(tabId, toIndex: index) else { return false }

        if let paneId = paneId(forPanelId: panelId) {
            applyTabSelection(tabId: tabId, inPane: paneId)
        } else {
            scheduleFocusReconcile()
        }
        scheduleTerminalGeometryReconcile()
        return true
    }

    /// The card a dragged sidebar row shows: the workspace's title over its
    /// focused pane's content.
    @MainActor
    func dragPreviewImage(badge: TabTearOffBadge? = nil) -> NSImage? {
        guard let panelId = focusedPanelId ?? panels.keys.first else { return nil }
        return dragPreviewImage(forPanel: panelId, title: title, trailing: nil, badge: badge)
    }

    /// The pane card a dragged tab-strip tab will become, with the terminal's
    /// latest screen lines, or the page address or folder for other panels.
    @MainActor
    private func dragPreviewImage(forTab tabId: TabID, showsTearOffBadge: Bool) -> NSImage? {
        guard let panelId = panelIdFromSurfaceId(tabId) else { return nil }
        let badge = showsTearOffBadge
            ? AppDelegate.shared?.tearOffDecision(panelId: panelId).map(TabTearOffPolicy.dragBadge(for:))
            : nil
        return dragPreviewImage(
            forPanel: panelId,
            title: bonsplitController.tab(tabId)?.title ?? "",
            trailing: nil,
            badge: badge
        )
    }

    @MainActor
    private func dragPreviewImage(forPanel panelId: UUID, title: String, trailing: String?, badge: TabTearOffBadge?) -> NSImage? {
        guard let panel = panels[panelId] else { return nil }
        var icon = "rectangle"
        var lines: [String] = []
        var details: [String] = []
        if let terminal = panel as? TerminalPanel {
            icon = "terminal"
            if let surface = terminal.surface.surface, let text = remotePaneViewportText(surface) {
                lines = RemotePaneDragPreviewText.lines(from: text)
            }
        } else if let browser = panel as? BrowserPanel {
            icon = "globe"
            if let url = browser.currentURL?.absoluteString { details.append(url) }
        }
        if details.isEmpty, let directory = panelDirectories[panelId] {
            details.append(directory)
        }
        return PaneDragPreviewCard(
            icon: icon,
            title: title,
            trailing: trailing,
            lines: lines,
            details: details,
            appearance: bonsplitController.configuration.appearance,
            badge: badge
        ).image()
    }

    /// A tab that no drop target took and that was let go outside every app
    /// window leaves for a new window. A drop inside a window frame that no
    /// target accepted is a cancelled drag, not a tear-off.
    private func tearOffTabIfDroppedOutside(_ end: BonsplitController.TabDragEnd) {
        guard !end.wasAccepted,
              let panelId = panelIdFromSurfaceId(end.tabId) else { return }
        guard let app = AppDelegate.shared, app.isOutsideAllAppWindows(end.screenPoint) else { return }
        let result = app.tearOffSurface(panelId: panelId, dropPoint: end.screenPoint, focus: true)
#if DEBUG
        dlog("tearOff.drag panel=\(panelId.uuidString.prefix(5)) outcome=\(result.outcome.rawValue) reason=\(result.reason ?? "-")")
#else
        _ = result
#endif
    }

    func detachSurface(panelId: UUID) -> DetachedSurfaceTransfer? {
        // Live mirror: panes cannot leave the mirrored workspace — their
        // sessions are bound to this workspace's host lease.
        if mirrorForwardsLocalActions { return nil }
        guard let tabId = surfaceIdFromPanelId(panelId) else { return nil }
        guard panels[panelId] != nil else { return nil }

        detachingTabIds.insert(tabId)
        forceCloseTabIds.insert(tabId)
        guard bonsplitController.closeTab(tabId) else {
            detachingTabIds.remove(tabId)
            pendingDetachedSurfaces.removeValue(forKey: tabId)
            forceCloseTabIds.remove(tabId)
            return nil
        }

        guard var transfer = pendingDetachedSurfaces.removeValue(forKey: tabId) else { return nil }
        // A detach is a move, not a close: hand the agent pane's peer
        // session to the transfer so the destination workspace can adopt
        // the binding. Left behind, this workspace's deinit would tear
        // down a session the transferred pane is still consuming.
        if transfer.panel is AgentPanel {
            transfer.remoteAgentSession = remoteAgentPaneSessions.removeValue(forKey: panelId)
            transfer.remoteAgentBindingRole = remoteAgentPaneBindingRoles.removeValue(forKey: panelId) ?? .owned
        }
        return transfer
    }

    @discardableResult
    func attachDetachedSurface(
        _ detached: DetachedSurfaceTransfer,
        inPane paneId: PaneID,
        atIndex index: Int? = nil,
        focus: Bool = true
    ) -> UUID? {
        guard bonsplitController.allPaneIds.contains(paneId) else { return nil }
        guard panels[detached.panelId] == nil else { return nil }

        panels[detached.panelId] = detached.panel
        if let terminalPanel = detached.panel as? TerminalPanel {
            terminalPanel.updateWorkspaceId(id)
        } else if let browserPanel = detached.panel as? BrowserPanel {
            browserPanel.updateWorkspaceId(id)
            installBrowserPanelSubscription(browserPanel)
        }

        if let directory = detached.directory {
            panelDirectories[detached.panelId] = directory
        }
        if let cachedTitle = detached.cachedTitle {
            panelTitles[detached.panelId] = cachedTitle
        }
        if let customTitle = detached.customTitle {
            panelCustomTitles[detached.panelId] = customTitle
        }
        if detached.isPinned {
            pinnedPanelIds.insert(detached.panelId)
        } else {
            pinnedPanelIds.remove(detached.panelId)
        }
        if detached.manuallyUnread {
            manualUnreadPanelIds.insert(detached.panelId)
            manualUnreadMarkedAt[detached.panelId] = .distantPast
        } else {
            manualUnreadPanelIds.remove(detached.panelId)
            manualUnreadMarkedAt.removeValue(forKey: detached.panelId)
        }

        guard let newTabId = bonsplitController.createTab(
            title: detached.title,
            hasCustomTitle: detached.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
            icon: detached.icon,
            iconImageData: detached.iconImageData,
            kind: detached.kind,
            isDirty: detached.panel.isDirty,
            isLoading: detached.isLoading,
            isPinned: detached.isPinned,
            inPane: paneId
        ) else {
            panels.removeValue(forKey: detached.panelId)
            panelDirectories.removeValue(forKey: detached.panelId)
            panelTitles.removeValue(forKey: detached.panelId)
            panelCustomTitles.removeValue(forKey: detached.panelId)
            pinnedPanelIds.remove(detached.panelId)
            manualUnreadPanelIds.remove(detached.panelId)
            manualUnreadMarkedAt.removeValue(forKey: detached.panelId)
            panelSubscriptions.removeValue(forKey: detached.panelId)
            // The binding was never adopted here (that happens below), so
            // nothing reconciles it away — close the orphaned session
            // rather than leaking a live peer connection. No dismissal:
            // the daemon still holds it, and the poller reopening a fresh
            // pane is the recovery, not a repeat of a close nobody made.
            detached.remoteAgentSession?.relaySession.onPtyData = nil
            detached.remoteAgentSession?.teardown()
            return nil
        }

        surfaceIdToPanelId[newTabId] = detached.panelId
        if let session = detached.remoteAgentSession {
            // Re-key the binding here and re-point the lifecycle closures
            // at THIS workspace — the ones installed at bind time capture
            // the source workspace, whose closePanel no longer knows this
            // panel. The data-path closures (sink, onPtyData) reference
            // the session and panel directly and move for free.
            remoteAgentPaneSessions[detached.panelId] = session
            if detached.remoteAgentBindingRole != .owned {
                remoteAgentPaneBindingRoles[detached.panelId] = detached.remoteAgentBindingRole
            }
            installRemoteAgentPaneLifecycle(session: session, panelId: detached.panelId)
            listRemoteAgentPane(
                session: session,
                panelId: detached.panelId,
                title: detached.panel.displayTitle,
                bindingRole: detached.remoteAgentBindingRole
            )
        }
        if let index {
            _ = bonsplitController.reorderTab(newTabId, toIndex: index)
        }
        syncPinnedStateForTab(newTabId, panelId: detached.panelId)
        syncUnreadBadgeStateForPanel(detached.panelId)
        syncHostBadgeForPanel(detached.panelId)
        scheduleRemotePaneLocationRefresh(panelId: detached.panelId, reason: .attached)
        normalizePinnedTabs(in: paneId)

        if focus {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newTabId)
            detached.panel.focus()
            applyTabSelection(tabId: newTabId, inPane: paneId)
        } else {
            scheduleFocusReconcile()
        }
        scheduleTerminalGeometryReconcile()

        return detached.panelId
    }
    // MARK: - Focus Management

    func preserveFocusAfterNonFocusSplit(
        preferredPanelId: UUID?,
        splitPanelId: UUID,
        previousHostedView: GhosttySurfaceScrollView?
    ) {
        guard let preferredPanelId, panels[preferredPanelId] != nil else {
            clearNonFocusSplitFocusReassert()
            scheduleFocusReconcile()
            return
        }

        let generation = beginNonFocusSplitFocusReassert(
            preferredPanelId: preferredPanelId,
            splitPanelId: splitPanelId
        )

        // Bonsplit splitPane focuses the newly created pane and may emit one delayed
        // didSelect/didFocus callback. Re-assert focus over multiple turns so model
        // focus and AppKit first responder stay aligned with non-focus-intent splits.
        reassertFocusAfterNonFocusSplit(
            generation: generation,
            preferredPanelId: preferredPanelId,
            splitPanelId: splitPanelId,
            previousHostedView: previousHostedView,
            allowPreviousHostedView: true
        )

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reassertFocusAfterNonFocusSplit(
                generation: generation,
                preferredPanelId: preferredPanelId,
                splitPanelId: splitPanelId,
                previousHostedView: previousHostedView,
                allowPreviousHostedView: false
            )

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reassertFocusAfterNonFocusSplit(
                    generation: generation,
                    preferredPanelId: preferredPanelId,
                    splitPanelId: splitPanelId,
                    previousHostedView: previousHostedView,
                    allowPreviousHostedView: false
                )
                self.scheduleFocusReconcile()
                self.clearNonFocusSplitFocusReassert(generation: generation)
            }
        }
    }

    func reassertFocusAfterNonFocusSplit(
        generation: UInt64,
        preferredPanelId: UUID,
        splitPanelId: UUID,
        previousHostedView: GhosttySurfaceScrollView?,
        allowPreviousHostedView: Bool
    ) {
        guard matchesPendingNonFocusSplitFocusReassert(
            generation: generation,
            preferredPanelId: preferredPanelId,
            splitPanelId: splitPanelId
        ) else {
            return
        }

        guard panels[preferredPanelId] != nil else {
            clearNonFocusSplitFocusReassert(generation: generation)
            return
        }

        if focusedPanelId == splitPanelId {
            focusPanel(
                preferredPanelId,
                previousHostedView: allowPreviousHostedView ? previousHostedView : nil
            )
            return
        }

        guard focusedPanelId == preferredPanelId,
              let terminalPanel = terminalPanel(for: preferredPanelId) else {
            return
        }
        terminalPanel.hostedView.ensureFocus(for: id, surfaceId: preferredPanelId)
    }

    func focusPanel(_ panelId: UUID, previousHostedView: GhosttySurfaceScrollView? = nil) {
        markExplicitFocusIntent(on: panelId)
#if DEBUG
        let pane = bonsplitController.focusedPaneId?.id.uuidString.prefix(5) ?? "nil"
        dlog("focus.panel panel=\(panelId.uuidString.prefix(5)) pane=\(pane)")
        FocusLogStore.shared.append("Workspace.focusPanel panelId=\(panelId.uuidString) focusedPane=\(pane)")
#endif
        guard let tabId = surfaceIdFromPanelId(panelId) else { return }
        let currentlyFocusedPanelId = focusedPanelId

        // Capture the currently focused terminal view so we can explicitly move AppKit first
        // responder when focusing another terminal (helps avoid "highlighted but typing goes to
        // another pane" after heavy split/tab mutations).
        // When a caller passes an explicit previousHostedView (e.g. during split creation where
        // bonsplit has already mutated focusedPaneId), prefer it over the derived value.
        let previousTerminalHostedView = previousHostedView ?? focusedTerminalPanel?.hostedView

        // `selectTab` does not necessarily move bonsplit's focused pane. For programmatic focus
        // (socket API, notification click, etc.), ensure the target tab's pane becomes focused
        // so `focusedPanelId` and follow-on focus logic are coherent.
        let targetPaneId = bonsplitController.allPaneIds.first(where: { paneId in
            bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == tabId })
        })
        let selectionAlreadyConverged: Bool = {
            guard let targetPaneId else { return false }
            return bonsplitController.focusedPaneId == targetPaneId &&
                bonsplitController.selectedTab(inPane: targetPaneId)?.id == tabId
        }()

        if let targetPaneId, !selectionAlreadyConverged {
            bonsplitController.focusPane(targetPaneId)
        }

        if !selectionAlreadyConverged {
            bonsplitController.selectTab(tabId)
        }

        // Also focus the underlying panel
        if let panel = panels[panelId] {
            if currentlyFocusedPanelId != panelId || !selectionAlreadyConverged {
                panel.focus()
            }

            if let terminalPanel = panel as? TerminalPanel {
                // Avoid re-entrant focus loops when focus was initiated by AppKit first-responder
                // (becomeFirstResponder -> onFocus -> focusPanel).
                if !terminalPanel.hostedView.isSurfaceViewFirstResponder() {
                    terminalPanel.hostedView.moveFocus(from: previousTerminalHostedView)
                }
            }
        }
        if let targetPaneId {
            applyTabSelection(tabId: tabId, inPane: targetPaneId)
        }
    }

    /// Collect pane IDs in visual reading order (left→right, top→bottom).
    /// Sorts by Y position first (row), then X position (column) — like Warp's
    /// sequential navigation: move right across a row, then wrap to the next row.
    func orderedPaneIds() -> [PaneID] {
        var panes: [(id: String, x: Double, y: Double)] = []
        func walk(_ node: ExternalTreeNode) {
            switch node {
            case .pane(let p):
                panes.append((id: p.id, x: p.frame.x, y: p.frame.y))
            case .split(let s):
                walk(s.first)
                walk(s.second)
            }
        }
        walk(bonsplitController.treeSnapshot())
        let allPanes = bonsplitController.allPaneIds
        // Sort by row (Y) then column (X) for reading-order traversal
        panes.sort { a, b in
            if abs(a.y - b.y) > 1 { return a.y < b.y }
            return a.x < b.x
        }
        return panes.compactMap { p in
            allPanes.first(where: { $0.id.uuidString == p.id })
        }
    }

    /// Focus the next pane in sequential (tree) order, wrapping around.
    func focusNextPane() {
        let ordered = orderedPaneIds()
        guard ordered.count > 1, let current = bonsplitController.focusedPaneId else { return }
        guard let idx = ordered.firstIndex(of: current) else { return }
        let next = ordered[(idx + 1) % ordered.count]
        if let prevPanelId = focusedPanelId, let prev = panels[prevPanelId] {
            prev.unfocus()
        }
        bonsplitController.focusPane(next)
        if let tabId = bonsplitController.selectedTab(inPane: next)?.id {
            applyTabSelection(tabId: tabId, inPane: next)
        }
    }

    /// Focus the previous pane in sequential (tree) order, wrapping around.
    func focusPrevPane() {
        let ordered = orderedPaneIds()
        guard ordered.count > 1, let current = bonsplitController.focusedPaneId else { return }
        guard let idx = ordered.firstIndex(of: current) else { return }
        let prev = ordered[(idx - 1 + ordered.count) % ordered.count]
        if let prevPanelId = focusedPanelId, let panel = panels[prevPanelId] {
            panel.unfocus()
        }
        bonsplitController.focusPane(prev)
        if let tabId = bonsplitController.selectedTab(inPane: prev)?.id {
            applyTabSelection(tabId: tabId, inPane: prev)
        }
    }

    func moveFocus(direction: NavigationDirection) {
        // Unfocus the currently-focused panel before navigating.
        if let prevPanelId = focusedPanelId, let prev = panels[prevPanelId] {
            prev.unfocus()
        }

        bonsplitController.navigateFocus(direction: direction)

        // Always reconcile selection/focus after navigation so AppKit first-responder and
        // bonsplit's focused pane stay aligned, even through split tree mutations.
        if let paneId = bonsplitController.focusedPaneId,
           let tabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyTabSelection(tabId: tabId, inPane: paneId)
        }
    }

    // MARK: - Surface Navigation

    /// Select the next surface in the currently focused pane
    func selectNextSurface() {
        bonsplitController.selectNextTab()

        if let paneId = bonsplitController.focusedPaneId,
           let tabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyTabSelection(tabId: tabId, inPane: paneId)
        }
    }

    /// Select the previous surface in the currently focused pane
    func selectPreviousSurface() {
        bonsplitController.selectPreviousTab()

        if let paneId = bonsplitController.focusedPaneId,
           let tabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyTabSelection(tabId: tabId, inPane: paneId)
        }
    }

    /// Select a surface by index in the currently focused pane
    func selectSurface(at index: Int) {
        guard let focusedPaneId = bonsplitController.focusedPaneId else { return }
        let tabs = bonsplitController.tabs(inPane: focusedPaneId)
        guard index >= 0 && index < tabs.count else { return }
        bonsplitController.selectTab(tabs[index].id)

        if let tabId = bonsplitController.selectedTab(inPane: focusedPaneId)?.id {
            applyTabSelection(tabId: tabId, inPane: focusedPaneId)
        }
    }

    /// Select the last surface in the currently focused pane
    func selectLastSurface() {
        guard let focusedPaneId = bonsplitController.focusedPaneId else { return }
        let tabs = bonsplitController.tabs(inPane: focusedPaneId)
        guard let last = tabs.last else { return }
        bonsplitController.selectTab(last.id)

        if let tabId = bonsplitController.selectedTab(inPane: focusedPaneId)?.id {
            applyTabSelection(tabId: tabId, inPane: focusedPaneId)
        }
    }

    /// Create a new terminal surface in the currently focused pane
    @discardableResult
    func newTerminalSurfaceInFocusedPane(focus: Bool? = nil) -> TerminalPanel? {
        guard let focusedPaneId = bonsplitController.focusedPaneId else { return nil }
        return newTerminalSurface(inPane: focusedPaneId, focus: focus)
    }

    // MARK: - Remote peer panes (Phase 1 remote pane primitive)

    /// Moves a pane from another workspace into this one as a split right of
    /// the focused pane. Returns false, with no side effects, when it cannot.
    @discardableResult
    func bringPanelHere(from source: Workspace, panelId: UUID) -> Bool {
        // A mirror with no pane yet still asks: the host puts the pane in
        // its empty workspace's seed pane.
        let focused = bonsplitController.focusedPaneId ?? bonsplitController.allPaneIds.first
        if let sent = requestAddToMirror(
            from: source, panelId: panelId,
            destination: focused.map { .split(targetPane: $0, orientation: .horizontal, insertFirst: false) }
        ) {
            return sent
        }
        guard source !== self,
              !mirrorForwardsLocalActions,
              let tabId = source.surfaceIdFromPanelId(panelId),
              let sourcePane = source.paneId(forPanelId: panelId),
              let targetPane = bonsplitController.focusedPaneId
                  ?? bonsplitController.allPaneIds.first
        else { return false }
        return handleExternalTabDrop(
            .init(
                tabId: tabId,
                sourcePaneId: sourcePane,
                destination: .split(
                    targetPane: targetPane,
                    orientation: .horizontal,
                    insertFirst: false
                )
            )
        )
    }

    /// A mirror cannot take a pane itself; its host can open one more relay
    /// pane on the machine that runs it, at `destination`. The source stays.
    /// A nil `destination` lets the host choose: beside its focused pane, or
    /// in the seed pane of an empty workspace.
    /// Nil when this is not a mirror or the pane cannot be added that way, so
    /// the caller goes on as before; otherwise whether the request was sent.
    func requestAddToMirror(
        from source: Workspace,
        panelId: UUID,
        destination: BonsplitController.ExternalTabDropRequest.Destination?
    ) -> Bool? {
        guard source !== self, mirrorForwardsLocalActions, let peerMirror,
              let origin = AddOriginPaneSource.origin(ofPanel: panelId, in: source)
        else { return nil }
        guard let destination else {
            return peerMirror.requestAddOriginPane(origin, besidePanelID: nil)
        }
        let placement = Self.mirrorAddPlacement(for: destination)
        let beside = bonsplitController.selectedTab(inPane: placement.pane).flatMap { panelIdFromSurfaceId($0.id) }
        return peerMirror.requestAddOriginPane(
            origin, besidePanelID: beside, vertical: placement.vertical, insertFirst: placement.insertFirst
        )
    }

    /// Where a host puts a pane dropped at `destination` in its mirror. The
    /// host takes a split, not a tab: a drop on a pane's tab strip or centre
    /// opens the pane beside it.
    nonisolated static func mirrorAddPlacement(
        for destination: BonsplitController.ExternalTabDropRequest.Destination
    ) -> (pane: PaneID, vertical: Bool, insertFirst: Bool) {
        switch destination {
        case .insert(let pane, _):
            return (pane, false, false)
        case .split(let pane, let orientation, let insertFirst):
            return (pane, orientation == .vertical, insertFirst)
        }
    }

    /// Handle a tab dragged from another Bonsplit controller.
    ///
    /// A mirrored relay pane is a viewer of a host-owned surface. Dragging it
    /// into a local workspace therefore creates another viewer; it must not
    /// detach the mirror's panel or mutate the host-owned layout. The drop
    /// delegate is synchronous, so accepting the drop schedules the attach and
    /// placement while keeping the original relay pane in place.
    private func handleExternalTabDrop(
        _ request: BonsplitController.ExternalTabDropRequest
    ) -> Bool {
        if mirrorForwardsLocalActions,
           let located = AppDelegate.shared?.locateBonsplitTab(
               tabId: request.tabId,
               sourcePaneId: request.sourcePaneId
           ),
           located.workspace === self,
           case let .split(target, orientation, first) = request.destination {
            forwardMirrorDrop(source: located.panelId, target: target, orientation: orientation, first: first)
            return true
        }
        if mirrorForwardsLocalActions,
           let located = AppDelegate.shared?.locateBonsplitTab(tabId: request.tabId, sourcePaneId: request.sourcePaneId),
           let sent = requestAddToMirror(
               from: located.workspace, panelId: located.panelId, destination: request.destination
           ) {
            return sent
        }
        guard !mirrorForwardsLocalActions,
              let located = AppDelegate.shared?.locateBonsplitTab(
                  tabId: request.tabId,
                  sourcePaneId: request.sourcePaneId
              ),
              let sourcePanel = located.workspace.panels[located.panelId]
        else { return false }

        // A local drag can arrive here even when its source and destination
        // use the same Bonsplit controller. The mouse-up monitor intentionally
        // clears the in-memory drag state; if that cleanup wins the race with
        // performDrop, Bonsplit recovers from the encoded transfer payload and
        // calls this external-drop hook. Treat that as the original local move
        // instead of rejecting it and leaving the user with only drop feedback.
        if located.workspace === self {
            return recoverLocalPanelDrop(
                panelId: located.panelId,
                destination: request.destination
            )
        }

        // Relay terminals are viewers of a host-owned surface. Preserve the
        // original viewer and attach another one at the destination. A shell
        // this Mac's daemon owns moves below like any local pane.
        if let sourcePanel = sourcePanel as? TerminalPanel,
           let sourceSession = sourcePanel.copyableRelaySession {
            let hostLabel = sourcePanel.remoteHostKey.map {
                PeerHostProfileStore.shared.displayLabel(for: $0)
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let session = try await PeerPaneSession.attach(
                        lease: sourceSession.lease,
                        surface: sourceSession.originSurface,
                        title: sourceSession.surfaceTitle,
                        spec: sourceSession.originSpec,
                        manualIO: RelayManualIO.isEnabled
                    )
                    let isDestinationWritable = !self.mirrorForwardsLocalActions
                    guard Self.finalizeExternalRemotePaneDrop(
                        isDestinationWritable: isDestinationWritable,
                        place: {
                            self.placeExternalRemotePane(
                                session: session,
                                destination: request.destination
                            )
                        },
                        teardown: { session.teardown() }
                    ) else {
                        let failure = Self.externalRemotePaneDropFailure(
                            isDestinationWritable: isDestinationWritable
                        )
                        RemoteWorkLog.info(
                            failure == .destinationChanged
                                ? "Remote pane drop failed because the destination changed."
                                : "Remote pane drop failed because the pane could not be placed."
                        )
                        Self.presentExternalRemotePaneDropFailure(failure)
                        return
                    }
                } catch {
                    RemoteWorkLog.info(
                        "Remote pane drop failed: \(error.localizedDescription)"
                    )
                    Self.presentExternalRemotePaneDropFailure(
                        .attachFailed(
                            hostLabel: hostLabel,
                            reason: error.localizedDescription
                        )
                    )
                }
            }
            return true
        }

        // A normal tab-strip drag transfers the existing panel. Use the same
        // detach/attach ownership path as the socket surface.move command so
        // the terminal/browser/agent object and its live process survive.
        return moveExternalLocalPanel(
            from: located.workspace,
            panelId: located.panelId,
            destination: request.destination
        )
    }

    /// The host moves a surface beside another surface, so a pane whose only
    /// tab is the one being dragged has nothing to move it beside.
    func mirrorDropAnchor(source: UUID, target: PaneID) -> UUID? {
        bonsplitController.tabs(inPane: target).lazy
            .compactMap { self.panelIdFromSurfaceId($0.id) }
            .first { $0 != source }
    }

    // The drop is already consumed, so a move that cannot be sent beeps like
    // the mirror's other refused actions instead of vanishing.
    private func forwardMirrorDrop(source: UUID, target: PaneID, orientation: SplitOrientation, first: Bool) {
        guard let anchor = mirrorDropAnchor(source: source, target: target),
              peerMirror?.forwardMove(source: source, target: anchor, orientation: orientation, first: first) == true
        else {
            NSSound.beep()
            return
        }
    }

    func movePeerPane(source: UUID, target: UUID, orientation: SplitOrientation, first: Bool) -> Bool {
        guard peerMirror == nil, source != target,
              let tab = surfaceIdFromPanelId(source), let pane = paneId(forPanelId: target),
              bonsplitController.splitPane(pane, orientation: orientation, movingTab: tab, insertFirst: first) != nil
        else { return false }
        postPeerLayoutChange()
        return true
    }

    private func recoverLocalPanelDrop(
        panelId: UUID,
        destination: BonsplitController.ExternalTabDropRequest.Destination
    ) -> Bool {
        guard !mirrorForwardsLocalActions,
              panels[panelId] != nil,
              let tabId = surfaceIdFromPanelId(panelId)
        else { return false }

        switch destination {
        case .insert(let targetPane, let targetIndex):
            // A center drop back onto the source pane is the same no-op as
            // UnifiedPaneDropDelegate's normal in-memory path. In particular,
            // do not reinterpret nil as "move this tab to the end".
            if paneId(forPanelId: panelId) == targetPane, targetIndex == nil {
                return true
            }
            guard moveSurface(
                panelId: panelId,
                toPane: targetPane,
                atIndex: targetIndex,
                focus: true
            ) else { return false }
            return true

        case .split(let targetPane, let orientation, let insertFirst):
            guard bonsplitController.configuration.allowSplits,
                  bonsplitController.allPaneIds.contains(targetPane),
                  let newPane = bonsplitController.splitPane(
                      targetPane,
                      orientation: orientation,
                      movingTab: tabId,
                      insertFirst: insertFirst
                  )
            else { return false }

            bonsplitController.focusPane(newPane)
            bonsplitController.selectTab(tabId)
            focusPanel(panelId)
            scheduleTerminalGeometryReconcile()
            return true
        }
    }

    private func moveExternalLocalPanel(
        from sourceWorkspace: Workspace,
        panelId: UUID,
        destination: BonsplitController.ExternalTabDropRequest.Destination
    ) -> Bool {
        guard sourceWorkspace !== self,
              !sourceWorkspace.mirrorForwardsLocalActions,
              sourceWorkspace.panels[panelId] != nil,
              panels[panelId] == nil,
              let sourcePane = sourceWorkspace.paneId(forPanelId: panelId)
        else { return false }

        let sourceIndex = sourceWorkspace.indexInPane(forPanelId: panelId)
        let targetPane: PaneID
        switch destination {
        case .insert(let pane, _):
            targetPane = pane
        case .split(let pane, _, _):
            guard bonsplitController.configuration.allowSplits else { return false }
            targetPane = pane
        }
        guard bonsplitController.allPaneIds.contains(targetPane),
              let transfer = sourceWorkspace.detachSurface(panelId: panelId)
        else { return false }

        let restoreToSource: (DetachedSurfaceTransfer) -> Bool = { detached in
            let rollbackPane = sourceWorkspace.bonsplitController.allPaneIds.contains(sourcePane)
                ? sourcePane
                : sourceWorkspace.bonsplitController.focusedPaneId
                    ?? sourceWorkspace.bonsplitController.allPaneIds.first
            guard let rollbackPane else { return false }
            return sourceWorkspace.attachDetachedSurface(
                detached,
                inPane: rollbackPane,
                atIndex: sourceIndex,
                focus: true
            ) != nil
        }

        switch destination {
        case .insert(_, let targetIndex):
            guard attachDetachedSurface(
                transfer,
                inPane: targetPane,
                atIndex: targetIndex,
                focus: true
            ) != nil else {
                _ = restoreToSource(transfer)
                return false
            }
            return true

        case .split(_, let orientation, let insertFirst):
            guard attachDetachedSurface(
                transfer,
                inPane: targetPane,
                focus: false
            ) != nil else {
                _ = restoreToSource(transfer)
                return false
            }
            guard let movedTabId = surfaceIdFromPanelId(panelId),
                  let newPane = bonsplitController.splitPane(
                      targetPane,
                      orientation: orientation,
                      movingTab: movedTabId,
                      insertFirst: insertFirst
                  )
            else {
                // Split refusal must not strand the live panel in a partially
                // applied destination. Detach it again and restore its source
                // position. If detaching unexpectedly fails, the panel remains
                // safely visible in this workspace and the drop is accepted.
                guard let rollbackTransfer = detachSurface(panelId: panelId) else {
                    focusPanel(panelId)
                    return true
                }
                if restoreToSource(rollbackTransfer) {
                    return false
                }
                // Last-resort visibility recovery: keep the live panel in the
                // destination instead of leaving the transfer unowned.
                if attachDetachedSurface(
                    rollbackTransfer,
                    inPane: targetPane,
                    focus: true
                ) != nil {
                    return true
                }
                return false
            }

            bonsplitController.focusPane(newPane)
            bonsplitController.selectTab(movedTabId)
            focusPanel(panelId)
            scheduleTerminalGeometryReconcile()
            return true
        }
    }

    /// Complete the synchronous half of an already-attached remote-pane drop.
    /// The writable flag is captured after the async attach returns. Rejection
    /// and placement failure both own exactly one teardown, while success
    /// transfers session ownership to the newly bound panel.
    /// Why a relay pane dragged or brought into this workspace did not open.
    /// The attach runs after the drop was accepted, so without this the user
    /// sees the drop succeed and then nothing appear.
    enum ExternalRemotePaneDropFailure: Equatable {
        /// The destination turned into a mirror before the pane could be placed.
        case destinationChanged
        /// The pane attached, but the split it was dropped on no longer
        /// exists, so it could not be placed there.
        case placementFailed
        /// The host refused or could not be reached for a second view.
        case attachFailed(hostLabel: String?, reason: String)

        var title: String {
            LanguageSettings.localized("Could not open the pane here")
        }

        var message: String {
            switch self {
            case .destinationChanged:
                return LanguageSettings.localized(
                    "This workspace now mirrors a host, so the pane was not added. The original pane is unchanged."
                )
            case .placementFailed:
                return LanguageSettings.localized(
                    "The place where the pane was dropped no longer exists, so it was not added. The original pane is unchanged."
                )
            case let .attachFailed(hostLabel, reason):
                let format = LanguageSettings.localized(
                    "Could not attach to the shell on %@. The original pane is unchanged.\n\n%@"
                )
                let host = hostLabel ?? LanguageSettings.localized("the host")
                return String(format: format, host, reason)
            }
        }
    }

    /// Which failure a rejected `finalizeExternalRemotePaneDrop` was: it
    /// fails either because the destination stopped being writable (it became
    /// a mirror) or because placement itself failed.
    nonisolated static func externalRemotePaneDropFailure(
        isDestinationWritable: Bool
    ) -> ExternalRemotePaneDropFailure {
        isDestinationWritable ? .placementFailed : .destinationChanged
    }

    @MainActor
    static func presentExternalRemotePaneDropFailure(_ failure: ExternalRemotePaneDropFailure) {
        let alert = NSAlert()
        alert.messageText = failure.title
        alert.informativeText = failure.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: LanguageSettings.localized("OK"))
        alert.presentAsSheet()
    }

    static func finalizeExternalRemotePaneDrop(
        isDestinationWritable: Bool,
        place: () -> Bool,
        teardown: () -> Void
    ) -> Bool {
        guard isDestinationWritable, place() else {
            teardown()
            return false
        }
        return true
    }

    /// Materialize an already-attached remote session at the exact Bonsplit
    /// drop destination. Layout mutation completes before session binding on
    /// the main actor after the network attach completes.
    func placeExternalRemotePane(
        session: PeerPaneSession,
        destination: BonsplitController.ExternalTabDropRequest.Destination
    ) -> Bool {
        guard let placement = placeRemotePaneKeepingFocus(session: session, destination: destination)
        else { return false }
        bonsplitController.focusPane(placement.finalPane)
        bonsplitController.selectTab(placement.tabId)
        focusPanel(placement.panel.id)
        return true
    }

    /// `placeExternalRemotePane` without moving focus, for a pane another
    /// machine asked for: a remote request must not change this app's
    /// selection.
    func placeRemotePaneKeepingFocus(
        session: PeerPaneSession,
        destination: BonsplitController.ExternalTabDropRequest.Destination
    ) -> ExternalRemotePanePlacement? {
        let io = session.makePaneIO()
        guard let placement = materializeExternalRemotePane(
            command: io.command,
            environment: io.environment,
            manualIO: io.manualIO,
            destination: destination,
            keepFocus: true
        )
        else { return nil }

        if let manualIO = io.manualIO { session.connectManualIO(manualIO) }
        bindRemotePane(session: session, to: placement.panel)
        scheduleTerminalGeometryReconcile()
        return placement
    }

    struct ExternalRemotePanePlacement {
        let panel: TerminalPanel
        let tabId: TabID
        let finalPane: PaneID
    }

    /// Create and place the terminal half of an external relay-pane drop.
    /// Session binding stays in `placeExternalRemotePane`; keeping layout
    /// mutation separate makes insert, split, and rollback behavior directly
    /// verifiable without fabricating a network session.
    func materializeExternalRemotePane(
        command: String?,
        environment: [String: String],
        manualIO: RelayManualIO? = nil,
        destination: BonsplitController.ExternalTabDropRequest.Destination,
        keepFocus: Bool = false
    ) -> ExternalRemotePanePlacement? {
        // Bonsplit focuses the pane a split creates and selects a tab it
        // creates; `keepFocus` puts both back for a caller with no focus intent.
        let focusedBefore = bonsplitController.focusedPaneId
        let selectedBefore: [(pane: PaneID, tab: TabID)] = bonsplitController.allPaneIds.compactMap { pane in
            bonsplitController.selectedTab(inPane: pane).map { (pane, $0.id) }
        }
        defer {
            if keepFocus { restoreFocus(pane: focusedBefore, selectedTabs: selectedBefore) }
        }
        let targetPane: PaneID
        switch destination {
        case .insert(let pane, _), .split(let pane, _, _):
            targetPane = pane
        }
        guard bonsplitController.allPaneIds.contains(targetPane),
              let panel = newRemoteTerminalTab(
                  inPane: targetPane,
                  command: command,
                  environment: environment,
                  manualIO: manualIO
              ),
              let tabId = surfaceIdFromPanelId(panel.id)
        else { return nil }

        let finalPane: PaneID
        switch destination {
        case .insert(_, let targetIndex):
            if let targetIndex {
                _ = bonsplitController.reorderTab(tabId, toIndex: targetIndex)
            }
            finalPane = targetPane

        case .split(_, let orientation, let insertFirst):
            guard let newPane = bonsplitController.splitPane(
                targetPane,
                orientation: orientation,
                movingTab: tabId,
                insertFirst: insertFirst
            ) else {
                discardPanelForRollback(panel.id)
                return nil
            }
            finalPane = newPane
        }

        return ExternalRemotePanePlacement(
            panel: panel,
            tabId: tabId,
            finalPane: finalPane
        )
    }

    private func restoreFocus(pane: PaneID?, selectedTabs: [(pane: PaneID, tab: TabID)]) {
        let panes = Set(bonsplitController.allPaneIds)
        for (pane, tab) in selectedTabs
        where panes.contains(pane)
            && bonsplitController.selectedTab(inPane: pane)?.id != tab
            && bonsplitController.tabs(inPane: pane).contains(where: { $0.id == tab }) {
            bonsplitController.reselectTabQuietly(tab)
        }
        if let pane, panes.contains(pane), bonsplitController.focusedPaneId != pane {
            bonsplitController.focusPane(pane)
        }
    }

    /// Phase 2B live mirror: non-nil when this workspace mirrors a host
    /// workspace. The HOST owns the layout — local structural actions
    /// forward to it instead of mutating the local tree (see the entry
    /// gates below and the delegate vetoes in
    /// Workspace+BonsplitDelegate). The controller's reconciler is the
    /// only writer, marked by `isApplyingRemoteLayout`.
    @ObservationIgnored weak var peerMirror: PeerWorkspaceMirrorController?
    var isPeerMirror: Bool { peerMirror != nil }

    /// True when a local structural action must forward to the mirror
    /// host instead of applying (mirror mode, and not currently inside
    /// the reconciler's own mutation pass).
    var mirrorForwardsLocalActions: Bool {
        guard let peerMirror else { return false }
        return !peerMirror.isApplyingRemoteLayout && !peerMirror.isTornDown
    }

    /// The mirror reconciler is rebuilding this workspace's split tree.
    var isApplyingPeerMirrorLayout: Bool {
        peerMirror?.isApplyingRemoteLayout == true
    }

    /// Host key of this workspace's "dominant" remote pane, for the
    /// titlebar/sidebar host chip (pane-mixing model — a workspace can
    /// hold a mix of local and remote panes, unlike `peerMirror` above).
    /// Prefers the focused panel's host so the chip tracks "where my
    /// keystrokes go right now" (same rationale as
    /// `PeerTitlebarAccentController`); falls back to the first remote
    /// panel found so a workspace with only remote panes (none focused,
    /// or focus on a local pane) still shows a chip. `panels` is
    /// unordered, so a workspace mixing panes from DIFFERENT hosts has
    /// no stable "first" beyond focus — rare in practice (splitting a
    /// remote pane normally stays on the same host). nil for purely
    /// local workspaces.
    var dominantRemoteHostKey: PeerPaneHostKey? {
        // See `sidebarBranchDirectoryEntriesInDisplayOrder`: the cache is
        // unobserved by necessity, so the version counter carries the
        // dependency a cache hit would otherwise skip. Reading an `Int` of our
        // own also keeps the note below true — validating a hit still does not
        // enter Bonsplit's observation graph.
        _ = dominantRemoteHostDataVersion
        if let cached = dominantRemoteHostKeyCache {
            return cached
        }
        let hostKey = computeDominantRemoteHostKey(focusedPanelId: focusedPanelId)
        dominantRemoteHostKeyCachedFocusedPanelId = focusedPanelId
        dominantRemoteHostKeyCache = .some(hostKey)
        return hostKey
    }

    private func invalidateDominantRemoteHostKeyCache() {
        dominantRemoteHostKeyCache = nil
        dominantRemoteHostKeyCachedFocusedPanelId = nil
        dominantRemoteHostDataVersion &+= 1
    }

    /// Selection callbacks already know the focused panel. Refresh from that
    /// ID so subsequent sidebar renders do not have to enter Bonsplit's
    /// observation graph merely to validate a cache hit.
    func refreshDominantRemoteHostKeyCache(focusedPanelId: UUID?) {
        if dominantRemoteHostKeyCache != nil,
           dominantRemoteHostKeyCachedFocusedPanelId == focusedPanelId {
            return
        }
        dominantRemoteHostKeyCachedFocusedPanelId = focusedPanelId
        dominantRemoteHostKeyCache = .some(
            computeDominantRemoteHostKey(focusedPanelId: focusedPanelId)
        )
    }

    private func computeDominantRemoteHostKey(focusedPanelId: UUID?) -> PeerPaneHostKey? {
        dominantRemoteHostKeyComputationCount += 1
        if let focusedPanelId,
           let focusedHostKey = (panels[focusedPanelId] as? TerminalPanel)?.remoteHostKey {
            return focusedHostKey
        }
        return panels.values.lazy.compactMap {
            ($0 as? TerminalPanel)?.remoteHostKey
        }.first
    }

    /// Host a remote peer surface as a NORMAL Bonsplit pane: split from
    /// the focused panel with the relay binary as the pane's shell, hand
    /// the panel ownership of `session`, and start pumping. Layout stays
    /// local — this is the pane-mixing model, not a workspace mirror.
    ///
    /// Returns nil when there is no focused terminal panel to split from
    /// (the caller should surface that to the user). On a relay start
    /// failure the session is torn down; the pane shows the exited relay
    /// process (t4 replaces this with a reconnect banner).
    func openRemotePane(
        session: PeerPaneSession,
        orientation: SplitOrientation = .horizontal,
        insertFirst: Bool = false,
        focus: Bool = true,
        from explicitSourcePanelId: UUID? = nil,
        lifetime: RemotePaneLifetime = .temporary,
        bindingRole: PaneBindingRole = .owned
    ) -> TerminalPanel? {
        // An agent surface has no terminal to put the relay helper in, and
        // this entry point returns a TerminalPanel — it cannot host one.
        // Refusing with NO side effects keeps every caller's
        // nil-means-failed teardown correct; the agent path is
        // `openRemoteAgentPane`, and `SessionHostPanes` routes there.
        guard !SessionHostPanes.isAgentSurfaceType(session.originSurface.surfaceType) else {
            RemoteWorkLog.debug(
                "Refusing to open agent surface "
                    + "\(session.surfaceTitle.isEmpty ? "<surface>" : session.surfaceTitle) "
                    + "as a terminal pane — it needs openRemoteAgentPane"
            )
            return nil
        }
        let io = session.makePaneIO()
        guard let sourcePanelId = explicitSourcePanelId ?? focusedPanelId,
              let panel = newTerminalSplit(
                  from: sourcePanelId,
                  orientation: orientation,
                  insertFirst: insertFirst,
                  focus: focus,
                  command: io.command,
                  environment: io.environment,
                  manualIO: io.manualIO
              )
        else { return nil }
        if let manualIO = io.manualIO { session.connectManualIO(manualIO) }
        bindRemotePane(
            session: session,
            to: panel,
            lifetime: lifetime,
            bindingRole: bindingRole
        )
        return panel
    }

    /// Replace an existing terminal panel in-place with a remote relay panel.
    ///
    /// The Bonsplit tab and pane identities stay unchanged, so callers that
    /// are turning a connection placeholder into a remote terminal do not
    /// flash a second split and then collapse the first one.
    func replaceTerminalPaneWithRemote(
        panelId: UUID,
        session: PeerPaneSession,
        lifetime: RemotePaneLifetime = .temporary,
        bindingRole: PaneBindingRole = .owned
    ) -> TerminalPanel? {
        guard let oldPanel = panels[panelId] as? TerminalPanel,
              let tabId = surfaceIdFromPanelId(panelId),
              let paneId = paneId(forPanelId: panelId)
        else { return nil }

        let inheritedConfig = inheritedTerminalConfig(
            preferredPanelId: panelId,
            inPane: paneId
        )
        let io = session.makePaneIO()
        let replacement = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_TAB,
            configTemplate: inheritedConfig,
            portOrdinal: portOrdinal,
            command: io.command,
            environment: io.environment,
            manualIO: io.manualIO
        )
        swapTerminalPanel(oldPanel, tabId: tabId, for: replacement, configTemplate: inheritedConfig)

        if let manualIO = io.manualIO { session.connectManualIO(manualIO) }
        bindRemotePane(
            session: session,
            to: replacement,
            lifetime: lifetime,
            bindingRole: bindingRole
        )
        if bonsplitController.selectedTab(inPane: paneId)?.id == tabId {
            applyTabSelection(tabId: tabId, inPane: paneId)
        }
        return replacement
    }

    /// Put `replacement` in the tab that shows `oldPanel`, and close
    /// `oldPanel` with everything this workspace kept for it.
    private func swapTerminalPanel(
        _ oldPanel: TerminalPanel,
        tabId: TabID,
        for replacement: TerminalPanel,
        configTemplate: ghostty_surface_config_s?
    ) {
        let oldPanelId = oldPanel.id
        panels[replacement.id] = replacement
        panelTitles[replacement.id] = replacement.displayTitle
        seedTerminalInheritanceFontPoints(
            panelId: replacement.id,
            configTemplate: configTemplate
        )
        surfaceIdToPanelId[tabId] = replacement.id
        bonsplitController.updateTab(
            tabId,
            title: replacement.displayTitle,
            icon: .some(replacement.displayIcon),
            iconImageData: .some(nil),
            kind: .some(SurfaceKind.terminal),
            hasCustomTitle: false,
            isDirty: replacement.isDirty,
            showsNotificationBadge: false,
            isLoading: false,
            isPinned: false
        )

        AutoReplyPoller.shared.forget(panelId: oldPanelId)
        PeerHostCoordinator.shared.invalidateTapHub(forSurfaceId: oldPanelId)
        TerminalController.shared.v2CleanupSurface(oldPanelId)
        retrievalStore.removeBinding(panelID: oldPanelId)
        panels.removeValue(forKey: oldPanelId)
        panelDirectories.removeValue(forKey: oldPanelId)
        panelGitBranches.removeValue(forKey: oldPanelId)
        panelTitles.removeValue(forKey: oldPanelId)
        panelCustomTitles.removeValue(forKey: oldPanelId)
        pinnedPanelIds.remove(oldPanelId)
        manualUnreadPanelIds.remove(oldPanelId)
        manualUnreadMarkedAt.removeValue(forKey: oldPanelId)
        panelSubscriptions.removeValue(forKey: oldPanelId)
        surfaceTTYNames.removeValue(forKey: oldPanelId)
        surfaceListeningPorts.removeValue(forKey: oldPanelId)
        PortScanner.shared.unregisterPanel(workspaceId: id, panelId: oldPanelId)
        terminalInheritanceFontPointsByPanelId.removeValue(forKey: oldPanelId)
        if lastTerminalConfigInheritancePanelId == oldPanelId {
            lastTerminalConfigInheritancePanelId = nil
        }
        oldPanel.close()
    }

    /// Replace `panelId`, a new daemon-owned pane whose shell the daemon did
    /// not start, with a shell the app runs in `directory`, in the same tab.
    /// `handOver` returns what the user typed into the waiting pane; it runs
    /// only once the pane is known to be replaceable, so a pane this
    /// workspace cannot replace keeps its keys. The pane's id changes: only a
    /// pane that was waiting with a manual-IO surface comes here, since that
    /// surface has no PTY a shell could take over.
    func replaceWaitingPaneWithAppShell(
        panelId: UUID,
        directory: String,
        handOver: () -> Data
    ) -> TerminalPanel? {
        guard let oldPanel = panels[panelId] as? TerminalPanel,
              let tabId = surfaceIdFromPanelId(panelId),
              let paneId = paneId(forPanelId: panelId)
        else { return nil }
        let typed = handOver()
        let inheritedConfig = inheritedTerminalConfig(preferredPanelId: panelId, inPane: paneId)
        let wasFocused = focusedPanelId == panelId
        let replacement = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_TAB,
            configTemplate: inheritedConfig,
            workingDirectory: directory,
            portOrdinal: portOrdinal
        )
        panelDirectories[replacement.id] = directory
        swapTerminalPanel(oldPanel, tabId: tabId, for: replacement, configTemplate: inheritedConfig)
        replacement.surface.sendTypedInput(typed)
        if bonsplitController.selectedTab(inPane: paneId)?.id == tabId {
            applyTabSelection(tabId: tabId, inPane: paneId)
        }
        if wasFocused { replacement.focus() }
        return replacement
    }

    /// Wire a remote session to a panel whose Ghostty surface was
    /// created with the session's relay command/env: session ownership,
    /// host signals, disconnect banner, and relay start. Split out of
    /// `openRemotePane` so the workspace-mirror flow can bind a fresh
    /// workspace's INITIAL panel the same way.
    func bindRemotePane(
        session: PeerPaneSession,
        to panel: TerminalPanel,
        lifetime: RemotePaneLifetime = .temporary,
        bindingRole: PaneBindingRole = .owned
    ) {
        panel.peerPaneSession = session
        invalidateDominantRemoteHostKeyCache()
        let remotePaneID = Self.remotePaneID(from: session.originSurface.surfaceID)
        panel.remotePaneID = remotePaneID
        panel.remotePaneLifetime = lifetime
        panel.remotePaneBindingRole = bindingRole
        retrievalStore.registerPane(
            WorkspaceRemotePaneRecord(
                id: remotePaneID,
                panelID: panel.id,
                sessionID: RemoteSessionID(),
                hostLabel: PeerHostProfileStore.shared.displayLabel(for: session.lease.key),
                sshTarget: session.lease.key.sshTarget,
                title: session.surfaceTitle.isEmpty ? "Remote Terminal" : session.surfaceTitle,
                remoteRoot: session.originSurface.cwd,
                lifetime: lifetime,
                bindingRole: bindingRole,
                state: .running,
                isOnThisMac: session.originSpec.targetsThisMac
            )
        )
        if !session.surfaceTitle.isEmpty {
            panel.updateTitle(session.surfaceTitle)
        }
        // Wheel-driven host scrollback browse (grid-snapshot hosts only —
        // the handler refuses to engage until the host sends a typed
        // snapshot, so legacy hosts keep plain local scrolling).
        panel.hostedView.scrollbackBrowseHandler = session.relaySession
        session.relaySession.localViewportAction = { [weak panel] action in
            _ = panel?.performBindingAction(action)
        }
        syncHostBadgeForPanel(panel.id)
        recordRemotePaneLocation(
            panelId: panel.id,
            directory: session.originSurface.cwd,
            branch: session.originSurface.branch
        )
        let panelId = panel.id
        session.requestPaneClose = { [weak self] in
            _ = self?.closePanel(panelId, force: true)
        }
        // Disconnect Host preserves this pane. Once a replacement lease is up,
        // move the parked relay onto it so the pane keeps its scrollback;
        // a relay that already ended is rebuilt the way the banner's explicit
        // Reconnect does, unless the host refused its surface — that pane
        // keeps its banner (`PeerPaneSession.hostReconnectReattach`). Mirror
        // panes stay under their controller's one-subscription reconnect path.
        session.requestHostReconnectReattach = { [weak self, weak panel, weak session] in
            guard let self, let panel, let session, self.peerMirror == nil else { return }
            let retargeted = PeerPaneHostRegistry.shared.activeLease(forKey: session.lease.key)
                .map { session.retarget(to: $0) } ?? false
            guard PeerPaneSession.hostReconnectReattach(
                retargeted: retargeted,
                surfaceWasRejected: session.relaySession.hostNoLongerOffersSurface
            ) == .rebuild else { return }
            Task { @MainActor in
                await PeerClientCoordinator.shared.reconnectRemotePane(
                    oldSession: session, panelId: panel.id, workspace: self,
                    alertsWhenSurfaceGone: false
                )
            }
        }
        // Disconnect banner (portal-layer overlay): keep the pane's slot,
        // offer Reconnect (attach a fresh session + swap the pane) and
        // Close. Skipped when the pane itself initiated teardown.
        let hostLabel = String(describing: session.lease.key)
        let showBanner: @MainActor (String) -> Void = { [weak self, weak panel] reason in
            guard let self, let panel,
                  let current = panel.peerPaneSession, !current.isTorndown
            else { return }
            panel.hostedView.showPeerDisconnectBanner(
                reason: "Remote pane disconnected — \(reason)",
                onReconnect: { [weak self, weak panel] in
                    guard let self, let panel,
                          let session = panel.peerPaneSession else { return }
                    // Live mirror: individual pane reconnects would fight
                    // the reconciler — resync the whole mirror instead.
                    if let mirror = self.peerMirror {
                        Task { @MainActor in await mirror.forceResync() }
                        return
                    }
                    Task { @MainActor in
                        await PeerClientCoordinator.shared.reconnectRemotePane(
                            oldSession: session,
                            panelId: panel.id,
                            workspace: self
                        )
                    }
                },
                onClosePane: { [weak self] in
                    _ = self?.closePanel(panelId, force: true)
                }
            )
        }
        let recoverRemoteLeader: @MainActor (String) -> Bool = { [weak self, weak session] reason in
            guard let self, let session else { return false }
            let isPeerLeader = TeamOrchestrator.shared.remoteLeaderTeamName(
                runtimeClosedPanelID: panelId,
                workspaceID: self.id
            ) != nil
            guard TeamOrchestrator.shouldRecoverRemoteLeaderRelayFailure(
                isPeerLeader: isPeerLeader,
                paneWasExplicitlyTornDown: session.isTorndown,
                hostTransportWasDisconnected: session.hostTransportWasDisconnected
            ) else { return false }
            return TeamOrchestrator.shared.recoverRemoteLeaderAfterRelayFailure(
                panelID: panelId,
                workspaceID: self.id,
                description: reason
            )
        }
        session.relaySession.onDisconnect = { [weak self, weak session] in
            if recoverRemoteLeader("Remote leader relay disconnected") { return }
            // The banner below stays the fallback: a plain remote pane has
            // nothing else, and a mirror that cannot replace the pane now
            // still offers Reconnect.
            if session?.relaySession.endedOnWedgedPump == true {
                self?.peerMirror?.replacePaneWhoseRelayEnded(panelID: panelId)
            }
            // The layout this Mac serves stops listing a daemon surface
            // the daemon no longer has; nothing else would re-announce it,
            // since the bonsplit tree itself did not change.
            if session?.relaySession.hostNoLongerOffersSurface == true {
                self?.postPeerLayoutChange()
            }
            // A shell this Mac's daemon ran is replaced with a new one. Any
            // other pane the host refused stays on its banner; the banner's
            // Reconnect searches for its surface again when someone asks.
            if session?.relaySession.hostRestartEndedSurface == true {
                let endedBanner = "\(hostLabel) restarted — the shell ended"
                if let self, DaemonOwnedPanes.replaceShellEndedWithDaemon(
                    panelID: panelId,
                    in: self,
                    onFailure: { _ in showBanner(endedBanner) }
                ) {
                    return
                }
                showBanner(endedBanner)
                return
            }
            if session?.relaySession.retargetedSurfaceWasRejected == true {
                showBanner("\(hostLabel) no longer offers this surface")
                return
            }
            showBanner(hostLabel)
        }
        session.relaySession.onError = { error in
            showBanner("\(hostLabel): \(String(describing: error))")
        }
        session.relaySession.onReconnecting = { [weak self, weak panel] attempt in
            panel?.hostedView.showPeerDisconnectBanner(
                reason: "Remote pane disconnected — reconnecting to \(hostLabel) (try \(attempt))…",
                onReconnect: nil,
                onClosePane: { [weak self] in
                    _ = self?.closePanel(panelId, force: true)
                }
            )
        }
        session.relaySession.onAwaitingTransportReplacement = { [weak self, weak panel, weak session] in
            panel?.hostedView.showPeerDisconnectBanner(
                reason: "Remote pane paused — waiting for \(hostLabel) to reconnect",
                onReconnect: { [weak session] in
                    guard let session else { return }
                    Task { @MainActor in
                        await PeerClientCoordinator.shared.reconnectParkedPane(session)
                    }
                },
                onClosePane: { [weak self] in
                    _ = self?.closePanel(panelId, force: true)
                }
            )
        }
        session.relaySession.onReconnected = { [weak panel] in
            panel?.hostedView.hidePeerDisconnectBanner()
        }
        // The host says the shell exited. Say so on the pane, apart from the
        // disconnect banners: nothing will reconnect, and the pane stays so
        // its last output can be read. A mirror shows the host's layout and
        // follows the host's own close instead.
        session.relaySession.onSurfaceExited = { [weak self, weak panel] exitCode, signal, reason in
            guard let self, self.peerMirror == nil else { return }
            let notice = Self.remoteShellExitNotice(exitCode: exitCode, signal: signal, reason: reason)
            self.remotePaneExits[panelId] = RemotePaneExit(
                exitCode: exitCode, signal: signal, reason: reason, notice: notice
            )
            self.retrievalStore.markEnded(panelID: panelId, message: notice)
            panel?.hostedView.showPeerDisconnectBanner(
                reason: notice,
                onReconnect: nil,
                onClosePane: { [weak self] in
                    _ = self?.closePanel(panelId, force: true)
                }
            )
        }
        session.relaySession.onRemoteAgentCLI = { [weak self] cli in
            self?.applyRemoteAgentCLI(cli.flatMap(TerminalAgentCLI.init(rawValue:)), panelId: panelId)
        }
        session.relayStartupFailure = { error in
            let reason = "Remote leader relay failed to start: \(String(describing: error))"
            if recoverRemoteLeader(reason) { return }
            showBanner("relay start failed: \(String(describing: error))")
            session.teardown()
        }
        session.relayStartupSucceeded = { [weak self] in
            guard let self else { return }
            TeamOrchestrator.shared.markRemoteLeaderRelayStarted(
                panelID: panelId, workspaceID: self.id
            )
        }
        PeerTitlebarAccentController.refresh()
        #if DEBUG
        dlog("peer.pane.open workspace=\(id.uuidString.prefix(8)) host=\(session.lease.key) title=\(session.surfaceTitle)")
        #endif
        // Arming accept needs a mounted Ghostty view — a background Project has
        // none, and starting early would burn the 10s accept timeout and tear
        // the pane down before anyone opened it. But the mount and this binding
        // race, and until both have happened nothing can start the helper:
        // `TerminalPanelView.onAppear` runs `panel.startPeerRelayIfNeeded()`
        // through an optional chain that finds no session when the view wins,
        // and the check below finds no window when the binding wins. Missing
        // both left the leader pane showing only its login banner while the
        // remote CLI ran unseen, with the team stuck on "relay is pending".
        //
        // So take whichever edge is last. `startRelayIfNeeded` only acts on a
        // `.pending` session, which makes the double-arm idempotent.
        panel.surface.onDidEnterWindow = { [weak panel] in
            panel?.startPeerRelayIfNeeded()
        }
        if panel.surface.isViewInWindow { panel.startPeerRelayIfNeeded() }
    }

    // MARK: - Remote agent panes (peer-owned bridge surfaces)

    /// The remote sink threw because its relay is gone — the send had
    /// nowhere to go, and the session's notice entry should say so
    /// rather than report a nil-silently-dropped line as delivered.
    enum RemoteAgentPaneError: Error {
        case transportClosed
    }

    /// "reviewer @jw-server" — the surface's title when the host gave one,
    /// the CLI's name when it did not, and the host either way: five
    /// identical roles on five machines must stay tellable apart, the same
    /// reason the team path titles its panes "<name> @<host>". Pure so the
    /// naming is testable without a workspace.
    static func remoteAgentPaneTitle(
        surfaceTitle: String, agentCli: String, hostLabel: String
    ) -> String {
        let name = surfaceTitle.isEmpty ? agentCli : surfaceTitle
        return hostLabel.isEmpty ? name : "\(name) @\(hostLabel)"
    }

    /// Only claude is measured to take `control_request`/`interrupt` on
    /// its NDJSON stdin stream; bridged CLIs keep the local default of
    /// not offering a stop button that would do nothing.
    static func remoteAgentInterruptible(agentCli: String) -> Bool {
        agentCli == "claude"
    }

    /// Host a peer AGENT surface as a native AgentPanel pane.
    ///
    /// The terminal twin (`openRemotePane`) spawns the relay helper as the
    /// pane's shell; an agent surface has no terminal to render into, so
    /// nothing is spawned — `newAgentSplit` builds the pane and the peer
    /// session's callback delivery feeds the panel's `AgentSession`
    /// directly. The relay launch command and environment are deliberately
    /// unused here.
    ///
    /// Refuses a session attached with relay-socket delivery: its pump
    /// would wait on a helper that never dials in and the panel would sit
    /// blank forever, which is strictly worse than a visible failure.
    /// Delivery mode is fixed at attach time (`PeerRelaySession.attach`'s
    /// `ptyDelivery`), so the caller owns getting it right.
    func openRemoteAgentPane(
        session: PeerPaneSession,
        orientation: SplitOrientation = .horizontal,
        insertFirst: Bool = false,
        focus: Bool = true,
        from explicitSourcePanelId: UUID? = nil,
        agentName: String? = nil,
        color: String = "",
        rebuildCarry: PeerAgentCorrelationCarryStore.Entry? = nil,
        bindingRole: PaneBindingRole = .owned
    ) -> AgentPanel? {
        guard SessionHostPanes.isAgentSurfaceType(session.originSurface.surfaceType) else {
            return nil
        }
        guard case .callback = session.relaySession.ptyDelivery else {
            // Debug-level on purpose: the session-host poller retries every
            // pass, and a failure per pass must not be a log full of the
            // same line.
            RemoteWorkLog.debug(
                "Agent surface \(session.surfaceTitle.isEmpty ? "<surface>" : session.surfaceTitle) "
                    + "was attached with relay delivery; an AgentPanel needs "
                    + "callback delivery (PeerRelaySession.attach ptyDelivery)"
            )
            return nil
        }
        guard let sourcePanelId = explicitSourcePanelId ?? focusedPanelId else { return nil }
        let surface = session.originSurface
        let cli = surface.agentCli.isEmpty ? "claude" : surface.agentCli
        let hostLabel = PeerHostProfileStore.shared.displayLabel(for: session.lease.key)
        guard let panel = newAgentSplit(
            from: sourcePanelId,
            orientation: orientation,
            insertFirst: insertFirst,
            agentName: agentName ?? Self.remoteAgentPaneTitle(
                surfaceTitle: session.surfaceTitle, agentCli: cli, hostLabel: hostLabel
            ),
            teamName: "",
            workingDirectory: surface.cwd,
            cli: cli,
            color: color,
            focus: focus
        ) else { return nil }
        bindRemoteAgentPane(session: session, to: panel, rebuildCarry: rebuildCarry, bindingRole: bindingRole)
        #if DEBUG
        dlog(
            "peer.agentPane.open workspace=\(id.uuidString.prefix(8)) "
                + "host=\(session.lease.key) cli=\(cli) title=\(session.surfaceTitle)"
        )
        #endif
        RemoteWorkLog.info(
            "Remote agent pane attached: "
                + "\(session.surfaceTitle.isEmpty ? cli : session.surfaceTitle) on \(hostLabel)"
        )
        return panel
    }

    /// The AgentPanel counterpart of `bindRemotePane`: session ownership,
    /// input/output wiring, lifecycle, and relay start. No Ghostty surface
    /// and no relay helper exist on this path — arriving PtyData chunks
    /// are NDJSON event bytes fed straight into the panel's AgentSession,
    /// and outgoing turns leave as ordered `Input.keys` frames through the
    /// authenticated peer session.
    /// List a remote agent pane in the sidebar like a remote terminal, so it
    /// can be linked into another workspace. An agent's process belongs to
    /// its host, so there is no temporary lifetime to promote.
    private func listRemoteAgentPane(
        session: PeerPaneSession,
        panelId: UUID,
        title: String,
        bindingRole: PaneBindingRole
    ) {
        retrievalStore.registerPane(
            WorkspaceRemotePaneRecord(
                id: Self.remotePaneID(from: session.originSurface.surfaceID),
                panelID: panelId,
                sessionID: RemoteSessionID(),
                hostLabel: PeerHostProfileStore.shared.displayLabel(for: session.lease.key),
                sshTarget: session.lease.key.sshTarget,
                title: title,
                remoteRoot: session.originSurface.cwd,
                lifetime: .keepAlive,
                bindingRole: bindingRole,
                state: .running
            )
        )
    }

    func bindRemoteAgentPane(
        session: PeerPaneSession,
        to panel: AgentPanel,
        rebuildCarry: PeerAgentCorrelationCarryStore.Entry? = nil,
        bindingRole: PaneBindingRole = .owned,
        /// Set when the pane's session already started with this link as its
        /// sink (`TeamOrchestrator.attachLocalDaemonAgent`); the caller binds
        /// the link to this session's relay.
        preStartedLink: LocalDaemonAgentLink? = nil,
        /// Set when the pane attaches to an agent that was already running
        /// before the app started (this Mac's daemon kept it through a
        /// relaunch). The replayed turns render as history and report nothing.
        replayIsHistory: Bool = false
    ) {
        let relay = session.relaySession
        let agentSession = panel.session
        let panelId = panel.id
        remoteAgentPaneSessions[panelId] = session
        if bindingRole == .owned {
            remoteAgentPaneBindingRoles.removeValue(forKey: panelId)
        } else {
            remoteAgentPaneBindingRoles[panelId] = bindingRole
        }
        listRemoteAgentPane(session: session, panelId: panelId, title: panel.title, bindingRole: bindingRole)
        // The tab was titled before the pane knew its host.
        if let tabId = surfaceIdFromPanelId(panelId) {
            bonsplitController.updateTab(
                tabId,
                title: resolvedPanelTitle(
                    panelId: panelId,
                    fallback: panelTitles[panelId] ?? panel.displayTitle
                ),
                hasCustomTitle: panelCustomTitles[panelId] != nil
            )
        }
        // Reattach is the drop path, deliberately: the pane's AgentSession is
        // fixed for the panel's life and `consume` is not idempotent, so a
        // replayed stream needs a fresh pane. Dropping here rebuilds it
        // against the same surface with the peer's replay behind it.
        session.requestHostReconnectReattach = { [weak self] in
            self?.dropRemoteAgentPane(panelId: panelId, reason: "host reconnected")
        }

        // Input: every NDJSON line the session writes (turns, queued
        // turns, interrupts) goes out as one Input.keys frame. Weak relay:
        // when it is gone the send must fail visibly — the session leaves
        // a notice — instead of vanishing into a released closure.
        if preStartedLink == nil {
            panel.startRemote(
                interruptible: Self.remoteAgentInterruptible(agentCli: session.originSurface.agentCli),
                cli: session.originSurface.agentCli,
                sink: { [weak relay] line in
                    guard let relay else { throw RemoteAgentPaneError.transportClosed }
                    guard try await relay.sendRemoteKeys(line) else {
                        throw RemoteAgentPaneError.transportClosed
                    }
                }
            )
        }

        // Output: the pump delivers chunks off-main in arrival order,
        // straight into the session's receive pipeline — `consume` decodes
        // and coalesces on its own serial queue (order preserved end to
        // end) and hands the main actor only whole batches, the same
        // contract the local pipe path has. Under a streaming flood the
        // main thread therefore pays per batch, never per chunk.
        relay.onPtyData = { [weak agentSession] chunk in
            agentSession?.consume(chunk)
        }

        installRemoteAgentPaneLifecycle(session: session, panelId: panelId)

        if session.usesLivePresentation {
            panel.runtimeOwnership = .guiOwned(hostName: session.lease.hostDisplayName)
            agentSession.prepareLivePresentation()
            let decoder = AgentLiveDecoder(invalid: { [weak agentSession, weak session] in
                DispatchQueue.main.async {
                    agentSession?.livePresentationDisconnected()
                    session?.teardown()
                }
            }) { [weak agentSession, weak session] frame in
                DispatchQueue.main.async {
                    guard let session, !session.isTorndown else { return }
                    if agentSession?.acceptLivePresentation(frame) == false {
                        agentSession?.livePresentationDisconnected()
                        session.teardown()
                    }
                }
            }
            relay.onPtyData = { bytes in decoder.consume(bytes) }
            // Full snapshots replace the projection atomically on reconnect.
            // They never replay CLI events or restart the host's process.
            relay.onPtyDeliveryRestart = { decoder.resetForRestart() }
            relay.onDisconnect = { [weak agentSession] in
                Task { @MainActor in agentSession?.livePresentationDisconnected() }
            }
            session.requestHostReconnectReattach = { [weak agentSession] in
                agentSession?.livePresentationDisconnected()
            }
            session.requestPaneClose = { [weak agentSession] in
                agentSession?.livePresentationDisconnected()
            }
        }

        if let rebuildCarry {
            expectRebuildReplay(rebuildCarry, session: session, agentSession: agentSession)
        } else if replayIsHistory {
            agentSession.expectReplayHistory(
                bytes: relay.originReplayHistoryBytes,
                carried: nil,
                lossReason: "",
                deadline: Self.relaunchReplayHistoryDeadline
            )
        }

        // Callback delivery has no helper to accept, so start is quick —
        // but a failure must still be final and visible, matching
        // `bindRemotePane`'s start contract.
        Task { [weak self] in
            do {
                try await session.start()
            } catch {
                RemoteWorkLog.info(
                    "Remote agent pane failed to start: \(String(describing: error))"
                )
                self?.dropRemoteAgentPane(panelId: panelId, reason: "start failed")
            }
        }
    }

    /// How long a relaunched pane waits for the replay of an agent that kept
    /// running. It only bounds a stream that stops short of its own history;
    /// the window normally closes at the boundary.
    static let relaunchReplayHistoryDeadline: TimeInterval = 60

    /// The rebuilt session starts past the bytes the retired pane applied.
    /// Runs before `start()`, so no byte has been delivered yet.
    private func expectRebuildReplay(
        _ entry: PeerAgentCorrelationCarryStore.Entry,
        session: PeerPaneSession,
        agentSession: AgentSession
    ) {
        guard !session.usesLivePresentation else {
            entry.lose(entry.rebuildLossReason)
            return
        }
        guard let initialSeq = session.relaySession.originHostSeq,
              let replayLimit = RemoteAgentReplayBoundary.replayLimit(
                  newAttachReplaysWholeRing: session.relaySession.originReplaysWholeRing,
                  retiredHostInstanceID: entry.retiredHostInstanceID,
                  newHostInstanceID: session.relaySession.hostInstanceID,
                  retiredProcessInstanceID: entry.retiredProcessInstanceID,
                  newProcessInstanceID: session.relaySession.originProcessInstanceID
              ),
              let history = RemoteAgentReplayBoundary.historyBytes(
                  appliedHostSeq: entry.boundarySeq,
                  retiredInitialSeq: entry.retiredInitialSeq,
                  newInitialSeq: initialSeq,
                  replayLimit: replayLimit
              )
        else {
            entry.lose(AgentSession.paneRebuildLossReason(cause: entry.cause, acrossGap: true))
            return
        }
        var carried = entry.carry
        carried.replayBoundarySeq = entry.boundarySeq
        let armed = agentSession.expectReplayHistory(
            bytes: history,
            carried: carried,
            lossReason: entry.rebuildLossReason,
            deadline: entry.deadline.timeIntervalSinceNow
        )
        if !armed { entry.lose(entry.rebuildLossReason) }
    }

    /// Stop the pane's session for a rebuild. A peer-owned team member whose
    /// applied stream position is known hands its pending task to the rebuilt
    /// pane; every other pane, and any pane whose stream restarted (the host
    /// no longer holds what follows that position), loses it with the
    /// rebuild reason.
    private func stopRemoteAgentForRebuild(
        session: PeerPaneSession,
        panelId: UUID,
        cause: String,
        streamRestarted: Bool
    ) {
        guard let agentSession = (panels[panelId] as? AgentPanel)?.session else { return }
        let surfaceID = session.originSurface.surfaceID
        guard !streamRestarted,
              !session.usesLivePresentation,
              !Self.isLocalSessionHost(session.originSpec),
              let origin = session.relaySession.originHostSeq,
              let (teamName, agent) = TeamOrchestrator.shared.peerOwnedAgentMember(
                  panelID: panelId, surfaceID: surfaceID
              )
        else {
            agentSession.stopForPaneRebuild(after: cause)
            return
        }
        let report = agentSession.onTaskCorrelationLost
        guard let carried = agentSession.stopForPaneRebuild(after: cause, carry: true) else {
            return
        }
        let key = PeerAgentPaneRecoveryCoordinator.Request(
            teamName: teamName,
            agentInstanceID: agent.agentInstanceId,
            closedPanelID: panelId,
            surfaceID: surfaceID
        ).key
        PeerAgentCorrelationCarryStore.shared.store(
            key: key,
            surfaceID: surfaceID,
            boundarySeq: carried.replayBoundarySeq ?? (origin &+ agentSession.appliedRemoteBytes),
            retiredInitialSeq: origin,
            retiredHostInstanceID: session.relaySession.hostInstanceID,
            retiredProcessInstanceID: session.relaySession.originProcessInstanceID,
            carry: carried,
            cause: cause
        ) { reason in
            report?(carried.taskId, .sessionEnded(reason))
        }
    }

    /// Lifecycle closures that capture THIS workspace. Split from
    /// `bindRemoteAgentPane` because a cross-workspace tab detach must
    /// re-install them on the destination (`attachDetachedSurface`) — the
    /// data-path closures move with the session, these do not.
    private func installRemoteAgentPaneLifecycle(session: PeerPaneSession, panelId: UUID) {
        let relay = session.relaySession
        // Host-side close (roster/terminate): drop the pane with the
        // session, mirroring `bindRemotePane`'s requestPaneClose.
        session.requestPaneClose = { [weak self] in
            _ = self?.closePanel(panelId, force: true)
        }
        // The stream is about to repeat bytes this consumer already
        // processed (resume anchored before the requested position), and
        // `AgentSession.consume` is not idempotent — a replayed stream
        // belongs to a fresh AgentSession. `AgentPanel.session` is fixed
        // for the panel's life, so the recovery is a fresh PANE: drop this
        // one without a dismissal and let the session-host poller reopen
        // it, replay and all. The hook fires strictly before the first
        // restarted byte, and clearing `onPtyData` inside it keeps that
        // byte from reaching the retired session.
        relay.onPtyDeliveryRestart = { [weak self] in
            self?.dropRemoteAgentPane(panelId: panelId, reason: "stream rewound", streamRestarted: true)
        }
        let boundSurfaceID = session.originSurface.surfaceID
        relay.onSurfaceExited = { [weak self] exitCode, signal, reason in
            guard let self else { return }
            await (self.panels[panelId] as? AgentPanel)?.session.finishRemoteSurfaceExited(
                    exitCode: exitCode,
                    signal: signal,
                    reason: reason
                )
            guard Self.remoteAgentPaneCloseDuties(
                role: self.remoteAgentPaneBindingRoles[panelId] ?? .owned
            ).retiresEndedAgent else { return }
            TeamOrchestrator.shared.retireEndedPeerOwnedAgent(
                panelID: panelId,
                surfaceID: boundSurfaceID,
                exitCode: exitCode,
                signal: signal,
                reason: reason,
                workspace: self
            )
        }
        // Terminal death of the relay session (heartbeat kill, writer
        // failure, host teardown). Same recovery as a rewind: the daemon
        // owning the bridge is the survivability story, so if it still
        // holds the session the poller brings the pane back with the
        // replayed transcript; if the daemon is gone there is nothing to
        // show a banner for.
        relay.onDisconnect = { [weak self, weak session] in
            // A user chose Disconnect Host. Keep the transcript/pane exactly
            // where it is; only accidental loss uses the drop-and-reopen
            // recovery path below. The remote bridge remains daemon-owned.
            if session?.hostTransportWasDisconnected == true {
                RemoteWorkLog.infoOffMain(
                    "Remote agent pane transport disconnected; pane preserved"
                )
                return
            }
            self?.dropRemoteAgentPane(panelId: panelId, reason: "disconnected")
        }
        relay.onError = { error in
            RemoteWorkLog.infoOffMain(
                "Remote agent pane transport error: \(String(describing: error))"
            )
        }
    }

    /// Tear down an agent pane's peer binding WITHOUT marking a user
    /// dismissal: the daemon still holds the session, and the poller
    /// reopening it with a fresh AgentSession is the recovery path.
    /// Removing the map entry FIRST is what keeps the panels-didSet
    /// reconciler from recording this close as the user's.
    private func dropRemoteAgentPane(
        panelId: UUID,
        reason: String,
        streamRestarted: Bool = false
    ) {
        guard let session = remoteAgentPaneSessions.removeValue(forKey: panelId) else { return }
        #if DEBUG
        dlog("peer.agentPane.drop panel=\(panelId.uuidString.prefix(8)) reason=\(reason)")
        #endif
        session.relaySession.onPtyData = nil
        // End any in-flight turn as session_stopped so the task board is
        // not left holding an in_progress task for a pane that is going
        // away. Safe when already stopped.
        stopRemoteAgentForRebuild(
            session: session, panelId: panelId, cause: reason, streamRestarted: streamRestarted
        )
        session.teardown()
        let surfaceID = session.originSurface.surfaceID
        let isLocalDaemonSession = Self.isLocalSessionHost(session.originSpec)
        // Reopen promptly when the daemon still holds the session — the
        // poller would get there on its own schedule, this just asks now.
        // "Promptly" is for the healthy cases (a rewind is one or two
        // drops); a host that disconnects every fresh attach would turn
        // the kick into a destroy/recreate spin, so past a burst the
        // governor withholds it and the reopen falls back to the poller's
        // own cadence.
        let mayReopenNow = SessionHostPanes.noteAgentPaneDropped(surfaceID: surfaceID)
        // A team member whose agent this Mac's daemon runs is not a Project
        // surface, so the poller below never reopens it. The team rebuilds the
        // pane in place against the same surface; the old pane stays until the
        // new one is up, which keeps the layout.
        if isLocalDaemonSession,
           let member = TeamOrchestrator.shared.localDaemonAgentMember(panelID: panelId, surfaceID: surfaceID) {
            Task { @MainActor in
                if !mayReopenNow { try? await Task.sleep(for: SessionHostPanes.pollInterval) }
                let result = await TeamOrchestrator.shared.restartAgentPaneHard(
                    teamName: member.teamName,
                    agentName: member.agentName,
                    disambiguatePanelId: panelId,
                    keepDaemonAgent: true
                )
                if case .failure(let error) = result {
                    RemoteWorkLog.info("\(member.agentName)'s pane could not be reopened: \(error)")
                }
            }
            return
        }
        _ = closePanel(panelId, force: true)
        // WHICH daemon holds it decides who can bring it back, and only one
        // of the two answers is the poller's. `SessionHostPanes.reconcile()`
        // lists this Mac's own daemon socket and nothing else, so a surface
        // owned by a peer is never in its result — before this branch existed,
        // one rewind (which the comment above rightly calls a healthy case)
        // retired a peer-owned team member for good: pane gone, roster still
        // naming the closed panel, and the peer's `tm-agent-bridge` still
        // running with nothing left pointing at it. A peer's surface is
        // reattached by the team that owns the member, which is the only side
        // that knows the host, the instance, and the report wiring to restore.
        guard !isLocalDaemonSession else {
            guard mayReopenNow else {
                #if DEBUG
                dlog("peer.agentPane.drop.backoff surface reopen demoted to poller cadence")
                #endif
                return
            }
            Task { await SessionHostPanes.reconcile() }
            return
        }
        Task { @MainActor in
            // The governor means something different on this side. For a local
            // surface, withholding the kick costs nothing — the poller reopens
            // it on its own schedule anyway. A peer surface has no poller
            // behind it, so withholding would BE the permanent loss this
            // branch exists to prevent. The burst limit therefore buys a wait
            // instead of a give-up: same anti-spin effect, same eventual
            // reopen once the host settles.
            if !mayReopenNow {
                #if DEBUG
                dlog("peer.agentPane.drop.backoff peer reattach delayed one poll interval")
                #endif
                try? await Task.sleep(for: SessionHostPanes.pollInterval)
            }
            await TeamOrchestrator.shared.recoverPeerOwnedAgentPane(
                closedPanelID: panelId,
                surfaceID: surfaceID
            )
        }
    }

    /// Explicit Repair counterpart to the automatic drop path. It removes the
    /// unusable local consumer without recording a user dismissal, then waits
    /// for the team-scoped peer recovery to bind a fresh AgentPanel to the
    /// same durable surface.
    func repairRemoteAgentPane(panelId: UUID) async -> Bool {
        guard let session = remoteAgentPaneSessions.removeValue(forKey: panelId) else {
            return false
        }
        session.relaySession.onPtyData = nil
        stopRemoteAgentForRebuild(
            session: session, panelId: panelId, cause: "repair requested", streamRestarted: false
        )
        session.teardown()
        let surfaceID = session.originSurface.surfaceID
        _ = closePanel(panelId, force: true)
        return await TeamOrchestrator.shared.recoverPeerOwnedAgentPane(
            closedPanelID: panelId,
            surfaceID: surfaceID
        )
    }

    /// Close a pane whose host has confirmed the process is gone. Remove the
    /// binding before mutating `panels` so the generic user-close reconciler
    /// does not record a dismissal for a surface that no longer exists.
    func closeEndedRemoteAgentPane(panelId: UUID) {
        guard let session = remoteAgentPaneSessions.removeValue(forKey: panelId) else {
            _ = closePanel(panelId, force: true)
            return
        }
        session.relaySession.onPtyData = nil
        session.teardown()
        _ = closePanel(panelId, force: true)
    }

    /// Whether a pane session is held by THIS machine's daemon — the only
    /// surfaces `SessionHostPanes.reconcile()` can see, and therefore the only
    /// ones it can reopen.
    static func isLocalSessionHost(_ spec: PeerPaneHostSpec) -> Bool {
        guard case let .direct(sockPath) = spec else { return false }
        let daemonPath = TermMeshDaemon.shared.daemonPeerSocketPath
        guard !daemonPath.isEmpty, !sockPath.isEmpty else { return false }
        return (sockPath as NSString).standardizingPath
            == (daemonPath as NSString).standardizingPath
    }

    /// A closed agent pane must close its peer session. `TerminalPanel`
    /// does that in `close()`; `AgentPanel` has no transport of its own,
    /// so the workspace watches the panels map instead — every close
    /// funnel (tab close, pane close, workspace teardown paths that empty
    /// the map) converges here. Runs on every `panels` mutation and
    /// no-ops unless an agent binding lost its panel.
    private func reconcileRemoteAgentPaneSessions() {
        // Runs on every panels change: also forget how closed relay panes'
        // shells ended.
        if remotePaneExits.keys.contains(where: { panels[$0] == nil }) {
            remotePaneExits = remotePaneExits.filter { panels[$0.key] != nil }
        }
        guard !remoteAgentPaneSessions.isEmpty else { return }
        for (panelId, session) in remoteAgentPaneSessions where panels[panelId] == nil {
            // A tab detach is a move, not a close: the panel is parked in
            // `pendingDetachedSurfaces` on its way to another workspace,
            // and `detachSurface` re-keys the binding when it hands the
            // transfer out.
            if pendingDetachedSurfaces.values.contains(where: { $0.panelId == panelId }) {
                continue
            }
            remoteAgentPaneSessions.removeValue(forKey: panelId)
            let role = remoteAgentPaneBindingRoles.removeValue(forKey: panelId) ?? .owned
            // Same contract as TerminalPanel.close(): a close of a
            // session-host pane stays closed — the daemon still holds the
            // session, so without this the next pass reopens it. A linked
            // view is an extra one; closing it leaves the original's alone.
            if Self.remoteAgentPaneCloseDuties(role: role).notesDismissal {
                SessionHostPanes.noteClosedByUser(surfaceID: session.originSurface.surfaceID)
            }
            session.relaySession.onPtyData = nil
            session.teardown()
            #if DEBUG
            dlog("peer.agentPane.close panel=\(panelId.uuidString.prefix(8))")
            #endif
        }
    }

    func promoteRemotePane(panelID: UUID) {
        guard let panel = terminalPanel(for: panelID) else { return }
        panel.remotePaneLifetime = .keepAlive
        retrievalStore.promote(panelID: panelID)
    }

    /// Whether `target` may take a linked view of a remote pane from `source`.
    /// A mirror is left out: its layout belongs to the host it mirrors, so a
    /// pane added there would exist on this Mac only, and the mirror would
    /// stop matching the host it is meant to show.
    nonisolated static func acceptsLinkedRemotePane(isSource: Bool, isPeerMirror: Bool) -> Bool {
        !isSource && !isPeerMirror
    }

    /// The workspaces in `candidates` that may take a linked view of a remote
    /// pane from this workspace.
    func remotePaneLinkTargets(among candidates: [Workspace]) -> [Workspace] {
        candidates.filter {
            Self.acceptsLinkedRemotePane(isSource: $0 === self, isPeerMirror: $0.isPeerMirror)
        }
    }

    /// What closing a remote agent pane, or its agent exiting, does beyond
    /// the pane. Only the view that holds the surface (`.owned`) records the
    /// close so the session-host poller does not reopen it, and retires an
    /// ended peer-owned team agent. A `.linked` view is an extra view of the
    /// same surface, so it does neither.
    nonisolated static func remoteAgentPaneCloseDuties(
        role: PaneBindingRole
    ) -> (notesDismissal: Bool, retiresEndedAgent: Bool) {
        role == .owned ? (true, true) : (false, false)
    }

    /// Open another view of a remote pane's surface in `targetWorkspace`.
    /// Returns the new panel's id, or nil when the target cannot take one or
    /// the attach failed (the error is shown in the sidebar).
    @discardableResult
    func linkRemotePane(panelID: UUID, to targetWorkspace: Workspace, focus: Bool = true) async -> UUID? {
        guard Self.acceptsLinkedRemotePane(
                  isSource: targetWorkspace === self,
                  isPeerMirror: targetWorkspace.isPeerMirror
              )
        else { return nil }
        if panels[panelID] is AgentPanel, let sourceSession = remoteAgentPaneSessions[panelID] {
            do {
                let linkedSession = try await PeerPaneSession.attach(
                    lease: sourceSession.lease,
                    surface: sourceSession.originSurface,
                    title: sourceSession.surfaceTitle,
                    spec: sourceSession.originSpec,
                    manualIO: RelayManualIO.isEnabled
                )
                guard let panel = targetWorkspace.openRemoteAgentPane(
                    session: linkedSession,
                    focus: focus,
                    bindingRole: .linked
                ) else {
                    linkedSession.teardown()
                    return nil
                }
                return panel.id
            } catch {
                retrievalStore.errorMessage = error.localizedDescription
                return nil
            }
        }
        guard let panel = terminalPanel(for: panelID),
              let sourceSession = panel.peerPaneSession else { return nil }
        promoteRemotePane(panelID: panelID)
        do {
            let linkedSession = try await PeerPaneSession.attach(
                lease: sourceSession.lease,
                surface: sourceSession.originSurface,
                title: sourceSession.surfaceTitle,
                spec: sourceSession.originSpec,
                manualIO: RelayManualIO.isEnabled
            )
            guard let linked = targetWorkspace.openRemotePane(
                session: linkedSession,
                focus: focus,
                lifetime: .keepAlive,
                bindingRole: .linked
            ) else {
                linkedSession.teardown()
                return nil
            }
            return linked.id
        } catch {
            retrievalStore.errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Ask the host where this pane's shell currently is.
    ///
    /// The host reads it from the OS, so it is right even for a shell with no
    /// shell integration — and it is the only source available, since a
    /// terminal drops a remote shell's own OSC 7 report as untrusted.
    ///
    /// Costs a short-lived connection to the host, so this is for moments of
    /// intent (opening the binding sheet), not for anything that repeats.
    enum RemotePaneLocationRefreshReason {
        case focused
        case attached
        /// The titlebar is showing this pane. It redraws on its own tick and
        /// whenever the pane retitles, so only the pane on screen is asked
        /// about, however many remote panes keep retitling themselves.
        case shownInTitlebar

        /// Each query opens a host connection, and an agent CLI retitles its
        /// pane every second. Focus and attach are rare and want the answer
        /// now.
        var minimumInterval: Duration {
            switch self {
            case .focused, .attached: .zero
            case .shownInTitlebar: .seconds(5)
            }
        }
    }

    func recordRemotePaneLocation(panelId: UUID, directory: String, branch: String) {
        let location = RemotePaneLocation(directory: directory, branch: branch)
        guard remotePaneLocations[panelId] != location else { return }
#if DEBUG
        dlog(
            "remote.location panel=\(panelId.uuidString.prefix(8)) " +
            "dir=\(directory.isEmpty ? "-" : directory) branch=\(branch.isEmpty ? "-" : branch)"
        )
#endif
        remotePaneLocations[panelId] = location
        NotificationCenter.default.post(name: .remotePaneLocationDidChange, object: self)
    }

    func forgetRemotePaneLocation(panelId: UUID) {
        remotePaneLocations.removeValue(forKey: panelId)
        remotePaneLocationRefreshes.removeValue(forKey: panelId)?.cancel()
        remotePaneLocationRefreshAgain.remove(panelId)
        remotePaneLocationLastQuery.removeValue(forKey: panelId)
    }

    /// Re-reads where a remote pane's shell is. One query per pane at a time:
    /// a request that arrives while one runs is folded into a single rerun.
    /// A host that stops answering ends the query through the read timeout
    /// of `PeerRelaySession.connectAndList`.
    func scheduleRemotePaneLocationRefresh(panelId: UUID, reason: RemotePaneLocationRefreshReason) {
        guard (panels[panelId] as? TerminalPanel)?.peerPaneSession != nil else { return }
        if remotePaneLocationRefreshes[panelId] != nil {
            remotePaneLocationRefreshAgain.insert(panelId)
            return
        }
        let delay: Duration = {
            guard let last = remotePaneLocationLastQuery[panelId] else { return .zero }
            let remaining = reason.minimumInterval - (ContinuousClock.now - last)
            return remaining > .zero ? remaining : .zero
        }()
        remotePaneLocationRefreshes[panelId] = Task { @MainActor [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            await self.queryRemotePaneLocation(panelId: panelId)
            guard !Task.isCancelled else { return }
            self.remotePaneLocationRefreshes[panelId] = nil
            if self.remotePaneLocationRefreshAgain.remove(panelId) != nil {
                self.scheduleRemotePaneLocationRefresh(panelId: panelId, reason: .shownInTitlebar)
            }
        }
    }

    private func queryRemotePaneLocation(panelId: UUID) async {
        guard let session = (panels[panelId] as? TerminalPanel)?.peerPaneSession else { return }
        remotePaneLocationLastQuery[panelId] = .now
        let wanted = session.originSurface.surfaceID
        do {
            let surfaces = try await PeerPaneSession.listSurfaces(on: session.lease)
            guard !Task.isCancelled, panels[panelId] != nil,
                  let match = surfaces.first(where: { $0.surfaceID == wanted }) else { return }
            recordRemotePaneLocation(panelId: panelId, directory: match.cwd, branch: match.branch)
        } catch {
            RemoteWorkLog.debug("location lookup for panel \(panelId.uuidString.prefix(8)) failed: \(error.localizedDescription)")
        }
    }

    func terminateRemotePane(panelID: UUID) async {
        guard let panel = terminalPanel(for: panelID),
              let session = panel.peerPaneSession else { return }
        do {
            try await session.relaySession.requestRemoteClose()
            _ = closePanel(panelID, force: true)
        } catch {
            retrievalStore.errorMessage = error.localizedDescription
        }
    }

    private static func remotePaneID(from data: Data) -> RemotePaneID {
        let bytes = Array(data.prefix(16))
        guard bytes.count == 16 else { return RemotePaneID() }
        let uuid = UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
        return RemotePaneID(rawValue: uuid)
    }

    // MARK: - Flash/Notification Support

    func triggerFocusFlash(panelId: UUID) {
        panels[panelId]?.triggerFlash()
    }

    func triggerNotificationFocusFlash(
        panelId: UUID,
        requiresSplit: Bool = false,
        shouldFocus: Bool = true
    ) {
        guard let terminalPanel = terminalPanel(for: panelId) else { return }
        if shouldFocus {
            focusPanel(panelId)
        }
        let isSplit = bonsplitController.allPaneIds.count > 1 || panels.count > 1
        if requiresSplit && !isSplit {
            return
        }
        terminalPanel.triggerFlash()
    }

    func triggerDebugFlash(panelId: UUID) {
        triggerNotificationFocusFlash(panelId: panelId, requiresSplit: false, shouldFocus: true)
    }

    // MARK: - Portal Lifecycle

    /// Hide all terminal portal views for this workspace.
    /// Called before the workspace is unmounted to prevent portal-hosted terminal
    /// views from covering browser panes in the newly selected workspace.
    func hideAllTerminalPortalViews() {
        for panel in panels.values {
            guard let terminal = panel as? TerminalPanel else { continue }
            terminal.hostedView.setVisibleInUI(false)
            TerminalWindowPortalRegistry.hideHostedView(terminal.hostedView)
        }
    }

    // MARK: - Utility

    /// Create a new terminal panel (used when replacing the last panel)
    @discardableResult
    func createReplacementTerminalPanel() -> TerminalPanel {
        let inheritedConfig = inheritedTerminalConfig(
            preferredPanelId: focusedPanelId,
            inPane: bonsplitController.focusedPaneId
        )
        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_TAB,
            configTemplate: inheritedConfig,
            portOrdinal: portOrdinal
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        // Create tab in bonsplit
        if let newTabId = bonsplitController.createTab(
            title: newPanel.displayTitle,
            icon: newPanel.displayIcon,
            kind: SurfaceKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false
        ) {
            surfaceIdToPanelId[newTabId] = newPanel.id
        }

        return newPanel
    }

    /// Check if any panel needs close confirmation
    func needsConfirmClose() -> Bool {
        for panel in panels.values {
            if let terminalPanel = panel as? TerminalPanel,
               terminalPanel.needsConfirmClose() {
                return true
            }
        }
        return false
    }

    func reconcileFocusState() {
        guard !isReconcilingFocusState else { return }
        isReconcilingFocusState = true
        defer { isReconcilingFocusState = false }

        // Source of truth: bonsplit focused pane + selected tab.
        // AppKit first responder must converge to this model state, not the other way around.
        var targetPanelId: UUID?

        if let focusedPane = bonsplitController.focusedPaneId,
           let focusedTab = bonsplitController.selectedTab(inPane: focusedPane),
           let mappedPanelId = panelIdFromSurfaceId(focusedTab.id),
           panels[mappedPanelId] != nil {
            targetPanelId = mappedPanelId
        } else {
            for pane in bonsplitController.allPaneIds {
                guard let selectedTab = bonsplitController.selectedTab(inPane: pane),
                      let mappedPanelId = panelIdFromSurfaceId(selectedTab.id),
                      panels[mappedPanelId] != nil else { continue }
                bonsplitController.focusPane(pane)
                bonsplitController.selectTab(selectedTab.id)
                targetPanelId = mappedPanelId
                break
            }
        }

        if targetPanelId == nil, let fallbackPanelId = panels.keys.first {
            targetPanelId = fallbackPanelId
            if let fallbackTabId = surfaceIdFromPanelId(fallbackPanelId),
               let fallbackPane = bonsplitController.allPaneIds.first(where: { paneId in
                   bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == fallbackTabId })
               }) {
                bonsplitController.focusPane(fallbackPane)
                bonsplitController.selectTab(fallbackTabId)
            }
        }

        guard let targetPanelId, let targetPanel = panels[targetPanelId] else { return }

        for (panelId, panel) in panels where panelId != targetPanelId {
            panel.unfocus()
        }

        targetPanel.focus()
        if let dir = panelDirectories[targetPanelId] {
            currentDirectory = dir
        }
        gitBranch = panelGitBranches[targetPanelId]
    }

    /// Reconcile focus/first-responder convergence.
    /// Coalesce to the next main-queue turn so bonsplit selection/pane mutations settle first.
    func scheduleFocusReconcile() {
        guard !focusReconcileScheduled else { return }
        focusReconcileScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.focusReconcileScheduled = false
            self.reconcileFocusState()
        }
    }

    /// Reconcile remaining terminal view geometries after split topology changes.
    /// This keeps AppKit bounds and Ghostty surface sizes in sync in the next runloop turn.
    func scheduleTerminalGeometryReconcile(reattachViews: Bool = true) {
        // A structural request must win if it is coalesced with a geometry-only
        // callback in the same runloop turn. Split/close recovery still needs
        // SwiftUI to revisit the portal binding; ordinary size changes do not.
        geometryReconcileNeedsViewReattach = Self.coalescedViewReattachRequirement(
            pending: geometryReconcileNeedsViewReattach,
            requested: reattachViews
        )
        guard !geometryReconcileScheduled else { return }
        geometryReconcileScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.geometryReconcileScheduled = false
            let reattachViews = self.geometryReconcileNeedsViewReattach
            self.geometryReconcileNeedsViewReattach = false

            for panel in self.panels.values {
                guard let terminalPanel = panel as? TerminalPanel else { continue }
                if reattachViews {
                    terminalPanel.requestViewReattach()
                }
                terminalPanel.hostedView.reconcileGeometryNow()
                terminalPanel.surface.forceRefresh()
            }
        }
    }

    nonisolated static func coalescedViewReattachRequirement(
        pending: Bool,
        requested: Bool
    ) -> Bool {
        pending || requested
    }

    func closeTabs(_ tabIds: [TabID], skipPinned: Bool = true) {
        for tabId in tabIds {
            if skipPinned,
               let panelId = panelIdFromSurfaceId(tabId),
               pinnedPanelIds.contains(panelId) {
                continue
            }
            _ = bonsplitController.closeTab(tabId)
        }
    }

    func tabIdsToLeft(of anchorTabId: TabID, inPane paneId: PaneID) -> [TabID] {
        let tabs = bonsplitController.tabs(inPane: paneId)
        guard let index = tabs.firstIndex(where: { $0.id == anchorTabId }) else { return [] }
        return Array(tabs.prefix(index).map(\.id))
    }

    func tabIdsToRight(of anchorTabId: TabID, inPane paneId: PaneID) -> [TabID] {
        let tabs = bonsplitController.tabs(inPane: paneId)
        guard let index = tabs.firstIndex(where: { $0.id == anchorTabId }),
              index + 1 < tabs.count else { return [] }
        return Array(tabs.suffix(from: index + 1).map(\.id))
    }

    func tabIdsToCloseOthers(of anchorTabId: TabID, inPane paneId: PaneID) -> [TabID] {
        bonsplitController.tabs(inPane: paneId)
            .map(\.id)
            .filter { $0 != anchorTabId }
    }

    func createTerminalToRight(of anchorTabId: TabID, inPane paneId: PaneID) {
        let targetIndex = insertionIndexToRight(of: anchorTabId, inPane: paneId)
        if DaemonOwnedPanes.applies(to: self) {
            DaemonOwnedPanes.openTab(in: self, pane: paneId, at: targetIndex)
            return
        }
        guard let newPanel = newTerminalSurface(inPane: paneId, focus: true) else { return }
        _ = reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
    }

    func createBrowserToRight(of anchorTabId: TabID, inPane paneId: PaneID, url: URL? = nil) {
        let targetIndex = insertionIndexToRight(of: anchorTabId, inPane: paneId)
        guard let newPanel = newBrowserSurface(inPane: paneId, url: url, focus: true) else { return }
        _ = reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
    }

    func duplicateBrowserToRight(anchorTabId: TabID, inPane paneId: PaneID) {
        guard let panelId = panelIdFromSurfaceId(anchorTabId),
              let browser = browserPanel(for: panelId) else { return }
        createBrowserToRight(of: anchorTabId, inPane: paneId, url: browser.currentURL)
    }

    func promptRenamePanel(tabId: TabID) {
        guard let panelId = panelIdFromSurfaceId(tabId),
              let panel = panels[panelId] else { return }

        let alert = NSAlert()
        alert.messageText = "Rename Tab"
        alert.informativeText = "Enter a custom name for this tab."
        let currentTitle = panelCustomTitles[panelId] ?? panelTitles[panelId] ?? panel.displayTitle
        let input = NSTextField(string: currentTitle)
        input.placeholderString = "Tab name"
        input.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        alert.accessoryView = input
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let alertWindow = alert.window
        alertWindow.initialFirstResponder = input
        DispatchQueue.main.async {
            alertWindow.makeFirstResponder(input)
            input.selectText(nil)
        }
        alert.presentAsSheet { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.setPanelCustomTitle(panelId: panelId, title: input.stringValue)
        }
    }

    isolated deinit {
        #if DEBUG
        dlog("deinit \(Self.self)")
        #endif
        let panelsToClose = panels.values.map { $0 }
        // Agent panes: their peer sessions live on the workspace, not the
        // panel (see `remoteAgentPaneSessions`), so a workspace torn down
        // with panes still in it must close them here — AgentPanel.close()
        // only stops the AgentSession.
        let agentSessionsToClose = remoteAgentPaneSessions.map { panelId, session in
            (
                session: session,
                notesDismissal: Self.remoteAgentPaneCloseDuties(
                    role: remoteAgentPaneBindingRoles[panelId] ?? .owned
                ).notesDismissal
            )
        }
        Task { @MainActor in
            panelsToClose.forEach { $0.close() }
            for (session, notesDismissal) in agentSessionsToClose {
                // The dismissal too, symmetric with `TerminalPanel.close()`:
                // closing the window closed these panes, and without the
                // record the poller resurrects them in the next workspace
                // fifteen seconds later. Not for a linked extra view.
                if notesDismissal {
                    SessionHostPanes.noteClosedByUser(
                        surfaceID: session.originSurface.surfaceID
                    )
                }
                session.relaySession.onPtyData = nil
                session.teardown()
            }
        }
    }
}
