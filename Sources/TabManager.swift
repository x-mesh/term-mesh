import AppKit
import SwiftUI
import Foundation
import Bonsplit
import CoreVideo
import Combine
import os

@MainActor
@Observable
class TabManager {
    /// Injected daemon service.
    let daemon: any DaemonService
    /// Injected notification service.
    let notifications: any NotificationService

    var tabs: [Workspace] = []
    private(set) var isWorkspaceCycleHot: Bool = false

    /// Workspaces held in the mounted set only so their Ghostty surfaces come
    /// into existence.
    ///
    /// A workspace made over the peer protocol is deliberately not selected —
    /// creating one carries no focus intent. But a workspace nobody selects is
    /// never mounted, an unmounted pane has no view, and `createSurface` needs
    /// a view inside a window. The pane then stays unrealized, and
    /// `translateBonsplitNode` drops an unrealized pane from the layout the
    /// asking machine reads. From over there it looks like an empty workspace,
    /// which is exactly the shape of "could not prepare the project workspace".
    ///
    /// Pinning mounts it the way a retiring workspace is mounted during
    /// handoff: present in the view tree, opacity ~0, hit-testing off. Nothing
    /// is shown and no focus moves. Once the surface exists it outlives the
    /// mount — only `panel.close()` frees it — so the pin is released as soon
    /// as it has done its job.
    private(set) var surfaceRealizationPins: Set<UUID> = []
    @ObservationIgnored private var surfaceRealizationPinCounts: [UUID: Int] = [:]

    /// Titlebar progress bar state. Set to non-nil to show, nil to hide.
    var titlebarProgress: TitlebarProgress?

    /// Global monotonically increasing counter for TERMMESH_PORT ordinal assignment.
    /// Static so port ranges don't overlap across multiple windows (each window has its own TabManager).
    private static var nextPortOrdinal: Int = 0
    var selectedTabId: UUID? {
        didSet {
            guard selectedTabId != oldValue else { return }
            sentryBreadcrumb("workspace.switch", data: [
                "tabCount": tabs.count
            ])
            // Titlebar accent tracks the focused pane of the newly
            // selected workspace (remote pane → host gradient).
            PeerTitlebarAccentController.refresh()
            let previousTabId = oldValue
            if let previousTabId,
               let previousPanelId = focusedPanelId(for: previousTabId) {
                lastFocusedPanelByTab[previousTabId] = previousPanelId
            }
            if !isNavigatingHistory, let selectedTabId {
                recordTabInHistory(selectedTabId)
            }
#if DEBUG
            let switchId = debugWorkspaceSwitchId
            let switchDtMs = debugWorkspaceSwitchStartTime > 0
                ? (CACurrentMediaTime() - debugWorkspaceSwitchStartTime) * 1000
                : 0
            dlog(
                "ws.select.didSet id=\(switchId) from=\(Self.debugShortWorkspaceId(previousTabId)) " +
                "to=\(Self.debugShortWorkspaceId(selectedTabId)) dt=\(Self.debugMsText(switchDtMs))"
            )
#endif
            selectionSideEffectsGeneration &+= 1
            let generation = selectionSideEffectsGeneration
            selectionSideEffectWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, self.selectionSideEffectsGeneration == generation else { return }
                self.focusSelectedTabPanel(previousTabId: previousTabId)
                self.updateWindowTitleForSelectedTab()
                if let selectedTabId = self.selectedTabId {
                    self.markFocusedPanelReadIfActive(tabId: selectedTabId)
                }
#if DEBUG
                let dtMs = self.debugWorkspaceSwitchStartTime > 0
                    ? (CACurrentMediaTime() - self.debugWorkspaceSwitchStartTime) * 1000
                    : 0
                dlog(
                    "ws.select.asyncDone id=\(self.debugWorkspaceSwitchId) dt=\(Self.debugMsText(dtMs)) " +
                    "selected=\(Self.debugShortWorkspaceId(self.selectedTabId))"
                )
#endif
            }
            selectionSideEffectWorkItem = workItem
            DispatchQueue.main.async(execute: workItem)
        }
    }
    // Everything below is bookkeeping no view body reads. Under `@Observable`
    // every stored property would otherwise become an invalidation source, and
    // `pendingPanelTitleUpdates` alone is written at the coalescer's 30Hz.
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Set while `restoreSession` rebuilds a saved order, so `addWorkspace`
    /// appends rather than consulting the new-workspace placement preference.
    @ObservationIgnored private var appendsInOrder = false
    @ObservationIgnored private var suppressFocusFlash = false
    @ObservationIgnored private var lastFocusedPanelByTab: [UUID: UUID] = [:]
    private struct PanelTitleUpdateKey: Hashable {
        let tabId: UUID
        let panelId: UUID
    }
    @ObservationIgnored private var pendingPanelTitleUpdates: [PanelTitleUpdateKey: String] = [:]
    @ObservationIgnored private var lastReceivedPanelTitles: [PanelTitleUpdateKey: String] = [:]
    /// Terminal programs can rewrite their title on every rendered chunk. The
    /// title is display metadata, so publishing the latest value at 4Hz keeps
    /// it responsive without waking the SwiftUI workspace graph at frame rate.
    @ObservationIgnored private let panelTitleUpdateCoalescer = NotificationBurstCoalescer(delay: 0.25)
    var recentlyClosedBrowsers = RecentlyClosedBrowserStack(capacity: 20)

    // Recent tab history for back/forward navigation (like browser history)
    @ObservationIgnored private var tabHistory: [UUID] = []
    @ObservationIgnored private var historyIndex: Int = -1
    @ObservationIgnored private var isNavigatingHistory = false
    @ObservationIgnored private let maxHistorySize = 50
    @ObservationIgnored private var selectionSideEffectsGeneration: UInt64 = 0
    @ObservationIgnored private var selectionSideEffectWorkItem: DispatchWorkItem?
    @ObservationIgnored private var workspaceCycleGeneration: UInt64 = 0
    @ObservationIgnored private var workspaceCycleCooldownTask: Task<Void, Never>?
    @ObservationIgnored private var pendingWorkspaceUnfocusTarget: (tabId: UUID, panelId: UUID)?
    private struct CloseConfirmationKey: Hashable {
        let workspaceID: UUID
        let panelID: UUID
    }
    /// A modal confirmation owns its pane until it resolves. Repeated Cmd+W
    /// and runtime close callbacks must not slip around the sheet and close the
    /// process the sheet is asking about.
    @ObservationIgnored private var closeConfirmationsInFlight: Set<CloseConfirmationKey> = []
    @ObservationIgnored private let persistsSessionState: Bool
    @ObservationIgnored private let isLaunchWindow: Bool
#if DEBUG
    @ObservationIgnored private var debugWorkspaceSwitchCounter: UInt64 = 0
    @ObservationIgnored private var debugWorkspaceSwitchId: UInt64 = 0
    @ObservationIgnored private var debugWorkspaceSwitchStartTime: CFTimeInterval = 0
#endif

#if DEBUG
    @ObservationIgnored var didSetupSplitCloseRightUITest = false
    @ObservationIgnored var didSetupUITestFocusShortcuts = false
    @ObservationIgnored var didSetupChildExitSplitUITest = false
    @ObservationIgnored var didSetupChildExitKeyboardUITest = false
    @ObservationIgnored var uiTestCancellables = Set<AnyCancellable>()
#endif

    init(
        initialWorkingDirectory: String? = nil,
        restoreSavedSession: Bool = false,
        restoringWindow: (session: SavedSessionState, index: Int)? = nil,
        persistsSessionState: Bool = true,
        daemon: (any DaemonService)? = nil,
        notifications: (any NotificationService)? = nil
    ) {
        self.persistsSessionState = persistsSessionState
        self.isLaunchWindow = restoreSavedSession
        self.daemon = daemon ?? TermMeshDaemon.shared
        self.notifications = notifications ?? TerminalNotificationStore.shared
        // Session restore: only the primary window (created by TermMeshApp at launch)
        // opts into restoring the saved session. Secondary windows opened via
        // AppDelegate.createMainWindow intentionally start with a fresh workspace so
        // they don't duplicate the primary window's workspaces.
        // An isolated e2e run restores regardless of the machine's preference:
        // the runner host may have session restore turned off, and a test that
        // silently skipped the restore would pass without asserting anything.
        let restoresSession = SessionRestoreSettings.mode() == .always
            || SessionRestoreSettings.stateDirectoryOverride() != nil
        if let restoringWindow {
            restoreSession(restoringWindow.session, window: restoringWindow.index, isLaunch: false)
            if tabs.isEmpty { addUserWorkspace(workingDirectory: initialWorkingDirectory) }
        } else if initialWorkingDirectory == nil,
           restoreSavedSession,
           restoresSession,
           let saved = Self.loadSavedSession() {
            restoreLaunchSession(saved)
        } else {
            addUserWorkspace(workingDirectory: initialWorkingDirectory)
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidSetTitle,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                guard let tabId = notification.userInfo?[GhosttyNotificationKey.tabId] as? UUID else { return }
                guard let surfaceId = notification.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID else { return }
                guard let title = notification.userInfo?[GhosttyNotificationKey.title] as? String else { return }
                enqueuePanelTitleUpdate(tabId: tabId, panelId: surfaceId, title: title)
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { [weak self] in
                self?.flushPendingPanelTitleUpdates()
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .termMeshBroadcastIMEText,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self = self,
                      let text = notification.userInfo?["text"] as? String else { return }
                self.broadcastIMEText(text)
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .termMeshStopAllAgents,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let count = MainActor.assumeIsolated {
                TeamOrchestrator.shared.interruptAllTeams(tabManager: self)
            }
            #if DEBUG
            dlog("[stopAllAgents] interrupted \(count) agents via IME bar")
            #endif
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                guard let tabId = notification.userInfo?[GhosttyNotificationKey.tabId] as? UUID else { return }
                guard let surfaceId = notification.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID else { return }
                markPanelReadOnFocusIfActive(tabId: tabId, panelId: surfaceId)
            }
        })

#if DEBUG
        setupUITestFocusShortcutsIfNeeded()
        setupSplitCloseRightUITestIfNeeded()
        setupChildExitSplitUITestIfNeeded()
        setupChildExitKeyboardUITestIfNeeded()
