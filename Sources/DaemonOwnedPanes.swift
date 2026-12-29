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
    /// The daemon reads it too (`USER_SHELL_KEY_PREFIX`): it counts these
    /// shells before an upgrade and does not mark them as reached over SSH.
    static let keyPrefix = "local-pane-"

    /// Set once the app has decided to quit. A pane closed after that is the
    /// app leaving, and its shell stays.
    static var appIsQuitting = false

    /// How long a restore waits for the daemon, which the app starts in
    /// parallel with restoring its windows.
    nonisolated static let restoreAttempts = 60
    nonisolated static let restoreRetryDelay: Duration = .milliseconds(500)

    /// Whether a terminal the user opens in `workspace` is one of these. A
    /// mirror forwards the action to the machine it mirrors instead.
    static func applies(to workspace: Workspace) -> Bool {
        guard DaemonOwnedPaneSettings.isEnabled, !workspace.mirrorForwardsLocalActions else {
            return false
        }
        // Only where the saved session records the pane: anywhere else the
        // shell would outlive the app with nothing to lead back to it.
        return TabManager.restoresFromSavedSession(
            workspace,
            teamWorkspaceIDs: workspacesBuiltForTeams(
                TeamOrchestrator.shared.teams.values.map { (id: $0.id, workspaceID: $0.workspaceId) }
            )
        )
    }

    /// The workspaces a team made for itself, whose panes are the team's to
    /// run. A workspace team (`ws-…`) is the reverse: the user's own
    /// workspace with its team switch on. Its terminals stay the user's, and
    /// the session saves it once it shows a daemon shell.
    nonisolated static func workspacesBuiltForTeams(
        _ teams: some Sequence<(id: String, workspaceID: UUID)>
    ) -> Set<UUID> {
        Set(teams.lazy.filter { !$0.id.hasPrefix("ws-") }.map(\.workspaceID))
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
    nonisolated static func loginShell(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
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
        let panel = workspace.panels[panelID] as? TerminalPanel
        if let panel, panel.daemonOwnedSurfaceSpec != nil {
            // The shell runs on this machine, so Ghostty takes its OSC 7 and
            // that report is current right after a cd. The recorded answer of
            // the daemon dates from the last focus or attach; `fillNew` asks
            // again for a shell that does not report.
            if let directory = panel.surface.reportedWorkingDirectory, !directory.isEmpty {
                return directory
            }
            if let directory = workspace.remotePaneLocations[panelID]?.directory, !directory.isEmpty {
                return directory
            }
        } else if panel?.isRemoteOrigin != true,
                  let directory = workspace.panelDirectories[panelID], !directory.isEmpty {
            return directory
        }
        // Next to a pane on another machine, whose directory means nothing
        // here.
        return NSHomeDirectory()
    }

    /// The session to ask where the shell of `panelID` is now, for a
    /// daemon-owned shell that does not report its directory with OSC 7. Only
    /// a local zig build puts Ghostty's shell integration, which reports it,
    /// in the app bundle; a release has none.
    static func directorySource(in workspace: Workspace, nextTo panelID: UUID) -> PeerPaneSession? {
        guard let panel = workspace.panels[panelID] as? TerminalPanel,
              panel.daemonOwnedSurfaceSpec != nil,
              panel.surface.reportedWorkingDirectory?.isEmpty != false
        else { return nil }
        return panel.peerPaneSession
    }

    /// Where the shell of `session` is now. The daemon reads it from the OS.
    private static func askDirectory(of session: PeerPaneSession) async throws -> String? {
        let wanted = session.originSurface.surfaceID
        return try await PeerPaneSession.listSurfaces(on: session.lease)
            .first { $0.surfaceID == wanted }?.cwd
    }

    /// How long a new shell waits to learn where its neighbour is. The answer
    /// normally takes tens of milliseconds; the wait counts against
    /// `newShellDeadline`, so it has to leave most of that for the attach.
    nonisolated static let directoryAnswerDeadline: Duration = .seconds(1)

    /// The directory `ask` answers with, or `recorded` when the daemon fails,
    /// does not know the shell, or is slower than `deadline`: a shell in an
    /// older directory beats no shell.
    static func currentDirectory(
        recorded: String,
        deadline: Duration = directoryAnswerDeadline,
        ask: @escaping @MainActor () async throws -> String?
    ) async -> String {
        let decided = DecidedOnce()
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                var answer: String?
                do {
                    answer = try await ask()
                } catch {
                    RemoteWorkLog.debug("Could not ask where a shell is; its last known directory is used: \(error.localizedDescription)")
                }
                guard decided.claim() else { return }
                continuation.resume(returning: answer.flatMap { $0.isEmpty ? nil : $0 } ?? recorded)
            }
            Task { @MainActor in
                try? await Task.sleep(for: deadline)
                guard decided.claim() else { return }
                RemoteWorkLog.debug("The background service did not say where a shell is in time; its last known directory is used")
                continuation.resume(returning: recorded)
            }
        }
    }

    /// Have the daemon run `spec`, or find the shell it already runs under
    /// that key, and attach to it.
    static func attach(_ spec: PeerRunnerSurfaceSpec, workspaceID: UUID, manualIO: Bool = false) async throws -> PeerPaneSession {
        try await attachNotingFreshness(spec, workspaceID: workspaceID, manualIO: manualIO).session
    }

    /// `attach`, saying whether the daemon started the shell for this call
    /// rather than handing over one that was already running.
    static func attachNotingFreshness(
        _ spec: PeerRunnerSurfaceSpec,
        workspaceID: UUID,
        manualIO: Bool = false
    ) async throws -> (session: PeerPaneSession, fresh: Bool) {
        let sockPath = TermMeshDaemon.shared.daemonPeerSocketPath
        let hostSpec = PeerPaneHostSpec.direct(sockPath: sockPath)
        let registry = PeerPaneHostRegistry.shared
        let lease = try await registry.acquire(hostSpec)
        defer { registry.release(lease) }
        let ensured = try await PeerPaneSession.ensureAndAttach(
            lease: lease,
            surfaceSpec: spec,
            attachment: PeerRunnerAttachment(title: "Terminal", lifetime: .keepAlive),
            hostSpec: hostSpec,
            environment: shellEnvironment(workspaceID: workspaceID),
            manualIO: manualIO
        )
        return (ensured.session, ensured.outcome.result == .created || ensured.outcome.result == .recreated)
    }

    /// What a pane the app runs itself tells its shell about the app, so
    /// `tm-agent`, `term-mesh` and the Claude hooks reach this app from a
    /// shell the daemon runs (`GhosttyTerminalView` sets the same names). The
    /// daemon adds the pane's own id, and on a reattach the shell keeps what
    /// it was started with.
    static func shellEnvironment(
        workspaceID: UUID,
        appSocketPath: String = SocketControlSettings.socketPath(),
        daemonSocketPath: String = TermMeshDaemon.shared.socketPath,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        resourceURL: URL? = Bundle.main.resourceURL,
        claudeHooksEnabled: Bool = ClaudeCodeIntegrationSettings.hooksEnabled(),
        inheritedPluginDirs: String? = ProcessInfo.processInfo.environment["CLAUDE_CODE_PLUGIN_DIRS"],
        shell: String = loginShell(),
        shellIntegrationEnabled: Bool = UserDefaults.standard.object(forKey: "sidebarShellIntegration") as? Bool ?? true,
        inherited: (String) -> String? = { ProcessInfo.processInfo.environment[$0] }
    ) -> [String: String] {
        let workspace = workspaceID.uuidString
        var env = TerminalSurface.shellIntegrationEnvironment(
            resourceURL: resourceURL,
            shell: shell,
            integrationEnabled: shellIntegrationEnabled,
            lookup: inherited
        )
        // The daemon refuses a value over this size, and then the pane would
        // get no shell at all: a shell without the app's bin first is the
        // smaller loss.
        if let path = env["PATH"], path.utf8.count > PeerEnsureEnvironment.maximumValueUTF8Bytes {
            env["PATH"] = nil
        }
        // The integration wrapper loads Ghostty's own integration, which
        // reports the directory with OSC 7, only when this is set. A daemon
        // the app did not start (the E2E runner's, or one from another copy
        // of the app) does not carry this app's value. Like PATH, a value the
        // daemon would refuse is left out: a shell without OSC 7 beats none.
        if env["TERMMESH_SHELL_INTEGRATION"] == "1",
           let ghosttyResources = inherited("GHOSTTY_RESOURCES_DIR"), !ghosttyResources.isEmpty,
           ghosttyResources.utf8.count <= PeerEnsureEnvironment.maximumValueUTF8Bytes {
            env["GHOSTTY_RESOURCES_DIR"] = ghosttyResources
        }
        env.merge([
            "TERMMESH_WORKSPACE_ID": workspace,
            "CMUX_WORKSPACE_ID": workspace,
            "TERMMESH_TAB_ID": workspace,
            "CMUX_TAB_ID": workspace,
            "TERMMESH_SOCKET_PATH": appSocketPath,
            "CMUX_SOCKET_PATH": appSocketPath,
            "TERMMESH_DAEMON_UNIX_PATH": daemonSocketPath,
        ]) { _, new in new }
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            env["TERMMESH_BUNDLE_ID"] = bundleIdentifier
            env["CMUX_BUNDLE_ID"] = bundleIdentifier
        }
        if let resourceURL {
            env["TERMMESH_APP_BIN"] = resourceURL.appendingPathComponent("bin").path
        }
        if !claudeHooksEnabled {
            env["TERMMESH_CLAUDE_HOOKS_DISABLED"] = "1"
            env["CMUX_CLAUDE_HOOKS_DISABLED"] = "1"
        }
        if let pluginDirs = TerminalSurface.claudePluginDirs(
            inherited: inheritedPluginDirs,
            bundlePluginPath: resourceURL?.appendingPathComponent("claude-plugin").path,
            hooksEnabled: claudeHooksEnabled
        ) {
            env["CLAUDE_CODE_PLUGIN_DIRS"] = pluginDirs
        }
        return env
    }

    // MARK: - Naming a pane from inside its shell

    /// The daemon tells a shell its own surface id (`TERMMESH_SURFACE_ID`),
    /// 32 hex digits the app's commands did not understand: `term-mesh
    /// identify` in one of these panes failed on it. This maps that id to the
    /// pane showing the shell. Read from the socket threads, hence the lock.
    private static let handleLock = NSLock()
    nonisolated(unsafe) private static var panelByHandle: [String: UUID] = [:]

    nonisolated static func isSurfaceHandle(_ text: String) -> Bool {
        text.utf8.count == 32 && text.utf8.allSatisfy { UInt8(ascii: "0")...UInt8(ascii: "9") ~= $0 || UInt8(ascii: "a")...UInt8(ascii: "f") ~= $0 }
    }

    nonisolated static func panelID(forSurfaceHandle handle: String) -> UUID? {
        let key = handle.lowercased()
        guard isSurfaceHandle(key) else { return nil }
        handleLock.lock(); defer { handleLock.unlock() }
        return panelByHandle[key]
    }

    nonisolated static func remember(surfaceID: Data, shownBy panelID: UUID?) {
        let key = surfaceID.map { String(format: "%02x", $0) }.joined()
        handleLock.lock(); defer { handleLock.unlock() }
        panelByHandle[key] = panelID
    }

    /// Mark `panel` as showing a shell the user opened on the daemon, and
    /// close it when that shell exits.
    static func adopt(_ panel: TerminalPanel, spec: PeerRunnerSurfaceSpec, session: PeerPaneSession, in workspace: Workspace) {
        panel.daemonOwnedSurfaceSpec = spec
        panel.awaitsDaemonShell = false
        // The split tree did not change, so nothing else tells a viewer that
        // the pane can be attached now.
        workspace.postPeerLayoutChange()
        workspace.syncHostBadgeForPanel(panel.id)
        remember(surfaceID: session.originSurface.surfaceID, shownBy: panel.id)
        // A resumed Claude can report its session before its pane is
        // adopted; the report waits under the shell's handle until now.
        ClaudeResumeStore.shared.bind(
            handle: session.originSurface.surfaceID.map { String(format: "%02x", $0) }.joined(),
            key: spec.key
        )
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
        remember(surfaceID: surfaceID, shownBy: nil)
        guard !appIsQuitting else { return }
        let sockPath = TermMeshDaemon.shared.daemonPeerSocketPath
        Task { await end(surfaceID: surfaceID, hostSockPath: sockPath) }
    }

    static let endAttempts = 4
    static let endDelay: Duration = .milliseconds(250)

    /// End one shell on the daemon, asking again when it does not answer.
    ///
    /// The request goes out as the pane's relay is leaving, and a daemon busy
    /// with that sometimes never answers it (about one close in eight, as
    /// measured). An unanswered request leaves a shell nobody can see, so it
    /// is repeated; ending a shell that is already gone is not an error.
    private static func end(surfaceID: Data, hostSockPath: String) async {
        // Let the relay finish leaving first; see above.
        try? await Task.sleep(for: endDelay)
        for attempt in 1...endAttempts {
            guard let connection = try? await PeerRelaySession.connect(hostSockPath: hostSockPath) else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            let answered: Bool
            do {
                try await connection.session.terminateSurface(surfaceID: surfaceID)
                answered = true
            } catch PeerSessionError.rpcTimedOut {
                answered = false
            } catch {
                // The daemon answered and refused: asking again changes nothing.
                answered = true
                RemoteWorkLog.warningOffMain("Could not end a shell in the background service: \(error)")
            }
            await connection.cancel()
            if answered { return }
            RemoteWorkLog.infoOffMain("The background service did not answer a request to end a shell (attempt \(attempt))")
        }
        RemoteWorkLog.errorOffMain("A shell is still running in the background service: it did not answer \(endAttempts) requests to end it")
    }

    /// Ask the daemon which of these shells are running something, so that
    /// closing one can warn first. A daemon that does not answer leaves the
    /// last answer in place.
    static func refreshBusy() async {
        let spec = PeerPaneHostSpec.direct(sockPath: TermMeshDaemon.shared.daemonPeerSocketPath)
        let registry = PeerPaneHostRegistry.shared
        guard let lease = try? await registry.acquire(spec) else { return }
        defer { registry.release(lease) }
        guard let surfaces = try? await PeerPaneSession.listSurfaces(on: lease) else { return }
        noteBusy(from: surfaces)
    }

    /// `refreshBusy`, when `panel` is one of these shells.
    static func refreshBusy(for panel: TerminalPanel?) async {
        guard panel?.daemonOwnedSurfaceSpec != nil else { return }
        await refreshBusy()
    }

    static func noteBusy(from surfaces: [Termmesh_Peer_V1_SurfaceInfo]) {
        let busy = Set(surfaces.filter { $0.foregroundBusyKnown && $0.foregroundBusy }.map(\.surfaceID))
        guard let app = AppDelegate.shared, let tabManager = app.tabManager else { return }
        for manager in SessionHostPanes.allTabManagers(app: app, fallback: tabManager) {
            for workspace in manager.tabs {
                for case let panel as TerminalPanel in workspace.panels.values
                where panel.daemonOwnedSurfaceSpec != nil {
                    guard let surfaceID = panel.peerPaneSession?.originSurface.surfaceID else { continue }
                    panel.daemonShellBusy = busy.contains(surfaceID)
                }
            }
        }
    }

    private static func discard(_ session: PeerPaneSession) {
        let surfaceID = session.originSurface.surfaceID
        session.teardown()
        paneClosed(surfaceID: surfaceID)
    }

    /// What runs in a new pane until the daemon's shell is attached.
    ///
    /// The daemon answers about a fifth of a second after the user asks, and
    /// people type sooner than that. So the pane exists and has focus at once,
    /// running a script that reads nothing: what is typed waits in the
    /// terminal's own input queue. When the shell is ready the script becomes
    /// the relay helper, in the same pane, and the helper reads the queue in
    /// the order it was typed. Replacing the pane instead lost the keys typed
    /// while the new one was being created.
    struct InputHold {
        private static let script = """
        stty raw -echo 2>/dev/null
        while [ ! -e "$TERMMESH_HOLD_FILE.ready" ] && [ ! -e "$TERMMESH_HOLD_FILE.failed" ]; do sleep 0.02; done
        if [ -e "$TERMMESH_HOLD_FILE.ready" ]; then
          next=$(cat "$TERMMESH_HOLD_FILE.ready")
          rm -f "$TERMMESH_HOLD_FILE.ready"
          eval "$next"
        fi
        stty sane 2>/dev/null
        cat "$TERMMESH_HOLD_FILE.failed"
        rm -f "$TERMMESH_HOLD_FILE.failed"
        read -r _
        """

        private static let directory: URL = {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("term-mesh-hold-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            // The hand-over file carries the relay's secret.
            try? FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try? Data(script.utf8).write(to: url.appendingPathComponent("hold.sh"))
            return url
        }()

        private let file: URL

        init() {
            file = Self.directory.appendingPathComponent(UUID().uuidString)
        }

        private static func quoted(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        var command: String {
            "/bin/sh " + Self.quoted(Self.directory.appendingPathComponent("hold.sh").path)
        }

        var environment: [String: String] { ["TERMMESH_HOLD_FILE": file.path] }

        /// Have the waiting pane become `session`'s relay helper.
        @MainActor func handOver(to session: PeerPaneSession) {
            let exports = session.relayEnvironment
                .sorted { $0.key < $1.key }
                .map { "export \($0.key)=\(Self.quoted($0.value))" }
            let next = (exports + ["exec \(session.relayLaunchCommand)"]).joined(separator: "\n")
            write(next, as: "ready")
        }

        /// Have the waiting pane become a shell the app runs, in `directory`.
        /// The keys typed while it waited stay queued for that shell.
        func runAppShell(in directory: String, shell: String) {
            let next = [
                "stty sane 2>/dev/null",
                "unset TERMMESH_HOLD_FILE",
                "cd \(Self.quoted(directory)) 2>/dev/null",
                "exec \(Self.quoted(shell)) -l",
            ].joined(separator: "\n")
            write(next, as: "ready")
        }

        /// Show `message` in the waiting pane, which then closes on Return.
        func fail(_ message: String) {
            write(message + "\r\n", as: "failed")
        }

        /// Written whole or not at all: the script acts on the file the
        /// moment it exists.
        private func write(_ text: String, as suffix: String) {
            let staged = file.appendingPathExtension("tmp")
            try? Data(text.utf8).write(to: staged)
            try? FileManager.default.moveItem(at: staged, to: file.appendingPathExtension(suffix))
        }
    }

    /// How a new pane waits for its shell. While the daemon is listening the
    /// pane is a manual-IO surface: the daemon's bytes reach Ghostty without
    /// the relay helper, and `RelayManualIO` keeps what is typed until the
    /// session reads it. Otherwise it waits with `InputHold`, whose PTY can
    /// become the app's own shell in place, keeping the pane and its id. A
    /// manual-IO pane has no PTY, so on the rare fallback after all (the
    /// daemon was listening but refused, did not answer or could not be
    /// reached) it is replaced by a new pane, with a new id.
    enum PaneWait {
        case script(InputHold)
        case manual(RelayManualIO)

        @MainActor static func forNewShell() -> PaneWait {
            usesManualIO(
                enabled: RelayManualIO.isEnabled,
                daemonIsListening: TermMeshDaemon.isListening(
                    atUnixSocketPath: TermMeshDaemon.shared.daemonPeerSocketPath
                ),
                daemonIsBeingReplaced: TermMeshDaemon.shared.isReplacingInPlace
            ) ? .manual(RelayManualIO()) : .script(InputHold())
        }

        static func usesManualIO(enabled: Bool, daemonIsListening: Bool, daemonIsBeingReplaced: Bool) -> Bool {
            enabled && daemonIsListening && !daemonIsBeingReplaced
        }

        /// How a pane for a shell the daemon already runs waits. It waits as
        /// long as it takes and never becomes a shell of the app's own, only
        /// shows a failure, so it needs no PTY: manual IO whenever it is on,
        /// even while the daemon is still starting.
        @MainActor static func forExistingShell() -> PaneWait {
            RelayManualIO.isEnabled ? .manual(RelayManualIO()) : .script(InputHold())
        }

        /// Show `session`'s shell in `waiting`, the pane made this way.
        @MainActor func connect(
            _ session: PeerPaneSession,
            to waiting: TerminalPanel,
            spec: PeerRunnerSurfaceSpec,
            in workspace: Workspace
        ) {
            switch self {
            case .manual(let io):
                // Before the session starts: its first read takes the
                // keys typed while the pane waited.
                session.connectManualIO(io)
                workspace.bindRemotePane(session: session, to: waiting, lifetime: .keepAlive)
                adopt(waiting, spec: spec, session: session, in: workspace)
            case .script(let hold):
                workspace.bindRemotePane(session: session, to: waiting, lifetime: .keepAlive)
                adopt(waiting, spec: spec, session: session, in: workspace)
                hold.handOver(to: session)
            }
        }

        /// Show `text` in the pane made this way, which then closes on Return.
        @MainActor func fail(_ text: String, in waiting: TerminalPanel?, workspace: Workspace?) {
            if let waiting { DaemonOwnedPanes.stopAwaitingShell(waiting, in: workspace) }
            switch self {
            case .manual(let io):
                guard let waiting else { return }
                showFailure(text, in: waiting, io: io, workspace: workspace)
            case .script(let hold):
                hold.fail(text)
            }
        }

        var command: String? {
            if case .script(let hold) = self { return hold.command }
            return nil
        }

        var environment: [String: String] {
            if case .script(let hold) = self { return hold.environment }
            return [:]
        }

        var manualIO: RelayManualIO? {
            if case .manual(let io) = self { return io }
            return nil
        }
    }

    /// Split `sourcePanelID` with a shell the daemon owns.
    ///
    /// A failure is shown in the new pane and starts nothing there: a shell
    /// the app owns in its place would look the same and die with the app,
    /// which is the one thing the person who turned this on asked not to
    /// happen.
    @discardableResult
    static func openSplit(
        in workspace: Workspace,
        from sourcePanelID: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        focus: Bool = true
    ) -> TerminalPanel? {
        let spec = newSurfaceSpec(startingIn: startDirectory(in: workspace, nextTo: sourcePanelID))
        let wait = PaneWait.forNewShell()
        guard let waiting = workspace.newTerminalSplit(
            from: sourcePanelID,
            orientation: orientation,
            insertFirst: insertFirst,
            focus: focus,
            command: wait.command,
            environment: wait.environment,
            manualIO: wait.manualIO
        ) else { return nil }
        fillNew(waiting, with: spec, nextTo: directorySource(in: workspace, nextTo: sourcePanelID), wait: wait, in: workspace)
        return waiting
    }

    /// Add a tab to `paneID` with a shell the daemon owns. `index` places it
    /// among the pane's tabs; nil leaves it where a new tab goes.
    @discardableResult
    static func openTab(
        in workspace: Workspace,
        pane paneID: PaneID,
        at index: Int? = nil,
        focus: Bool = true,
        showing existing: PeerRunnerSurfaceSpec? = nil
    ) -> TerminalPanel? {
        let neighbour = workspace.bonsplitController.selectedTab(inPane: paneID)
            .flatMap { workspace.panelIdFromSurfaceId($0.id) }
        let directory = neighbour.map { startDirectory(in: workspace, nextTo: $0) } ?? NSHomeDirectory()
        let source = neighbour.flatMap { directorySource(in: workspace, nextTo: $0) }
        let wait: PaneWait = existing == nil ? .forNewShell() : .forExistingShell()
        guard let waiting = workspace.newRemoteTerminalTab(
            inPane: paneID,
            command: wait.command,
            environment: wait.environment,
            manualIO: wait.manualIO
        ) else { return nil }
        if let index {
            _ = workspace.reorderSurface(panelId: waiting.id, toIndex: index)
        }
        if focus, let tabID = workspace.surfaceIdFromPanelId(waiting.id) {
            workspace.bonsplitController.focusPane(paneID)
            workspace.bonsplitController.selectTab(tabID)
            waiting.focus()
            workspace.applyTabSelection(tabId: tabID, inPane: paneID)
        }
        if let existing {
            fillExisting(waiting, with: existing, wait: wait, in: workspace)
        } else {
            fillNew(waiting, with: newSurfaceSpec(startingIn: directory), nextTo: source, wait: wait, in: workspace)
        }
        return waiting
    }

    /// A terminal split that a socket or CLI command asks for. It follows the
    /// setting the way the menu, Cmd+D and Cmd+T do.
    @discardableResult
    static func terminalSplit(
        in workspace: Workspace,
        from sourcePanelID: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        focus: Bool = true
    ) -> TerminalPanel? {
        if applies(to: workspace) {
            return openSplit(in: workspace, from: sourcePanelID, orientation: orientation, insertFirst: insertFirst, focus: focus)
        }
        return workspace.newTerminalSplit(from: sourcePanelID, orientation: orientation, insertFirst: insertFirst, focus: focus)
    }

    /// A terminal tab that a socket or CLI command asks for; see `terminalSplit`.
    @discardableResult
    static func terminalTab(in workspace: Workspace, pane paneID: PaneID, focus: Bool = true) -> TerminalPanel? {
        if applies(to: workspace) {
            return openTab(in: workspace, pane: paneID, focus: focus)
        }
        return workspace.newTerminalSurface(inPane: paneID, focus: focus)
    }

    // MARK: - Quitting

    /// What Cmd+Q asks before it quits. A pane whose shell runs in the app
    /// ends with it, and while this setting is on the user expects the
    /// opposite, so work running in one is asked about even when the plain
    /// quit warning is off.
    enum QuitPrompt: Equatable {
        case none
        case general
        case endsWork(count: Int)
    }

    nonisolated static func quitPrompt(warnsBeforeQuit: Bool, appShellsRunningWork: Int) -> QuitPrompt {
        if appShellsRunningWork > 0 { return .endsWork(count: appShellsRunningWork) }
        return warnsBeforeQuit ? .general : .none
    }

    static let endsWorkFormat = "%lld terminal(s) running a program will end: they run in the app, not in the background service. The next launch opens them in the background service."

    /// The panes in every window whose shell ends with the app, though it
    /// would run in the daemon were the pane opened now, and that run
    /// something.
    static func appShellsRunningWork() -> Int {
        guard DaemonOwnedPaneSettings.isEnabled else { return 0 }
        var count = 0
        for context in AppDelegate.shared?.mainWindowContexts.values.map({ $0 }) ?? [] {
            for workspace in context.tabManager.tabs where applies(to: workspace) {
                for case let panel as TerminalPanel in workspace.panels.values
                where panel.daemonOwnedSurfaceSpec == nil && !panel.isRemoteOrigin && panel.needsConfirmClose() {
                    count += 1
                }
            }
        }
        return count
    }

    // MARK: - Shells no pane shows

    /// The keys of the shells the app's panes show, in every window. A pane
    /// still waiting for its shell counts: it has its key already.
    static func shownKeys() -> Set<String> {
        var keys = restoringKeys
        for context in AppDelegate.shared?.mainWindowContexts.values.map({ $0 }) ?? [] {
            for workspace in context.tabManager.tabs {
                for case let panel as TerminalPanel in workspace.panels.values {
                    if let key = panel.daemonOwnedSurfaceSpec?.key { keys.insert(key) }
                }
            }
        }
        return keys
    }

    /// The shells the daemon keeps that no pane shows: a pane closed with its
    /// window, a session the app could not save, a pane that could not be
    /// restored. They still run, and keep a newer daemon from replacing this
    /// one, so the app offers them.
    static func unshown(_ shells: [TermMeshDaemon.UserShell], shown: Set<String>) -> [TermMeshDaemon.UserShell] {
        shells.filter { !shown.contains($0.key) }
    }

    /// Open each shell in a new tab of the focused pane of `workspace`. The
    /// daemon finds a user's shell by its key alone, so the rest of the spec
    /// only has to describe a shell like it.
    static func reopen(_ shells: [TermMeshDaemon.UserShell], in workspace: Workspace) {
        guard let paneID = workspace.bonsplitController.focusedPaneId
            ?? workspace.bonsplitController.allPaneIds.first else { return }
        for (index, shell) in shells.enumerated() {
            var spec = newSurfaceSpec(startingIn: shell.cwd.isEmpty ? NSHomeDirectory() : shell.cwd)
            spec.key = shell.key
            openTab(in: workspace, pane: paneID, focus: index == shells.count - 1, showing: spec)
        }
    }

    /// End shells no pane shows.
    static func end(_ shells: [TermMeshDaemon.UserShell]) async {
        let sockPath = TermMeshDaemon.shared.daemonPeerSocketPath
        for shell in shells {
            guard let surfaceID = surfaceID(hex: shell.surfaceID) else { continue }
            await end(surfaceID: surfaceID, hostSockPath: sockPath)
        }
    }

    nonisolated static func surfaceID(hex: String) -> Data? {
        guard isSurfaceHandle(hex.lowercased()) else { return nil }
        var bytes = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    /// Hand a pane that showed one of these shells to a pane that now shows
    /// it, so closing the first does not end the shell.
    static func handOff(from old: TerminalPanel, to replacement: TerminalPanel, session: PeerPaneSession, in workspace: Workspace) {
        guard let spec = old.daemonOwnedSurfaceSpec else { return }
        old.daemonOwnedSurfaceSpec = nil
        adopt(replacement, spec: spec, session: session, in: workspace)
    }

    /// Put a new shell the daemon owns in `waiting`, a pane created the way
    /// `wait` says. `directory` is where the shell starts, unless `source`
    /// (`directorySource`) answers with where its shell is now.
    static func fill(
        _ waiting: TerminalPanel,
        startingIn directory: String,
        nextTo source: PeerPaneSession? = nil,
        wait: PaneWait,
        in workspace: Workspace
    ) {
        fillNew(waiting, with: newSurfaceSpec(startingIn: directory), nextTo: source, wait: wait, in: workspace)
    }

    private static func fillNew(
        _ waiting: TerminalPanel,
        with recordedSpec: PeerRunnerSurfaceSpec,
        nextTo source: PeerPaneSession?,
        wait: PaneWait,
        in workspace: Workspace
    ) {
        // Recorded on the waiting pane too, so a session saved in between
        // still leads back to the shell.
        waiting.daemonOwnedSurfaceSpec = recordedSpec
        waiting.awaitsDaemonShell = true
        waiting.hostedView.showShellWait(after: newPaneSpinnerDelay)
        let workspaceID = workspace.id
        let manualIO = wait.manualIO != nil
        Task { @MainActor [weak waiting, weak workspace] in
            var spec = recordedSpec
            let outcome = await attachNewShell(
                isListening: {
                    TermMeshDaemon.isListening(atUnixSocketPath: TermMeshDaemon.shared.daemonPeerSocketPath)
                },
                daemonIsBeingReplaced: { TermMeshDaemon.shared.isReplacingInPlace },
                daemonIsWanted: { TermMeshDaemon.shared.daemonRunIntended },
                attach: { [weak waiting] in
                    if let source {
                        spec.cwd = await currentDirectory(recorded: recordedSpec.cwd) { try await askDirectory(of: source) }
                        // The daemon refuses a key whose spec changed, so a
                        // saved session has to name the directory it runs in.
                        if waiting?.daemonOwnedSurfaceSpec?.key == spec.key {
                            waiting?.daemonOwnedSurfaceSpec = spec
                        }
                    }
                    return try await attach(spec, workspaceID: workspaceID, manualIO: manualIO)
                },
                lateSuccess: { session in
                    RemoteWorkLog.info("The background service started a shell after its pane stopped waiting; ending it")
                    discard(session)
                }
            )
            switch outcome {
            case .attached(let session):
                guard let waiting, let home = Self.workspace(showing: waiting, preferring: workspace) else {
                    discard(session)
                    return
                }
                wait.connect(session, to: waiting, spec: spec, in: home)
            case .fallBack(let reason):
                RemoteWorkLog.warning("A new terminal runs in the app instead of the background service: \(reason.rawValue)")
                waiting?.daemonOwnedSurfaceSpec = nil
                switch wait {
                case .manual(let io):
                    guard let waiting else { return }
                    _ = fallBackToAppShell(waiting, io: io, directory: spec.cwd, reason: reason, in: workspace)
                case .script(let hold):
                    hold.runAppShell(in: spec.cwd, shell: spec.executable)
                    if let waiting {
                        stopAwaitingShell(waiting, in: workspace)
                        showFallback(reason, on: waiting)
                    }
                }
            }
        }
    }

    /// `waiting` gets no daemon shell: the app serves what it shows now.
    private static func stopAwaitingShell(_ waiting: TerminalPanel, in workspace: Workspace?) {
        waiting.awaitsDaemonShell = false
        Self.workspace(showing: waiting, preferring: workspace)?.postPeerLayoutChange()
    }

    /// Replace `waiting`, a manual-IO pane whose shell the daemon did not
    /// start, with a shell the app runs, wherever the pane is now: the user
    /// can drag it to another workspace while it waits. Returns the new
    /// pane, or nil when there is none. A pane that is gone is left alone;
    /// one that cannot be replaced keeps its keys and says why it has no
    /// shell.
    @discardableResult
    static func fallBackToAppShell(
        _ waiting: TerminalPanel,
        io: RelayManualIO,
        directory: String,
        reason: FallbackReason,
        in workspace: Workspace?,
        locate: ((UUID) -> Workspace?)? = nil
    ) -> TerminalPanel? {
        // Closed while it waited: nothing shows the keys any more.
        guard let home = Self.workspace(showing: waiting, preferring: workspace, locate: locate) else { return nil }
        // Listed again whichever way this ends: the replacement, or `waiting`
        // with its notice.
        waiting.awaitsDaemonShell = false
        defer { home.postPeerLayoutChange() }
        // Keys that reach `io` after the hand-over go to the new pane on
        // main, after this turn has set `target`.
        let target = TypedInputTarget()
        guard let replacement = home.replaceWaitingPaneWithAppShell(
            panelId: waiting.id,
            directory: directory,
            handOver: {
                io.handOverTypedInput { data in
                    DispatchQueue.main.async { target.surface?.sendTypedInput(data) }
                }
            }
        ) else {
            RemoteWorkLog.error("A new terminal could not be replaced by a shell of the app")
            let notice = "\r\n" + LanguageSettings.localized(
                "Could not start a shell for this terminal. Close it and open a new one."
            ) + "\r\n"
            io.showNotice(notice)
            showFallback(reason, on: waiting)
            return nil
        }
        target.surface = replacement.surface
        showFallback(reason, on: replacement)
        return replacement
    }

    /// The pane that takes the keys typed into a waiting pane. Read and
    /// written on main only.
    private final class TypedInputTarget: @unchecked Sendable {
        weak var surface: TerminalSurface?
    }

    /// The workspace `panel` is in now, or nil when it was closed. A waiting
    /// pane can be dragged to another workspace, so `preferred` is only
    /// where it was made.
    static func workspace(
        showing panel: TerminalPanel,
        preferring preferred: Workspace?,
        locate: ((UUID) -> Workspace?)? = nil
    ) -> Workspace? {
        let home: Workspace?
        if let preferred, (preferred.panels[panel.id] as? TerminalPanel) === panel {
            home = preferred
        } else if let locate {
            home = locate(panel.id)
        } else {
            home = AppDelegate.shared?.locateSurface(surfaceId: panel.id).flatMap { located in
                located.tabManager.tabs.first { $0.id == located.workspaceId }
            }
        }
        guard let home, (home.panels[panel.id] as? TerminalPanel) === panel else { return nil }
        return home
    }

    /// A waiting pane and the workspace it was made in, read on main only.
    final class PanelRef: @unchecked Sendable {
        weak var panel: TerminalPanel?
        weak var workspace: Workspace?
        let locate: ((UUID) -> Workspace?)?
        init(_ panel: TerminalPanel, in workspace: Workspace?, locate: ((UUID) -> Workspace?)? = nil) {
            self.panel = panel
            self.workspace = workspace
            self.locate = locate
        }

        /// Close the pane wherever it is now.
        @MainActor func close() {
            guard let panel,
                  let home = DaemonOwnedPanes.workspace(showing: panel, preferring: workspace, locate: locate)
            else { return }
            _ = home.closePanel(panel.id, force: true)
        }
    }

    /// Whether a key typed at a failure notice is Return.
    nonisolated static func isReturn(_ typed: Data) -> Bool {
        typed.contains(0x0D) || typed.contains(0x0A)
    }

    /// Show `message` in `waiting`, a manual-IO pane whose shell did not
    /// come, which then closes on Return, as the script's pane does.
    static func showFailure(
        _ message: String,
        in waiting: TerminalPanel,
        io: RelayManualIO,
        workspace: Workspace?,
        locate: ((UUID) -> Workspace?)? = nil
    ) {
        let ref = PanelRef(waiting, in: workspace, locate: locate)
        io.showFailureNotice(message + "\r\n") { typed in
            guard isReturn(typed) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { ref.close() } }
        }
    }

    /// Show `spec`, a shell the daemon already runs, in `waiting`, a pane
    /// created the way `wait` says.
    private static func fillExisting(
        _ waiting: TerminalPanel,
        with spec: PeerRunnerSurfaceSpec,
        wait: PaneWait,
        in workspace: Workspace
    ) {
        waiting.daemonOwnedSurfaceSpec = spec
        waiting.awaitsDaemonShell = true
        waiting.hostedView.showShellWait(after: newPaneSpinnerDelay)
        let workspaceID = workspace.id
        let manualIO = wait.manualIO != nil
        Task { @MainActor [weak waiting, weak workspace] in
            do {
                let attached = try await attachWhenDaemonIsUp(spec, workspaceID: workspaceID, manualIO: manualIO)
                let session = attached.session
                guard let waiting, let home = Self.workspace(showing: waiting, preferring: workspace) else {
                    // The user closed the pane before the shell arrived.
                    discard(session)
                    return
                }
                wait.connect(session, to: waiting, spec: spec, in: home)
                noteResumeOutcome(attached.resume, on: waiting)
            } catch {
                waiting?.daemonOwnedSurfaceSpec = nil
                RemoteWorkLog.error("Could not start a shell in the background service: \(error)")
                wait.fail(
                    failureText("Could not start a shell in the background service.", error: error),
                    in: waiting, workspace: workspace
                )
            }
        }
    }

    // MARK: - When the daemon cannot take a new shell

    /// Why a new terminal runs in the app although new terminals are set to
    /// run in the background service. The raw value is what the debug socket
    /// reports; the user sees `text`.
    enum FallbackReason: String, Equatable, CaseIterable {
        case notRunning = "not_running"
        case beingUpdated = "being_updated"
        case refused
        case noAnswer = "no_answer"
        case unreachable

        /// The English source of each reason, as the catalog keys it.
        var sourceText: String {
            switch self {
            case .notRunning: return "the service is not running"
            case .beingUpdated: return "the service is being updated"
            case .refused: return "the service refused to start a shell"
            case .noAnswer: return "the service did not answer in time"
            case .unreachable: return "could not connect to the service"
            }
        }

        static let bannerFormat = "Not running in the background service: %@"

        var bannerText: String {
            String(
                format: LanguageSettings.localized(Self.bannerFormat),
                LanguageSettings.localized(sourceText)
            )
        }
    }

    /// How long a new terminal waits for the daemon before it runs a shell
    /// of the app's own. The daemon answers in about a fifth of a second; the
    /// rest covers a daemon the app is still starting.
    nonisolated static let newShellDeadline: Duration = .seconds(3)
    /// Most new shells come sooner than this, and a spinner would only flash.
    nonisolated static let newPaneSpinnerDelay: DispatchTimeInterval = .milliseconds(400)
    nonisolated static let listenPollInterval: Duration = .milliseconds(100)
    /// How long a new terminal waits for a `daemon.replace` the app started
    /// to finish before it runs a shell of the app's own.
    nonisolated static let newShellReplacementWait: Duration = .seconds(15)

    enum NewShellOutcome<Attached> {
        case attached(Attached)
        case fallBack(FallbackReason)
    }

    static func fallbackReason(for error: Error) -> FallbackReason {
        if case RelayError.ensureRejected = error { return .refused }
        return .unreachable
    }

    /// Attach a new terminal's shell, or say why the app should run it
    /// instead. A new pane must not sit blocked on a daemon that is gone or
    /// stuck (a restore does wait for those; see `retryingUntilDaemonIsUp`).
    ///
    /// A replacement the app started is waited out for `replacementWait`.
    /// After that, nothing waits longer than `deadline`: a daemon that is
    /// wanted but not listening yet is one the app is still starting, so it
    /// is given the deadline to come up, and one that comes up only after
    /// the deadline is not asked at all. An attach that finishes after the
    /// deadline hands its shell to `lateSuccess`, since no pane shows it.
    static func attachNewShell<Attached>(
        deadline: Duration = newShellDeadline,
        replacementWait: Duration = newShellReplacementWait,
        pollInterval: Duration = listenPollInterval,
        isListening: () -> Bool,
        daemonIsBeingReplaced: () -> Bool,
        daemonIsWanted: () -> Bool,
        attach: @escaping @MainActor () async throws -> Attached,
        lateSuccess: @escaping @MainActor (Attached) -> Void
    ) async -> NewShellOutcome<Attached> {
        let clock = ContinuousClock()
        if daemonIsBeingReplaced() {
            let waitStart = clock.now
            repeat {
                if waitStart.duration(to: clock.now) >= replacementWait { return .fallBack(.beingUpdated) }
                try? await Task.sleep(for: pollInterval)
            } while daemonIsBeingReplaced()
        }
        let start = clock.now
        if !isListening() {
            guard daemonIsWanted() else { return .fallBack(.notRunning) }
            repeat {
                if start.duration(to: clock.now) >= deadline { return .fallBack(.notRunning) }
                try? await Task.sleep(for: pollInterval)
            } while !isListening()
        }
        let remaining = deadline - start.duration(to: clock.now)
        // The poll can wake to an open socket after the deadline. Attaching
        // then would race a deadline that has already passed.
        guard remaining > .zero else { return .fallBack(.notRunning) }
        let decided = DecidedOnce()
        return await withCheckedContinuation { continuation in
            Task { @MainActor in
                do {
                    let value = try await attach()
                    if decided.claim() {
                        continuation.resume(returning: .attached(value))
                    } else {
                        lateSuccess(value)
                    }
                } catch {
                    RemoteWorkLog.error("Could not start a shell in the background service: \(error)")
                    if decided.claim() {
                        continuation.resume(returning: .fallBack(fallbackReason(for: error)))
                    }
                }
            }
            Task { @MainActor in
                try? await Task.sleep(for: max(remaining, .zero))
                if decided.claim() {
                    continuation.resume(returning: .fallBack(.noAnswer))
                }
            }
        }
    }

    /// The first of the attach and the deadline to finish decides.
    @MainActor
    private final class DecidedOnce {
        private var decided = false
        func claim() -> Bool {
            guard !decided else { return false }
            decided = true
            return true
        }
    }

    /// Say in `panel` why its shell runs in the app.
    static func showFallback(_ reason: FallbackReason, on panel: TerminalPanel) {
        let view = panel.hostedView
        view.hideShellWait()
        view.showDaemonFallbackBanner(
            code: reason.rawValue,
            text: reason.bannerText,
            onDismiss: { [weak view] in view?.hideDaemonFallbackBanner() }
        )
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

    /// The terminals of `workspace` whose shell runs in the app, keyed like
    /// `savedSpecs`.
    static func appShellTabIDs(in workspace: Workspace) -> [String] {
        var ids: [String] = []
        for pane in leaves(of: workspace.bonsplitController.treeSnapshot()) {
            for tab in pane.tabs {
                guard let tabUUID = UUID(uuidString: tab.id),
                      let panelID = workspace.surfaceIdToPanelId[TabID(uuid: tabUUID)],
                      let terminal = workspace.panels[panelID] as? TerminalPanel,
                      terminal.daemonOwnedSurfaceSpec == nil,
                      !terminal.isRemoteOrigin
                else { continue }
                ids.append(tab.id)
            }
        }
        return ids
    }

    /// The shells a restore puts in a saved workspace, keyed by tab id: the
    /// daemon-owned ones it showed, and, when `convertsAppShells`, a new one
    /// for each terminal whose shell ran in the app. That shell ended with
    /// the app and the restore starts another either way, so it starts where
    /// the setting says new terminals run; otherwise the setting would never
    /// reach a tab the user had open when they turned it on. `fresh` holds
    /// the keys of those new shells. A pane that also showed a pane from
    /// another machine is left as it was.
    ///
    /// `appShellTabIDs` names those terminals. A session written before it
    /// was saved (`nil`) does not say which tab is a terminal, so only the
    /// one shell the restore always starts in such a pane, for the tab the
    /// user was looking at, is moved.
    static func restoreSpecs(
        savedTree: ExternalTreeNode,
        daemonSpecs: [String: PeerRunnerSurfaceSpec],
        remoteTabIDs: Set<String>,
        appShellTabIDs: Set<String>?,
        paneDirectories: [String: String],
        fallbackDirectory: String,
        convertsAppShells: Bool,
        directoryExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> (specs: [String: PeerRunnerSurfaceSpec], fresh: Set<String>) {
        guard convertsAppShells else { return (daemonSpecs, []) }
        var specs = daemonSpecs
        var fresh = Set<String>()
        for pane in leaves(of: savedTree) {
            let tabIDs = pane.tabs.map(\.id)
            guard !tabIDs.contains(where: remoteTabIDs.contains) else { continue }
            let converted: [String]
            if let appShellTabIDs {
                converted = tabIDs.filter { appShellTabIDs.contains($0) && specs[$0] == nil }
            } else if !tabIDs.contains(where: { specs[$0] != nil }),
                      let shown = pane.selectedTabId ?? tabIDs.first {
                converted = [shown]
            } else {
                converted = []
            }
            for tabID in converted {
                let directory = paneDirectories[tabID].flatMap { directoryExists($0) ? $0 : nil }
                    ?? fallbackDirectory
                let spec = newSurfaceSpec(startingIn: directory)
                specs[tabID] = spec
                fresh.insert(spec.key)
            }
        }
        return (specs, fresh)
    }

    /// Put the saved shells back where they were. `workspace` has just been
    /// rebuilt from `savedTree`, one app-owned shell per pane; each pane that
    /// showed daemon-owned shells gets those instead. A shell in `fresh` is
    /// started rather than reattached, and when the daemon cannot start it
    /// the pane keeps a shell of the app's own, as a new terminal does.
    static func restore(
        savedTree: ExternalTreeNode,
        specs: [String: PeerRunnerSurfaceSpec],
        fresh: Set<String> = [],
        in workspace: Workspace
    ) {
        for pane in layOutRestore(savedTree: savedTree, specs: specs, fresh: fresh, in: workspace) {
            Task { @MainActor in
                await restore(pane, in: workspace)
            }
        }
    }

    /// One pane's shells as a restore lays them out, before any is attached.
    struct RestoringPane {
        let placeholderID: UUID
        let first: PeerRunnerSurfaceSpec
        let waiting: [(panel: TerminalPanel, spec: PeerRunnerSurfaceSpec, wait: PaneWait)]
        var fresh: Set<String> = []

        var keys: [String] { [first.key] + waiting.map(\.spec.key) }
    }

    /// Give every saved shell its tab at once: the placeholder stands for the
    /// first, and a waiting pane for each of the others.
    ///
    /// The session is saved again while the daemon is still coming up. Each
    /// tab carries the shell it stands for, so that save names all of them;
    /// a tab made only once its shell was attached was missing from it.
    static func layOutRestore(
        savedTree: ExternalTreeNode,
        specs: [String: PeerRunnerSurfaceSpec],
        fresh: Set<String> = [],
        in workspace: Workspace
    ) -> [RestoringPane] {
        let saved = leaves(of: savedTree)
        let live = leaves(of: workspace.bonsplitController.treeSnapshot())
        guard saved.count == live.count else { return [] }
        var panes: [RestoringPane] = []
        for (savedPane, livePane) in zip(saved, live) {
            let wanted = specsToRestore(for: savedPane, from: specs)
            guard let first = wanted.first,
                  let tabID = livePane.tabs.first.flatMap({ UUID(uuidString: $0.id) }),
                  let placeholderID = workspace.surfaceIdToPanelId[TabID(uuid: tabID)],
                  let placeholder = workspace.panels[placeholderID] as? TerminalPanel,
                  let paneID = workspace.paneId(forPanelId: placeholderID)
            else { continue }
            placeholder.daemonOwnedSurfaceSpec = first
            placeholder.hostedView.showShellWait()
            var waiting: [(panel: TerminalPanel, spec: PeerRunnerSurfaceSpec, wait: PaneWait)] = []
            for spec in wanted.dropFirst() {
                // A shell started fresh can still become one of the app's
                // own, in place, as a new terminal does.
                let wait: PaneWait = fresh.contains(spec.key) ? .forNewShell() : .forExistingShell()
                guard let panel = workspace.newRemoteTerminalTab(
                    inPane: paneID,
                    command: wait.command,
                    environment: wait.environment,
                    manualIO: wait.manualIO
                ) else { continue }
                panel.daemonOwnedSurfaceSpec = spec
                panel.awaitsDaemonShell = true
                panel.hostedView.showShellWait()
                waiting.append((panel, spec, wait))
            }
            // Each new tab took the selection; the placeholder is the tab the
            // user was looking at.
            if !waiting.isEmpty {
                workspace.bonsplitController.reselectTabQuietly(TabID(uuid: tabID))
            }
            let paneKeys = Set([first.key] + waiting.map(\.spec.key))
            panes.append(RestoringPane(
                placeholderID: placeholderID,
                first: first,
                waiting: waiting,
                fresh: fresh.intersection(paneKeys)
            ))
        }
        return panes
    }

    /// What the daemon says about a key whose shell ended.
    static let goneShellContext = "surface is not running"

    /// How a daemon that is shutting down or being replaced in place refuses
    /// a shell. The next daemon still runs that shell, so a restore asks again.
    static let closingStage = "admission"
    static let closingContext = "daemon is shutting down"

    /// Whether `error` is a refusal from a daemon that is going away rather
    /// than its answer about the shell. During an update the app talks to the
    /// daemon it is replacing, and a daemon from before `closingStage` existed
    /// sends that refusal as a plain internal error, so that shape counts too.
    /// A real internal error then fails only after the restore's attempts.
    static func isClosingRefusal(_ error: Error) -> Bool {
        guard case RelayError.ensureRejected(let code, let stage, let context) = error else { return false }
        if stage == closingStage && context == closingContext { return true }
        return code == "INTERNAL" && stage == "internal" && context == "surface ensure failed"
    }

    /// Keys a restore is still attaching: their panes do not hold them yet,
    /// and a shell among them is not one no pane shows.
    private(set) static var restoringKeys = Set<String>()

    /// Attach to the shell `saved` names, waiting for a daemon that is still
    /// starting. When the daemon says that shell is gone — it ended, or the
    /// daemon that ran it did — a new one starts in the same directory under
    /// a new key: the old key names a shell that cannot come back. A refusal
    /// from a daemon that is going away (`isClosingRefusal`) is retried like
    /// a daemon that does not answer. Any other refusal is the daemon's
    /// answer and is thrown at once.
    ///
    /// When the shell has to start anew and it ran a recorded Claude
    /// session, it starts `claude --resume` instead (`ClaudeResume`). The
    /// daemon does not compare the rest of the spec for a user's shell key,
    /// so a shell that is still running is handed over untouched. The spec
    /// returned is the bare one the pane keeps.
    static func attachWhenDaemonIsUp(
        _ saved: PeerRunnerSurfaceSpec,
        workspaceID: UUID,
        manualIO: Bool = false
    ) async throws -> (session: PeerPaneSession, spec: PeerRunnerSurfaceSpec, resume: ClaudeResume.Outcome) {
        let plan = ClaudeResume.plan(
            record: ClaudeResumeStore.shared.record(forKey: saved.key),
            enabled: ClaudeResume.isEnabled()
        )
        await letReplacementFinish()
        let (attached, spec) = try await retryingUntilDaemonIsUp(saved) { spec in
            try await attachNotingFreshness(
                ClaudeResume.prepared(spec, plan: plan), workspaceID: workspaceID, manualIO: manualIO
            )
        }
        // Tried once: a Claude that came back reports its session again.
        if attached.fresh, plan != .none {
            ClaudeResumeStore.shared.set(nil, forKey: saved.key)
        }
        return (attached.session, spec, ClaudeResume.outcome(plan: plan, fresh: attached.fresh))
    }

    /// Record what a restore did to `panel`'s shell and say it in the pane
    /// when Claude came back, or should have and did not.
    static func noteResumeOutcome(_ outcome: ClaudeResume.Outcome, on panel: TerminalPanel) {
        ClaudeResumeStore.shared.setOutcome(outcome, forPanel: panel.id)
        switch outcome.state {
        case .resumed:
            RemoteWorkLog.info("Reopened the Claude session a restored shell ran")
        case .shellOnly:
            RemoteWorkLog.info("Restored a shell without its Claude session: \(outcome.reason ?? "unknown")")
        case .reattached, .newShell:
            break
        }
        guard let text = ClaudeResume.bannerText(for: outcome) else { return }
        let view = panel.hostedView
        view.showClaudeResumeBanner(
            state: outcome.state.rawValue,
            text: text,
            dismissAfter: outcome.state == .resumed ? .seconds(8) : nil
        )
    }

    /// How long a restore holds its first attach for a `daemon.replace` the
    /// app started. An update takes about two seconds; a daemon that waits
    /// for busy agents can take two minutes, and its shells still answer.
    nonisolated static let replacementHeadStart: Duration = .seconds(5)

    /// Wait for a daemon that is being replaced, up to `limit`. An attach to
    /// the outgoing daemon is cut a second later, so a restore made every
    /// pane connect twice and reached the daemon's connection ceiling.
    static func letReplacementFinish(
        limit: Duration = replacementHeadStart,
        pollInterval: Duration = listenPollInterval,
        daemonIsBeingReplaced: () -> Bool = { TermMeshDaemon.shared.mayBeReplacedInPlace }
    ) async {
        let clock = ContinuousClock()
        let start = clock.now
        while daemonIsBeingReplaced(), start.duration(to: clock.now) < limit, !Task.isCancelled {
            try? await Task.sleep(for: pollInterval)
        }
    }

    /// The retry loop of `attachWhenDaemonIsUp`, with the attach and the
    /// clock passed in. A failure while the daemon is being replaced in place
    /// does not use up an attempt, since that can last longer than all of
    /// them, but the wait it adds is capped at `replacementWaitLimit`: the
    /// replacement gives up after 125 s and the status poll after it 30 s
    /// more. A cancelled task stops at once.
    static func retryingUntilDaemonIsUp<Attached>(
        _ saved: PeerRunnerSurfaceSpec,
        attempts: Int = restoreAttempts,
        retryDelay: Duration = restoreRetryDelay,
        replacementWaitLimit: Duration = .seconds(160),
        daemonIsBeingReplaced: () -> Bool = { TermMeshDaemon.shared.isReplacingInPlace },
        attach: (PeerRunnerSurfaceSpec) async throws -> Attached
    ) async throws -> (Attached, PeerRunnerSurfaceSpec) {
        let clock = ContinuousClock()
        var spec = saved
        var lastError: Error = CancellationError()
        var failures = 0
        var replacementWaitStarted: ContinuousClock.Instant?
        while failures < attempts {
            try Task.checkCancellation()
            do {
                return (try await attach(spec), spec)
            } catch RelayError.ensureRejected(_, _, let context)
                        where context == goneShellContext && spec.key == saved.key {
                RemoteWorkLog.info("A shell kept in the background service is gone; starting a new one in \(saved.cwd)")
                spec = newSurfaceSpec(startingIn: saved.cwd)
                failures += 1
            } catch {
                if case RelayError.ensureRejected = error, !isClosingRefusal(error) { throw error }
                lastError = error
                if daemonIsBeingReplaced() {
                    let started = replacementWaitStarted ?? clock.now
                    replacementWaitStarted = started
                    if started.duration(to: clock.now) >= replacementWaitLimit { failures += 1 }
                } else {
                    failures += 1
                }
                try await Task.sleep(for: retryDelay)
            }
        }
        throw lastError
    }

    /// A pane in `paneID` that says `message` and closes on Return. It keeps
    /// `spec`, so a session saved while it shows still names the shell.
    @discardableResult
    static func showFailure(
        _ message: String,
        error: Error,
        keeping spec: PeerRunnerSurfaceSpec?,
        in workspace: Workspace,
        pane paneID: PaneID
    ) -> TerminalPanel? {
        let hold = InputHold()
        guard let panel = workspace.newRemoteTerminalTab(
            inPane: paneID,
            command: hold.command,
            environment: hold.environment
        ) else { return nil }
        panel.daemonOwnedSurfaceSpec = spec
        hold.fail(failureText(message, error: error))
        return panel
    }

    static func failureText(_ message: String, error: Error) -> String {
        LanguageSettings.localized(message) + "\r\n\(error)\r\n\r\n"
            + LanguageSettings.localized("Press Return to close this pane.")
    }

    private static func restore(_ pane: RestoringPane, in workspace: Workspace) async {
        restoringKeys.formUnion(pane.keys)
        defer { restoringKeys.subtract(pane.keys) }
        if pane.fresh.contains(pane.first.key) {
            await startFresh(pane.first, replacing: pane.placeholderID, in: workspace)
        } else {
            await reattach(pane.first, replacing: pane.placeholderID, in: workspace)
        }
        for (waiting, saved, wait) in pane.waiting {
            if pane.fresh.contains(saved.key) {
                await startFresh(saved, waiting: waiting, wait: wait, in: workspace)
                continue
            }
            do {
                let (session, spec, resume) = try await attachWhenDaemonIsUp(
                    saved, workspaceID: workspace.id, manualIO: wait.manualIO != nil
                )
                guard let home = Self.workspace(showing: waiting, preferring: workspace) else {
                    // Closed while waiting; the shell stays, as above.
                    session.teardown()
                    continue
                }
                wait.connect(session, to: waiting, spec: spec, in: home)
                noteResumeOutcome(resume, on: waiting)
            } catch {
                RemoteWorkLog.error("Could not reattach a shell kept in the background service: \(error)")
                // The pane keeps the shell's spec, like `showFailure`, so a
                // session saved while it shows still names the shell.
                wait.fail(
                    failureText("Could not reattach a shell kept in the background service.", error: error),
                    in: waiting, workspace: workspace
                )
            }
        }
    }

    // MARK: - Across a restart of the daemon

    /// Panes whose shell `replaceShellEndedWithDaemon` is starting.
    private(set) static var replacingPanelIDs = Set<UUID>()

    /// Whether a pane whose shell ended with the daemon gets a new shell.
    /// Only a pane this Mac shows its own shell in: a mirror follows its
    /// host's layout, and a pane the app is leaving keeps its spec for the
    /// saved session.
    nonisolated static func replacesShellEndedWithDaemon(
        isDaemonOwned: Bool,
        isMirror: Bool,
        appIsQuitting: Bool,
        alreadyReplacing: Bool
    ) -> Bool {
        isDaemonOwned && !isMirror && !appIsQuitting && !alreadyReplacing
    }

    /// Start a new shell in `panelID`, a pane whose shell ended with a daemon
    /// that exited. The daemon cannot run that shell again: its spec says
    /// never to restart it, and it is gone with the old process. Without
    /// this the pane kept its banner for as long as the app ran, and a viewer
    /// mirroring the workspace found the pane missing. The new shell starts
    /// where the old one last was, under a new key. Returns false when the
    /// pane is not one of these; `onFailure` runs when no shell comes.
    @discardableResult
    static func replaceShellEndedWithDaemon(
        panelID: UUID,
        in workspace: Workspace,
        onFailure: @escaping @MainActor (Error) -> Void
    ) -> Bool {
        let panel = workspace.panels[panelID] as? TerminalPanel
        guard replacesShellEndedWithDaemon(
            isDaemonOwned: panel?.daemonOwnedSurfaceSpec != nil,
            isMirror: workspace.peerMirror != nil,
            appIsQuitting: appIsQuitting,
            alreadyReplacing: replacingPanelIDs.contains(panelID)
        ) else { return false }
        replacingPanelIDs.insert(panelID)
        let spec = newSurfaceSpec(startingIn: startDirectory(in: workspace, nextTo: panelID))
        let workspaceID = workspace.id
        // The Claude the old shell ran ended with it; the new shell reopens
        // that session (`ClaudeResume`).
        let endedKey = panel?.daemonOwnedSurfaceSpec?.key
        let plan = ClaudeResume.plan(
            record: endedKey.flatMap { ClaudeResumeStore.shared.record(forKey: $0) },
            enabled: ClaudeResume.isEnabled()
        )
        RemoteWorkLog.info("A shell ended with the background service; starting a new one in \(spec.cwd)")
        Task { @MainActor [weak panel, weak workspace] in
            defer { replacingPanelIDs.remove(panelID) }
            await finishShellReplacement(
                attach: {
                    try await retryingUntilDaemonIsUp(spec) { spec in
                        try await attachNotingFreshness(
                            ClaudeResume.prepared(spec, plan: plan),
                            workspaceID: workspaceID,
                            manualIO: RelayManualIO.isEnabled
                        )
                    }
                },
                appIsQuitting: { appIsQuitting },
                replace: { attached in
                    let ((session, fresh), spec) = attached
                    guard let panel,
                          let home = Self.workspace(showing: panel, preferring: workspace),
                          let replacement = home.replaceTerminalPaneWithRemote(
                              panelId: panelID,
                              session: session,
                              lifetime: .keepAlive
                          )
                    else { return false }
                    adopt(replacement, spec: spec, session: session, in: home)
                    if fresh, plan != .none, let endedKey {
                        ClaudeResumeStore.shared.set(nil, forKey: endedKey)
                    }
                    noteResumeOutcome(ClaudeResume.outcome(plan: plan, fresh: fresh), on: replacement)
                    return true
                },
                // Closed while the shell started: nothing else would show it.
                discard: { discard($0.0.session) },
                end: { attached in
                    let session = attached.0.session
                    let surfaceID = session.originSurface.surfaceID
                    session.teardown()
                    remember(surfaceID: surfaceID, shownBy: nil)
                    let sockPath = TermMeshDaemon.shared.daemonPeerSocketPath
                    Task { await end(surfaceID: surfaceID, hostSockPath: sockPath) }
                },
                onFailure: { error in
                    RemoteWorkLog.error("Could not start a new shell after the background service restarted: \(error)")
                    onFailure(error)
                }
            )
        }
        return true
    }

    enum ShellReplacementOutcome: Equatable {
        case replaced
        case paneGone
        case appQuit
        case failed
    }

    /// What `replaceShellEndedWithDaemon` does once the new shell is asked
    /// for, with the daemon and the workspace passed in. The wait can be long,
    /// since it waits for a daemon that is still starting, and the app may
    /// start to quit during it. A pane the app is leaving keeps the spec it
    /// is saved with, so the new shell is ended rather than shown or left
    /// running where no pane leads to it.
    @discardableResult
    static func finishShellReplacement<Attached>(
        attach: () async throws -> Attached,
        appIsQuitting: () -> Bool,
        replace: (Attached) -> Bool,
        discard: (Attached) -> Void,
        end: (Attached) -> Void,
        onFailure: (Error) -> Void
    ) async -> ShellReplacementOutcome {
        let attached: Attached
        do {
            attached = try await attach()
        } catch {
            onFailure(error)
            return .failed
        }
        if appIsQuitting() {
            end(attached)
            return .appQuit
        }
        guard replace(attached) else {
            discard(attached)
            return .paneGone
        }
        return .replaced
    }

    private static func reattach(_ saved: PeerRunnerSurfaceSpec, replacing placeholderID: UUID, in workspace: Workspace) async {
        guard let placeholder = workspace.panels[placeholderID] as? TerminalPanel else { return }
        do {
            // The placeholder is replaced either way, so the new pane can use
            // manual IO whenever it is on.
            let (session, spec, resume) = try await attachWhenDaemonIsUp(
                saved, workspaceID: workspace.id, manualIO: RelayManualIO.isEnabled
            )
            if let home = Self.workspace(showing: placeholder, preferring: workspace),
               let panel = home.replaceTerminalPaneWithRemote(
                   panelId: placeholderID,
                   session: session,
                   lifetime: .keepAlive
               ) {
                adopt(panel, spec: spec, session: session, in: home)
                noteResumeOutcome(resume, on: panel)
            } else {
                // The pane was closed while the daemon was coming up. Leave
                // the shell: nobody asked for it to end.
                session.teardown()
            }
        } catch {
            // Said in the pane, not replaced by a shell the app owns: that
            // would look the same and end with the app.
            RemoteWorkLog.error("Could not reattach a shell kept in the background service: \(error)")
            if let home = Self.workspace(showing: placeholder, preferring: workspace),
               let paneID = home.paneId(forPanelId: placeholderID) {
                showFailure(
                    "Could not reattach a shell kept in the background service.",
                    error: error, keeping: saved, in: home, pane: paneID
                )
                placeholder.daemonOwnedSurfaceSpec = nil
                _ = home.closePanel(placeholderID, force: true)
            }
        }
    }

    /// Start the shell a restore gives a tab that ran in the app. A restore
    /// runs before the app has started the daemon, so it waits for it the way
    /// a reattach does, not with a new terminal's deadline. When the daemon
    /// does not come, the pane runs a shell of the app's own, as a new
    /// terminal does, and says why.
    ///
    /// When the app shell ran a recorded Claude session, the new shell
    /// starts `claude --resume`, as a daemon shell that had to start anew
    /// does (`attachWhenDaemonIsUp`).
    private static func startFresh(
        _ spec: PeerRunnerSurfaceSpec,
        workspaceID: UUID,
        manualIO: Bool
    ) async -> NewShellOutcome<(session: PeerPaneSession, resume: ClaudeResume.Outcome)> {
        let plan = ClaudeResume.plan(
            record: ClaudeResumeStore.shared.record(forKey: spec.key),
            enabled: ClaudeResume.isEnabled()
        )
        do {
            await letReplacementFinish()
            let (session, _) = try await retryingUntilDaemonIsUp(spec) { spec in
                try await attach(ClaudeResume.prepared(spec, plan: plan), workspaceID: workspaceID, manualIO: manualIO)
            }
            // Tried once: a Claude that came back reports its session again.
            if plan != .none {
                ClaudeResumeStore.shared.set(nil, forKey: spec.key)
            }
            return .attached((session, ClaudeResume.outcome(plan: plan, fresh: true)))
        } catch {
            RemoteWorkLog.warning("A restored terminal runs in the app instead of the background service: \(error)")
            let listening = TermMeshDaemon.isListening(atUnixSocketPath: TermMeshDaemon.shared.daemonPeerSocketPath)
            return .fallBack(listening ? fallbackReason(for: error) : .notRunning)
        }
    }

    /// `startFresh` for the tab the pane already shows: its placeholder runs
    /// a shell of the app's own, which stays when the daemon does not come.
    private static func startFresh(_ spec: PeerRunnerSurfaceSpec, replacing placeholderID: UUID, in workspace: Workspace) async {
        guard let placeholder = workspace.panels[placeholderID] as? TerminalPanel else { return }
        // Only a shell that came replaces the placeholder, so it can use
        // manual IO whenever it is on.
        switch await startFresh(spec, workspaceID: workspace.id, manualIO: RelayManualIO.isEnabled) {
        case .attached(let (session, resume)):
            if let home = Self.workspace(showing: placeholder, preferring: workspace),
               let panel = home.replaceTerminalPaneWithRemote(
                   panelId: placeholderID,
                   session: session,
                   lifetime: .keepAlive
               ) {
                adopt(panel, spec: spec, session: session, in: home)
                noteResumeOutcome(resume, on: panel)
            } else {
                // Closed while the daemon came up: nothing else would show it.
                discard(session)
            }
        case .fallBack(let reason):
            guard Self.workspace(showing: placeholder, preferring: workspace) != nil else { return }
            placeholder.daemonOwnedSurfaceSpec = nil
            ClaudeResumeStore.shared.returnRecordToAppShell(fromKey: spec.key, panel: placeholderID)
            showFallback(reason, on: placeholder)
        }
    }

    /// `startFresh` for one of the pane's other tabs, a waiting pane made
    /// the way `wait` says.
    private static func startFresh(
        _ spec: PeerRunnerSurfaceSpec,
        waiting: TerminalPanel,
        wait: PaneWait,
        in workspace: Workspace
    ) async {
        switch await startFresh(spec, workspaceID: workspace.id, manualIO: wait.manualIO != nil) {
        case .attached(let (session, resume)):
            guard let home = Self.workspace(showing: waiting, preferring: workspace) else {
                discard(session)
                return
            }
            wait.connect(session, to: waiting, spec: spec, in: home)
            noteResumeOutcome(resume, on: waiting)
        case .fallBack(let reason):
            waiting.daemonOwnedSurfaceSpec = nil
            switch wait {
            case .manual(let io):
                if let shell = fallBackToAppShell(waiting, io: io, directory: spec.cwd, reason: reason, in: workspace) {
                    ClaudeResumeStore.shared.returnRecordToAppShell(fromKey: spec.key, panel: shell.id)
                }
            case .script(let hold):
                hold.runAppShell(in: spec.cwd, shell: spec.executable)
                stopAwaitingShell(waiting, in: workspace)
                ClaudeResumeStore.shared.returnRecordToAppShell(fromKey: spec.key, panel: waiting.id)
                showFallback(reason, on: waiting)
            }
        }
    }
}
