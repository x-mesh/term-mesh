import Foundation
import Combine
import AppKit
import Bonsplit

/// TerminalPanel wraps an existing TerminalSurface and conforms to the Panel protocol.
/// This allows TerminalSurface to be used within the bonsplit-based layout system.
@MainActor
final class TerminalPanel: Panel, ObservableObject {
    let id: UUID
    let panelType: PanelType = .terminal

    /// The underlying terminal surface
    let surface: TerminalSurface

    /// The workspace ID this panel belongs to
    private(set) var workspaceId: UUID

    /// Published title from the terminal process
    @Published private(set) var title: String = "Terminal"

    /// Published directory from the terminal
    @Published private(set) var directory: String = ""

    /// Agent session ID bound to this panel (F-06). nil = plain terminal.
    var agentSessionId: String?

    /// Remote peer session when this pane hosts a remote surface
    /// (Phase 1 remote pane primitive). The panel owns the session:
    /// `close()` tears it down, releasing the shared host lease.
    /// nil = local terminal.
    var peerPaneSession: PeerPaneSession?

    /// Workspace retrieval metadata is deliberately separate from the relay
    /// session: closing a local binding does not imply closing the host PTY.
    var remotePaneID: RemotePaneID?
    var remotePaneLifetime: RemotePaneLifetime = .temporary
    var remotePaneBindingRole: PaneBindingRole = .owned

    /// Set when the shell in this pane is one the user opened and this
    /// machine's daemon owns. Closing the pane then ends the shell, where a
    /// remote pane's close only stops watching it.
    var daemonOwnedSurfaceSpec: PeerRunnerSurfaceSpec? {
        didSet {
            // The tab says whether the shell ends with the app; a pane the
            // daemon could not take becomes one that does.
            guard (oldValue == nil) != (daemonOwnedSurfaceSpec == nil) else { return }
            let panelID = id
            DispatchQueue.main.async {
                guard let located = AppDelegate.shared?.locateSurface(surfaceId: panelID) else { return }
                located.tabManager.tabs.first { $0.id == located.workspaceId }?.syncHostBadgeForPanel(panelID)
            }
        }
    }
    /// Whether this pane is still waiting for its daemon shell. It has no
    /// session yet, so it reads as one the app serves; a viewer told so asks
    /// the app for it and is refused once the shell is here.
    var awaitsDaemonShell = false {
        didSet { if !awaitsDaemonShell { hostedView.hideShellWait() } }
    }
    /// The remote surface a restore is waiting to reattach, or could not; a save keeps writing it.
    var pendingRemotePane: SavedRemotePane?
    /// Whether that shell was running something when the daemon was last
    /// asked. See `DaemonOwnedPanes.refreshBusy`.
    var daemonShellBusy = false

    /// Host identity for visual signals (titlebar tint, pane strip,
    /// tab chip). nil = local pane.
    var remoteHostKey: PeerPaneHostKey? { peerPaneSession?.lease.key }

    /// A relay pane renders a peer-owned terminal locally.  It must never be
    /// re-exported by this Mac's PeerSurfaceProvider: doing so permits an
    /// A → B → A attach loop and gives a remote UUID a misleading local
    /// identity.  `remotePaneID` covers the brief lifecycle window after a
    /// binding is registered while a reconnect is replacing its session.
    var isRemoteOrigin: Bool {
        isPaneOriginCell || Self.isRemoteOrigin(
            peerPaneSessionPresent: peerPaneSession != nil,
            remotePaneIDPresent: remotePaneID != nil
        )
    }

    /// A mirror cell for a terminal on another machine. It has no session
    /// while it waits or is blocked, and is still never this Mac's own.
    var isPaneOriginCell = false

    nonisolated static func isRemoteOrigin(
        peerPaneSessionPresent: Bool,
        remotePaneIDPresent: Bool
    ) -> Bool {
        peerPaneSessionPresent || remotePaneIDPresent
    }

    /// Whether the shell in this pane runs on another machine. A shell this
    /// Mac's daemon owns is also shown through a relay, but it runs here, and
    /// `tm-agent` in it reaches this app by its surface handle.
    var shellRunsOnAnotherMachine: Bool {
        Self.shellRunsOnAnotherMachine(
            isRemoteOrigin: isRemoteOrigin,
            isDaemonOwned: daemonOwnedSurfaceSpec != nil
        )
    }

    nonisolated static func shellRunsOnAnotherMachine(isRemoteOrigin: Bool, isDaemonOwned: Bool) -> Bool {
        isRemoteOrigin && !isDaemonOwned
    }

    /// The session a drag attaches one more viewer to, leaving this pane in
    /// place. Nil for a shell this Mac's daemon owns: it also has a session,
    /// but it is this Mac's pane, so a drag moves it like any local pane.
    var copyableRelaySession: PeerPaneSession? {
        shellRunsOnAnotherMachine ? peerPaneSession : nil
    }