#endif

        // Periodic session save for crash-safety (every 30s). XCTest app hosts
        // opt out so their blank workspace cannot replace the user's session.
        if persistsSessionState {
            joinSessionWriters()
        }
    }

    deinit {
        selectionSideEffectWorkItem?.cancel()
        workspaceCycleCooldownTask?.cancel()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private struct SessionWriter {
        weak var manager: TabManager?
    }

    /// Every main window has its own manager, and all of them share one
    /// session file. Each used to save only its own workspaces on its own 30s
    /// timer, so whichever window saved last erased the others: across an
    /// update, a background window's autosave landed 155ms after the update
    /// checkpoint, and the relaunch restored that window's 3 panes instead of
    /// the 5 the checkpoint held. Every save now writes all live windows.
    private static var sessionWriters: [SessionWriter] = []
    private static var periodicSessionSaveTimer: DispatchSourceTimer?
    /// Set once the launch window joins. Until then no other manager joins:
    /// an XCTest host's launch window opts out, and the managers its tests
    /// build must not write the user's session file either.
    private(set) static var sessionPersistenceEnabled = false

    static var liveSessionWriters: [TabManager] {
        sessionWriters.removeAll { $0.manager == nil }
        return sessionWriters.compactMap(\.manager)
    }

    var isSessionWriter: Bool {
        Self.liveSessionWriters.contains { $0 === self }
    }

    func joinSessionWriters() {
        guard persistsSessionState,
              isLaunchWindow || Self.sessionPersistenceEnabled,
              !isSessionWriter
        else { return }
        Self.sessionWriters.append(SessionWriter(manager: self))
        Self.sessionPersistenceEnabled = true
        Self.startPeriodicSessionSave()
    }

    /// A closed window's workspaces leave the session with the next save of
    /// a window still open, made here at once. Closing the last window
    /// leaves the file as it was.
    func leaveSessionWriters() {
        guard isSessionWriter else { return }
        sessionSaveWorkItem?.cancel()
        Self.sessionWriters.removeAll { $0.manager == nil || $0.manager === self }
        Self.liveSessionWriters.first?.saveSessionState()
    }

    private static func startPeriodicSessionSave() {
        guard periodicSessionSaveTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler {
            MainActor.assumeIsolated {
                liveSessionWriters.first?.saveSessionState()
            }
        }
        timer.resume()
        periodicSessionSaveTimer = timer
    }

    static func combinedSessionState(
        of writers: [TabManager],
        selectingFrom active: TabManager?,
        windowFrame: (TabManager) -> SavedWindowFrame? = { _ in nil }
    ) -> SavedSessionState {
        let parts = writers.map { $0.savedSessionState() }
        var seen = Set<UUID>()
        let workspaces = parts.enumerated().flatMap { index, part in
            part.workspaces.map { $0.placed(inWindow: index) }
        }.filter { saved in
            guard let id = saved.id else { return true }
            return seen.insert(id).inserted
        }
        let windows = zip(writers, parts).map { writer, part in
            SavedWindowState(frame: windowFrame(writer), selectedWorkspaceID: part.selectedWorkspaceID)
        }
        let activePart = active.flatMap { active in
            writers.firstIndex { $0 === active }.map { parts[$0] }
        }
        let selectedID = activePart?.selectedWorkspaceID
            ?? parts.lazy.compactMap(\.selectedWorkspaceID).first
        let selectedIndex = selectedID.flatMap { id in
            workspaces.firstIndex { $0.id == id }
        }
        return SavedSessionState(
            version: 2,
            workspaces: workspaces,
            selectedIndex: selectedIndex,
            windowFrame: nil,
            selectedWorkspaceID: selectedIndex.flatMap { workspaces[$0].id },
            windows: windows
        )
    }

    /// `nil` when no window persists, so nothing replaces the file with an
    /// empty session, and while the launch window still holds windows to
    /// reopen: a save then would write only the launch window's workspaces.
    private static func persistedSessionState() -> SavedSessionState? {
        let writers = liveSessionWriters
        guard !writers.isEmpty,
              !writers.contains(where: \.holdsSavesForWindowRestore)
        else { return nil }
        let app = AppDelegate.shared
        return combinedSessionState(
            of: writers,
            selectingFrom: app?.tabManager,
            windowFrame: { app?.savedWindowFrame(for: $0) }
        )
    }

    private func wireClosedBrowserTracking(for workspace: Workspace) {
        workspace.onClosedBrowserPanel = { [weak self] snapshot in
            self?.recentlyClosedBrowsers.push(snapshot)
        }
    }

    private func unwireClosedBrowserTracking(for workspace: Workspace) {
        workspace.onClosedBrowserPanel = nil
    }

    var selectedWorkspace: Workspace? {
        guard let selectedTabId else { return nil }
        return tabs.first(where: { $0.id == selectedTabId })
    }

    // Keep selectedTab as convenience alias
    var selectedTab: Workspace? { selectedWorkspace }

    // MARK: - Surface/Panel Compatibility Layer

    /// Returns the focused terminal surface for the selected workspace
    var selectedSurface: TerminalSurface? {
        selectedWorkspace?.focusedTerminalPanel?.surface
    }

    /// Returns the focused panel's terminal panel (if it is a terminal)
    var selectedTerminalPanel: TerminalPanel? {
        selectedWorkspace?.focusedTerminalPanel
    }

    var isFindVisible: Bool {
        selectedTerminalPanel?.searchState != nil
    }

    var canUseSelectionForFind: Bool {
        selectedTerminalPanel?.hasSelection() == true
    }

    /// Hard recovery for a blank/stuck focused terminal: rebuild its renderer's swap
    /// chain + IOSurface in place (PTY, terminal state, and scrollback untouched), then
    /// poke a refresh so the rebuilt target presents a frame without a focus change.
    @discardableResult
    func rebuildFocusedTerminalRenderer() -> Bool {
        guard let panel = selectedTerminalPanel else { return false }
        let accepted = panel.surface.rebuildRenderer()
        if accepted { panel.surface.forceRefresh() }
        return accepted
    }

    func startSearch() {
        guard let panel = selectedTerminalPanel else { return }
        if panel.searchState == nil {
            panel.searchState = TerminalSurface.SearchState()
        }
        NSLog("Find: startSearch workspace=%@ panel=%@", panel.workspaceId.uuidString, panel.id.uuidString)
        NotificationCenter.default.post(name: .ghosttySearchFocus, object: panel.surface)
        _ = panel.performBindingAction("start_search")
    }

    func searchSelection() {
        guard let panel = selectedTerminalPanel else { return }
        if panel.searchState == nil {
            panel.searchState = TerminalSurface.SearchState()
        }
        NSLog("Find: searchSelection workspace=%@ panel=%@", panel.workspaceId.uuidString, panel.id.uuidString)
        NotificationCenter.default.post(name: .ghosttySearchFocus, object: panel.surface)
        _ = panel.performBindingAction("search_selection")
    }

    func findNext() {
        _ = selectedTerminalPanel?.performBindingAction("search:next")
    }

    func findPrevious() {
        _ = selectedTerminalPanel?.performBindingAction("search:previous")
    }

    func hideFind() {
        selectedTerminalPanel?.searchState = nil
    }

    func toggleIMEInputBar() {
        guard let panel = selectedTerminalPanel else { return }
        var userInfo: [String: Any]?
        if let cwd = selectedWorkspace?.currentDirectory, !cwd.isEmpty {
            userInfo = ["workingDirectory": cwd]
        }
        NotificationCenter.default.post(name: .termMeshToggleIMEInputBar, object: panel.surface, userInfo: userInfo)
    }

    func broadcastIMEText(_ text: String) {
        guard let workspace = selectedWorkspace else { return }
        // Send text + Enter to all terminal panes for immediate execution
        let textWithReturn = text + "\r"
        for panel in workspace.panels.values {
            guard let terminalPanel = panel as? TerminalPanel else { continue }
            terminalPanel.sendText(textWithReturn)
        }
    }

    /// Hold `id` in the mounted set until its panes have surfaces.
    ///
    /// See `surfaceRealizationPins`. Each call acquires one lease; callers must
    /// release exactly the lease they acquired.
    func pinWorkspaceForSurfaceRealization(_ id: UUID) {
        let count = surfaceRealizationPinCounts[id, default: 0]
        surfaceRealizationPinCounts[id] = count + 1
        if count == 0 { surfaceRealizationPins.insert(id) }
    }

    /// Release a realization pin. Safe to call for an id that was never
    /// pinned — the caller's timeout and its success path both end here.
    func unpinWorkspaceForSurfaceRealization(_ id: UUID) {
        guard let count = surfaceRealizationPinCounts[id] else { return }
        if count > 1 {
            surfaceRealizationPinCounts[id] = count - 1
        } else {
            surfaceRealizationPinCounts.removeValue(forKey: id)
            surfaceRealizationPins.remove(id)
        }
    }

    /// Whether `id` now holds a pane the peer protocol would actually report.
    ///
    /// This is the pin's exit condition, so it must match what
    /// `translateBonsplitNode` accepts rather than merely "a surface exists".
    /// A remote-origin pane owns a surface and is still never reported — a
    /// looser test here would drop the mount while the asking machine still
    /// sees an empty workspace, which is the failure the pin exists to
    /// prevent. A workspace with no such pane answers false: there is nothing
    /// to release yet.
    func workspaceHasReportablePane(_ id: UUID) -> Bool {
        guard let workspace = tabs.first(where: { $0.id == id }) else { return false }
        return workspace.panels.values.contains { panel in
            guard let terminal = panel as? TerminalPanel else { return false }
            return !terminal.isRemoteOrigin && terminal.surface.surface != nil
        }
    }

    @discardableResult
    func addWorkspace(workingDirectory overrideWorkingDirectory: String? = nil, select: Bool = true, command: String? = nil, environment: [String: String] = [:], manualIO: RelayManualIO? = nil, id: UUID? = nil) -> Workspace {
        sentryBreadcrumb("workspace.create", data: ["tabCount": tabs.count + 1])
        let workingDirectory = normalizedWorkingDirectory(overrideWorkingDirectory) ?? preferredWorkingDirectoryForNewTab()

        // term-mesh: Worktree sandbox setup runs asynchronously to avoid blocking
        // the main thread with daemon RPC calls (up to 5s timeout each).
        // findGitRoot is local FS only (fast), but createWorktreeWithError does RPC.
        let worktreeEnabled = daemon.worktreeEnabled
        let worktreeCwd = workingDirectory

        let inheritedConfig = inheritedTerminalConfigForNewWorkspace()
        let ordinal = Self.nextPortOrdinal
        Self.nextPortOrdinal += 1
        let tabNumber = tabs.count + 1
        let newWorkspace = Workspace(
            id: id ?? UUID(),
            title: "Terminal \(tabNumber)",
            workingDirectory: workingDirectory,
            portOrdinal: ordinal,
            configTemplate: inheritedConfig,
            command: command,
            environment: environment,
            manualIO: manualIO
        )

        // term-mesh: Async worktree setup — creates worktree sandbox without blocking UI
        if worktreeEnabled, let cwd = worktreeCwd {
            let daemon = self.daemon
            DispatchQueue.global(qos: .userInitiated).async { [weak newWorkspace] in
                let gitRepoRoot = daemon.findGitRoot(from: cwd)
                let result = daemon.createWorktreeWithError(repoPath: cwd, branch: nil)
                DispatchQueue.main.async { [weak newWorkspace] in
                    guard let newWorkspace else { return }
                    switch result {
                    case .success(let info):
                        Logger.app.info("worktree created: \(info.name, privacy: .public) at \(info.path, privacy: .public)")
                        newWorkspace.worktreeName = info.name
                        newWorkspace.worktreeRepoPath = gitRepoRoot
                        newWorkspace.title = "[\(info.branch)] Terminal \(tabNumber)"
                        newWorkspace.currentDirectory = info.path
                    case .failure(let error):
                        let message: String
                        switch error {
                        case .daemonNotConnected:
                            message = "term-meshd daemon is not running.\nNew tab will open without sandbox."
                        case .notGitRepo:
                            message = "Current directory is not a git repository.\nNew tab will open without sandbox."
                        case .rpcError(let detail):
                            message = "Failed to create worktree: \(detail)\nNew tab will open without sandbox."
                        }
                        Logger.app.error("worktree error: \(message, privacy: .public)")
                    }
                }
            }
        }

        wireClosedBrowserTracking(for: newWorkspace)
        // A restore rebuilds an order the user already arranged, so the
        // placement preference — which describes where a *new* workspace goes —
        // does not apply. Under `.top` it returned `pinnedCount`, which is 0 for
        // an unpinned session, so every restored workspace landed at index 0 and
        // the sidebar came back reversed on each launch.
        let insertIndex = appendsInOrder ? tabs.count : newTabInsertIndex()
        if insertIndex >= 0 && insertIndex <= tabs.count {
            tabs.insert(newWorkspace, at: insertIndex)
        } else {
            tabs.append(newWorkspace)
        }
        if select {
            selectedTabId = newWorkspace.id
            NotificationCenter.default.post(
                name: .ghosttyDidFocusTab,
                object: nil,
                userInfo: [GhosttyNotificationKey.tabId: newWorkspace.id]
            )
        }
#if DEBUG
        UITestRecorder.incrementInt("addTabInvocations")
        UITestRecorder.record([
            "tabCount": String(tabs.count),
            "selectedTabId": select ? newWorkspace.id.uuidString : (selectedTabId?.uuidString ?? "")
        ])
#endif
        scheduleSessionSave()
        observeDirectoryChanges(for: newWorkspace)
        return newWorkspace
    }

    // Keep addTab as convenience alias
    @discardableResult
    func addTab(select: Bool = true) -> Workspace {
        addUserWorkspace(select: select)
    }

    /// A workspace the user asked for, whose first pane follows the setting
    /// for new terminals. `addWorkspace` also builds workspaces for Projects,
    /// teams and restores, whose first pane is theirs to decide.
    @discardableResult
    func addUserWorkspace(workingDirectory: String? = nil, select: Bool = true) -> Workspace {
        guard DaemonOwnedPaneSettings.isEnabled else {
            return addWorkspace(workingDirectory: workingDirectory, select: select)
        }
        let wait = DaemonOwnedPanes.PaneWait.forNewShell()
        let workspace = addWorkspace(
            workingDirectory: workingDirectory,
            select: select,
            command: wait.command,
            environment: wait.environment,
            manualIO: wait.manualIO
        )
        if let first = workspace.focusedPanelId, let waiting = workspace.panels[first] as? TerminalPanel {
            DaemonOwnedPanes.fill(waiting, startingIn: workspace.currentDirectory, wait: wait, in: workspace)
        }
        return workspace
    }

    // MARK: - Session Save/Restore

    /// Background queue for session save I/O. Serial so writes never interleave.
    private static let sessionSaveQueue = DispatchQueue(
        label: "com.term-mesh.session-save",
        qos: .utility
    )

    /// Whether `workspace` is one the saved session brings back, as opposed
    /// to one rebuilt from a team or a peer's roster. Shared with the code
    /// that opens daemon-owned shells: a shell opened where nothing records
    /// its place would be unreachable after the next launch.
    static func restoresFromSavedSession(
        _ workspace: Workspace,
        teamWorkspaceIDs: Set<UUID>
    ) -> Bool {
        !teamWorkspaceIDs.contains(workspace.id)
            && !workspace.isPeerMirror
            && !RemoteLiveProject.ownsWorkspace(workspace.id)
            && WorkspaceProjectNames.shared.projectID(for: workspace.id) == nil
            && workspace.customTitle != "Host Sessions"
            && !(
            WorkspaceProjectNames.shared.projectName(for: workspace.id) != nil
            && SessionHostPanes.projectName(
                fromWorkspaceTitle: workspace.customTitle
            ) != nil
            )
    }

    /// The saved form of the current workspaces, split out from
    /// `saveSessionState` so a test can assert what gets written without
    /// touching the real session file — `sessionFilePath` is a fixed shared
    /// path, so a test that saved for real would clobber the developer's own
    /// session.
    func savedSessionState() -> SavedSessionState {
        // Main-thread snapshot (Workspace is @MainActor-isolated).
        let teamWorkspaceIds = Set(
            TeamOrchestrator.shared.teams.values.map { $0.workspaceId }
        )
        // Peer-backed workspaces are excluded too. Their daemon surfaces are
        // the source of truth and SessionHostPanes recreates the view. Saving
        // the local split tree turns those panes into ordinary login shells on
        // restore; one corrupted session restored 64 Kiro runtimes and drove
        // the compressor to its hard limit. A durable project declaration is
        // the proof that this workspace is reconstructed from a peer roster.
        // A remote Project viewer declares no project, so it is named here:
        // it is rebuilt only from the roster, and restoring it as shells left
        // one dead duplicate per relaunch.
        //
        // A team workspace is the exception that is kept when it shows
        // daemon-owned shells: those outlive the app, and the saved team
        // switch can only re-form the team around a workspace that came back
        // under its own id. Leaving it out lost every such workspace across an
        // update while the daemon kept running all of its shells.
        let savedTabs = tabs.filter {
            Self.restoresFromSavedSession($0, teamWorkspaceIDs: teamWorkspaceIds)
                || (teamWorkspaceIds.contains($0.id)
                    && Self.restoresFromSavedSession($0, teamWorkspaceIDs: [])
                    && !DaemonOwnedPanes.savedSpecs(in: $0).isEmpty)
        }

        let encoder = JSONEncoder()
        let workspaceStates = savedTabs.map { workspace -> SavedWorkspaceState in
            let treeData: Data? = {
                let snapshot = workspace.bonsplitController.treeSnapshot()
                return try? encoder.encode(snapshot)
            }()
            let paneDirs = Self.collectPaneDirectories(in: workspace)
            let daemonPanes = DaemonOwnedPanes.savedSpecs(in: workspace)
            let remotePanes = RemoteAdoptedPanes.savedReferences(in: workspace)
            let appShellTabs = DaemonOwnedPanes.appShellTabIDs(in: workspace)
            var appShellPanels: [String: String] = [:]
            for tabID in appShellTabs {
                if let tabUUID = UUID(uuidString: tabID),
                   let panelID = workspace.surfaceIdToPanelId[TabID(uuid: tabUUID)] {
                    appShellPanels[tabID] = panelID.uuidString
                }
            }
            let claudeResume = ClaudeResumeStore.shared.saved(forKeys: daemonPanes.values.map(\.key))
                .merging(ClaudeResumeStore.shared.savedAppShells(panelByTab: appShellPanels)) { daemon, _ in daemon }
            return SavedWorkspaceState(
                id: workspace.id,
                title: workspace.title,
                customTitle: workspace.customTitle,
                agentTitle: workspace.agentTitle,
                claudeAutoNameEnabled: workspace.claudeAutoNameEnabled ? true : nil,
                claudeAutoNameAttempted: workspace.claudeAutoNameAttempted ? true : nil,
                directory: workspace.currentDirectory,
                isPinned: workspace.isPinned,
                customColor: workspace.customColor,
                paneDirectories: paneDirs.isEmpty ? nil : paneDirs,
                daemonPanes: daemonPanes.isEmpty ? nil : daemonPanes,
                remotePanes: remotePanes.isEmpty ? nil : remotePanes,
                claudeResume: claudeResume.isEmpty ? nil : claudeResume,
                appShellTabs: appShellTabs,
                splitTree: treeData,
                focusedPaneId: workspace.bonsplitController.focusedPaneId?.id.uuidString
            )
        }
        let selectedIndex = selectedTabId.flatMap { id in
            savedTabs.firstIndex(where: { $0.id == id })
        }
        return SavedSessionState(
            version: 2,
            workspaces: workspaceStates,
            selectedIndex: selectedIndex,
            windowFrame: nil,
            selectedWorkspaceID: selectedIndex.map { savedTabs[$0].id }
        )
    }

    func finishSessionSaveForQuit(updating: Bool) {
        Self.cancelPendingSessionSaves()
        Self.enqueueSessionSave(backup: updating)
        Self.sessionSaveQueue.sync {}
    }

    func saveSessionState() {
        guard isSessionWriter else { return }
        Self.enqueueSessionSave(backup: false)
    }

    func prepareSessionForUpdate() throws {
        Self.cancelPendingSessionSaves()
        guard let session = Self.persistedSessionState() else { return }
        let url = URL(fileURLWithPath: SessionRestoreSettings.sessionFilePath)
        try Self.sessionSaveQueue.sync {
            try Self.writeSession(session, to: url, backup: true)
        }
    }

    nonisolated static func writeSession(_ session: SavedSessionState, to url: URL, backup: Bool) throws {
        let data = try JSONEncoder().encode(session)
        if backup && !session.workspaces.isEmpty {
            try data.write(to: url.appendingPathExtension("before-update"), options: .atomic)
        }
        try data.write(to: url, options: .atomic)
    }

    private static func cancelPendingSessionSaves() {
        for writer in liveSessionWriters {
            writer.sessionSaveWorkItem?.cancel()
        }
    }

    private static func enqueueSessionSave(backup: Bool) {
        guard let session = persistedSessionState() else { return }
        let sessionFilePath = SessionRestoreSettings.sessionFilePath

        // Off-main JSON encode + atomicWrite. atomicWrite does a rename that
        // triggers FSEvents/Darwin notify; keeping it on main caused 2s+ hangs
        // in the 30s periodic save (Sentry TERM-MESH-2).
        Self.sessionSaveQueue.async {
            do {
                try Self.writeSession(session, to: URL(fileURLWithPath: sessionFilePath), backup: backup)
                Logger.app.info("session-restore: saved \(session.workspaces.count, privacy: .public) workspace(s) (v2, split trees included)")
            } catch {
                Logger.app.error("session-restore: save failed: \(error, privacy: .public)")
            }
        }
    }

    /// Debounced session save — coalesces rapid tab open/close/directory changes
    /// into a single disk write. Safe to call frequently.
    @ObservationIgnored private var sessionSaveWorkItem: DispatchWorkItem?
#if DEBUG
    @ObservationIgnored private(set) var debugSessionSaveRequestCount = 0
#endif

    private func scheduleSessionSave() {
#if DEBUG
        debugSessionSaveRequestCount += 1
#endif
        sessionSaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.saveSessionState()
        }
        sessionSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Observe currentDirectory changes on a workspace so session state is
    /// persisted when the user cd's into a different directory.
    ///
    /// `Workspace` is `@Observable`, which has no `$currentDirectory`
    /// publisher, so the workspace calls back instead. Its `didSet` carries
    /// what the operators used to: nothing fires for the initial value, and
    /// nothing fires when the path is reassigned unchanged.
    private func observeDirectoryChanges(for workspace: Workspace) {
        workspace.onCurrentDirectoryChange = { [weak self] in
            self?.scheduleSessionSave()
        }
    }

    private func stopObservingDirectoryChanges(for workspace: Workspace) {
        workspace.onCurrentDirectoryChange = nil
    }

    static func loadSavedSession() -> SavedSessionState? {
        loadSavedSession(at: URL(fileURLWithPath: SessionRestoreSettings.sessionFilePath))
    }

    static func loadSavedSession(at url: URL) -> SavedSessionState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let session = try JSONDecoder().decode(SavedSessionState.self, from: data)
            // Load guard: reject unknown future formats (version 3+) rather than silently misinterpret.
            // The >= 2 guard in restoreSplitTree is intentionally broader — split tree restore degrades
            // gracefully on unknown data (try? decode + silent skip), whereas loading unknown top-level
            // fields could corrupt workspace state.
            guard session.version == 1 || session.version == 2 else {
                preserveUnreadableSession(at: url)
                return nil
            }
            guard !session.workspaces.isEmpty else { return nil }
            return session
        } catch {
            preserveUnreadableSession(at: url)
            Logger.app.error("session-restore: load failed: \(error, privacy: .public)")
            return nil
        }
    }

    private static func preserveUnreadableSession(at url: URL) {
        do {
            try FileManager.default.copyItem(at: url, to: url.appendingPathExtension("unreadable-" + UUID().uuidString))
        } catch {
            Logger.app.error("session-restore: backup failed: \(error, privacy: .public)")
        }
    }

    /// Restore is otherwise reachable only through `init`, which also reads the
    /// real session file. Tests need the restore itself, on a session they
    /// wrote.
    func restoreSessionForTests(_ session: SavedSessionState) {
        restoreSession(session)
    }

    func restoreLaunchSessionForTests(_ session: SavedSessionState) -> PendingWindowRestore? {
        restoreLaunchSession(session)
        return takePendingWindowRestore()
    }

    private func restoreLaunchSession(_ saved: SavedSessionState) {
        let windows = Self.windowIndexes(restoredFrom: saved)
        let launchIndex = windows.first ?? 0
        restoreSession(saved, window: launchIndex, isLaunch: true)
        if let savedWindows = saved.windows, savedWindows.indices.contains(launchIndex) {
            launchWindowFrame = savedWindows[launchIndex].frame
        }
        if windows.count > 1 {
            pendingWindowRestore = (saved, launchIndex, Array(windows.dropFirst()))
            holdsSavesForWindowRestore = true
        }
    }

    /// Bring shells the daemon still runs back as one workspace, the way a
    /// session restore lays them out: each leaf of `tree` shows the shell its
    /// tab id names in `specs`. `id` is the workspace the shells used to be
    /// in; reusing it lets a saved team switch re-form around them. It is
    /// dropped when a live workspace already has it. `attach` connects the
    /// laid-out panes to the daemon; tests lay out without connecting.
    @discardableResult
    func restoreDetachedWorkspace(
        id: UUID?,
        title: String,
        directory: String,
        tree: ExternalTreeNode,
        specs: [String: PeerRunnerSurfaceSpec],
        attach: @MainActor (ExternalTreeNode, [String: PeerRunnerSurfaceSpec], Workspace) -> Void = {
            DaemonOwnedPanes.restore(savedTree: $0, specs: $1, in: $2)
        }
    ) -> Workspace {
        let restoredID = id.flatMap { candidate in
            tabs.contains(where: { $0.id == candidate }) ? nil : candidate
        }
        let workspace = addWorkspace(workingDirectory: directory, select: true, id: restoredID)
        workspace.customTitle = title
        workspace.title = title
        restoreSplitTree(tree, in: workspace, fallbackDirectory: directory, paneDirectories: [:])
        attach(tree, specs, workspace)
        scheduleSessionSave()
        return workspace
    }

    typealias PendingWindowRestore = (session: SavedSessionState, launchIndex: Int, windows: [Int])

    /// The other windows the launch window's restore left for
    /// `AppDelegate` to open, taken once.
    @ObservationIgnored private var pendingWindowRestore: PendingWindowRestore?
    /// Saves wait until `finishWindowRestore`, which runs after the other
    /// windows are open, not when they are handed out.
    @ObservationIgnored private var holdsSavesForWindowRestore = false

    func takePendingWindowRestore() -> PendingWindowRestore? {
        defer { pendingWindowRestore = nil }
        return pendingWindowRestore
    }

    func finishWindowRestore() {
        holdsSavesForWindowRestore = false
    }

    /// The saved frame of the window the launch window restored, taken once.
    @ObservationIgnored private var launchWindowFrame: SavedWindowFrame?

    func takeLaunchWindowFrame() -> SavedWindowFrame? {
        defer { launchWindowFrame = nil }
        return launchWindowFrame
    }

    /// The windows a restore of `session` fills, in order. Only windows that
    /// get a workspace count, so a window whose workspaces are all rebuilt
    /// elsewhere (peer projects, host sessions) is not reopened empty, and
    /// the launch window takes the first one that has any.
    static func windowIndexes(restoredFrom session: SavedSessionState) -> [Int] {
        Array(Set(restorableWorkspaces(in: session).map { $0.element.windowIndex ?? 0 })).sorted()
    }

    private static func restorableWorkspaces(
        in session: SavedSessionState
    ) -> [(offset: Int, element: SavedWorkspaceState)] {
        let durableProjectNames = Set(session.workspaces.compactMap { saved -> String? in
            guard let id = saved.id,
                  WorkspaceProjectNames.shared.projectID(for: id) != nil
            else { return nil }
            return WorkspaceProjectNames.shared.projectName(for: id)?.lowercased()
                ?? SessionHostPanes.projectName(fromWorkspaceTitle: saved.customTitle)?.lowercased()
        })
        return session.workspaces.enumerated().filter { _, saved in
            guard saved.customTitle != "Host Sessions" else { return false }
            guard let id = saved.id else { return true }
            if WorkspaceProjectNames.shared.projectID(for: id) != nil { return false }
            guard let titleProject = SessionHostPanes.projectName(
                fromWorkspaceTitle: saved.customTitle
            ) else { return true }
            if WorkspaceProjectNames.shared.projectName(for: id) != nil { return false }
            return !durableProjectNames.contains(titleProject.lowercased())
        }.map { (offset: $0.offset, element: $0.element) }
    }

    /// Restore the workspaces saved in main window `window`.
    private func restoreSession(_ session: SavedSessionState, window: Int = 0, isLaunch: Bool = true) {
        // Remove the default workspace created by init
        tabs.removeAll()
        selectedTabId = nil

        let adoptsSavedIdentities = session.identitiesBelongToThisBuild
        appendsInOrder = true
        defer { appendsInOrder = false }
        let fm = FileManager.default
        let allRestorable = Self.restorableWorkspaces(in: session)
        let restorable = allRestorable.filter { ($0.element.windowIndex ?? 0) == window }
        for (_, saved) in restorable {
            let fallbackDir = fm.fileExists(atPath: saved.directory)
                ? saved.directory
                : fm.homeDirectoryForCurrentUser.path

            // v2: Pre-decode split tree so we can pick per-pane directories and seed the
            // root pane with the correct saved cwd (the workspace's root pane is the
            // leftmost leaf in the saved tree, which may differ from saved.directory —
            // that one tracks the last-focused pane).
            let savedTree: ExternalTreeNode? = {
                guard session.version >= 2, let data = saved.splitTree else { return nil }
                return try? JSONDecoder().decode(ExternalTreeNode.self, from: data)
            }()
            let paneDirs = saved.paneDirectories ?? [:]
            let rootDir: String = {
                guard let tree = savedTree,
                      let firstLeafId = Self.firstLeafTabId(in: tree),
                      let dir = paneDirs[firstLeafId],
                      fm.fileExists(atPath: dir) else { return fallbackDir }
                return dir
            }()

            // Two workspaces sharing an ID would share every UUID-keyed
            // sidecar, so a repeated or already-live ID falls back to a fresh
            // one — as does an ID another build minted, which a sibling
            // process may still be holding. `id` stays an additive optional
            // rather than a version bump: `loadSavedSession` rejects any
            // version it does not know, so a bump would make a downgrade drop
            // the whole session.
            let restoredID: UUID? = adoptsSavedIdentities
                ? saved.id.flatMap { candidate in
                    tabs.contains(where: { $0.id == candidate }) ? nil : candidate
                }
                : nil
            let workspace = addWorkspace(
                workingDirectory: rootDir, select: false, id: restoredID
            )
            workspace.restoreClaudeAutoName(
                enabled: saved.claudeAutoNameEnabled ?? false,
                attempted: saved.claudeAutoNameAttempted ?? false
            )
            if let agentTitle = saved.agentTitle {
                workspace.setAgentTitle(agentTitle)
            }
            if let customTitle = saved.customTitle {
                workspace.customTitle = customTitle
                workspace.title = customTitle
            }
            workspace.isPinned = saved.isPinned
            workspace.customColor = saved.customColor

            if let tree = savedTree {
                restoreSplitTree(
                    tree,
                    in: workspace,
                    fallbackDirectory: fallbackDir,
                    paneDirectories: paneDirs
                )
                if let claudeResume = saved.claudeResume {
                    ClaudeResumeStore.shared.load(claudeResume)
                }
                let daemonRestore = DaemonOwnedPanes.restoreSpecs(
                    savedTree: tree,
                    daemonSpecs: saved.daemonPanes ?? [:],
                    remoteTabIDs: Set(saved.remotePanes.map { Array($0.keys) } ?? []),
                    appShellTabIDs: saved.appShellTabs.map(Set.init),
                    paneDirectories: paneDirs,
                    fallbackDirectory: fallbackDir,
                    convertsAppShells: DaemonOwnedPanes.applies(to: workspace)
                )
                for (tabID, spec) in daemonRestore.specs where daemonRestore.fresh.contains(spec.key) {
                    ClaudeResumeStore.shared.moveAppShellRecord(tab: tabID, toKey: spec.key)
                }
                if !daemonRestore.specs.isEmpty {
                    DaemonOwnedPanes.restore(
                        savedTree: tree,
                        specs: daemonRestore.specs,
                        fresh: daemonRestore.fresh,
                        in: workspace
                    )
                }
                if let remotePanes = saved.remotePanes, !remotePanes.isEmpty {
                    RemoteAdoptedPanes.restore(savedTree: tree, refs: remotePanes, in: workspace)
                }
            }
        }

        // Restore selected tab. By ID first: the index is a position in the
        // saved array, so anything that reorders during restore selects the
        // wrong workspace. The index remains the fallback for sessions written
        // before the ID was saved.
        let windowSelectedID = session.windows?.indices.contains(window) == true
            ? session.windows?[window].selectedWorkspaceID
            : nil
        if adoptsSavedIdentities,
           let savedID = windowSelectedID,
           tabs.contains(where: { $0.id == savedID }) {
            selectedTabId = savedID
        } else if adoptsSavedIdentities,
           let savedID = session.selectedWorkspaceID,
           tabs.contains(where: { $0.id == savedID }) {
            selectedTabId = savedID
        } else if let originalIndex = session.selectedIndex,
                  let restoredIndex = restorable.firstIndex(where: {
                      $0.offset == originalIndex
                  }),
                  restoredIndex < tabs.count {
            selectedTabId = tabs[restoredIndex].id
        } else if let first = tabs.first {
            selectedTabId = first.id
        }
        // Launch is the one moment the live workspaces are exactly the restored
        // ones, so it is the only place a declaration for a workspace that no
        // longer exists can be told apart from one still in use. The launch
        // window decides for every window: the others restore after it, under
        // the saved ids when this build adopts them.
        if isLaunch {
            let otherWindowIDs = adoptsSavedIdentities
                ? Set(allRestorable.filter { ($0.element.windowIndex ?? 0) != window }.compactMap(\.element.id))
                : []
            WorkspaceProjectNames.shared.retain(
                ids: Set(tabs.map(\.id)).union(otherWindowIDs),
                protecting: Set(TeamOrchestrator.shared.teams.values.map(\.workspaceId))
            )
        }
        let version = session.version
        Logger.app.info("session-restore: restored \(self.tabs.count, privacy: .public) workspace(s) in window \(window, privacy: .public) (v\(version, privacy: .public))")
    }

    /// Rebuild bonsplit split tree from a deserialized ExternalTreeNode.
    /// The workspace already has one pane (created by addWorkspace). We walk the saved tree
    /// recursively: at each split node, split the current pane to produce two children,
    /// then recurse into each subtree. Divider positions are set on the LIVE split UUID
    /// (not the saved one) by querying the tree immediately after each split.
    private func restoreSplitTree(
        _ savedTree: ExternalTreeNode,
        in workspace: Workspace,
        fallbackDirectory: String,
        paneDirectories: [String: String]
    ) {
        let paneCount = countPanes(in: savedTree, depth: 0)
        guard paneCount > 1, paneCount <= 128 else {
            if paneCount > 128 {
                Logger.app.warning("session-restore: split tree too large (\(paneCount, privacy: .public) panes), skipping")
            } else if paneCount == 0 {
                Logger.app.warning("session-restore: split tree returned 0 panes (possible depth guard), skipping")
            }
            return
        }

        guard let rootPaneId = workspace.bonsplitController.allPaneIds.first else { return }
        rebuildSubtree(
            savedTree,
            currentPaneId: rootPaneId,
            workspace: workspace,
            fallbackDirectory: fallbackDirectory,
            paneDirectories: paneDirectories
        )

        Logger.app.info("session-restore: rebuilt \(paneCount, privacy: .public) panes from split tree")
    }

    /// Recursively rebuild the tree starting from a single pane.
    /// - `currentPaneId`: the live pane that represents this subtree position
    /// - `node`: the saved tree node to reconstruct
    private func rebuildSubtree(
        _ node: ExternalTreeNode,
        currentPaneId: PaneID,
        workspace: Workspace,
        fallbackDirectory: String,
        paneDirectories: [String: String]
    ) {
        switch node {
        case .pane:
            // Leaf — pane already exists, nothing to do
            break

        case .split(let split):
            let orientation: SplitOrientation = split.orientation == "horizontal" ? .horizontal : .vertical

            // The new pane corresponds to the leftmost leaf of split.second.
            // Pick its saved cwd so each restored pane launches in its own directory.
            let newPaneDir = Self.resolvePaneDirectory(
                for: split.second,
                paneDirectories: paneDirectories,
                fallback: fallbackDirectory
            )

            // Split the current pane. The new pane appears as "second" (insertFirst: false).
            // After this: currentPaneId = first child, newPaneId = second child.
            guard let newPaneId = workspace.restoreSplitTerminal(
                at: currentPaneId,
                orientation: orientation,
                directory: newPaneDir
            ) else {
                Logger.app.warning("session-restore: split failed, aborting subtree")
                return
            }

            // Find the LIVE split UUID by walking the current tree to find the split
            // that directly contains currentPaneId and newPaneId as children.
            let liveTree = workspace.bonsplitController.treeSnapshot()
            if let liveSplitId = findLiveSplitId(containing: currentPaneId, in: liveTree) {
                workspace.bonsplitController.setDividerPosition(
                    CGFloat(split.dividerPosition),
                    forSplit: liveSplitId,
                    fromExternal: true
                )
            } else {
                Logger.app.debug("session-restore: liveSplitId not found for pane \(currentPaneId.id, privacy: .public), divider position skipped")
            }

            // Recurse: first child keeps currentPaneId, second child uses newPaneId
            rebuildSubtree(
                split.first,
                currentPaneId: currentPaneId,
                workspace: workspace,
                fallbackDirectory: fallbackDirectory,
                paneDirectories: paneDirectories
            )
            rebuildSubtree(
                split.second,
                currentPaneId: newPaneId,
                workspace: workspace,
                fallbackDirectory: fallbackDirectory,
                paneDirectories: paneDirectories
            )
        }
    }

    /// Resolve a pane's restore directory: use the leftmost leaf's saved cwd when the path
    /// still exists, otherwise fall back. Returning the fallback keeps the shell launchable
    /// even if the saved project was deleted between sessions.
    private static func resolvePaneDirectory(
        for node: ExternalTreeNode,
        paneDirectories: [String: String],
        fallback: String
    ) -> String {
        let fm = FileManager.default
        guard let tabId = firstLeafTabId(in: node),
              let dir = paneDirectories[tabId],
              fm.fileExists(atPath: dir) else { return fallback }
        return dir
    }

    /// Walk to the leftmost leaf and return the tab ID its cwd is keyed by in
    /// `paneDirectories` (prefers the saved selected tab so multi-tab panes restore
    /// into the tab the user was looking at).
    private static func firstLeafTabId(in node: ExternalTreeNode) -> String? {
        switch node {
        case .pane(let pane):
            return pane.selectedTabId ?? pane.tabs.first?.id
        case .split(let split):
            return firstLeafTabId(in: split.first)
        }
    }

    /// Snapshot per-pane working directories keyed by Bonsplit tab UUID string, so restore
    /// can launch each pane's shell in its original cwd instead of collapsing to the
    /// workspace-level directory (which only tracks the last-focused pane).
    private static func collectPaneDirectories(in workspace: Workspace) -> [String: String] {
        var result: [String: String] = [:]
        let tree = workspace.bonsplitController.treeSnapshot()
        walk(tree, workspace: workspace, into: &result)
        return result
    }

    private static func walk(
        _ node: ExternalTreeNode,
        workspace: Workspace,
        into dirs: inout [String: String]
    ) {
        switch node {
        case .pane(let pane):
            for tab in pane.tabs {
                guard let tabUUID = UUID(uuidString: tab.id),
                      let panelId = workspace.surfaceIdToPanelId[TabID(uuid: tabUUID)],
                      let dir = workspace.panelDirectories[panelId],
                      !dir.isEmpty else { continue }
                dirs[tab.id] = dir
            }
        case .split(let split):
            walk(split.first, workspace: workspace, into: &dirs)
            walk(split.second, workspace: workspace, into: &dirs)
        }
    }

    /// Count leaf panes in a saved tree, with a depth guard to prevent stack overflow.
    private func countPanes(in node: ExternalTreeNode, depth: Int) -> Int {
        guard depth < 64 else { return 0 }
        switch node {
        case .pane:
            return 1
        case .split(let split):
            return countPanes(in: split.first, depth: depth + 1) + countPanes(in: split.second, depth: depth + 1)
        }
    }

    /// Find the UUID of the live split node that directly contains `paneId` as a child.
    private func findLiveSplitId(containing paneId: PaneID, in node: ExternalTreeNode) -> UUID? {
        switch node {
        case .pane:
            return nil
        case .split(let split):
            // Check if either direct child is the target pane
            if case .pane(let p) = split.first, p.id == paneId.id.uuidString {
                return UUID(uuidString: split.id)
            }
            if case .pane(let p) = split.second, p.id == paneId.id.uuidString {
                return UUID(uuidString: split.id)
            }
            // Also check if a direct child split contains the pane as its first leaf
            // (after a split, the pane is the leftmost leaf of a subtree)
            return findLiveSplitId(containing: paneId, in: split.first)
                ?? findLiveSplitId(containing: paneId, in: split.second)
        }
    }

    func terminalPanelForWorkspaceConfigInheritanceSource() -> TerminalPanel? {
        guard let workspace = selectedWorkspace else { return nil }
        if let focusedTerminal = workspace.focusedTerminalPanel {
            return focusedTerminal
        }
        if let rememberedTerminal = workspace.lastRememberedTerminalPanelForConfigInheritance() {
            return rememberedTerminal
        }
        if let focusedPaneId = workspace.bonsplitController.focusedPaneId,
           let paneTerminal = workspace.terminalPanelForConfigInheritance(inPane: focusedPaneId) {
            return paneTerminal
        }
        return workspace.terminalPanelForConfigInheritance()
    }

    private func inheritedTerminalConfigForNewWorkspace() -> ghostty_surface_config_s? {
        if let sourceSurface = terminalPanelForWorkspaceConfigInheritanceSource()?.surface.surface {
            return termMeshInheritedSurfaceConfig(
                sourceSurface: sourceSurface,
                context: GHOSTTY_SURFACE_CONTEXT_TAB
            )
        }
        if let fallbackFontPoints = selectedWorkspace?.lastRememberedTerminalFontPointsForConfigInheritance() {
            var config = ghostty_surface_config_new()
            config.font_size = fallbackFontPoints
            return config
        }
        return nil
    }

    private func normalizedWorkingDirectory(_ directory: String?) -> String? {
        guard let directory else { return nil }
        let normalized = normalizeDirectory(directory)
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : normalized
    }

    private func newTabInsertIndex() -> Int {
        let placement = WorkspacePlacementSettings.current()
        let pinnedCount = tabs.filter { $0.isPinned }.count
        let selectedIndex = selectedTabId.flatMap { tabId in
            tabs.firstIndex(where: { $0.id == tabId })
        }
        let selectedIsPinned = selectedIndex.map { tabs[$0].isPinned } ?? false
        return WorkspacePlacementSettings.insertionIndex(
            placement: placement,
            selectedIndex: selectedIndex,
            selectedIsPinned: selectedIsPinned,
            pinnedCount: pinnedCount,
            totalCount: tabs.count
        )
    }

    private func preferredWorkingDirectoryForNewTab() -> String? {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }) else {
            return nil
        }
        let focusedDirectory = tab.focusedPanelId
            .flatMap { tab.panelDirectories[$0] }
        let candidate = focusedDirectory ?? tab.currentDirectory
        let normalized = normalizeDirectory(candidate)
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : normalized
    }

    func moveTabToTop(_ tabId: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        guard index != 0 else { return }
        let tab = tabs.remove(at: index)
        let pinnedCount = tabs.filter { $0.isPinned }.count
        let insertIndex = tab.isPinned ? 0 : pinnedCount
        tabs.insert(tab, at: insertIndex)
    }

    func moveTabsToTop(_ tabIds: Set<UUID>) {
        guard !tabIds.isEmpty else { return }
        let selectedTabs = tabs.filter { tabIds.contains($0.id) }
        guard !selectedTabs.isEmpty else { return }
        let remainingTabs = tabs.filter { !tabIds.contains($0.id) }
        let selectedPinned = selectedTabs.filter { $0.isPinned }
        let selectedUnpinned = selectedTabs.filter { !$0.isPinned }
        let remainingPinned = remainingTabs.filter { $0.isPinned }
        let remainingUnpinned = remainingTabs.filter { !$0.isPinned }
        tabs = selectedPinned + remainingPinned + selectedUnpinned + remainingUnpinned
    }

    @discardableResult
    func reorderWorkspace(tabId: UUID, toIndex targetIndex: Int) -> Bool {
        guard let currentIndex = tabs.firstIndex(where: { $0.id == tabId }) else { return false }
        if tabs.count <= 1 { return true }

        let clamped = max(0, min(targetIndex, tabs.count - 1))
        if currentIndex == clamped { return true }

        let workspace = tabs.remove(at: currentIndex)
        tabs.insert(workspace, at: clamped)
        return true
    }

    @discardableResult
    func reorderWorkspace(tabId: UUID, before beforeId: UUID? = nil, after afterId: UUID? = nil) -> Bool {
        guard tabs.contains(where: { $0.id == tabId }) else { return false }
        if let beforeId {
            guard let idx = tabs.firstIndex(where: { $0.id == beforeId }) else { return false }
            return reorderWorkspace(tabId: tabId, toIndex: idx)
        }
        if let afterId {
            guard let idx = tabs.firstIndex(where: { $0.id == afterId }) else { return false }
            return reorderWorkspace(tabId: tabId, toIndex: idx + 1)
        }
        return false
    }

    func setCustomTitle(tabId: UUID, title: String?) {
        guard let index = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        tabs[index].setCustomTitle(title)
        if selectedTabId == tabId {
            updateWindowTitle(for: tabs[index])
        }
    }

    func setClaudeAutoName(for workspace: Workspace, enabled: Bool) {
        workspace.claudeAutoNameEnabled = enabled
        scheduleSessionSave()
    }

    func applyClaudeAutoName(_ title: String, to workspace: Workspace) -> Bool {
        let attemptedBefore = workspace.claudeAutoNameAttempted
        let applied = workspace.applyClaudeAutoName(title)
        if applied, selectedTabId == workspace.id {
            updateWindowTitle(for: workspace)
        }
        if workspace.claudeAutoNameAttempted != attemptedBefore {
            scheduleSessionSave()
        }
        return applied
    }

    func setAgentTitle(tabId: UUID, title: String?) {
        guard let index = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        tabs[index].setAgentTitle(title)
        if selectedTabId == tabId {
            updateWindowTitle(for: tabs[index])
        }
    }

    /// The user's "remove the name" action returns the workspace to its
    /// automatic title, so it drops an agent's name as well as their own.
    func clearCustomTitle(tabId: UUID) {
        tabs.first(where: { $0.id == tabId })?.setAgentTitle(nil)
        setCustomTitle(tabId: tabId, title: nil)
    }

    func setTabColor(tabId: UUID, color: String?) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        tab.setCustomColor(color)
    }

    func togglePin(tabId: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        let tab = tabs[index]
        setPinned(tab, pinned: !tab.isPinned)
    }

    func setPinned(_ tab: Workspace, pinned: Bool) {
        guard tab.isPinned != pinned else { return }
        tab.isPinned = pinned
        reorderTabForPinnedState(tab)
    }

    private func reorderTabForPinnedState(_ tab: Workspace) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tabs.remove(at: index)
        let pinnedCount = tabs.filter { $0.isPinned }.count
        let insertIndex = min(pinnedCount, tabs.count)
        tabs.insert(tab, at: insertIndex)
    }

    // MARK: - Surface Directory Updates (Backwards Compatibility)

    func updateSurfaceDirectory(tabId: UUID, surfaceId: UUID, directory: String) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else {
            #if DEBUG
            dlog("pwd.drop no tab \(tabId.uuidString.prefix(8)) among \(tabs.count)")
            #endif
            return
        }
        let normalized = normalizeDirectory(directory)
        tab.updatePanelDirectory(panelId: surfaceId, directory: normalized)
    }

    private func normalizeDirectory(_ directory: String) -> String {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return directory }
        if trimmed.hasPrefix("file://"), let url = URL(string: trimmed) {
            if !url.path.isEmpty {
                return url.path
            }
        }
        return trimmed
    }

    func closeWorkspace(_ workspace: Workspace) {
        // Ownership guard. The panel teardown below is deliberately
        // unconditional, and the `tabs.firstIndex` check that would notice a
        // foreign workspace only runs *after* it — so a call routed to the
        // wrong window's manager destroys that window's live surfaces and
        // then bails, leaving a tab whose panes are all dead. Refuse the
        // foreign case up front.
        //
        // A workspace that no manager owns (already detached from tabs) still
        // needs its cleanup to run — that path is what the unconditional
        // teardown exists for — so only a *different* owner returns early.
        if let owner = AppDelegate.shared?.tabManagerFor(tabId: workspace.id), owner !== self {
            return
        }

        sentryBreadcrumb("workspace.close", data: ["tabCount": max(0, tabs.count - 1)])
        RemoteLiveProject.detach(workspaceID: workspace.id)

        // The declaration outlives the workspace otherwise: nothing ever
        // called `forget`, so the stored map kept every ID this install had
        // ever declared.
        WorkspaceProjectNames.shared.forget(workspaceId: workspace.id)

        // Live mirror: drop the layout-sync plane first (subscription,
        // heartbeat, lease ref). Pane sessions tear down below via each
        // panel's close(). Never forwards anything upstream.
        workspace.peerMirror?.teardown()

        // Panel cleanup runs unconditionally regardless of how many tabs remain.
        // Previously guarded behind `tabs.count > 1`, which silently skipped all
        // TerminalPanel/Surface/Ghostty resource teardown for the last tab, causing
        // a 40–80GB memory leak after repeated team create/destroy cycles.
        //
        // Bonsplit's didCloseTab delegate won't fire when the entire workspace is removed,
        // so we must explicitly close panels here.
        for (panelId, panel) in workspace.panels {
            // Clean up TerminalController singleton state for each surface.
            // didCloseTab won't fire, so we must do it here.
            if let tabId = workspace.surfaceIdFromPanelId(panelId) {
                TerminalController.shared.v2CleanupSurface(tabId.uuid)
            }
            TerminalController.shared.v2CleanupSurface(panelId)
            workspace.unexposeForClosingPanel(panelId)
            panel.close()
            AutoReplyPoller.shared.forget(panelId: panelId)
            PeerHostCoordinator.shared.invalidateTapHub(forSurfaceId: panelId)
        }

        // term-mesh: Mark worktree as stale (no longer auto-deleted on tab close)
        if let name = workspace.worktreeName {
            Logger.app.info("worktree '\(name, privacy: .public)' detached from closed tab (kept for manual cleanup)")
        }

        notifications.clearNotifications(forTabId: workspace.id)
        unwireClosedBrowserTracking(for: workspace)
        stopObservingDirectoryChanges(for: workspace)

        guard let index = tabs.firstIndex(where: { $0.id == workspace.id }) else {
            scheduleSessionSave()
            return
        }

        if tabs.count > 1 {
            // Normal case: multiple tabs — remove and reselect.
            tabs.remove(at: index)
            if selectedTabId == workspace.id {
                // Keep the "focused index" stable when possible:
                // - If we closed workspace i and there is still a workspace at index i, focus it (the one that moved up).
                // - Otherwise (we closed the last workspace), focus the new last workspace (i-1).
                let newIndex = min(index, max(0, tabs.count - 1))
                selectedTabId = tabs[newIndex].id
            }
        } else {
            // Last tab: the UI requires at least one workspace. Replace the old
            // workspace with a fresh blank one so all panels (now closed above)
            // are released while the window stays open.
            let replacement = addUserWorkspace(select: true)
            tabs.remove(at: tabs.firstIndex(where: { $0.id == workspace.id }) ?? index)
            selectedTabId = replacement.id

            // Peer federation: the WorkspaceRemoved push below only tells
            // attached clients the OLD workspace_id is gone — without this,
            // a push-only viewer's roster goes from "1 workspace" to "0"
            // and never learns the replacement exists (it never gets a
            // ListWorkspaces re-poll). `replacement`'s own bonsplit
            // delegate hasn't fired yet (wired up after Workspace.init
            // returns), so nothing else announces it — post the same
            // layout-changed signal a normal new-tab/split does.
            // PeerHostCoordinator's existing debounce (120 ms) plus
            // GhosttyPaneSurfaceProvider.listWorkspaces()'s own lazy-surface
            // poll (up to 300 ms) already tolerate the replacement's
            // ghostty_surface_t not being ready yet at this exact instant —
            // no extra "wait for pane" step is needed here.
            replacement.postPeerLayoutChange()
        }

        // Peer federation: tell PeerHostCoordinator this workspace_id is
        // gone regardless of how it was closed — peer-initiated
        // DeleteWorkspaceRequest (GhosttyPaneSurfaceProvider.deleteWorkspace
        // calls closeWorkspace directly) or host-local UI (Cmd+W, sidebar,
        // tab-bar). Fires the ORIGINAL workspace's id even in the
        // last-tab self-heal branch above — the id that's actually gone,
        // not its blank replacement. No-op when no peer server is running
        // (NotificationCenter post with zero observers).
        NotificationCenter.default.post(
            name: .peerWorkspaceDidClose,
            object: nil,
            userInfo: ["workspaceID": workspace.id]
        )

        scheduleSessionSave()
    }

    /// Detach a workspace from this window without closing its panels.
    /// Used by the socket API for cross-window moves.
    @discardableResult
    func detachWorkspace(tabId: UUID) -> Workspace? {
        guard let index = tabs.firstIndex(where: { $0.id == tabId }) else { return nil }

        let removed = tabs.remove(at: index)
        unwireClosedBrowserTracking(for: removed)
        stopObservingDirectoryChanges(for: removed)
        lastFocusedPanelByTab.removeValue(forKey: removed.id)

        if tabs.isEmpty {
            // The UI assumes each window always has at least one workspace.
            _ = addUserWorkspace()
            return removed
        }

        if selectedTabId == removed.id {
            let nextIndex = min(index, max(0, tabs.count - 1))
            selectedTabId = tabs[nextIndex].id
        }

        return removed
    }

    /// Attach an existing workspace to this window.
    func attachWorkspace(_ workspace: Workspace, at index: Int? = nil, select: Bool = true) {
        wireClosedBrowserTracking(for: workspace)
        // detachWorkspace drops the directory observer along with the row, so
        // the manager taking the workspace has to subscribe again. Without it
        // a `cd` after the move schedules no session save, and a crash before
        // the next periodic one restores the directory the workspace had
        // before it was moved.
        observeDirectoryChanges(for: workspace)
        let insertIndex: Int = {
            guard let index else { return tabs.count }
            return max(0, min(index, tabs.count))
        }()
        tabs.insert(workspace, at: insertIndex)
        if select {
            selectedTabId = workspace.id
        }
        workspace.scheduleTerminalGeometryReconcile()
        workspace.scheduleFocusReconcile()
    }

    // Keep closeTab as convenience alias
    func closeTab(_ tab: Workspace) { closeWorkspace(tab) }
    func closeCurrentTabWithConfirmation() { closeCurrentWorkspaceWithConfirmation() }

    func closeCurrentWorkspace() {
        guard let selectedId = selectedTabId,
              let workspace = tabs.first(where: { $0.id == selectedId }) else { return }
        closeWorkspace(workspace)
    }

    func closeCurrentPanelWithConfirmation() {
#if DEBUG
        UITestRecorder.incrementInt("closePanelInvocations")
#endif
        guard let selectedId = selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedId }),
              let focusedPanelId = tab.focusedPanelId else { return }
        Task { @MainActor in
            await closePanelWithConfirmation(tab: tab, panelId: focusedPanelId)
        }
    }

    /// Explicit emergency path for Option+Cmd+W. It bypasses only the
    /// confirmation prompt; pane, workspace and last-pane semantics remain
    /// identical to ordinary Cmd+W.
    func closeCurrentPanelImmediately() {
        guard let selectedId = selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedId }),
              let focusedPanelId = tab.focusedPanelId else { return }
        Task { @MainActor in
            await closePanelWithConfirmation(tab: tab, panelId: focusedPanelId, bypassConfirmation: true)
        }
    }

    func closeCurrentWorkspaceWithConfirmation() {
#if DEBUG
        UITestRecorder.incrementInt("closeTabInvocations")
#endif
        guard let selectedId = selectedTabId,
              let workspace = tabs.first(where: { $0.id == selectedId }) else { return }
        closeWorkspaceWithConfirmation(workspace)
    }

    func closeWorkspaceWithConfirmation(_ workspace: Workspace) {
        Task { @MainActor in
            await closeWorkspaceIfRunningProcess(workspace)
        }
    }

    func closeWorkspaceWithConfirmation(tabId: UUID) {
        guard let workspace = tabs.first(where: { $0.id == tabId }) else { return }
        closeWorkspaceWithConfirmation(workspace)
    }

    func selectWorkspace(_ workspace: Workspace) {
        selectedTabId = workspace.id
        // The headers about to be drawn may have been exposed or unexposed by
        // something outside this app — `/rc on` in a pane, another window, a
        // TTL that ran out. Coalesced in the store, so switching quickly
        // between workspaces still costs one read.
        RemoteExposureStore.shared.refresh()
    }

    // Keep selectTab as convenience alias
    func selectTab(_ tab: Workspace) { selectWorkspace(tab) }

    private func confirmClose(title: String, message: String, acceptCmdD: Bool) async -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")

        // macOS convention: Cmd+D = confirm destructive close (e.g. "Don't Save").
        // We only opt into this for the "close last workspace => close window" path to avoid
        // conflicting with app-level Cmd+D (split right) during normal usage.
        if acceptCmdD, let closeButton = alert.buttons.first {
            closeButton.keyEquivalent = "d"
            closeButton.keyEquivalentModifierMask = [.command]

            // Keep Return/Enter behavior by explicitly setting the default button cell.
            alert.window.defaultButtonCell = closeButton.cell as? NSButtonCell
        }

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            var resumed = false
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { response in
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard !resumed else { return }
                    resumed = true
                    window.endSheet(alert.window)
                    continuation.resume(returning: false)
                }
            }
        }

        var resumed = false
        return await withCheckedContinuation { continuation in
            alert.presentAsSheet { response in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: false)
            }
        }
    }

    private func closeWorkspaceIfRunningProcess(_ workspace: Workspace) async {
        let willCloseWindow = tabs.count <= 1
        // A preserved Project workspace closes nothing, so the "close all panels" prompt would be false.
        if TeamOrchestrator.shared.preserveProjectPresentation(for: workspace, from: self) {
            scheduleSessionSave()
            return
        }
        if workspaceNeedsConfirmClose(workspace),
           !(await confirmClose(
               title: "Close workspace?",
               message: "This will close the workspace and all of its panels.",
               acceptCmdD: willCloseWindow
           )) {
            return
        }
        if tabs.count <= 1 {
            // Last workspace in this window: close the window (Cmd+Shift+W behavior).
            AppDelegate.shared?.closeMainWindowContainingTabId(workspace.id)
        } else {
            closeWorkspace(workspace)
        }
    }

    private func closePanelWithConfirmation(
        tab: Workspace, panelId: UUID, bypassConfirmation: Bool = false
    ) async {
        // Each Cmd+W schedules its own task, and a confirmation sheet lets the
        // next one start before this one has closed anything. Without this the
        // second press acts on a panel that is already gone: harmless in the
        // ordinary branch, but in the last-pane branch below it would open a
        // second replacement terminal for a pane nobody asked to close twice.
        guard tab.panels[panelId] != nil else { return }
        let key = CloseConfirmationKey(workspaceID: tab.id, panelID: panelId)
        // Once a sheet owns this pane, every subsequent close request is a
        // no-op, including the explicit bypass shortcut. Letting Option+Cmd+W
        // close beneath an already-present sheet would leave an orphaned
        // confirmation over a pane that no longer exists. The bypass applies
        // only before a confirmation has begun.
        if closeConfirmationsInFlight.contains(key) { return }
        // Cmd+W closes the focused Bonsplit tab (a "tab" in the UI). The last
        // tab in a workspace takes the workspace with it — but the last
        // workspace does NOT take the window. Cmd+W is the close-a-pane key;
        // closing the window is Ctrl+Cmd+W, and a key that usually removes one
        // pane must not, on its final press, remove everything. With one
        // workspace holding one pane — the ordinary state of a fresh window —
        // every Cmd+W was landing on that final press.
        let isLastTabInWorkspace = tab.panels.count <= 1
        if isLastTabInWorkspace {
            let isLastWorkspace = tabs.count <= 1
            if !bypassConfirmation, workspaceNeedsConfirmClose(tab) {
                let message = isLastWorkspace
                    ? "This will close the last tab and start a new terminal."
                    : "This will close the last tab and close its workspace."
                closeConfirmationsInFlight.insert(key)
                defer { closeConfirmationsInFlight.remove(key) }
                guard await confirmClose(
                    title: "Close tab?",
                    message: message,
                    acceptCmdD: isLastWorkspace
                ) else { return }
            }

            if isLastWorkspace {
                // Replace rather than close: open the new terminal first, so
                // the workspace is never momentarily empty and the pane keeps
                // its place in the layout.
                notifications.clearNotifications(forTabId: tab.id, surfaceId: panelId)
                if DaemonOwnedPanes.applies(to: tab), let paneID = tab.bonsplitController.focusedPaneId {
                    DaemonOwnedPanes.openTab(in: tab, pane: paneID)
                } else {
                    _ = tab.newTerminalSurfaceInFocusedPane(focus: true)
                }
                _ = tab.closePanel(panelId, force: true)
            } else {
                notifications.clearNotifications(forTabId: tab.id)
                closeWorkspace(tab)
            }
            return
        }

        if !bypassConfirmation { await DaemonOwnedPanes.refreshBusy(for: tab.terminalPanel(for: panelId)) }
        if !bypassConfirmation, let terminalPanel = tab.terminalPanel(for: panelId),
           terminalPanel.needsConfirmClose() {
            closeConfirmationsInFlight.insert(key)
            defer { closeConfirmationsInFlight.remove(key) }
            guard await confirmClose(
                title: "Close tab?",
                message: "This will close the current tab.",
                acceptCmdD: false
            ) else { return }
        }

        // We already confirmed (if needed); bypass Bonsplit's delegate gating.
        _ = tab.closePanel(panelId, force: true)
    }

    func closePanelWithConfirmation(tabId: UUID, surfaceId: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        Task { @MainActor in
            await closePanelWithConfirmation(tab: tab, panelId: surfaceId)
        }
    }

    /// Entry point for Ghostty's `close_surface_cb`.
    ///
    /// A remote pane's child is the relay helper. Once it has exited, Ghostty
    /// closes the surface on the next key or text input ("press any key to
    /// close"), and in a live mirror `closePanel` forwards that close to the
    /// host, which ends the LIVE host pane the dead view was showing. A
    /// keystroke in a disconnected pane is not a request to end remote work,
    /// so it gets the same answer as the child exit itself: keep the slot and
    /// its Reconnect / Close banner.
    func closeSurfaceRequestedByGhostty(tabId: UUID, surfaceId: UUID, needsConfirmClose: Bool) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        if let panel = tab.terminalPanel(for: surfaceId),
           Self.ghosttyCloseKeepsPanel(
               isRemoteRelay: panel.isRemoteOrigin,
               childProcessExited: panel.surface.childProcessExited()
           ) {
#if DEBUG
            dlog(
                "surface.close.ghostty.preservedRemote tab=\(tabId.uuidString.prefix(5)) " +
                "surface=\(surfaceId.uuidString.prefix(5))"
            )
#endif
            return
        }
        if needsConfirmClose {
            closeRuntimeSurfaceWithConfirmation(tabId: tabId, surfaceId: surfaceId)
        } else {
            closeRuntimeSurface(tabId: tabId, surfaceId: surfaceId)
        }
    }

    nonisolated static func ghosttyCloseKeepsPanel(isRemoteRelay: Bool, childProcessExited: Bool) -> Bool {
        isRemoteRelay && childProcessExited
    }

    /// Runtime close requests from Ghostty should only ever target the specific surface.
    /// They must not escalate into workspace/window-close semantics for "last tab".
    func closeRuntimeSurfaceWithConfirmation(tabId: UUID, surfaceId: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        guard tab.panels[surfaceId] != nil else { return }

        Task { @MainActor in
            let key = CloseConfirmationKey(workspaceID: tab.id, panelID: surfaceId)
            guard !closeConfirmationsInFlight.contains(key) else { return }
            await DaemonOwnedPanes.refreshBusy(for: tab.terminalPanel(for: surfaceId))
            if let terminalPanel = tab.terminalPanel(for: surfaceId),
               terminalPanel.needsConfirmClose() {
                closeConfirmationsInFlight.insert(key)
                defer { closeConfirmationsInFlight.remove(key) }
                guard await confirmClose(
                    title: "Close tab?",
                    message: "This will close the current tab.",
                    acceptCmdD: false
                ) else { return }
            }

            _ = tab.closePanel(surfaceId, force: true)
            notifications.clearNotifications(forTabId: tab.id, surfaceId: surfaceId)
        }
    }

    /// Runtime close requests from Ghostty without confirmation (e.g. child-exit).
    /// This path must only close the addressed surface and must never close the workspace window.
    func closeRuntimeSurface(tabId: UUID, surfaceId: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        guard tab.panels[surfaceId] != nil else { return }
        let remoteLeaderTeam = TeamOrchestrator.shared.remoteLeaderTeamName(
            runtimeClosedPanelID: surfaceId,
            workspaceID: tabId
        )

#if DEBUG
        dlog(
            "surface.close.runtime tab=\(tabId.uuidString.prefix(5)) " +
            "surface=\(surfaceId.uuidString.prefix(5)) panelsBefore=\(tab.panels.count)"
        )
#endif

        // Keep AppKit first responder in sync with workspace focus before routing the close.
        // If split reparenting caused a temporary model/view mismatch, fallback close logic in
        // Workspace.closePanel uses focused selection to resolve the correct tab deterministically.
        reconcileFocusedPanelFromFirstResponderForKeyboard()
        let closed = tab.closePanel(surfaceId, force: true)
#if DEBUG
        dlog(
            "surface.close.runtime.done tab=\(tabId.uuidString.prefix(5)) " +
            "surface=\(surfaceId.uuidString.prefix(5)) closed=\(closed ? 1 : 0) panelsAfter=\(tab.panels.count)"
        )
#endif
        notifications.clearNotifications(forTabId: tab.id, surfaceId: surfaceId)
        if closed, let remoteLeaderTeam {
            Task { @MainActor in
                _ = await TeamOrchestrator.shared.recoverRemoteLeaderAfterRuntimeClose(
                    teamName: remoteLeaderTeam,
                    closedPanelID: surfaceId
                )
            }
        }
    }

    /// Close a panel because its child process exited (e.g. the user hit Ctrl+D).
    ///
    /// This should never prompt: the process is already gone, and Ghostty emits the
    /// `SHOW_CHILD_EXITED` action specifically so the host app can decide what to do.
    func closePanelAfterChildExited(tabId: UUID, surfaceId: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        guard let panel = tab.panels[surfaceId] else { return }

        // A remote pane's local child is only the relay helper. Its exit says
        // the peer connection was interrupted; it does not say the pane (or
        // its team member) was intentionally closed. `isRemoteOrigin` also
        // covers the short session-replacement window where the panel still
        // has its stable remote identity but the old session has been detached.
        // PeerRelaySession has already installed a disconnect banner with
        // Reconnect / Close actions, so keep the slot alive instead of routing
        // this through the ordinary shell child-exit path and silently deleting
        // the leader.
        let isRemoteRelay = (panel as? TerminalPanel)?.isRemoteOrigin == true
        if Self.shouldPreservePanelAfterChildExit(isRemoteRelay: isRemoteRelay) {
#if DEBUG
            dlog(
                "surface.close.childExited.preservedRemote tab=\(tabId.uuidString.prefix(5)) " +
                "surface=\(surfaceId.uuidString.prefix(5))"
            )
#endif
            return
        }

#if DEBUG
        dlog(
            "surface.close.childExited tab=\(tabId.uuidString.prefix(5)) " +
            "surface=\(surfaceId.uuidString.prefix(5)) panels=\(tab.panels.count) workspaces=\(tabs.count)"
        )
#endif

        // Child-exit on the last panel should collapse the workspace, matching explicit close
        // semantics (and close the window when it was the last workspace).
        if tab.panels.count <= 1 {
            if tabs.count <= 1 {
                if let app = AppDelegate.shared {
                    notifications.clearNotifications(forTabId: tabId)
                    app.closeMainWindowContainingTabId(tabId)
                } else {
                    // Headless/test fallback when no AppDelegate window context exists.
                    closeRuntimeSurface(tabId: tabId, surfaceId: surfaceId)
                }
            } else {
                closeWorkspace(tab)
            }
            return
        }

        closeRuntimeSurface(tabId: tabId, surfaceId: surfaceId)
    }

    static func shouldPreservePanelAfterChildExit(isRemoteRelay: Bool) -> Bool {
        isRemoteRelay
    }

    private func workspaceNeedsConfirmClose(_ workspace: Workspace) -> Bool {
#if DEBUG
        if termMeshEnv("UI_TEST_FORCE_CONFIRM_CLOSE_WORKSPACE") == "1" {
            return true
        }
#endif
        return workspace.needsConfirmClose()
    }

    func titleForTab(_ tabId: UUID) -> String? {
        tabs.first(where: { $0.id == tabId })?.title
    }

    // MARK: - Panel/Surface ID Access

    /// Returns the focused panel ID for a tab (replaces focusedSurfaceId)
    func focusedPanelId(for tabId: UUID) -> UUID? {
        tabs.first(where: { $0.id == tabId })?.focusedPanelId
    }

    /// Returns the focused panel if it's a BrowserPanel, nil otherwise
    var focusedBrowserPanel: BrowserPanel? {
        guard let tab = selectedWorkspace,
              let panelId = tab.focusedPanelId else { return nil }
        return tab.panels[panelId] as? BrowserPanel
    }

    @discardableResult
    func zoomInFocusedBrowser() -> Bool {
        focusedBrowserPanel?.zoomIn() ?? false
    }

    @discardableResult
    func zoomOutFocusedBrowser() -> Bool {
        focusedBrowserPanel?.zoomOut() ?? false
    }

    @discardableResult
    func resetZoomFocusedBrowser() -> Bool {
        focusedBrowserPanel?.resetZoom() ?? false
    }

    @discardableResult
    func toggleDeveloperToolsFocusedBrowser() -> Bool {
        focusedBrowserPanel?.toggleDeveloperTools() ?? false
    }

    @discardableResult
    func showJavaScriptConsoleFocusedBrowser() -> Bool {
        focusedBrowserPanel?.showDeveloperToolsConsole() ?? false
    }

    /// Backwards compatibility: returns the focused surface ID
    func focusedSurfaceId(for tabId: UUID) -> UUID? {
        focusedPanelId(for: tabId)
    }

    func rememberFocusedSurface(tabId: UUID, surfaceId: UUID) {
        lastFocusedPanelByTab[tabId] = surfaceId
    }

    func applyWindowBackgroundForSelectedTab() {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }),
              let terminalPanel = tab.focusedTerminalPanel else { return }
        terminalPanel.applyWindowBackgroundIfActive()
    }

    private func focusSelectedTabPanel(previousTabId: UUID?) {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }) else { return }

        // Try to restore previous focus
        if let restoredPanelId = lastFocusedPanelByTab[selectedTabId],
           tab.panels[restoredPanelId] != nil,
           tab.focusedPanelId != restoredPanelId {
            tab.focusPanel(restoredPanelId)
        }

        // Focus the panel
        guard let panelId = tab.focusedPanelId,
              let panel = tab.panels[panelId] else { return }

        // Defer unfocusing the previous workspace's panel until ContentView confirms handoff
        // completion (new workspace has focus or timeout fallback), to avoid a visible freeze gap.
        if let previousTabId,
           let previousTab = tabs.first(where: { $0.id == previousTabId }),
           let previousPanelId = previousTab.focusedPanelId,
           previousTab.panels[previousPanelId] != nil {
            replacePendingWorkspaceUnfocusTarget(
                with: (tabId: previousTabId, panelId: previousPanelId)
            )
        }

        panel.focus()
    }

    func completePendingWorkspaceUnfocus(reason: String) {
        guard let pending = pendingWorkspaceUnfocusTarget else { return }
        // If this tab became selected again before handoff completion, drop the stale
        // pending entry so it cannot be flushed later and deactivate the selected workspace.
        guard Self.shouldUnfocusPendingWorkspace(
            pendingTabId: pending.tabId,
            selectedTabId: selectedTabId
        ) else {
            pendingWorkspaceUnfocusTarget = nil
#if DEBUG
            dlog(
                "ws.unfocus.drop tab=\(Self.debugShortWorkspaceId(pending.tabId)) panel=\(String(pending.panelId.uuidString.prefix(5))) reason=selected_again"
            )
#endif
            return
        }
        pendingWorkspaceUnfocusTarget = nil
        unfocusWorkspacePanel(tabId: pending.tabId, panelId: pending.panelId)
#if DEBUG
        if let snapshot = debugCurrentWorkspaceSwitchSnapshot() {
            let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
            dlog(
                "ws.unfocus.complete id=\(snapshot.id) dt=\(Self.debugMsText(dtMs)) " +
                "tab=\(Self.debugShortWorkspaceId(pending.tabId)) panel=\(String(pending.panelId.uuidString.prefix(5))) reason=\(reason)"
            )
        } else {
            dlog(
                "ws.unfocus.complete id=none tab=\(Self.debugShortWorkspaceId(pending.tabId)) " +
                "panel=\(String(pending.panelId.uuidString.prefix(5))) reason=\(reason)"
            )
        }
#endif
    }

    private func replacePendingWorkspaceUnfocusTarget(with next: (tabId: UUID, panelId: UUID)) {
        if let current = pendingWorkspaceUnfocusTarget,
           current.tabId == next.tabId,
           current.panelId == next.panelId {
            return
        }

        if let current = pendingWorkspaceUnfocusTarget {
            // Never unfocus the currently selected workspace when replacing stale pending state.
            if Self.shouldUnfocusPendingWorkspace(
                pendingTabId: current.tabId,
                selectedTabId: selectedTabId
            ) {
                unfocusWorkspacePanel(tabId: current.tabId, panelId: current.panelId)
#if DEBUG
                dlog(
                    "ws.unfocus.flush tab=\(Self.debugShortWorkspaceId(current.tabId)) panel=\(String(current.panelId.uuidString.prefix(5))) reason=replaced"
                )
#endif
            } else {
#if DEBUG
                dlog(
                    "ws.unfocus.drop tab=\(Self.debugShortWorkspaceId(current.tabId)) panel=\(String(current.panelId.uuidString.prefix(5))) reason=replaced_selected"
                )
#endif
            }
        }

        pendingWorkspaceUnfocusTarget = next
#if DEBUG
        if let snapshot = debugCurrentWorkspaceSwitchSnapshot() {
            let dtMs = (CACurrentMediaTime() - snapshot.startedAt) * 1000
            dlog(
                "ws.unfocus.defer id=\(snapshot.id) dt=\(Self.debugMsText(dtMs)) " +
                "tab=\(Self.debugShortWorkspaceId(next.tabId)) panel=\(String(next.panelId.uuidString.prefix(5)))"
            )
        } else {
            dlog(
                "ws.unfocus.defer id=none tab=\(Self.debugShortWorkspaceId(next.tabId)) panel=\(String(next.panelId.uuidString.prefix(5)))"
            )
        }
#endif
    }

    private func unfocusWorkspacePanel(tabId: UUID, panelId: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabId }),
              let panel = tab.panels[panelId] else { return }
        panel.unfocus()
    }

    static func shouldUnfocusPendingWorkspace(pendingTabId: UUID, selectedTabId: UUID?) -> Bool {
        selectedTabId != pendingTabId
    }

    private func markFocusedPanelReadIfActive(tabId: UUID) {
        let shouldSuppressFlash = suppressFocusFlash
        suppressFocusFlash = false
        guard !shouldSuppressFlash else { return }
        guard AppFocusState.isAppActive() else { return }
        guard let panelId = focusedPanelId(for: tabId) else { return }
        markPanelReadOnFocusIfActive(tabId: tabId, panelId: panelId)
    }

    private func markPanelReadOnFocusIfActive(tabId: UUID, panelId: UUID) {
        guard selectedTabId == tabId else { return }
        guard !suppressFocusFlash else { return }
        guard AppFocusState.isAppActive() else { return }
        guard notifications.hasUnreadNotification(forTabId: tabId, surfaceId: panelId) else { return }
        if let tab = tabs.first(where: { $0.id == tabId }) {
            tab.triggerNotificationFocusFlash(panelId: panelId, requiresSplit: false, shouldFocus: false)
        }
        notifications.markRead(forTabId: tabId, surfaceId: panelId)
    }

    private func enqueuePanelTitleUpdate(tabId: UUID, panelId: UUID, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = PanelTitleUpdateKey(tabId: tabId, panelId: panelId)
        guard Self.shouldEnqueuePanelTitleUpdate(
            lastReceivedTitle: lastReceivedPanelTitles[key],
            newTitle: trimmed
        ) else { return }
        prunePanelTitleDeduplicationCacheIfNeeded(adding: key)
        lastReceivedPanelTitles[key] = trimmed
        pendingPanelTitleUpdates[key] = trimmed
        // Terminal programs may update their title continuously while the app is
        // inactive. Publishing those strings through Workspace/@Published wakes
        // every sidebar subscriber and can keep hidden NSHostingView graphs in a
        // layout loop. Preserve only the newest value per surface; the activation
        // observer above publishes the accumulated snapshot once it is visible.
        guard AppFocusState.isAppActive() else { return }
        panelTitleUpdateCoalescer.signal { [weak self] in
            self?.flushPendingPanelTitleUpdates()
        }
    }

    static func shouldEnqueuePanelTitleUpdate(
        lastReceivedTitle: String?,
        newTitle: String
    ) -> Bool {
        lastReceivedTitle != newTitle
    }

    private func prunePanelTitleDeduplicationCacheIfNeeded(adding key: PanelTitleUpdateKey) {
        guard lastReceivedPanelTitles[key] == nil,
              lastReceivedPanelTitles.count >= 512 else { return }
        let validKeys = Set(tabs.flatMap { tab in
            tab.panels.keys.map { PanelTitleUpdateKey(tabId: tab.id, panelId: $0) }
        })
        lastReceivedPanelTitles = lastReceivedPanelTitles.filter { validKeys.contains($0.key) }
    }

    private func flushPendingPanelTitleUpdates() {
        // A flush scheduled while active can run after the app resigns active.
        // Keep the snapshot queued rather than publishing into an inactive graph.
        guard AppFocusState.isAppActive() else { return }
        guard !pendingPanelTitleUpdates.isEmpty else { return }
        let updates = pendingPanelTitleUpdates
        pendingPanelTitleUpdates.removeAll(keepingCapacity: true)
        for (key, title) in updates {
            updatePanelTitle(tabId: key.tabId, panelId: key.panelId, title: title)
        }
    }

    private func updatePanelTitle(tabId: UUID, panelId: UUID, title: String) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        let didChange = tab.updatePanelTitle(panelId: panelId, title: title)
        guard didChange else { return }

        // Update window title if this is the selected tab and focused panel
        if selectedTabId == tabId && tab.focusedPanelId == panelId {
            updateWindowTitle(for: tab)
        }
    }

    func focusedSurfaceTitleDidChange(tabId: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabId }),
              let focusedPanelId = tab.focusedPanelId,
              let title = tab.panelTitles[focusedPanelId] else { return }
        tab.applyProcessTitle(title)
        if selectedTabId == tabId {
            updateWindowTitle(for: tab)
        }
    }

    private func updateWindowTitleForSelectedTab() {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }) else {
            updateWindowTitle(for: nil)
            return
        }
        updateWindowTitle(for: tab)
    }

    private func updateWindowTitle(for tab: Workspace?) {
        let title = windowTitle(for: tab)
        let targetWindow = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first
        targetWindow?.title = title
    }

    private func windowTitle(for tab: Workspace?) -> String {
        guard let tab else { return "Term-Mesh" }
        let trimmedTitle = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            return trimmedTitle
        }
        let trimmedDirectory = tab.currentDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedDirectory.isEmpty ? "Term-Mesh" : trimmedDirectory
    }

    func focusTab(_ tabId: UUID, surfaceId: UUID? = nil, suppressFlash: Bool = false) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        if let surfaceId, tab.panels[surfaceId] != nil {
            // Keep selected-surface intent stable across selectedTabId didSet async restore.
            lastFocusedPanelByTab[tabId] = surfaceId
        }
        selectedTabId = tabId
        NotificationCenter.default.post(
            name: .ghosttyDidFocusTab,
            object: nil,
            userInfo: [GhosttyNotificationKey.tabId: tabId]
        )

        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.unhide(nil)
            if let window = NSApp.keyWindow ?? NSApp.windows.first {
                window.makeKeyAndOrderFront(nil)
            }
        }

        if let surfaceId {
            if !suppressFlash {
                focusSurface(tabId: tabId, surfaceId: surfaceId)
            } else {
                tab.focusPanel(surfaceId)
            }
        }
    }

    func focusTabFromNotification(_ tabId: UUID, surfaceId: UUID? = nil) {
        let wasSelected = selectedTabId == tabId
        let desiredPanelId = surfaceId ?? tabs.first(where: { $0.id == tabId })?.focusedPanelId
#if DEBUG
        if let desiredPanelId {
            AppDelegate.shared?.armJumpUnreadFocusRecord(tabId: tabId, surfaceId: desiredPanelId)
        }
#endif
        suppressFocusFlash = true
        focusTab(tabId, surfaceId: desiredPanelId, suppressFlash: true)
        if wasSelected {
            suppressFocusFlash = false
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self,
                  let tab = self.tabs.first(where: { $0.id == tabId }) else { return }
            let targetPanelId = desiredPanelId ?? tab.focusedPanelId
            guard let targetPanelId,
                  tab.panels[targetPanelId] != nil else { return }
            guard self.notifications.hasUnreadNotification(forTabId: tabId, surfaceId: targetPanelId) else { return }
            tab.triggerNotificationFocusFlash(panelId: targetPanelId, requiresSplit: false, shouldFocus: true)
            self.notifications.markRead(forTabId: tabId, surfaceId: targetPanelId)
        }
    }

    func focusSurface(tabId: UUID, surfaceId: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return }
        tab.focusPanel(surfaceId)
    }

    func selectNextTab() {
        guard let currentId = selectedTabId,
              let currentIndex = tabs.firstIndex(where: { $0.id == currentId }) else { return }
        let nextIndex = (currentIndex + 1) % tabs.count
#if DEBUG
        let nextId = tabs[nextIndex].id
        debugWorkspaceSwitchCounter &+= 1
        debugWorkspaceSwitchId = debugWorkspaceSwitchCounter
        debugWorkspaceSwitchStartTime = CACurrentMediaTime()
        dlog(
            "ws.switch.begin id=\(debugWorkspaceSwitchId) dir=next from=\(Self.debugShortWorkspaceId(currentId)) " +
            "to=\(Self.debugShortWorkspaceId(nextId)) hot=\(isWorkspaceCycleHot ? 1 : 0) tabs=\(tabs.count)"
        )
#endif
        activateWorkspaceCycleHotWindow()
        selectedTabId = tabs[nextIndex].id
    }

    func selectPreviousTab() {
        guard let currentId = selectedTabId,
              let currentIndex = tabs.firstIndex(where: { $0.id == currentId }) else { return }
        let prevIndex = (currentIndex - 1 + tabs.count) % tabs.count
#if DEBUG
        let prevId = tabs[prevIndex].id
        debugWorkspaceSwitchCounter &+= 1
        debugWorkspaceSwitchId = debugWorkspaceSwitchCounter
        debugWorkspaceSwitchStartTime = CACurrentMediaTime()
        dlog(
            "ws.switch.begin id=\(debugWorkspaceSwitchId) dir=prev from=\(Self.debugShortWorkspaceId(currentId)) " +
            "to=\(Self.debugShortWorkspaceId(prevId)) hot=\(isWorkspaceCycleHot ? 1 : 0) tabs=\(tabs.count)"
        )
#endif
        activateWorkspaceCycleHotWindow()
        selectedTabId = tabs[prevIndex].id
    }

    private func activateWorkspaceCycleHotWindow() {
        workspaceCycleGeneration &+= 1
        let generation = workspaceCycleGeneration
#if DEBUG
        let switchId = debugWorkspaceSwitchId
        let switchDtMs = debugWorkspaceSwitchStartTime > 0
            ? (CACurrentMediaTime() - debugWorkspaceSwitchStartTime) * 1000
            : 0
#endif
        if !isWorkspaceCycleHot {
            isWorkspaceCycleHot = true
#if DEBUG
            dlog(
                "ws.hot.on id=\(switchId) gen=\(generation) dt=\(Self.debugMsText(switchDtMs))"
            )
#endif
        }

        let hadPendingCooldown = workspaceCycleCooldownTask != nil
        workspaceCycleCooldownTask?.cancel()
#if DEBUG
        if hadPendingCooldown {
            dlog(
                "ws.hot.cancelPrev id=\(switchId) gen=\(generation) dt=\(Self.debugMsText(switchDtMs))"
            )
        }
#endif
        workspaceCycleCooldownTask = Task { [weak self, generation] in
            do {
                try await Task.sleep(nanoseconds: 220_000_000)
            } catch {
#if DEBUG
                await MainActor.run {
                    guard let self else { return }
                    let dtMs = self.debugWorkspaceSwitchStartTime > 0
                        ? (CACurrentMediaTime() - self.debugWorkspaceSwitchStartTime) * 1000
                        : 0
                    dlog(
                        "ws.hot.cooldownCanceled id=\(self.debugWorkspaceSwitchId) gen=\(generation) dt=\(Self.debugMsText(dtMs))"
                    )
                }
#endif
                return
            }
            await MainActor.run {
                guard let self else { return }
                guard self.workspaceCycleGeneration == generation else { return }
#if DEBUG
                let dtMs = self.debugWorkspaceSwitchStartTime > 0
                    ? (CACurrentMediaTime() - self.debugWorkspaceSwitchStartTime) * 1000
                    : 0
                dlog(
                    "ws.hot.off id=\(self.debugWorkspaceSwitchId) gen=\(generation) dt=\(Self.debugMsText(dtMs))"
                )
#endif
                self.isWorkspaceCycleHot = false
                self.workspaceCycleCooldownTask = nil
            }
        }
    }

