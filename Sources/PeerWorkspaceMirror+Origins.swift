//  Origin leaves for the live workspace mirror.
//
//  A host can relay a terminal that runs on a third machine. Its layout then
//  tags that leaf with where the terminal lives (`PaneOrigin`), and this Mac
//  attaches to the owner itself, over a route of its own. The bytes never pass
//  through the host. Close, split, focus and tab changes still go to the host
//  under the layout surface id, like every other mirrored leaf.
//
//  The cell is placed synchronously and filled later, so an owner that is slow
//  or refuses this Mac never holds up the rest of the host's layout.

import AppKit
import Bonsplit
import Combine
import PeerProto

struct PaneOriginEntry {
    /// Tells a recreated cell for the same surface from the one an attach
    /// task was started for; attempt numbers restart with each cell.
    let id = UUID()
    var cell: PaneOriginCell
    let io: RelayManualIO
    let panelID: UUID
    let tab: PeerWorkspaceMirrorController.MirroredTab
    var task: Task<Void, Never>?
    /// Automatic retries left after an attach that could not reach the
    /// owner; reset whenever the cell gets a session or a new origin.
    var unreachableRetries = PeerWorkspaceMirrorController.originUnreachableRetryDelays.count
    /// What the last failed attach reported, shown in the cell as the cause.
    var lastFailureDetail: String?
}

extension PeerWorkspaceMirrorController {
    /// An owner that was just woken, or whose tunnel is still coming up, can
    /// fail the first attach; a couple of spaced retries cover that before
    /// the cell asks the user.
    static let originUnreachableRetryDelays: [UInt64] = [3, 10]

    func resolveOrigin(_ origin: Termmesh_Peer_V1_PaneOrigin) -> PaneOriginResolution {
        PaneOriginResolver.resolve(
            origin,
            thisMachineKey: thisMachineKey,
            candidates: RemoteHostStore.shared.paneOriginCandidates
        )
    }

    func isOriginCell(panelID: UUID) -> Bool {
        originCells.values.contains { $0.panelID == panelID }
    }

    /// Before the fast paths: a mapped leaf whose origin changed. A cell that
    /// has no session yet takes the new origin in place. A leaf that changes
    /// kind, or a cell already showing a session, is respawned, because a
    /// panel cannot swap one relay session for another.
    func applyOriginChanges(targetTabs: [MirroredTab], workspace: Workspace) {
        for tab in targetTabs {
            guard let panelID = panelBySurfaceID[tab.surfaceID] else { continue }
            let entry = originCells[tab.surfaceID]
            let respawn: Bool
            switch (entry, tab.origin) {
            case (nil, nil):
                continue
            case (nil, .some), (.some, nil):
                respawn = true
            case (.some(var entry), .some(let origin)):
                guard entry.cell.origin != origin else { continue }
                if entry.cell.state == .attached {
                    respawn = true
                } else {
                    let effect = entry.cell.layoutChanged(origin, resolution: resolveOrigin(origin))
                    entry.unreachableRetries = Self.originUnreachableRetryDelays.count
                    originCells[tab.surfaceID] = entry
                    if let effect { run(effect, for: tab.surfaceID) }
                    continue
                }
            }
            guard respawn else { continue }
            dropOriginCell(tab.surfaceID)
            panelBySurfaceID.removeValue(forKey: tab.surfaceID)
            if workspace.panels[panelID] != nil { pendingStalePanelIds.append(panelID) }
        }
    }

    /// B2: the cell's panel, a manual-IO terminal with no process behind it
    /// until a session is bound.
    func spawnOriginCell(
        _ tab: MirroredTab,
        origin: Termmesh_Peer_V1_PaneOrigin,
        inPane pane: PaneID,
        workspace: Workspace
    ) -> UUID? {
        let io = RelayManualIO()
        guard let panel = workspace.newRemoteTerminalTab(
            inPane: pane, command: nil, environment: [:], manualIO: io
        ) else { return nil }
        panel.isPaneOriginCell = true
        dropOriginCell(tab.surfaceID)
        originCells[tab.surfaceID] = PaneOriginEntry(
            cell: PaneOriginCell(origin: origin, resolution: resolveOrigin(origin)),
            io: io,
            panelID: panel.id,
            tab: tab
        )
        observeOriginHosts()
        return panel.id
    }

    func startOriginCells(_ surfaceIDs: [Data]) {
        for surfaceID in surfaceIDs {
            guard let entry = originCells[surfaceID] else { continue }
            run(entry.cell.initialEffect, for: surfaceID)
        }
    }

    func dropOriginCells(notIn active: Set<Data>) {
        for surfaceID in originCells.keys where !active.contains(surfaceID) {
            dropOriginCell(surfaceID)
        }
    }

