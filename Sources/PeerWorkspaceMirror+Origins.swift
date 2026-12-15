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
    var cell: PaneOriginCell
    let io: RelayManualIO
    let panelID: UUID
    let tab: PeerWorkspaceMirrorController.MirroredTab
    var task: Task<Void, Never>?
    /// Automatic retries left after an attach that could not reach the
    /// owner; reset whenever the cell gets a session or a new origin.
    var unreachableRetries = PeerWorkspaceMirrorController.originUnreachableRetryDelays.count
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
        switch effect {
        case .show(let state):
            entry.io.showFailureNotice(PaneOriginNotice.text(for: state, owner: owner)) { [weak self] typed in
                guard DaemonOwnedPanes.isReturn(typed) else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.retryOrigin(surfaceID) } }
            }
            logOrigin(surfaceID, entry.cell, state)
        case .attach(let spec, let ownerSurfaceID, let attempt):
            // Keys typed while connecting are dropped, not queued: they would
            // reach the owner's shell on attach, and an impatient Return would
            // run whatever sits at its prompt.
            entry.io.showFailureNotice(PaneOriginNotice.text(for: .connecting, owner: owner)) { _ in }
            let expectedKey = PeerMachineKey.validated(entry.cell.origin.machineKey)
            var surface = Self.surfaceInfo(fromTab: entry.tab)
            surface.surfaceID = ownerSurfaceID
            let title = entry.tab.title
            entry.task = Task { @MainActor [weak self] in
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
                        session.teardown()
                        outcome = .failure(PaneOriginAttachFailure(reason: .machineMismatch, detail: "different machine key"))
                    }
                } catch {
                    outcome = .failure(PaneOriginAttachFailure(
                        reason: .attachFailure(error), detail: String(describing: error)
                    ))
                }
                guard let self else {
                    if case .success(let session) = outcome { session.teardown() }
                    return
                }
                self.originAttachFinished(surfaceID, attempt: attempt, outcome: outcome)
            }
        }
        originCells[surfaceID] = entry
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

    private func originHostsChanged() {
        for surfaceID in Array(originCells.keys) {
            guard var entry = originCells[surfaceID] else { continue }
            let effect = entry.cell.hostsChanged(resolution: resolveOrigin(entry.cell.origin))
            originCells[surfaceID] = entry
            if let effect { run(effect, for: surfaceID) }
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
        let key = PeerMachineKey.validated(cell.origin.machineKey).prefix(4)
            .map { String(format: "%02x", $0) }.joined()
        let outcome: String
        switch state {
        case .connecting: outcome = "connecting"
        case .attached: outcome = "attached"
        case .thisMac: outcome = "this Mac"
        case .blocked(let reason): outcome = reason.rawValue
        }
        RemoteWorkLog.infoOffMain(
            "Origin pane surface \(Self.surfaceMarker(surfaceID)) on \(cell.origin.displayNameHint)"
                + " (key \(key.isEmpty ? "-" : key)) → \(outcome)"
        )
    }
}

struct PaneOriginAttachFailure: Error {
    let reason: PaneOriginBlockReason
    let detail: String
}
