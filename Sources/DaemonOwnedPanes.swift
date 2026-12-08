import Bonsplit
import Foundation
import PeerProto

/// Whether a terminal the user opens is a shell this machine's daemon owns.
///
/// A shell the app spawns dies with the app. One the daemon spawns keeps
/// running through a quit, a crash, or an update of the app, and the app shows
/// it through the same relay a remote pane uses.
enum DaemonOwnedPaneSettings {
    static let enabledKey = "terminal.daemonOwnedPanes.enabled"
    static let defaultEnabled = false

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? defaultEnabled
    }
}

@MainActor
enum DaemonOwnedPanes {
    /// Every key this feature ensures starts with this, so the daemon's
    /// surfaces that belong to it can be told from a Project's or a runner's.
    static let keyPrefix = "local-pane-"

    /// Set once the app has decided to quit. A pane closed after that is the
    /// app leaving, and its shell stays.
    static var appIsQuitting = false

    /// How long a restore waits for the daemon, which the app starts in
    /// parallel with restoring its windows.
    static let restoreAttempts = 60
    static let restoreRetryDelay: Duration = .milliseconds(500)

    /// Whether a terminal the user opens in `workspace` is one of these. A
    /// mirror forwards the action to the machine it mirrors instead.
    static func applies(to workspace: Workspace) -> Bool {
        DaemonOwnedPaneSettings.isEnabled && !workspace.mirrorForwardsLocalActions
    }

    static func newSurfaceSpec(startingIn directory: String) -> PeerRunnerSurfaceSpec {
        PeerRunnerSurfaceSpec(
            key: keyPrefix + UUID().uuidString.lowercased(),
            cwd: directory,
            executable: loginShell(),
            args: ["-l"],
            // The key names one shell. When that shell exits there is nothing
            // left to name, and a daemon that restarts cannot bring it back.
            restartPolicy: .never
        )
    }