    private var lastPaneOriginFacts: PaneOriginFacts?
    /// The grid this pane last had while its surface existed. A relay leaf
    /// stays in the layout while its surface is unrealized, and needs a size.
    var lastLayoutGridSize: (cols: UInt32, rows: UInt32)?

    /// Where this relay pane's terminal lives, for viewers of this Mac.
    ///
    /// Read from the live session and remembered, because `isRemoteOrigin`
    /// also holds while a reconnect replaces the session. Answering nil in
    /// that window would drop the leaf from the next layout push, and a
    /// viewer closes a dropped leaf along with its scrollback.
    func paneOriginFacts() -> PaneOriginFacts? {
        if let peerPaneSession {
            lastPaneOriginFacts = PaneOriginFacts(session: peerPaneSession)
        }
        return lastPaneOriginFacts
    }

    /// Injected daemon service (defaults to singleton for backward compatibility).
    var daemon: any DaemonService = TermMeshDaemon.shared

    /// Search state for find functionality
    @Published var searchState: TerminalSurface.SearchState? {
        didSet {
            surface.searchState = searchState
        }
    }

    /// Bump this token to force SwiftUI to call `updateNSView` on `GhosttyTerminalView`,
    /// which re-attaches the hosted view after bonsplit close/reparent operations.
    ///
    /// Without this, certain pane-close sequences can leave terminal views detached
    /// (hostedView.window == nil) until the user switches workspaces.
    @Published var viewReattachToken: UInt64 = 0

    private var cancellables = Set<AnyCancellable>()

    var displayTitle: String {
        title.isEmpty ? "Terminal" : title
    }

    var displayIcon: String? {
        "terminal.fill"
    }

    /// The foreground app the daemon last reported in this pane; its logo or
    /// category symbol replaces the tab's terminal glyph.
    var agentCLI: TerminalAgentCLI?

    var isDirty: Bool {
        // Bonsplit's "dirty" indicator is a very small dot in the tab strip.
        //
        // For terminals, `ghostty_surface_needs_confirm_quit` is driven by shell integration
        // heuristics and can be transiently (or permanently) wrong, which results in a dot
        // showing on every new terminal. That reads as a notification/alert and is misleading.
        //
        // We still honor `needsConfirmClose()` when actually closing a panel; we just don't
        // surface it as a tab-level dirty indicator.
        false
    }

    /// The hosted NSView for embedding in SwiftUI
    var hostedView: GhosttySurfaceScrollView {
        surface.hostedView
    }

    init(workspaceId: UUID, surface: TerminalSurface) {
        self.id = surface.id
        self.workspaceId = workspaceId
        self.surface = surface

        // Subscribe to surface's search state changes
        surface.$searchState
            .sink { [weak self] state in
                if self?.searchState !== state {
                    self?.searchState = state
                }
            }
            .store(in: &cancellables)
    }

    /// Create a new terminal panel with a fresh surface
    convenience init(
        workspaceId: UUID,
        context: ghostty_surface_context_e = GHOSTTY_SURFACE_CONTEXT_SPLIT,
        configTemplate: ghostty_surface_config_s? = nil,
        workingDirectory: String? = nil,
        portOrdinal: Int = 0,
        command: String? = nil,
        environment: [String: String] = [:],
        manualIO: RelayManualIO? = nil
    ) {
        let surface = TerminalSurface(
            tabId: workspaceId,
            context: context,
            configTemplate: configTemplate,
            workingDirectory: workingDirectory,
            command: command,
            environment: environment,
            manualIO: manualIO
        )
        surface.portOrdinal = portOrdinal
        self.init(workspaceId: workspaceId, surface: surface)
    }

    func updateTitle(_ newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && title != trimmed {
            title = trimmed
        }
    }

    func updateDirectory(_ newDirectory: String) {
        let trimmed = newDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && directory != trimmed {
            directory = trimmed
        }
    }

    func updateWorkspaceId(_ newWorkspaceId: UUID) {
        workspaceId = newWorkspaceId
        surface.updateWorkspaceId(newWorkspaceId)
    }

    func focus() {
        surface.setFocus(true)
        // `unfocus()` force-disables active state to stop stale retries from stealing focus.
        // Re-enable it immediately for explicit focus requests (socket/UI) so ensureFocus can run.
        hostedView.setActive(true)
        hostedView.ensureFocus(for: workspaceId, surfaceId: id)
    }

    func unfocus() {
        surface.setFocus(false)
        // Cancel any pending focus work items so an inactive terminal can't steal first responder
        // back from another surface (notably WKWebView) during rapid focus changes in tests.
        //
        // Also flip the hosted view's active state immediately: SwiftUI focus propagation can lag
        // by a runloop tick, and `requestFocus` retries that are already executing can otherwise
        // schedule new work items that fire after we navigate away.
        hostedView.setActive(false)
    }

    deinit {
        #if DEBUG
        // Leak instrumentation: TerminalPanel holds `surface` strongly, so if this
        // never fires after a close, the TerminalSurface (and its GPU/IOSurface
        // backing) is being retained somewhere.
        dlog("deinit TerminalPanel id=\(id.uuidString.prefix(8))")
        #endif
    }