    private func dropOriginCell(_ surfaceID: Data) {
        originCells.removeValue(forKey: surfaceID)?.task?.cancel()
    }

    private func run(_ effect: PaneOriginCell.Effect, for surfaceID: Data) {
        guard var entry = originCells[surfaceID] else { return }
        entry.task?.cancel()
        entry.task = nil
        let owner = entry.cell.origin.displayNameHint
        let entryID = entry.id
        switch effect {
        case .show(let state):
            if case .blocked(let reason) = state, reason.comesFromAttach {} else { entry.lastFailureDetail = nil }
            let text = PaneOriginNotice.text(for: state, owner: owner, cause: entry.lastFailureDetail)
            entry.io.showFailureNotice(text) { [weak self] typed in
                guard DaemonOwnedPanes.isReturn(typed) else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.retryOrigin(surfaceID) } }
            }
            showOriginBanner(for: entry, state: state)
            logOrigin(surfaceID, entry.cell, state)
            if case .blocked(let reason) = state {
                refreshThisMachineKeyIfMissing()
                connectOriginHostsWithoutAsking(for: reason, origin: entry.cell.origin)
            }
        case .attach(let spec, let ownerSurfaceID, let attempt):
            // Keys typed while connecting are dropped, not queued: they would
            // reach the owner's shell on attach, and an impatient Return would
            // run whatever sits at its prompt.
            entry.io.showFailureNotice(PaneOriginNotice.text(for: .connecting, owner: owner)) { _ in }
            entry.lastFailureDetail = nil
            showOriginBanner(for: entry, state: .connecting)
            let expectedKey = PeerMachineKey.validated(entry.cell.origin.machineKey)
            var surface = Self.surfaceInfo(fromTab: entry.tab)
            surface.surfaceID = ownerSurfaceID
            let title = entry.tab.title
            var hostID: String?
            if case .attach(let resolvedHost, _, _) = entry.cell.resolution { hostID = resolvedHost }
            let thisMacUnknown = thisMachineKey.isEmpty
            entry.task = Task { @MainActor [weak self] in
                // Without this Mac's key the cell cannot tell an origin here
                // from one elsewhere, and a saved host that is this Mac would
                // dial itself. Wait for the key in this cell, not in the
                // reconcile that every other pane needs.
                if thisMacUnknown, let key = await MeshHostMachineKeyCache.shared.value() {
                    guard let self, !Task.isCancelled, self.originCells[surfaceID]?.id == entryID else { return }
                    if self.learnThisMachineKey(key, attachingSurface: surfaceID, attempt: attempt) { return }
                }
                let outcome: Result<PeerPaneSession, PaneOriginAttachFailure>
                do {
                    let registry = PeerPaneHostRegistry.shared
                    let lease = try await registry.acquire(spec)
                    defer { registry.release(lease) }
                    let session = try await PeerPaneSession.attach(
                        lease: lease, surface: surface, title: title, spec: spec, manualIO: true
                    )
                    if session.relaySession.hostMachineKey == expectedKey {
                        outcome = .success(session)
                    } else {
                        // The stored key was stale. Keep what the host showed,
                        // so the next resolve stops sending this cell there.
                        if let hostID {
                            RemoteHostStore.shared.recordMachineKey(
                                session.relaySession.hostMachineKey, forHost: hostID
                            )
                        }
                        session.teardown()
                        outcome = .failure(PaneOriginAttachFailure(reason: .machineMismatch, detail: "different machine key"))
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled { return }
                    outcome = .failure(PaneOriginAttachFailure(
                        reason: .attachFailure(error), detail: String(describing: error)
                    ))
                }
                guard let self, !Task.isCancelled, self.originCells[surfaceID]?.id == entryID else {
                    if case .success(let session) = outcome { session.teardown() }
                    return
                }
                self.originAttachFinished(surfaceID, attempt: attempt, outcome: outcome)
            }
        }
        originCells[surfaceID] = entry
    }

    /// Keep a key this Mac just read (another cell may have read it first),
    /// re-resolve the blocked cells when it is new, and say whether the cell
    /// attaching `attempt` turned out to be this Mac.
    private func learnThisMachineKey(_ key: Data, attachingSurface surfaceID: Data, attempt: UInt64) -> Bool {
        let learned = thisMachineKey.isEmpty
        if learned { thisMachineKey = key }
        var isThisMac = false
        if var entry = originCells[surfaceID],
           let effect = entry.cell.ownerIsThisMac(attempt: attempt, resolution: resolveOrigin(entry.cell.origin)) {
            originCells[surfaceID] = entry
            run(effect, for: surfaceID)
            isThisMac = true
        }
        if learned { originHostsChanged() }
        return isThisMac
    }

    private func originAttachFinished(
        _ surfaceID: Data,
        attempt: UInt64,
        outcome: Result<PeerPaneSession, PaneOriginAttachFailure>
    ) {
        let session = try? outcome.get()
        guard !isTornDown,
              let workspace,
              var entry = originCells[surfaceID],
              panelBySurfaceID[surfaceID] == entry.panelID,
              let panel = workspace.terminalPanel(for: entry.panelID)
        else {
            session?.teardown()
            return
        }
        let failure: PaneOriginAttachFailure?
        if case .failure(let error) = outcome { failure = error } else { failure = nil }
        guard entry.cell.attachFinished(attempt: attempt, failure: failure?.reason) else {
            session?.teardown()
            return
        }
        entry.task = nil
        entry.lastFailureDetail = failure?.detail
        if session != nil { entry.unreachableRetries = Self.originUnreachableRetryDelays.count }
        let retryDelay: UInt64?
        if failure?.reason == .unreachable, entry.unreachableRetries > 0 {
            let delays = Self.originUnreachableRetryDelays
            retryDelay = delays[delays.count - entry.unreachableRetries]
            entry.unreachableRetries -= 1
        } else {
            retryDelay = nil
        }
        originCells[surfaceID] = entry
        if let session {
            // Once this host drops its connection, the next cell blocked on
            // its socket may connect it again without asking.
            if case .attach(let hostID, _, _) = entry.cell.resolution { originAutoConnectedHosts.remove(hostID) }
            showOriginBanner(for: entry, state: .attached)
            entry.io.resumeSessionInput()
            entry.io.showNotice("\u{1B}[2J\u{1B}[H")
            session.connectManualIO(entry.io)
            workspace.bindRemotePane(session: session, to: panel)
            logOrigin(surfaceID, entry.cell, .attached)
        } else if let failure {
            RemoteWorkLog.info(
                "Origin pane surface \(Self.surfaceMarker(surfaceID)) could not attach: \(failure.detail)"
            )
            run(.show(entry.cell.state), for: surfaceID)
            if let retryDelay { scheduleOriginRetry(surfaceID, afterSeconds: retryDelay) }
        }
    }

    private func showOriginBanner(for entry: PaneOriginEntry, state: PaneOriginCell.State) {
        guard let view = workspace?.terminalPanel(for: entry.panelID)?.hostedView else { return }
        guard case .blocked(let reason) = state else {
            view.hidePaneOriginBanner()
            return
        }
        let owner = PaneOriginNotice.owner(entry.cell.origin.displayNameHint)
        let surfaceID = entry.tab.surfaceID
        var actions: [(title: String, run: () -> Void)] = [
            (LanguageSettings.localized("Retry"), { [weak self] in self?.retryOrigin(surfaceID) }),
        ]
        switch PaneOriginResolver.action(
            for: reason, origin: entry.cell.origin, candidates: RemoteHostStore.shared.paneOriginCandidates
        ) {
        case .addHost:
            actions.append((LanguageSettings.localized("Add Host…"), {
                NotificationCenter.default.post(
                    name: PeerClientCoordinator.addRemoteHostRequestedNotification, object: nil
                )
            }))
        case .connectHosts(let hostIDs):
            actions.append((LanguageSettings.localized("Connect Host"), {
                let store = RemoteHostStore.shared
                for hostID in hostIDs {
                    guard let host = store.hosts[hostID] else { continue }
                    store.connectSavedHost(host)
                }
            }))
        case nil:
            break
        }
        view.showPaneOriginBanner(
            text: String(format: LanguageSettings.localized("%@ · %@"), owner, reason.shortText),
            actions: actions
        )
    }

    /// The host observer re-resolves the cell once a connection reports the
    /// owner's sockets. A connect that fails leaves the banner's Connect Host.
    private func connectOriginHostsWithoutAsking(for reason: PaneOriginBlockReason, origin: Termmesh_Peer_V1_PaneOrigin) {
        // Without this Mac's key, a saved host matching the origin's key may
        // be this Mac itself. `originHostsChanged` calls again once it is known.
        guard !thisMachineKey.isEmpty else { return }
        let store = RemoteHostStore.shared
        let hostIDs = PaneOriginResolver.hostsToConnectWithoutAsking(
            for: reason, origin: origin, candidates: store.paneOriginCandidates, alreadyTried: originAutoConnectedHosts
        )
        for hostID in hostIDs {
            originAutoConnectedHosts.insert(hostID)
            guard let host = store.hosts[hostID] else { continue }
            RemoteWorkLog.info("Origin pane on \(PaneOriginNotice.owner(origin.displayNameHint)): connecting \(host.displayName) to learn its sockets")
            store.connectSavedHost(host)
        }
    }

    private func scheduleOriginRetry(_ surfaceID: Data, afterSeconds delay: UInt64) {
        guard var entry = originCells[surfaceID] else { return }
        let attempt = entry.cell.attempt
        entry.task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard !Task.isCancelled, let self,
                  self.originCells[surfaceID]?.cell.attempt == attempt
            else { return }
            self.retryOrigin(surfaceID)
        }
        originCells[surfaceID] = entry
    }

    func retryOrigin(_ surfaceID: Data) {
        guard var entry = originCells[surfaceID] else { return }
        entry.task?.cancel()
        entry.task = nil
        let effect = entry.cell.retry(resolution: resolveOrigin(entry.cell.origin))
        originCells[surfaceID] = entry
        if let effect { run(effect, for: surfaceID) }
    }

    /// A cell resolved without this Mac's key cannot tell an origin on this
    /// Mac from one elsewhere. Ask again in the background, with no layout
    /// change needed, and re-resolve the blocked cells once the key is known.
    private func refreshThisMachineKeyIfMissing() {
        guard thisMachineKey.isEmpty, thisMachineKeyRefresh == nil else { return }
        thisMachineKeyRefresh = Task { [weak self] in
            let key = await MeshHostMachineKeyCache.shared.value()
            guard let self, !Task.isCancelled else { return }
            self.thisMachineKeyRefresh = nil
            guard let key, self.thisMachineKey.isEmpty else { return }
            self.thisMachineKey = key
            self.originHostsChanged()
        }
    }

    private func originHostsChanged() {
        for surfaceID in Array(originCells.keys) {
            guard var entry = originCells[surfaceID] else { continue }
            let effect = entry.cell.hostsChanged(resolution: resolveOrigin(entry.cell.origin))
            originCells[surfaceID] = entry
            if let effect {
                run(effect, for: surfaceID)
            } else if case .blocked(let reason) = entry.cell.state {
                connectOriginHostsWithoutAsking(for: reason, origin: entry.cell.origin)
            }
        }
    }

    /// A blocked cell clears itself once this Mac connects to the owner and
    /// learns its key or socket, without the user pressing Return.
    private func observeOriginHosts() {
        guard originHostObserver == nil else { return }
        originHostObserver = RemoteHostStore.shared.objectWillChange
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.originHostsChanged() }
            }
    }

    private func logOrigin(_ surfaceID: Data, _ cell: PaneOriginCell, _ state: PaneOriginCell.State) {
        let key = Self.keyPrefix(cell.origin.machineKey)
        var reason = ""
        if case .blocked(let blocked) = state { reason = ": \(blocked.rawValue)" }
        RemoteWorkLog.infoOffMain(
            "Origin pane surface \(Self.surfaceMarker(surfaceID)) on \(PaneOriginNotice.owner(cell.origin.displayNameHint))"
                + " (key \(key.isEmpty ? "-" : key)) → \(state.label)\(reason)"
        )
    }

    private static func keyPrefix(_ key: Data) -> String {
        PeerMachineKey.validated(key).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// One entry per origin cell, for `peer.mirror.status`.
    func debugOrigins() -> [[String: Any]] {
        originCells
            .sorted { $0.key.lexicographicallyPrecedes($1.key) }
            .map { surfaceID, entry in
                let panel = workspace?.terminalPanel(for: entry.panelID)
                var item: [String: Any] = [
                    "surface_id": surfaceID.map { String(format: "%02x", $0) }.joined(),
                    "panel_id": entry.panelID.uuidString,
                    "owner": PaneOriginNotice.oneLine(entry.cell.origin.displayNameHint, limit: 64),
                    "machine_key_prefix": Self.keyPrefix(entry.cell.origin.machineKey),
                    "state": entry.cell.state.label,
                    "attempt": entry.cell.attempt,
                    "has_session": panel?.peerPaneSession != nil,
                    "remote_origin": panel?.isRemoteOrigin ?? false,
                    "forwards_close": forwardsClose(panelId: entry.panelID),
                ]
                if case .blocked(let reason) = entry.cell.state { item["reason"] = reason.rawValue }
                if let cause = entry.lastFailureDetail { item["cause"] = cause }
                if let banner = panel?.hostedView.paneOriginBannerState {
                    item["banner"] = ["text": banner.text, "buttons": banner.buttons]
                }
                if case .attach(let hostID, _, _) = entry.cell.resolution { item["resolved_host"] = hostID }
                return item
            }
    }
}

struct PaneOriginAttachFailure: Error {
    let reason: PaneOriginBlockReason
    let detail: String
}