    /// The account's login shell. The daemon runs it as given, so it has to be
    /// a path: `$SHELL` first, because that is what a terminal the app spawns
    /// uses, then the account database.
    static func loginShell(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let shell = environment["SHELL"], shell.hasPrefix("/") {
            return shell
        }
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if path.hasPrefix("/") { return path }
        }
        return "/bin/zsh"
    }

    /// Where a new pane next to `panelID` starts: the directory of the shell it
    /// is split from, wherever that shell runs.
    static func startDirectory(in workspace: Workspace, nextTo panelID: UUID) -> String {
        if let remote = workspace.remotePaneLocations[panelID]?.directory, !remote.isEmpty {
            return remote
        }
        if let local = workspace.panelDirectories[panelID], !local.isEmpty {
            return local
        }
        return NSHomeDirectory()
    }

    /// Have the daemon run `spec`, or find the shell it already runs under
    /// that key, and attach to it.
    static func attach(_ spec: PeerRunnerSurfaceSpec) async throws -> PeerPaneSession {
        let sockPath = TermMeshDaemon.shared.daemonPeerSocketPath
        let hostSpec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let registry = PeerPaneHostRegistry.shared
        let lease = try await registry.acquire(hostSpec)
        defer { registry.release(lease) }
        return try await PeerPaneSession.ensureAndAttach(
            lease: lease,
            surfaceSpec: spec,
            attachment: PeerRunnerAttachment(title: "Terminal", lifetime: .keepAlive),
            hostSpec: hostSpec
        ).session
    }

    /// Mark `panel` as showing a shell the user opened on the daemon, and
    /// close it when that shell exits.
    static func adopt(_ panel: TerminalPanel, spec: PeerRunnerSurfaceSpec, session: PeerPaneSession, in workspace: Workspace) {
        panel.daemonOwnedSurfaceSpec = spec
        // Saved now, not at the next periodic save: the shell outlives a
        // crash of the app, and only the saved session says where it goes.
        workspace.onCurrentDirectoryChange?()
        let panelID = panel.id
        session.relaySession.onSurfaceExited = { [weak workspace] _, _, _ in
            _ = workspace?.closePanel(panelID, force: true)
        }
    }

    /// A pane showing one of these shells was closed.
    static func paneClosed(surfaceID: Data) {
        guard !appIsQuitting else { return }
        let sockPath = TermMeshDaemon.shared.daemonPeerSocketPath
        Task {
            await PeerPaneSession.terminateSurface(hostSockPath: sockPath, surfaceID: surfaceID)
        }
    }

    private static func discard(_ session: PeerPaneSession) {
        let surfaceID = session.originSurface.surfaceID
        session.teardown()
        paneClosed(surfaceID: surfaceID)
    }

    /// Split `sourcePanelID` with a shell the daemon owns.
    ///
    /// Asynchronous because the shell does not exist until the daemon answers.
    /// A failure is reported and opens nothing: a shell the app owns in its
    /// place would look the same and die with the app, which is the one thing
    /// the person who turned this on asked not to happen.
    static func openSplit(
        in workspace: Workspace,
        from sourcePanelID: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        focus: Bool = true
    ) {
        let spec = newSurfaceSpec(startingIn: startDirectory(in: workspace, nextTo: sourcePanelID))
        Task { @MainActor in
            do {
                let session = try await attach(spec)
                guard let panel = workspace.openRemotePane(
                    session: session,
                    orientation: orientation,
                    insertFirst: insertFirst,
                    focus: focus,
                    from: sourcePanelID,
                    lifetime: .keepAlive
                ) else {
                    discard(session)
                    RemoteWorkLog.warning("Could not open a daemon-owned terminal: the pane to split is gone")
                    return
                }
                adopt(panel, spec: spec, session: session, in: workspace)
            } catch {
                RemoteWorkLog.warning("Could not open a daemon-owned terminal: \(error)")
            }
        }
    }

    /// Add a tab to `paneID` with a shell the daemon owns. `index` places it
    /// among the pane's tabs; nil leaves it where a new tab goes.
    static func openTab(
        in workspace: Workspace,
        pane paneID: PaneID,
        at index: Int? = nil,
        focus: Bool = true
    ) {
        let neighbour = workspace.bonsplitController.selectedTab(inPane: paneID)
            .flatMap { workspace.panelIdFromSurfaceId($0.id) }
        let directory = neighbour.map { startDirectory(in: workspace, nextTo: $0) } ?? NSHomeDirectory()
        let spec = newSurfaceSpec(startingIn: directory)
        Task { @MainActor in
            do {
                let session = try await attach(spec)
                guard let panel = workspace.newRemoteTerminalTab(
                    inPane: paneID,
                    command: session.relayLaunchCommand,
                    environment: session.relayEnvironment
                ) else {
                    discard(session)
                    RemoteWorkLog.warning("Could not open a daemon-owned terminal: the pane is gone")
                    return
                }
                workspace.bindRemotePane(session: session, to: panel, lifetime: .keepAlive)
                adopt(panel, spec: spec, session: session, in: workspace)
                if let index {
                    _ = workspace.reorderSurface(panelId: panel.id, toIndex: index)
                }
                if focus, let tabID = workspace.surfaceIdFromPanelId(panel.id) {
                    workspace.bonsplitController.focusPane(paneID)
                    workspace.bonsplitController.selectTab(tabID)
                    panel.focus()
                    workspace.applyTabSelection(tabId: tabID, inPane: paneID)
                }
            } catch {
                RemoteWorkLog.warning("Could not open a daemon-owned terminal: \(error)")
            }
        }
    }

    /// Put a shell the daemon owns where `panelID` is. Used where the pane
    /// has to exist before the daemon can answer: the first pane of a new
    /// workspace, and a split made by dragging.
    static func replace(panelID: UUID, in workspace: Workspace) {
        let spec = newSurfaceSpec(startingIn: startDirectory(in: workspace, nextTo: panelID))
        Task { @MainActor in
            do {
                let session = try await attach(spec)
                guard let panel = workspace.replaceTerminalPaneWithRemote(
                    panelId: panelID,
                    session: session,
                    lifetime: .keepAlive
                ) else {
                    discard(session)
                    return
                }
                adopt(panel, spec: spec, session: session, in: workspace)
            } catch {
                RemoteWorkLog.warning("Could not open a daemon-owned terminal: \(error)")
            }
        }
    }

    // MARK: - Across a restart of the app

    /// The daemon-owned shells `workspace` shows, keyed by Bonsplit tab id
    /// like the saved pane directories.
    static func savedSpecs(in workspace: Workspace) -> [String: PeerRunnerSurfaceSpec] {
        var specs: [String: PeerRunnerSurfaceSpec] = [:]
        for pane in leaves(of: workspace.bonsplitController.treeSnapshot()) {
            for tab in pane.tabs {
                guard let tabUUID = UUID(uuidString: tab.id),
                      let panelID = workspace.surfaceIdToPanelId[TabID(uuid: tabUUID)],
                      let spec = (workspace.panels[panelID] as? TerminalPanel)?.daemonOwnedSurfaceSpec
                else { continue }
                specs[tab.id] = spec
            }
        }
        return specs
    }

    static func leaves(of node: ExternalTreeNode) -> [ExternalPaneNode] {
        switch node {
        case .pane(let pane): return [pane]
        case .split(let split): return leaves(of: split.first) + leaves(of: split.second)
        }
    }

    /// The saved shells of one pane, the tab the user was looking at first.
    static func specsToRestore(
        for pane: ExternalPaneNode,
        from specs: [String: PeerRunnerSurfaceSpec]
    ) -> [PeerRunnerSurfaceSpec] {
        let ids = pane.tabs.map(\.id)
        let ordered = ids.filter { $0 == pane.selectedTabId } + ids.filter { $0 != pane.selectedTabId }
        return ordered.compactMap { specs[$0] }
    }

    /// Put the saved shells back where they were. `workspace` has just been
    /// rebuilt from `savedTree`, one app-owned shell per pane; each pane that
    /// showed daemon-owned shells gets those instead.
    static func restore(
        savedTree: ExternalTreeNode,
        specs: [String: PeerRunnerSurfaceSpec],
        in workspace: Workspace
    ) {
        let saved = leaves(of: savedTree)
        let live = leaves(of: workspace.bonsplitController.treeSnapshot())
        guard saved.count == live.count else { return }
        for (savedPane, livePane) in zip(saved, live) {
            let wanted = specsToRestore(for: savedPane, from: specs)
            guard !wanted.isEmpty,
                  let tabID = livePane.tabs.first.flatMap({ UUID(uuidString: $0.id) }),
                  let placeholderID = workspace.surfaceIdToPanelId[TabID(uuid: tabID)]
            else { continue }
            // The session is saved again while the daemon is still coming
            // up. The placeholder carries the shell it stands for, so that
            // save does not forget it.
            (workspace.panels[placeholderID] as? TerminalPanel)?.daemonOwnedSurfaceSpec = wanted[0]
            Task { @MainActor in
                await restore(wanted, in: workspace, replacing: placeholderID)
            }
        }
    }

    private static func attachWhenDaemonIsUp(_ spec: PeerRunnerSurfaceSpec) async -> PeerPaneSession? {
        for attempt in 0..<restoreAttempts {
            do {
                return try await attach(spec)
            } catch {
                if attempt == restoreAttempts - 1 {
                    RemoteWorkLog.warning("Could not reattach a daemon-owned terminal: \(error)")
                }
                try? await Task.sleep(for: restoreRetryDelay)
            }
        }
        return nil
    }

    private static func restore(
        _ specs: [PeerRunnerSurfaceSpec],
        in workspace: Workspace,
        replacing placeholderID: UUID
    ) async {
        var paneID: PaneID?
        for spec in specs {
            guard let session = await attachWhenDaemonIsUp(spec) else {
                if paneID == nil {
                    (workspace.panels[placeholderID] as? TerminalPanel)?.daemonOwnedSurfaceSpec = nil
                }
                continue
            }
            let panel: TerminalPanel?
            if let paneID {
                panel = workspace.newRemoteTerminalTab(
                    inPane: paneID,
                    command: session.relayLaunchCommand,
                    environment: session.relayEnvironment
                )
                if let panel {
                    workspace.bindRemotePane(session: session, to: panel, lifetime: .keepAlive)
                }
            } else {
                panel = workspace.replaceTerminalPaneWithRemote(
                    panelId: placeholderID,
                    session: session,
                    lifetime: .keepAlive
                )
            }
            guard let panel else {
                // The pane was closed while the daemon was coming up. Leave
                // the shell: nobody asked for it to end.
                session.teardown()
                continue
            }
            adopt(panel, spec: spec, session: session, in: workspace)
            paneID = paneID ?? workspace.paneId(forPanelId: panel.id)
        }
    }
}
