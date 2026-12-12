import Bonsplit
import Foundation
import PeerProto

/// Where a remote pane's host is, in a form a session file can hold.
/// `PeerPaneHostSpec` is not `Codable`.
enum SavedRemoteHost: Codable, Equatable, Sendable {
    case direct(sockPath: String)
    case ssh(target: String, remoteSockPath: String, port: Int?, identityFile: String?)

    init(_ spec: PeerPaneHostSpec) {
        switch spec {
        case .direct(let sockPath):
            self = .direct(sockPath: sockPath)
        case .ssh(let target, let remoteSockPath, let port, let identityFile):
            self = .ssh(target: target, remoteSockPath: remoteSockPath, port: port, identityFile: identityFile)
        }
    }

    var spec: PeerPaneHostSpec {
        switch self {
        case .direct(let sockPath):
            return .direct(sockPath: sockPath)
        case .ssh(let target, let remoteSockPath, let port, let identityFile):
            return .ssh(target: target, remoteSockPath: remoteSockPath, port: port, identityFile: identityFile)
        }
    }
}

/// The surface on another machine that a pane shows, enough to find it again.
/// A lifetime label keeps the shell running on its host but does not bring the
/// pane back after a relaunch; this reference does.
struct SavedRemotePane: Codable, Equatable, Sendable {
    var host: SavedRemoteHost
    var surfaceIDHex: String
    var hostInstanceIDHex: String
    var title: String
    var lifetime: RemotePaneLifetime
}

@MainActor
enum RemoteAdoptedPanes {
    /// The reference a save writes for `panel`, or nil when the pane is not a
    /// remote one a restore should reattach (local, daemon-owned, torn down).
    static func reference(for panel: TerminalPanel) -> SavedRemotePane? {
        if let pending = panel.pendingRemotePane { return pending }
        guard panel.daemonOwnedSurfaceSpec == nil,
              let session = panel.peerPaneSession,
              !session.isTorndown,
              !session.originSpec.targetsLocalPeerServer
        else { return nil }
        return SavedRemotePane(
            host: SavedRemoteHost(session.originSpec),
            surfaceIDHex: hex(session.originSurface.surfaceID),
            hostInstanceIDHex: hex(session.relaySession.hostInstanceID),
            title: session.surfaceTitle,
            lifetime: panel.remotePaneLifetime
        )
    }

    /// References keyed by bonsplit tab id, like `DaemonOwnedPanes.savedSpecs`.
    static func savedReferences(in workspace: Workspace) -> [String: SavedRemotePane] {
        var references: [String: SavedRemotePane] = [:]
        for pane in DaemonOwnedPanes.leaves(of: workspace.bonsplitController.treeSnapshot()) {
            for tab in pane.tabs {
                guard let tabUUID = UUID(uuidString: tab.id),
                      let panelID = workspace.surfaceIdToPanelId[TabID(uuid: tabUUID)],
                      let panel = workspace.panels[panelID] as? TerminalPanel,
                      let reference = reference(for: panel)
                else { continue }
                references[tab.id] = reference
            }
        }
        return references
    }