    func close() {
        // Remote pane: stop the relay session and release the shared
        // host lease (the last pane on a host stops its SSH tunnel).
        // Must precede the surface close so the relay binary's exit is
        // an orderly teardown, not a broken-pipe surprise.
        //
        // Closing a pane onto this machine's own session host also has to
        // *stay* closed. The session keeps running — that is the point of it —
        // so without this the next reconcile finds it unshown and opens it
        // again a few seconds later.
        if let session = peerPaneSession {
            SessionHostPanes.noteClosedByUser(surfaceID: session.originSurface.surfaceID)
            if daemonOwnedSurfaceSpec != nil {
                DaemonOwnedPanes.paneClosed(surfaceID: session.originSurface.surfaceID)
            }
        }
        peerPaneSession?.teardown()
        // Terminate agent session if bound (kills agent process + unbinds panel)
        if let sessionId = agentSessionId {
            let daemon = daemon
            DispatchQueue.global(qos: .utility).async {
                let _ = daemon.terminateAgent(id: sessionId, force: false)
            }
        }
        // dismantleNSView leaves the portal entry in place for SwiftUI's
        // transient rebuilds, and the portal drops a dead entry only on a later
        // sync. Until then the closed tab's last frame stays above the tab
        // that is shown in its place.
        TerminalWindowPortalRegistry.detachHostedView(hostedView)
        // Close the Ghostty surface immediately so plain shell PTY children are
        // terminated even if SwiftUI/AppKit keeps view references alive briefly.
        unfocus()
        surface.closeGhosttySurface()
    }

    func requestViewReattach() {
        viewReattachToken &+= 1
    }

    func startPeerRelayIfNeeded() {
        peerPaneSession?.startRelayIfNeeded()
    }

    // MARK: - Terminal-specific methods

    func sendText(_ text: String) {
        surface.sendText(text)
    }

    /// Send a synthetic key press via NSEvent (bypasses bracketed paste).
    func sendKeyPress(keycode: UInt16, characters: String = "\r") {
        hostedView.sendSyntheticKeyPress(keycode: keycode, characters: characters)
    }

    /// Send text as key events (works with TUI apps like Claude Code).
    func sendInputText(_ text: String) {
        surface.sendInputText(text)
    }

    /// Send text via the IME-style path (PRESS+RELEASE pairs) for reliable key state tracking.
    /// Unlike sendInputText which sends PRESS-only for text chars, this sends proper
    /// PRESS+RELEASE pairs that prevent key state ambiguity in TUI apps.
    @discardableResult
    func sendIMEText(_ text: String, withReturn: Bool = true) -> Bool {
        return surface.sendIMEText(text, withReturn: withReturn)
    }

    @discardableResult
    func sendIMETextPreservingNewlines(_ text: String, withReturn: Bool = true) -> Bool {
        surface.sendIMETextPreservingNewlines(text, withReturn: withReturn)
    }

    /// Send text using the proven socket-style delivery (per-character key events).
    /// Most reliable path for team agent text delivery.
    @discardableResult
    func sendSocketStyleText(_ text: String, withReturn: Bool = true) -> Bool {
        return surface.sendSocketStyleText(text, withReturn: withReturn)
    }

    /// Send a key press directly through the Ghostty surface API.
    /// Works even when the panel is not in the active tab (no window required).
    func sendSurfaceKeyPress(keycode: UInt16) {
        surface.sendSurfaceKeyPress(keycode: keycode)
    }

    func performBindingAction(_ action: String) -> Bool {
        surface.performBindingAction(action)
    }

    func hasSelection() -> Bool {
        surface.hasSelection()
    }

    func needsConfirmClose() -> Bool {
        // A remote pane always has a "running process": the foreground command
        // is term-mesh's own relay helper, so ghostty answers yes every single
        // time. Nothing it warns about is true here — closing this pane closes
        // a VIEW. `PeerPaneSession.teardown` stops the relay and releases the
        // lease; it sends nothing that ends the remote surface, so the shell
        // and whatever runs in it stay alive on the peer and the daemon still
        // holds the session to reattach to. Ending remote work is a separate,
        // explicitly labelled action ("Close All Panes and Disconnect").
        //
        // So the modal was a false alarm on every close, and a modal nobody
        // can answer correctly is worse than none: it is the reason a relay
        // pane could sit on "Close tab?" instead of closing.
        //
        // A shell the user opened on this machine's daemon is the exception:
        // closing its pane ends the shell, so what runs in it is at stake.
        if daemonOwnedSurfaceSpec != nil { return daemonShellBusy }
        guard !isRemoteOrigin else { return false }
        return surface.needsConfirmClose()
    }

    func triggerFlash() {
        hostedView.triggerFlash()
    }

    func applyWindowBackgroundIfActive() {
        surface.applyWindowBackgroundIfActive()
    }
}