#if DEBUG
    func debugCurrentWorkspaceSwitchSnapshot() -> (id: UInt64, startedAt: CFTimeInterval)? {
        guard debugWorkspaceSwitchId > 0, debugWorkspaceSwitchStartTime > 0 else { return nil }
        return (debugWorkspaceSwitchId, debugWorkspaceSwitchStartTime)
    }

    private static func debugShortWorkspaceId(_ id: UUID?) -> String {
        guard let id else { return "nil" }
        return String(id.uuidString.prefix(5))
    }

    private static func debugMsText(_ ms: Double) -> String {
        String(format: "%.2fms", ms)
    }
#endif

    func selectTab(at index: Int) {
        guard index >= 0 && index < tabs.count else { return }
        selectedTabId = tabs[index].id
    }

    func selectLastTab() {
        guard let lastTab = tabs.last else { return }
        selectedTabId = lastTab.id
    }

    // MARK: - Surface Navigation

    /// Select the next surface in the currently focused pane of the selected workspace
    func selectNextSurface() {
        selectedWorkspace?.selectNextSurface()
    }

    /// Select the previous surface in the currently focused pane of the selected workspace
    func selectPreviousSurface() {
        selectedWorkspace?.selectPreviousSurface()
    }

    /// Select a surface by index in the currently focused pane of the selected workspace
    func selectSurface(at index: Int) {
        selectedWorkspace?.selectSurface(at: index)
    }

    /// Select the last surface in the currently focused pane of the selected workspace
    func selectLastSurface() {
        selectedWorkspace?.selectLastSurface()
    }

    /// Create a new terminal surface in the focused pane of the selected workspace
    func newSurface() {
        // Cmd+T should always focus the newly created surface.
        if let workspace = selectedWorkspace,
           let paneID = workspace.bonsplitController.focusedPaneId,
           DaemonOwnedPanes.applies(to: workspace) {
            DaemonOwnedPanes.openTab(in: workspace, pane: paneID)
            return
        }
        selectedWorkspace?.newTerminalSurfaceInFocusedPane(focus: true)
    }

    // MARK: - Split Creation

    /// Create a new split in the current tab
    func createSplit(direction: SplitDirection) {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }),
              let focusedPanelId = tab.focusedPanelId else { return }
        sentryBreadcrumb("split.create", data: ["direction": String(describing: direction)])
        if DaemonOwnedPanes.applies(to: tab) {
            DaemonOwnedPanes.openSplit(
                in: tab,
                from: focusedPanelId,
                orientation: direction.orientation,
                insertFirst: direction.insertFirst
            )
            return
        }
        _ = newSplit(tabId: selectedTabId, surfaceId: focusedPanelId, direction: direction)
    }

    /// Create a new browser split from the currently focused panel.
    @discardableResult
    func createBrowserSplit(direction: SplitDirection, url: URL? = nil) -> UUID? {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }),
              let focusedPanelId = tab.focusedPanelId else { return nil }
        return newBrowserSplit(
            tabId: selectedTabId,
            fromPanelId: focusedPanelId,
            orientation: direction.orientation,
            insertFirst: direction.insertFirst,
            url: url
        )
    }

    /// Spawn N agent sessions as splits in the current workspace (F-06).
    /// Each agent gets its own worktree sandbox and is bound to its panel.
    func spawnAgentSessions(count: Int, command: String? = nil) {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }),
              let focusedPanelId = tab.focusedPanelId else { return }

        // Determine repo path from the focused terminal panel's directory
        let focusedDir = tab.panelDirectories[focusedPanelId] ?? ""
        let currentDir = focusedDir.isEmpty ? tab.currentDirectory : focusedDir
        let daemon = self.daemon

        // Move findGitRoot and spawnAgents off the main thread to avoid blocking UI (TERM-MESH-B)
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let repoPath = daemon.findGitRoot(from: currentDir), !repoPath.isEmpty else {
                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = "Spawn Agents"
                    alert.informativeText = "Current directory is not inside a git repository."
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "OK")
                    alert.presentAsSheet()
                }
                return
            }

            // Show indeterminate progress while spawning
            await MainActor.run { [weak self] in self?.titlebarProgress = .indeterminate("Spawning \(count) agent\(count > 1 ? "s" : "")…", color: .green) }

            let sessions = daemon.spawnAgents(repoPath: repoPath, count: count, name: nil, command: command)
            guard !sessions.isEmpty else {
                await MainActor.run { [weak self] in
                    self?.titlebarProgress = nil
                    let alert = NSAlert()
                    alert.messageText = "Spawn Agents"
                    alert.informativeText = "Failed to spawn agent sessions. Is term-meshd running?"
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "OK")
                    alert.presentAsSheet()
                }
                return
            }

            await MainActor.run { [weak self] in
                guard let self,
                      let tab = self.tabs.first(where: { $0.id == selectedTabId }),
                      let focusedPanelId = tab.focusedPanelId else {
                    self?.titlebarProgress = nil
                    return
                }

                let count = sessions.count

                // Grid layout: aspect-ratio-aware grid on the right side of the leader pane.
                // Chooses (cols, rows) so each agent pane is closest to square.
                let snapshot = tab.bonsplitController.layoutSnapshot()
                let containerSize: CGSize
                if snapshot.containerFrame.width > 0, snapshot.containerFrame.height > 0 {
                    containerSize = CGSize(width: snapshot.containerFrame.width, height: snapshot.containerFrame.height)
                } else if let screen = NSScreen.main?.visibleFrame {
                    containerSize = CGSize(width: screen.width, height: screen.height)
                } else {
                    containerSize = .zero
                }
                let (numCols, _) = self.optimalGridDimensions(
                    count: count, containerSize: containerSize, hasLeader: true
                )

                // Helper to bind a session to a newly created panel
                var created = 0
                let bindSession = { [weak self] (session: AgentSessionInfo, panelId: UUID) in
                    if let panel = tab.panels[panelId] as? TerminalPanel {
                        panel.agentSessionId = session.id
                        panel.updateTitle("🔀 [\(session.worktreeBranch)] \(session.name)")
                    }
                    created += 1
                    self?.titlebarProgress = .determinate(
                        Double(created) / Double(count),
                        label: "Spawning agents (\(created)/\(count))…",
                        color: .green
                    )
                    DispatchQueue.global(qos: .utility).async {
                        let _ = daemon.bindAgentPanel(
                            sessionId: session.id,
                            panelId: panelId.uuidString
                        )
                    }
                }

                // Assign sessions to grid cells: grid[col][row]
                var grid: [[Int]] = Array(repeating: [], count: numCols)
                for i in 0..<count {
                    grid[i % numCols].append(i)
                }

                // Phase 1: Create the first pane in each column (right splits chained L→R)
                // Each column splits from the previous column for natural left-to-right order.
                var columnTopPanelIds: [UUID] = []
                for col in 0..<numCols {
                    let sessionIdx = grid[col][0]
                    let splitFrom = columnTopPanelIds.last ?? focusedPanelId
                    if let panelId = self.newSplit(
                        tabId: selectedTabId,
                        surfaceId: splitFrom,
                        direction: .right,
                        focus: false,
                        workingDirectory: sessions[sessionIdx].worktreePath,
                        command: sessions[sessionIdx].command
                    ) {
                        bindSession(sessions[sessionIdx], panelId)
                        columnTopPanelIds.append(panelId)
                    }
                }

                // Phase 2: Split each column down to create rows
                for col in 0..<numCols {
                    guard col < columnTopPanelIds.count else { break }
                    var lastRowPanelId = columnTopPanelIds[col]
                    for rowIdx in 1..<grid[col].count {
                        let sessionIdx = grid[col][rowIdx]
                        if let panelId = self.newSplit(
                            tabId: selectedTabId,
                            surfaceId: lastRowPanelId,
                            direction: .down,
                            focus: false,
                            workingDirectory: sessions[sessionIdx].worktreePath,
                            command: sessions[sessionIdx].command
                        ) {
                            bindSession(sessions[sessionIdx], panelId)
                            lastRowPanelId = panelId
                        }
                    }
                }

                // Phase 3: Equalize splits via tree snapshot
                // Delay to let bonsplit complete its layout pass before setting divider positions.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    self?.equalizeAgentGrid(workspace: tab)

                    // Clear progress after a brief delay
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        withAnimation(.easeOut(duration: 0.3)) {
                            self?.titlebarProgress = nil
                        }
                    }
                }
            }
        }
    }

    /// Compute optimal (cols, rows) so each pane's aspect ratio is closest to 1:1 (square).
    /// Falls back to fixed column logic when container size is unavailable.
    private func optimalGridDimensions(
        count: Int,
        containerSize: CGSize,
        hasLeader: Bool
    ) -> (cols: Int, rows: Int) {
        guard count > 1 else { return (1, 1) }

        // When a leader pane exists, agent area is roughly count/(count+1) of total width
        let agentWidth: CGFloat
        let agentHeight: CGFloat = containerSize.height
        if hasLeader {
            agentWidth = containerSize.width * CGFloat(count) / CGFloat(count + 1)
        } else {
            agentWidth = containerSize.width
        }

        guard agentWidth > 0, agentHeight > 0 else {
            // Fallback: fixed column logic
            if count <= 3 { return (1, count) }
            if count <= 8 { return (2, Int(ceil(Double(count) / 2.0))) }
            return (3, Int(ceil(Double(count) / 3.0)))
        }

        var bestCols = 1
        var bestRatio = CGFloat.greatestFiniteMagnitude

        for cols in 1...count {
            let rows = Int(ceil(Double(count) / Double(cols)))
            let cellW = agentWidth / CGFloat(cols)
            let cellH = agentHeight / CGFloat(rows)
            let ratio = max(cellW / cellH, cellH / cellW)

            if ratio < bestRatio {
                bestRatio = ratio
                bestCols = cols
            }
        }

        let bestRows = Int(ceil(Double(count) / Double(bestCols)))
        return (bestCols, bestRows)
    }

    /// Equalize split dividers for uniform grid cells.
    /// H-splits use column-count (equal column widths regardless of row count).
    /// V-splits use leaf-count (equal row heights within each column).
    private func equalizeAgentGrid(workspace: Workspace) {
        func columnCount(_ node: ExternalTreeNode) -> Int {
            switch node {
            case .pane: return 1
            case .split(let s):
                if s.orientation == "horizontal" {
                    return columnCount(s.first) + columnCount(s.second)
                } else {
                    return 1
                }
            }
        }
        func leafCount(_ node: ExternalTreeNode) -> Int {
            switch node {
            case .pane: return 1
            case .split(let s): return leafCount(s.first) + leafCount(s.second)
            }
        }
        func equalizeSplits(_ node: ExternalTreeNode) {
            guard case .split(let splitNode) = node else { return }
            let ratio: Double
            if splitNode.orientation == "horizontal" {
                let leftCols = columnCount(splitNode.first)
                let rightCols = columnCount(splitNode.second)
                ratio = Double(leftCols) / Double(leftCols + rightCols)
            } else {
                let leftLeaves = leafCount(splitNode.first)
                let rightLeaves = leafCount(splitNode.second)
                ratio = Double(leftLeaves) / Double(leftLeaves + rightLeaves)
            }
            if let splitId = UUID(uuidString: splitNode.id) {
                workspace.bonsplitController.setDividerPosition(CGFloat(ratio), forSplit: splitId)
            }
            equalizeSplits(splitNode.first)
            equalizeSplits(splitNode.second)
        }
        let tree = workspace.bonsplitController.treeSnapshot()
        equalizeSplits(tree)
    }

    /// Spawn N plain CLI terminal panes without worktrees.
    /// Uses the same balanced grid layout as spawnAgentSessions.
    func spawnCLISessions(count: Int, command: String? = nil, newWorkspace: Bool = false) {
        // Suppress shell banners (e.g. motd, figlet) so commands run reliably.
        let spawnEnv: [String: String] = [
            "TERMMESH_SPAWN_CLI": "1",
            "CMUX_TEAM_AGENT": "1",
        ]

        let tab: Workspace
        let rootPanelId: UUID

        if newWorkspace {
            // Create a new workspace tab with CLI panes filling the entire space.
            // Pass command directly so the shell executes it on startup (no sendText timing issues).
            let ws = addWorkspace(select: true, command: command, environment: spawnEnv)
            tab = ws
            guard let firstPanel = ws.focusedPanelId else { return }
            rootPanelId = firstPanel
            ws.setPanelCustomTitle(panelId: firstPanel, title: "CLI 1")
        } else {
            guard let selectedTabId,
                  let t = tabs.first(where: { $0.id == selectedTabId }),
                  let focusedPanelId = t.focusedPanelId else { return }
            tab = t
            rootPanelId = focusedPanelId
        }

        let tabId = tab.id

        titlebarProgress = .indeterminate("Creating \(count) terminal\(count > 1 ? "s" : "")…", color: .blue)

        // For new workspace, the first pane is already CLI 1 — create count-1 more splits
        let splitsNeeded = newWorkspace ? count - 1 : count

        // Aspect-ratio-aware grid: choose (cols, rows) so each pane is closest to square.
        let snapshot = tab.bonsplitController.layoutSnapshot()
        let containerSize: CGSize
        if snapshot.containerFrame.width > 0, snapshot.containerFrame.height > 0 {
            containerSize = CGSize(width: snapshot.containerFrame.width, height: snapshot.containerFrame.height)
        } else if let screen = NSScreen.main?.visibleFrame {
            containerSize = CGSize(width: screen.width, height: screen.height)
        } else {
            containerSize = .zero
        }
        let (numCols, _) = optimalGridDimensions(
            count: count, containerSize: containerSize, hasLeader: !newWorkspace
        )

        // Get working directory
        let workDir = tab.panelDirectories[rootPanelId] ?? tab.currentDirectory

        var created = newWorkspace ? 1 : 0
        let totalCount = count
        let setTitle = { (panelId: UUID, index: Int) in
            tab.setPanelCustomTitle(panelId: panelId, title: "CLI \(index + 1)")
            created += 1
            self.titlebarProgress = .determinate(
                Double(created) / Double(totalCount),
                label: "Creating terminals (\(created)/\(totalCount))…",
                color: .blue
            )
        }

        if newWorkspace && splitsNeeded > 0 {
            // For new workspace: build grid from the root pane
            // Assign all count panes (including root=0) to grid cells
            var grid: [[Int]] = Array(repeating: [], count: numCols)
            for i in 0..<count {
                grid[i % numCols].append(i)
            }

            // The root pane is grid[0][0]. Chain splits L→R for natural column order.
            var columnTopPanelIds: [UUID] = [rootPanelId]  // col 0 = root pane
            for col in 1..<numCols {
                let idx = grid[col][0]
                if let panelId = self.newSplit(
                    tabId: tabId, surfaceId: columnTopPanelIds.last!,
                    direction: .right, focus: false,
                    workingDirectory: workDir, command: command,
                    environment: spawnEnv
                ) {
                    setTitle(panelId, idx)
                    columnTopPanelIds.append(panelId)
                }
            }

            // Split each column down for rows
            for col in 0..<numCols {
                guard col < columnTopPanelIds.count else { break }
                var lastRowPanelId = columnTopPanelIds[col]
                let startRow = (col == 0) ? 1 : 1  // col 0 row 0 is root (already titled)
                for rowIdx in startRow..<grid[col].count {
                    let idx = grid[col][rowIdx]
                    if let panelId = self.newSplit(
                        tabId: tabId, surfaceId: lastRowPanelId,
                        direction: .down, focus: false,
                        workingDirectory: workDir, command: command,
                        environment: spawnEnv
                    ) {
                        setTitle(panelId, idx)
                        lastRowPanelId = panelId
                    }
                }
            }
        } else if !newWorkspace {
            // Existing workspace: splits to the right of leader (original behavior)
            let numColsActual = numCols
            var grid: [[Int]] = Array(repeating: [], count: numColsActual)
            for i in 0..<count {
                grid[i % numColsActual].append(i)
            }

            var columnTopPanelIds: [UUID] = []
            for col in 0..<numColsActual {
                let idx = grid[col][0]
                let splitFrom = columnTopPanelIds.last ?? rootPanelId
                if let panelId = self.newSplit(
                    tabId: tabId, surfaceId: splitFrom,
                    direction: .right, focus: false,
                    workingDirectory: workDir, command: command,
                    environment: spawnEnv
                ) {
                    setTitle(panelId, idx)
                    columnTopPanelIds.append(panelId)
                }
            }

            for col in 0..<numColsActual {
                guard col < columnTopPanelIds.count else { break }
                var lastRowPanelId = columnTopPanelIds[col]
                for rowIdx in 1..<grid[col].count {
                    let idx = grid[col][rowIdx]
                    if let panelId = self.newSplit(
                        tabId: tabId, surfaceId: lastRowPanelId,
                        direction: .down, focus: false,
                        workingDirectory: workDir, command: command,
                        environment: spawnEnv
                    ) {
                        setTitle(panelId, idx)
                        lastRowPanelId = panelId
                    }
                }
            }
        }

        // Equalize splits (delay to let bonsplit complete layout pass)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.equalizeAgentGrid(workspace: tab)

            // Clear progress
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                withAnimation(.easeOut(duration: 0.3)) {
                    self?.titlebarProgress = nil
                }
            }
        }
    }

    /// Reconnect a detached agent session to a new split panel.
    /// Unlike spawnAgentSessions, this does NOT create a worktree or run a command —
    /// it opens a shell in the existing worktree directory and binds the panel to the session.
    func reconnectAgentSession(sessionId: String) {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }),
              let focusedPanelId = tab.focusedPanelId else { return }

        let daemon = self.daemon
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let session = daemon.getAgent(id: sessionId) else {
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "Reconnect Agent"
                    alert.informativeText = "Agent session not found."
                    alert.alertStyle = .warning
                    alert.addButton(withTitle: "OK")
                    alert.presentAsSheet()
                }
                return
            }

            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let tab = self.tabs.first(where: { $0.id == selectedTabId }) else { return }

                if let panelId = self.newSplit(
                    tabId: selectedTabId,
                    surfaceId: focusedPanelId,
                    direction: .right,
                    focus: true,
                    workingDirectory: session.worktreePath,
                    command: nil
                ) {
                    if let panel = tab.panels[panelId] as? TerminalPanel {
                        panel.agentSessionId = session.id
                        panel.updateTitle("🔀 [\(session.worktreeBranch)] \(session.name)")
                    }
                    DispatchQueue.global(qos: .utility).async {
                        let _ = daemon.bindAgentPanel(
                            sessionId: session.id,
                            panelId: panelId.uuidString
                        )
                    }
                }
            }
        }
    }

    /// Refresh Bonsplit right-side action button tooltips for all workspaces.
    func refreshSplitButtonTooltips() {
        for workspace in tabs {
            workspace.refreshSplitButtonTooltips()
        }
    }

    // MARK: - Pane Focus Navigation

    /// Move focus to an adjacent pane in the specified direction
    func movePaneFocus(direction: NavigationDirection) {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }) else { return }
        tab.moveFocus(direction: direction)
    }

    /// Focus the next pane in sequential order (wraps around)
    func focusNextPane() {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }) else { return }
        tab.focusNextPane()
    }

    /// Focus the previous pane in sequential order (wraps around)
    func focusPrevPane() {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }) else { return }
        tab.focusPrevPane()
    }

    // MARK: - Recent Tab History Navigation

    private func recordTabInHistory(_ tabId: UUID) {
        // If we're not at the end of history, truncate forward history
        if historyIndex < tabHistory.count - 1 {
            tabHistory = Array(tabHistory.prefix(historyIndex + 1))
        }

        // Don't add duplicate consecutive entries
        if tabHistory.last == tabId {
            return
        }

        tabHistory.append(tabId)

        // Trim history if it exceeds max size
        if tabHistory.count > maxHistorySize {
            tabHistory.removeFirst(tabHistory.count - maxHistorySize)
        }

        historyIndex = tabHistory.count - 1
    }

    func navigateBack() {
        guard historyIndex > 0 else { return }

        // Find the previous valid tab in history (skip closed tabs)
        var targetIndex = historyIndex - 1
        while targetIndex >= 0 {
            let tabId = tabHistory[targetIndex]
            if tabs.contains(where: { $0.id == tabId }) {
                isNavigatingHistory = true
                historyIndex = targetIndex
                selectedTabId = tabId
                isNavigatingHistory = false
                return
            }
            // Remove closed tab from history
            tabHistory.remove(at: targetIndex)
            historyIndex -= 1
            targetIndex -= 1
        }
    }

    func navigateForward() {
        guard historyIndex < tabHistory.count - 1 else { return }

        // Find the next valid tab in history (skip closed tabs)
        let targetIndex = historyIndex + 1
        while targetIndex < tabHistory.count {
            let tabId = tabHistory[targetIndex]
            if tabs.contains(where: { $0.id == tabId }) {
                isNavigatingHistory = true
                historyIndex = targetIndex
                selectedTabId = tabId
                isNavigatingHistory = false
                return
            }
            // Remove closed tab from history
            tabHistory.remove(at: targetIndex)
            // Don't increment targetIndex since we removed the element
        }
    }

    var canNavigateBack: Bool {
        historyIndex > 0 && tabHistory.prefix(historyIndex).contains { tabId in
            tabs.contains { $0.id == tabId }
        }
    }

    var canNavigateForward: Bool {
        historyIndex < tabHistory.count - 1 && tabHistory.suffix(from: historyIndex + 1).contains { tabId in
            tabs.contains { $0.id == tabId }
        }
    }

    // MARK: - Split Operations (Backwards Compatibility)

    /// Create a new split in the specified direction
    /// Returns the new panel's ID (which is also the surface ID for terminals)
    func newSplit(tabId: UUID, surfaceId: UUID, direction: SplitDirection, focus: Bool = true, workingDirectory: String? = nil, command: String? = nil, environment: [String: String] = [:]) -> UUID? {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return nil }
        // Ghostty's own new_split binding ends here when the app did not
        // take the key. A plain split follows the setting for new terminals,
        // as Cmd+D does; one that names a command or a directory runs in the
        // app.
        if workingDirectory == nil, command == nil, environment.isEmpty {
            return DaemonOwnedPanes.terminalSplit(
                in: tab,
                from: surfaceId,
                orientation: direction.orientation,
                insertFirst: direction.insertFirst,
                focus: focus
            )?.id
        }
        return tab.newTerminalSplit(
            from: surfaceId,
            orientation: direction.orientation,
            insertFirst: direction.insertFirst,
            focus: focus,
            workingDirectory: workingDirectory,
            command: command,
            environment: environment
        )?.id
    }

    /// Move focus in the specified direction
    func moveSplitFocus(tabId: UUID, surfaceId: UUID, direction: NavigationDirection) -> Bool {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return false }
        tab.moveFocus(direction: direction)
        return true
    }

    /// Resize split - not directly supported by bonsplit, but we can adjust divider positions
    func resizeSplit(tabId: UUID, surfaceId: UUID, direction: ResizeDirection, amount: UInt16) -> Bool {
        // Bonsplit handles resize through its own divider dragging
        // This is a no-op for now as bonsplit manages divider positions internally
        return false
    }

    /// Equalize splits - not directly supported by bonsplit
    func equalizeSplits(tabId: UUID) -> Bool {
        // Bonsplit doesn't have a built-in equalize feature
        // This would require manually setting all divider positions to 0.5
        return false
    }

    /// Toggle zoom on the focused pane — expands it to fill the workspace.
    func toggleSplitZoom(tabId: UUID, surfaceId: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return false }
        tab.togglePaneZoom()
        return true
    }

    /// Toggle zoom on the focused pane of the current workspace.
    func toggleFocusedPaneZoom() {
        guard let selectedTabId,
              let tab = tabs.first(where: { $0.id == selectedTabId }) else { return }
        tab.togglePaneZoom()
    }

    /// Close a surface/panel
    func closeSurface(tabId: UUID, surfaceId: UUID) -> Bool {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return false }
        // Guard against stale close callbacks (e.g. child-exit can trigger multiple actions).
        // A stale callback must never affect unrelated panels/workspaces.
        guard tab.panels[surfaceId] != nil,
              tab.surfaceIdFromPanelId(surfaceId) != nil else { return false }
        _ = tab.closePanel(surfaceId)
        notifications.clearNotifications(forTabId: tabId, surfaceId: surfaceId)
        return true
    }

}