    nonisolated static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func data(hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let high = nibble(chars[i]), let low = nibble(chars[i + 1]) else { return nil }
            bytes.append(high << 4 | low)
            i += 2
        }
        return Data(bytes)
    }

    // MARK: - Across a restart of the app

    /// What a saved reference finds on its host.
    enum RemoteAttachCheck: Equatable {
        case attach(index: Int)
        /// The host's service restarted since the save; its shells are gone.
        case hostRestarted
        case surfaceGone
    }

    /// A host that cannot say which run it is (either id empty) is not
    /// taken to have restarted: the surface list decides. Hosts up to 0.302.0
    /// send no instance id, and a surface id can repeat across a restart, so
    /// such an attach is unverified (`instanceIsVerifiable`).
    nonisolated static func check(
        saved: SavedRemotePane,
        surfaceIDs: [Data],
        hostInstanceID: Data
    ) -> RemoteAttachCheck {
        if !saved.hostInstanceIDHex.isEmpty,
           !hostInstanceID.isEmpty,
           saved.hostInstanceIDHex != hex(hostInstanceID) {
            return .hostRestarted
        }
        guard let savedID = data(hex: saved.surfaceIDHex),
              let index = surfaceIDs.firstIndex(of: savedID)
        else { return .surfaceGone }
        return .attach(index: index)
    }

    /// Whether `check` could tell a restarted host from a running one. False
    /// when the save or the host carries no instance id: the attach then
    /// trusts the surface id alone.
    nonisolated static func instanceIsVerifiable(saved: SavedRemotePane, hostInstanceID: Data) -> Bool {
        !saved.hostInstanceIDHex.isEmpty && !hostInstanceID.isEmpty
    }

    /// Why a host could not be reached, from what ssh said on the way out.
    /// ssh's wording is the only signal: the tunnel error carries its stderr.
    enum ReachFailure: Equatable {
        /// The login was refused.
        case authentication
        /// The host's SSH key no longer matches: possibly another machine at
        /// the same address.
        case hostIdentityChanged
        /// No answer: DNS, routing, refused or timed-out connection.
        case unreachable
        /// Anything else; the raw error is shown with it.
        case other
    }

    nonisolated static func reachFailure(from errorText: String) -> ReachFailure {
        let text = errorText.lowercased()
        if text.contains("host key verification failed")
            || text.contains("remote host identification has changed") {
            return .hostIdentityChanged
        }
        if text.contains("permission denied")
            || text.contains("too many authentication failures")
            || text.contains("authentication failed") {
            return .authentication
        }
        let unreachable = [
            "could not resolve hostname", "name or service not known",
            "nodename nor servname", "temporary failure in name resolution",
            "connection refused", "connection timed out", "operation timed out",
            "no route to host", "network is unreachable", "host is down",
            "connection closed by remote host",
        ]
        if unreachable.contains(where: text.contains) { return .unreachable }
        return .other
    }

    /// The pane's first line for a host that could not be reached.
    nonisolated static func reachFailureMessage(_ failure: ReachFailure) -> String {
        switch failure {
        case .authentication:
            return "The host refused the SSH login."
        case .hostIdentityChanged:
            return "The host's SSH identity changed. Another machine may answer at this address."
        case .unreachable, .other:
            return "Could not reach the host."
        }
    }

    /// The references of one pane, the tab the user was looking at first, and
    /// whether the pane's placeholder shell must stay for tabs that are not
    /// remote ones.
    nonisolated static func restorePlan(
        for savedPane: ExternalPaneNode,
        refs: [String: SavedRemotePane]
    ) -> (refs: [(tabID: String, ref: SavedRemotePane)], keepsPlaceholder: Bool) {
        let ids = savedPane.tabs.map(\.id)
        let ordered = ids.filter { $0 == savedPane.selectedTabId } + ids.filter { $0 != savedPane.selectedTabId }
        let planned = ordered.compactMap { id in refs[id].map { (tabID: id, ref: $0) } }
        let keeps = planned.isEmpty || ids.contains { refs[$0] == nil }
        return (planned, keeps)
    }

    /// What runs in a pane until its remote shell is attached. Like
    /// `DaemonOwnedPanes.InputHold`, it reads nothing while it waits, so what
    /// is typed stays queued for the relay helper. A failure is shown in the
    /// pane, and one key asks for another try: the host may only be slow.
    struct RemotePaneHold {
        static let script = """
        stty raw -echo 2>/dev/null
        while :; do
          while [ ! -e "$TERMMESH_HOLD_FILE.ready" ] && [ ! -e "$TERMMESH_HOLD_FILE.failed" ]; do sleep 0.02; done
          if [ -e "$TERMMESH_HOLD_FILE.ready" ]; then
            next=$(cat "$TERMMESH_HOLD_FILE.ready")
            rm -f "$TERMMESH_HOLD_FILE.ready"
            eval "$next"
          fi
          stty sane 2>/dev/null
          cat "$TERMMESH_HOLD_FILE.failed"
          rm -f "$TERMMESH_HOLD_FILE.failed"
          stty -icanon -echo 2>/dev/null
          key=$(dd bs=1 count=1 2>/dev/null)
          stty sane 2>/dev/null
          case "$key" in
            r|R)
              : > "$TERMMESH_HOLD_FILE.retry"
              printf 'retrying...\\r\\n'
              stty raw -echo 2>/dev/null
              ;;
            *) exit 0 ;;
          esac
        done
        """

        private static let directory: URL = {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("term-mesh-remote-hold-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            // The hand-over file carries the relay's secret.
            try? FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try? Data(script.utf8).write(to: url.appendingPathComponent("remote-hold.sh"))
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
            "/bin/sh " + Self.quoted(Self.directory.appendingPathComponent("remote-hold.sh").path)
        }

        var environment: [String: String] { ["TERMMESH_HOLD_FILE": file.path] }

        var retryPath: String { file.path + ".retry" }

        /// Have the waiting pane become `session`'s relay helper.
        @MainActor func handOver(to session: PeerPaneSession) {
            let exports = session.relayEnvironment
                .sorted { $0.key < $1.key }
                .map { "export \($0.key)=\(Self.quoted($0.value))" }
            let next = (exports + ["exec \(session.relayLaunchCommand)"]).joined(separator: "\n")
            write(next, as: "ready")
        }

        /// Show `message` in the waiting pane, which then waits for a key.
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

    /// How a pane waits for its remote shell: a manual-IO surface while
    /// manual IO is on, which keeps what is typed until the session reads it,
    /// otherwise `RemotePaneHold`. Neither ever becomes a local shell.
    enum Wait {
        case script(RemotePaneHold)
        case manual(RelayManualIO)

        @MainActor static func current() -> Wait {
            RelayManualIO.isEnabled ? .manual(RelayManualIO()) : .script(RemotePaneHold())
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

    /// What a key typed at a failure notice asks for: `r` another try, any
    /// other key to close the pane, as `RemotePaneHold` reads it.
    enum NoticeAnswer: Equatable {
        case retry
        case close
    }

    nonisolated static func noticeAnswer(_ typed: Data) -> NoticeAnswer? {
        guard let first = typed.first else { return nil }
        return first == UInt8(ascii: "r") || first == UInt8(ascii: "R") ? .retry : .close
    }

    /// One waiting pane and the shell it stands for.
    private final class Waiting: @unchecked Sendable {
        let panel: TerminalPanel
        let ref: SavedRemotePane
        let wait: Wait
        var inFlight = false

        init(panel: TerminalPanel, ref: SavedRemotePane, wait: Wait) {
            self.panel = panel
            self.ref = ref
            self.wait = wait
        }
    }

    /// Put the saved remote shells back. `workspace` has just been rebuilt
    /// from `savedTree`, one app-owned shell per pane; each pane that showed
    /// remote shells gets a waiting tab for each, and the reattach runs
    /// without blocking the launch. A shell that cannot be reached is said so
    /// in its pane: never a local shell in its place.
    static func restore(
        savedTree: ExternalTreeNode,
        refs: [String: SavedRemotePane],
        in workspace: Workspace
    ) {
        let saved = DaemonOwnedPanes.leaves(of: savedTree)
        let live = DaemonOwnedPanes.leaves(of: workspace.bonsplitController.treeSnapshot())
        guard saved.count == live.count else { return }
        var all: [Waiting] = []
        for (savedPane, livePane) in zip(saved, live) {
            let plan = restorePlan(for: savedPane, refs: refs)
            guard !plan.refs.isEmpty,
                  let tabUUID = livePane.tabs.first.flatMap({ UUID(uuidString: $0.id) }),
                  let placeholderID = workspace.surfaceIdToPanelId[TabID(uuid: tabUUID)],
                  let paneID = workspace.paneId(forPanelId: placeholderID)
            else { continue }
            var waiting: [(tabID: String, waiting: Waiting)] = []
            for (tabID, ref) in plan.refs {
                let wait = Wait.current()
                guard let panel = workspace.newRemoteTerminalTab(
                    inPane: paneID,
                    command: wait.command,
                    environment: wait.environment,
                    manualIO: wait.manualIO
                ) else { continue }
                panel.pendingRemotePane = ref
                waiting.append((tabID, Waiting(panel: panel, ref: ref, wait: wait)))
            }
            guard !waiting.isEmpty else { continue }
            let placeholder = workspace.panels[placeholderID] as? TerminalPanel
            let closesPlaceholder = !plan.keepsPlaceholder && placeholder?.daemonOwnedSurfaceSpec == nil
            // Each new tab took the selection; put it back on the tab the
            // user was looking at.
            if let selected = savedPane.selectedTabId,
               let stand = waiting.first(where: { $0.tabID == selected }),
               let standID = workspace.surfaceIdFromPanelId(stand.waiting.panel.id) {
                workspace.bonsplitController.reselectTabQuietly(standID)
            } else {
                workspace.bonsplitController.reselectTabQuietly(TabID(uuid: tabUUID))
            }
            if closesPlaceholder {
                _ = workspace.closePanel(placeholderID, force: true)
            }
            all += waiting.map(\.waiting)
        }
        for waiting in all {
            Task { @MainActor [weak workspace] in
                guard let workspace else { return }
                await attach(waiting, in: workspace)
            }
        }
    }

    /// Whether the saved host is still in the host list. Only an SSH host
    /// has a profile; a direct socket never had one.
    nonisolated static func profileWasRemoved(
        host: SavedRemoteHost,
        profileExists: (String) -> Bool
    ) -> Bool {
        guard case .ssh(let target, _, _, _) = host else { return false }
        return !profileExists(target)
    }

    private static func failureText(_ message: String, cause: Error?, ref: SavedRemotePane) -> String {
        let host = String(describing: ref.host.spec.hostKey)
        let title = ref.title.isEmpty ? "" : " (\(ref.title))"
        let removed = profileWasRemoved(host: ref.host) {
            PeerHostProfileStore.shared.profile(forSSHTarget: $0) != nil
        }
        return LanguageSettings.localized(message) + "\r\n"
            + (cause.map { "\($0)\r\n" } ?? "")
            + host + title + "\r\n"
            + (removed
                ? LanguageSettings.localized("This host is no longer in the host list.") + "\r\n"
                : "")
            + "\r\n"
            + LanguageSettings.localized("r: retry / Return: close")
    }

    private static func attach(_ waiting: Waiting, in workspace: Workspace) async {
        guard !waiting.inFlight else { return }
        waiting.inFlight = true
        defer { waiting.inFlight = false }
        let panel = waiting.panel
        let ref = waiting.ref
        let spec = ref.host.spec
        func fail(_ message: String, _ error: Error? = nil) {
            RemoteWorkLog.error("Could not reattach a remote shell on \(spec.hostKey): \(message) \(error.map { "\($0)" } ?? "")")
            let text = failureText(message, cause: error, ref: ref)
            switch waiting.wait {
            case .script(let hold):
                hold.fail(text)
                watchForRetry(waiting, hold: hold, in: workspace)
            case .manual(let io):
                answerNotice(text, io: io, waiting: waiting, in: workspace)
            }
        }
        let registry = PeerPaneHostRegistry.shared
        let lease: PeerPaneHostLease
        do {
            lease = try await registry.acquire(spec)
        } catch {
            fail(reachFailureMessage(reachFailure(from: String(describing: error))), error)
            return
        }
        let listed: (surfaces: [Termmesh_Peer_V1_SurfaceInfo], hostInstanceID: Data)
        do {
            listed = try await PeerPaneSession.listSurfacesAndHostInstance(on: lease)
        } catch {
            registry.release(lease)
            fail("Could not reach the host.", error)
            return
        }
        let surface: Termmesh_Peer_V1_SurfaceInfo
        switch check(saved: ref, surfaceIDs: listed.surfaces.map(\.surfaceID), hostInstanceID: listed.hostInstanceID) {
        case .hostRestarted:
            registry.release(lease)
            fail("The host's background service is not the run this pane was saved from: it restarted, or another machine answers at this address. This shell is gone.")
            return
        case .surfaceGone:
            registry.release(lease)
            fail("This shell is no longer running on the host.")
            return
        case .attach(let index):
            surface = listed.surfaces[index]
            if !instanceIsVerifiable(saved: ref, hostInstanceID: listed.hostInstanceID) {
                RemoteWorkLog.info(
                    "Reattaching \(ref.title.isEmpty ? "a remote shell" : ref.title) on \(spec.hostKey) "
                        + "by its surface id alone: the host does not report whether it restarted "
                        + "(no host instance id), so this may be a different shell with the same id."
                )
            }
        }
        guard !SessionHostPanes.isAgentSurfaceType(surface.surfaceType) else {
            registry.release(lease)
            fail("Agent panes are not restored here.")
            return
        }
        let session: PeerPaneSession
        do {
            session = try await PeerPaneSession.attach(
                lease: lease, surface: surface, title: ref.title, spec: spec,
                manualIO: waiting.wait.manualIO != nil
            )
        } catch {
            registry.release(lease)
            fail("Could not attach to the shell on the host.", error)
            return
        }
        // The session holds its own ref now.
        registry.release(lease)
        guard (workspace.panels[panel.id] as? TerminalPanel) === panel else {
            // Closed while attaching. The shell stays on its host.
            session.teardown()
            return
        }
        switch waiting.wait {
        case .script(let hold):
            workspace.bindRemotePane(session: session, to: panel, lifetime: ref.lifetime)
            panel.pendingRemotePane = nil
            hold.handOver(to: session)
        case .manual(let io):
            // Before the session starts: its first read takes the keys typed
            // while the pane waited.
            session.connectManualIO(io)
            workspace.bindRemotePane(session: session, to: panel, lifetime: ref.lifetime)
            panel.pendingRemotePane = nil
        }
    }

    /// Show `text` in a manual-IO waiting pane and act on the next key:
    /// `r` runs the attach again in the same pane, any other key closes it.
    private static func answerNotice(_ text: String, io: RelayManualIO, waiting: Waiting, in workspace: Workspace) {
        let ref = DaemonOwnedPanes.PanelRef(waiting.panel, in: workspace)
        io.showFailureNotice(text + "\r\n") { typed in
            guard let answer = noticeAnswer(typed) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch answer {
                    case .close:
                        ref.close()
                    case .retry:
                        guard let panel = ref.panel,
                              let home = DaemonOwnedPanes.workspace(showing: panel, preferring: ref.workspace),
                              panel.pendingRemotePane != nil
                        else { return }
                        io.showNotice("retrying...\r\n")
                        io.resumeSessionInput()
                        Task { @MainActor in await attach(waiting, in: home) }
                    }
                }
            }
        }
    }

    /// After a failure, run the attach again when the pane's key asks for it,
    /// for as long as the pane exists and has not attached.
    private static func watchForRetry(_ waiting: Waiting, hold: RemotePaneHold, in workspace: Workspace) {
        Task { @MainActor [weak workspace] in
            while let workspace,
                  (workspace.panels[waiting.panel.id] as? TerminalPanel) === waiting.panel,
                  waiting.panel.pendingRemotePane != nil {
                if FileManager.default.fileExists(atPath: hold.retryPath) {
                    try? FileManager.default.removeItem(atPath: hold.retryPath)
                    await attach(waiting, in: workspace)
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}
