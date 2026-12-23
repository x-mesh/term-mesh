//  Reconcile engine for the live workspace mirror (Phase 2B).
//
//  Every host push is a FULL layout snapshot; this engine reshapes the
//  local bonsplit tree to match while preserving TerminalPanel /
//  TerminalSurface identity (PTY continuity) for every surviving leaf.
//
//  Every tab the host stacks in a pane is mirrored as a local tab of the
//  matching local pane (`WorkspacePane.tabs`), and the local selection
//  follows the host's active tab. A pane is LOCATED by its seed tab: the
//  active tab when it is mirrored, else its first mirrored tab.
//
//  Strategy: three fast paths, then collapse+rebuild.
//   fast 0  no-op        — layout equivalent to last applied (covers our
//                          own forwarded-op echoes once converged)
//   fast 1  divider-only — same shape/leaves, only ratios changed →
//                          setDividerPosition(fromExternal:) via the
//                          hostSplitToLocal map
//   fast 2  selection    — same shape and tabs, only active tabs moved →
//                          select them locally, nothing respawns
//   full    structural   — Phase A (async, NO tree mutation): attach
//                          sessions for missing tabs. Phase B (sync,
//                          MainActor, remote-application flag set):
//                          B1 move every surviving tab into one anchor
//                             pane (emptied panes auto-collapse —
//                             bonsplit closes them without delegate
//                             round-trips)
//                          B2 spawn missing tabs as fresh remote-pane
//                             tabs in the anchor
//                          B3 close stale panels (spawn-before-close
//                             keeps the workspace non-empty throughout)
//                          B4 pre-order rebuild: each split pulls the
//                             second subtree's first-pane seed tab out
//                             with splitPane(movingTab:) — the anchor
//                             keeps its own seed, so it can never empty
//                             mid-rebuild
//                          B4b move every other tab into its pane in host
//                             order, then select the host's active tabs
//                          B5 divider ratios (fromExternal) + rebuild
//                             the hostSplitID → local split UUID map
//
//  Idempotence: reconcile always starts from the ACTUAL current tree,
//  so a dropped host push (Rust try_send) self-heals on the next one.

import AppKit
import Bonsplit
import PeerProto

extension PeerWorkspaceMirrorController {

    // MARK: - Entry point

    func reconcile(target pushed: Termmesh_Peer_V1_WorkspaceLayout) async throws {
        guard let workspace, !isTornDown else { return }
        // Nil when every leaf is daemon-owned and unreachable here. Apply it
        // as an empty layout, so panes the host closed do not stay behind.
        let attachable = spec.attachableLayout(pushed, sessionHostSockPath: sessionHostSockPath)
            ?? Termmesh_Peer_V1_WorkspaceLayout()
        hostRefusedSurfaceIDs = Self.stillRefused(hostRefusedSurfaceIDs, in: attachable)
        let target = Self.withoutSurfaces(Set(hostRefusedSurfaceIDs.keys), in: attachable)
            ?? Termmesh_Peer_V1_WorkspaceLayout()
        reconcilePassesInFlight += 1
        reconcilePassesInFlightPeak = max(reconcilePassesInFlightPeak, reconcilePassesInFlight)
        defer { reconcilePassesInFlight -= 1 }

        // Drop mappings whose local panel is gone before anything reads them.
        //
        // B3 below only sweeps surfaces the HOST stopped reporting. A panel
        // that disappeared on THIS side while the host still lists its surface
        // has no sweep at all, so its entry survives every future reconcile —
        // and it is load-bearing in two places at once. `missing` skips that
        // leaf (nothing left to attach), and `buildSplits` cannot resolve it to
        // a live tab, so every split seeded by it collapses into its first
        // subtree.
        //
        // Observed: a host reporting 7 panes rendered as 2, unchanged across
        // five consecutive layout pushes, each logging "0 spawned" with no
        // attach failure behind it. Nothing recovered it because nothing could:
        // the host kept reporting those surfaces, which is exactly the
        // condition under which the existing sweep declines to act.
        //
        // A panel whose peer session has TORN DOWN counts as gone too: it
        // renders nothing and never will again. That could not happen while
        // every reconnect rebuilt every mapping from scratch, so "the panel
        // object still exists" was a sufficient liveness test. Now that
        // `markPanesStaleKeepingRecovered` lets a mapping outlive a
        // reconnect, a kept pane whose relay dies afterwards would otherwise
        // stay mapped forever — permanently blank, with the host still
        // reporting its surface, which is precisely the case the sweep below
        // declines to act on. This is the safety net under keeping panes.
        //
        // `.pending` and `.starting` are NOT torn down and must not be swept:
        // a pane spawned moments ago is in exactly that state, and treating
        // it as dead would respawn it on every push forever.
        //
        // `isRelayEnded`, not `isTorndown`: the relay reaches its own
        // teardown (heartbeat dead, host goodbye, a reconnect loop that
        // stopped) without the PANE session being torn down, and it is the
        // relay's death that makes the panel permanently blank.
        let livePanelIDs = Set(workspace.panels.keys.filter { panelId in
            guard let session = workspace.terminalPanel(for: panelId)?.peerPaneSession
            else { return true }
            return !session.isRelayEnded
        })
        let orphaned = Self.orphanedSurfaceIDs(
            panelBySurfaceID: panelBySurfaceID,
            livePanelIDs: livePanelIDs
        )
        if !orphaned.isEmpty {
            // Unmapping is enough only when the PANEL is gone too. A panel
            // that still exists but whose relay ended must also be CLOSED,
            // and dropping its mapping is precisely what removes the only
            // two handles anything has on it: B3's stale-close loop iterates
            // the map, and B3b iterates `pendingStalePanelIds`. Miss both and
            // the leaf reattaches as a second tab while the first survives as
            // a ghost holding a dead relay helper open — the v0.159 leak,
            // re-entered through the sweep meant to prevent it.
            var stranded: [UUID] = []
            for surfaceID in orphaned {
                guard let panelId = panelBySurfaceID.removeValue(forKey: surfaceID)
                else { continue }
                if workspace.panels[panelId] != nil { stranded.append(panelId) }
            }
            pendingStalePanelIds.append(contentsOf: stranded)
            RemoteWorkLog.debugOffMain(
                "Dropped \(orphaned.count) mirror mapping(s) whose pane was already gone"
                    + " (\(stranded.count) still-open panel(s) queued to close)"
                    + " — they will be re-attached"
            )
        }

        // Fast paths below must only fire once every target leaf is
        // actually mirrored — see `allTargetLeavesMapped` — and no ghost is
        // waiting for B3c, which only the full path runs.
        let targetLeaves = Self.preorderLeaves(target)
        let rekeys = Self.sessionOwnerRekeys(
            targetTabs: targetLeaves.flatMap(Self.mirroredTabs(of:)),
            panelBySurfaceID: panelBySurfaceID,
            attachedSurfaceID: { workspace.terminalPanel(for: $0)?.peerPaneSession?.originSurface.surfaceID }
        )
        for move in rekeys {
            panelBySurfaceID[move.new] = panelBySurfaceID.removeValue(forKey: move.old)
        }
        if !rekeys.isEmpty {
            RemoteWorkLog.debugOffMain("Kept \(rekeys.count) daemon-owned mirror pane(s) the host relisted under new ids")
        }
        applyOriginChanges(targetTabs: targetLeaves.flatMap(Self.mirroredTabs(of:)), workspace: workspace)
        let allLeavesMapped = Self.allTargetLeavesMapped(targetLeaves, panelBySurfaceID: panelBySurfaceID)
        let hasGhosts = !ghostPanelIDs(in: workspace).isEmpty

        if let last = lastAppliedLayout, allLeavesMapped, !hasGhosts {
            if Self.layoutsEquivalent(last, target) {
                recordApplied(target)
                return
            }
            if Self.isDividerOnlyDelta(last, target), !hostSplitToLocal.isEmpty {
                applyDividerFastPath(target: target, workspace: workspace)
                recordApplied(target)
                return
            }
            if Self.isSelectionOnlyDelta(last, target) {
                let focusedBefore = workspace.focusedPanelId
                withRemoteApplication {
                    selectHostActiveTabs(targetLeaves, workspace: workspace)
                    restoreFocus(focusedBefore, targetLeaves: targetLeaves, workspace: workspace)
                }
                recordApplied(target)
                return
            }
        }

        if targetLeaves.isEmpty {
            guard supportsDurableWorkspace else { return }
            remoteLayoutIsEmpty = true
            withRemoteApplication {
                for panelID in Array(workspace.panels.keys) {
                    _ = workspace.closePanel(panelID, force: true)
                }
            }
            panelBySurfaceID.removeAll()
            dropOriginCells(notIn: [])
            hostSplitToLocal.removeAll()
            recordApplied(target)
            return
        }
        remoteLayoutIsEmpty = false

        // ── Phase A (async, no tree mutation): sessions for new tabs.
        let targetTabs = targetLeaves.flatMap(Self.mirroredTabs(of:))
        let activeIDs = Set(targetTabs.map(\.surfaceID))
        // A push that DROPS a leaf is the only layout change that destroys
        // local state — the pane and its scrollback go with it — and it used
        // to be indistinguishable in the log from the user closing that same
        // pane, since "Remote pane closed: …" is the whole record either way.
        // Name the surfaces the host stopped reporting BEFORE B3 acts on
        // them, so a pane that vanishes mid-session is answerable afterwards
        // instead of requiring a Debug host to reproduce.
        // `dropDiagnosticsBaseline` is the reconnect's copy of
        // `lastAppliedLayout`, which that path has to clear to force the full
        // reconcile. Without it a reconnect would be the one path that cannot
        // name what the host dropped — and a pane vanishing across a
        // reconnect is the incident this line was written for.
        if let last = lastAppliedLayout ?? dropDiagnosticsBaseline {
            let previousLeaves = Self.preorderLeaves(last)
            let dropped = previousLeaves.flatMap(Self.mirroredTabs(of:))
                .filter { !activeIDs.contains($0.surfaceID) }
            if !dropped.isEmpty {
                let names = dropped.map { tab in
                    tab.title.isEmpty
                        ? "surface \(Self.surfaceMarker(tab.surfaceID))"
                        : tab.title
                }
                lastDroppedPaneNames = names
                droppedPaneReportCount += 1
                if lastAppliedLayout == nil { droppedPaneReportsFromReconnectBaseline += 1 }
                RemoteWorkLog.infoOffMain(
                    "Host dropped \(dropped.count) tab(s) from the mirrored layout"
                        + " — closing locally: \(names.joined(separator: ", "))"
                        + " (\(previousLeaves.count) → \(targetLeaves.count) pane(s))"
                )
            }
        }
        let missing = targetTabs.filter { panelBySurfaceID[$0.surfaceID] == nil }
        var newSessions: [Data: PeerPaneSession] = [:]
        var spawnedCount = 0
        var spawnedPanels: [(surfaceID: Data, panelID: UUID)] = []
        var spawnedOriginCells: [Data] = []
        var newlyRefused: [Data: Data] = [:]
        if missing.contains(where: { $0.origin != nil }), thisMachineKey.isEmpty,
           let key = await MeshHostMachineKeyCache.shared.cachedValue() {
            thisMachineKey = key
        }
        for tab in missing where tab.origin == nil {
            #if DEBUG
            if Self.debugReconcileAttachDelaySeconds > 0 {
                try? await Task.sleep(
                    nanoseconds: UInt64(Self.debugReconcileAttachDelaySeconds * 1_000_000_000)
                )
            }
            #endif
            do {
                let session = try await PeerPaneSession.attachRosterLeaf(
                    lease: lease,
                    surface: Self.surfaceInfo(fromTab: tab),
                    sessionOwnerSurfaceID: tab.sessionOwnerSurfaceID,
                    sessionHostSockPath: sessionHostSockPath,
                    title: tab.title,
                    spec: spec,
                    manualIO: RelayManualIO.isEnabled
                )
                newSessions[tab.surfaceID] = session
            } catch where PaneOriginBlockReason.attachFailure(error) == .surfaceGone {
                newlyRefused[tab.surfaceID] = tab.sessionOwnerSurfaceID
            } catch {
                NSLog("[peer-mirror] leaf attach failed (bounded autonomous retry armed): %@",
                      String(describing: error))
            }
        }
        // Another attach, or the recovery's retries, cannot bring these back,
        // and a host that predates leaving them out lists them on every push.
        // Build this pass on the layout without them, as the host would.
        if !newlyRefused.isEmpty {
            for (_, session) in newSessions { session.teardown() }
            hostRefusedSurfaceIDs.merge(newlyRefused) { _, new in new }
            RemoteWorkLog.infoOffMain(
                "Host no longer has \(newlyRefused.count) mirrored surface(s): "
                    + newlyRefused.keys.map(Self.surfaceMarker).sorted().joined(separator: ", ")
                    + " — left out of the mirror until it reconnects"
            )
            try Task.checkCancellation()
            try await reconcile(target: pushed)
            return
        }
        do {
            try Task.checkCancellation()
        } catch {
            // A newer push superseded us — release what we attached.
            for (_, session) in newSessions { session.teardown() }
            throw error
        }
        guard let workspace2 = self.workspace, !isTornDown else {
            for (_, session) in newSessions { session.teardown() }
            return
        }

        // ── Phase B (synchronous, MainActor — atomic wrt user events).
        let focusedBefore = workspace2.focusedPanelId
        withRemoteApplication {
            workspace2.isProgrammaticSplit = true
            defer { workspace2.isProgrammaticSplit = false }

            let controller = workspace2.bonsplitController

            // Anchor: pane holding the first target pane's seed tab, else first pane.
            let anchor = anchorPane(for: targetLeaves, in: workspace2) ?? controller.allPaneIds.first
            guard let anchor else { return }

            // B1 — collapse: everything into the anchor.
            for pane in controller.allPaneIds where pane != anchor {
                for tab in controller.tabs(inPane: pane) {
                    _ = controller.moveTab(tab.id, toPane: anchor)
                }
            }

            // B2 — spawn missing tabs as remote-pane tabs in the anchor.
            for tab in missing {
                if let origin = tab.origin {
                    guard panelBySurfaceID[tab.surfaceID] == nil,
                          let panelID = spawnOriginCell(tab, origin: origin, inPane: anchor, workspace: workspace2)
                    else { continue }
                    panelBySurfaceID[tab.surfaceID] = panelID
                    spawnedCount += 1
                    spawnedPanels.append((tab.surfaceID, panelID))
                    spawnedOriginCells.append(tab.surfaceID)
                    continue
                }
                guard let session = newSessions[tab.surfaceID] else { continue }
                // Passes are serialized (`reconcileExclusively`), so this
                // should not fire; if a mapping appeared anyway, overwriting it
                // would leave its panel owned by nothing.
                guard panelBySurfaceID[tab.surfaceID] == nil else {
                    session.teardown()
                    continue
                }
                let io = session.makePaneIO()
                guard let panel = workspace2.newRemoteTerminalTab(
                    inPane: anchor,
                    command: io.command,
                    environment: io.environment,
                    manualIO: io.manualIO
                ) else {
                    session.teardown()
                    continue
                }
                if let manualIO = io.manualIO { session.connectManualIO(manualIO) }
                workspace2.bindRemotePane(session: session, to: panel)
                panelBySurfaceID[tab.surfaceID] = panel.id
                spawnedCount += 1
                spawnedPanels.append((tab.surfaceID, panel.id))
            }

            // B3 — close stale panels (their sessions tear down via
            // TerminalPanel.close()).
            for (sid, panelId) in panelBySurfaceID where !activeIDs.contains(sid) {
                _ = workspace2.closePanel(panelId, force: true)
                panelBySurfaceID.removeValue(forKey: sid)
            }
            dropOriginCells(notIn: activeIDs)
            // Defensive: drop any tab with no panel mapping (bonsplit
            // "Empty" placeholders can only appear through future code
            // paths — sweep them so the rebuild math stays exact).
            for tab in controller.tabs(inPane: anchor)
                where workspace2.panelIdFromSurfaceId(tab.id) == nil
            {
                _ = controller.closeTab(tab.id, inPane: anchor)
            }

            // B3b — reap panels displaced by markAllPanesStale() (resync /
            // reconnect). That wiped panelBySurfaceID before this reconcile,
            // so the loop above never sees them; closing here — after B2
            // spawned their replacements — preserves spawn-before-close and
            // frees each old pane's relay helper process (v0.159 relay leak).
            for panelId in pendingStalePanelIds {
                _ = workspace2.closePanel(panelId, force: true)
            }
            pendingStalePanelIds.removeAll()

            // B3c — close ghosts: panels this mirror mapped that are now
            // neither mapped nor queued for B3b. Unmapping a still-open panel
            // is meant to close it (B3) or queue it (B3b), so a correct pass
            // finds none. One that escapes both keeps its relay, which
            // reattaches to the host after every tunnel drop.
            let ghosts = ghostPanelIDs(in: workspace2)
            let closedGhosts = ghosts.filter { workspace2.closePanel($0, force: true) }
            everMappedPanelIDs.formIntersection(workspace2.panels.keys)
            if !ghosts.isEmpty {
                ghostPaneCloseCount += closedGhosts.count
                RemoteWorkLog.infoOffMain(
                    "Closed \(closedGhosts.count) of \(ghosts.count) mirror pane(s)"
                        + " that were neither mapped nor queued to close"
                )
            }

            // B4 — pre-order rebuild.
            buildSplits(node: target, currentPane: anchor, workspace: workspace2)

            // B4b — every non-seed tab is still in the anchor: move each into
            // its pane in host order, then select the host's active tabs.
            arrangeTabs(targetLeaves, workspace: workspace2)
            selectHostActiveTabs(targetLeaves, workspace: workspace2)

            // B5 — divider ratios + host→local split map.
            hostSplitToLocal.removeAll()
            Self.walkParallel(host: target, local: controller.treeSnapshot()) { hostSplit, localSplitId in
                self.hostSplitToLocal[hostSplit.splitID] = localSplitId
                if hostSplit.dividerPosition > 0, hostSplit.dividerPosition < 1 {
                    _ = controller.setDividerPosition(
                        CGFloat(hostSplit.dividerPosition),
                        forSplit: localSplitId,
                        fromExternal: true
                    )
                }
            }
        }

        // Post-reconcile healing: reparented portal views + focus.
        for (_, panelId) in panelBySurfaceID {
            workspace2.terminalPanel(for: panelId)?.requestViewReattach()
        }
        // Focusing selects a tab; under the flag that selection stays local.
        let splitFocusPanel = takeSplitFocusPanel(target: target, workspace: workspace2)
        withRemoteApplication {
            if let splitFocusPanel {
                workspace2.focusPanel(splitFocusPanel)
            } else {
                restoreFocus(focusedBefore, targetLeaves: targetLeaves, workspace: workspace2)
            }
        }

        // The rebuild split every pane again, and the delegate skips the
        // glow for those splits. Glow only surfaces the host added since the
        // last applied layout: a recovery pass respawns panes the host
        // already had, and the first apply (or a reconnect, which clears
        // the layout) opens every pane and glows none.
        if let last = lastAppliedLayout {
            let previousSurfaceIDs = Set(Self.preorderLeaves(last).flatMap(Self.mirroredTabs(of:)).map(\.surfaceID))
            for spawned in spawnedPanels where !previousSurfaceIDs.contains(spawned.surfaceID) {
                guard let pane = workspace2.paneId(forPanelId: spawned.panelID) else { continue }
                workspace2.playPaneTransitionGlow(in: pane, afterSlide: true)
            }
        }

        startOriginCells(spawnedOriginCells)
        recordApplied(target)
        #if DEBUG
        dlog("peer.mirror.reconcile leaves=\(targetLeaves.count) spawned=\(spawnedCount) shape=\(Self.shapeHash(target))")
        #endif
        // The shape hash is what makes this readable as a sequence: two
        // reconciles with the same hash mean the layout settled, and a hash
        // that keeps changing with nothing spawned means it is flapping.
        RemoteWorkLog.debugOffMain(
            "Layout synced — \(targetLeaves.count) pane(s), \(spawnedCount) spawned, shape \(Self.shapeHash(target))"
        )
    }

    // MARK: - Divider fast path

    private func applyDividerFastPath(
        target: Termmesh_Peer_V1_WorkspaceLayout,
        workspace: Workspace
    ) {
        withRemoteApplication {
            Self.walkHostSplits(target) { hostSplit in
                guard let localId = hostSplitToLocal[hostSplit.splitID],
                      hostSplit.dividerPosition > 0, hostSplit.dividerPosition < 1
                else { return }
                _ = workspace.bonsplitController.setDividerPosition(
                    CGFloat(hostSplit.dividerPosition),
                    forSplit: localId,
                    fromExternal: true
                )
            }
        }
    }

    // MARK: - Rebuild recursion

    private func buildSplits(
        node: Termmesh_Peer_V1_WorkspaceLayout,
        currentPane: PaneID,
        workspace: Workspace
    ) {
        guard case .split(let split) = node.node else { return }
        guard let secondLeaf = Self.firstLeaf(split.second),
              let tabId = seedTabID(of: secondLeaf, in: workspace)
        else {
            // Second subtree's seed leaf failed to attach — flatten:
            // keep first subtree in the current pane, skip the split.
            buildSplits(node: split.first, currentPane: currentPane, workspace: workspace)
            return
        }
        let orientation = SplitOrientation(rawValue: split.orientation) ?? .horizontal
        guard let newPane = workspace.bonsplitController.splitPane(
            currentPane,
            orientation: orientation,
            movingTab: tabId,
            insertFirst: false
        ) else {
            buildSplits(node: split.first, currentPane: currentPane, workspace: workspace)
            return
        }
        buildSplits(node: split.first, currentPane: currentPane, workspace: workspace)
        buildSplits(node: split.second, currentPane: newPane, workspace: workspace)
    }

    private func anchorPane(
        for leaves: [Termmesh_Peer_V1_WorkspacePane],
        in workspace: Workspace
    ) -> PaneID? {
        guard let first = leaves.first,
              let tabId = seedTabID(of: first, in: workspace)
        else { return nil }
        return localPane(holding: tabId, in: workspace)
    }

    // MARK: - Tabs

    private func tabID(forSurface surfaceID: Data, in workspace: Workspace) -> TabID? {
        panelBySurfaceID[surfaceID].flatMap { workspace.surfaceIdFromPanelId($0) }
    }

    /// The tab that locates a host pane locally: its active tab when that is
    /// mirrored, else its first mirrored tab. Falling back keeps the split
    /// when only the active tab's attach failed.
    private func seedTabID(
        of pane: Termmesh_Peer_V1_WorkspacePane,
        in workspace: Workspace
    ) -> TabID? {
        if let active = tabID(forSurface: pane.surfaceID, in: workspace) { return active }
        for tab in Self.mirroredTabs(of: pane) {
            if let id = tabID(forSurface: tab.surfaceID, in: workspace) { return id }
        }
        return nil
    }

    private func localPane(holding tabId: TabID, in workspace: Workspace) -> PaneID? {
        workspace.bonsplitController.allPaneIds.first { pane in
            workspace.bonsplitController.tabs(inPane: pane).contains { $0.id == tabId }
        }
    }

    /// Put each host pane's mirrored tabs into the local pane holding its seed,
    /// in host order.
    private func arrangeTabs(
        _ leaves: [Termmesh_Peer_V1_WorkspacePane],
        workspace: Workspace
    ) {
        let controller = workspace.bonsplitController
        for leaf in leaves {
            guard let seed = seedTabID(of: leaf, in: workspace),
                  let pane = localPane(holding: seed, in: workspace)
            else { continue }
            var index = 0
            for tab in Self.mirroredTabs(of: leaf) {
                guard let tabId = tabID(forSurface: tab.surfaceID, in: workspace) else { continue }
                let current = controller.tabs(inPane: pane)
                if index >= current.count || current[index].id != tabId {
                    _ = controller.moveTab(tabId, toPane: pane, atIndex: index)
                }
                index += 1
            }
        }
    }

    private func selectHostActiveTabs(
        _ leaves: [Termmesh_Peer_V1_WorkspacePane],
        workspace: Workspace
    ) {
        let controller = workspace.bonsplitController
        for leaf in leaves {
            guard let active = tabID(forSurface: leaf.surfaceID, in: workspace),
                  let pane = localPane(holding: active, in: workspace),
                  controller.selectedTab(inPane: pane)?.id != active
            else { continue }
            controller.selectTab(active)
        }
    }

    /// Selecting a tab also focuses its pane, so put focus back where the user
    /// had it. When the host switched the focused pane's tab, focus follows the
    /// new active tab instead of re-selecting the old one.
    private func restoreFocus(
        _ focusedBefore: UUID?,
        targetLeaves: [Termmesh_Peer_V1_WorkspacePane],
        workspace: Workspace
    ) {
        let controller = workspace.bonsplitController
        if let focusedBefore, workspace.panels[focusedBefore] != nil {
            if let tabId = workspace.surfaceIdFromPanelId(focusedBefore),
               let pane = localPane(holding: tabId, in: workspace),
               let selected = controller.selectedTab(inPane: pane),
               selected.id != tabId,
               let selectedPanel = workspace.panelIdFromSurfaceId(selected.id) {
                workspace.focusPanel(selectedPanel)
            } else {
                workspace.focusPanel(focusedBefore)
            }
        } else if let first = targetLeaves.first,
                  let tabId = seedTabID(of: first, in: workspace),
                  let panelId = workspace.panelIdFromSurfaceId(tabId) {
            workspace.focusPanel(panelId)
        }
    }

    /// The panel the newest settled focused split added, once `target`
    /// shows it. See `resolveSplitFocus` for which requests settle.
    private func takeSplitFocusPanel(
        target: Termmesh_Peer_V1_WorkspaceLayout,
        workspace: Workspace
    ) -> UUID? {
        guard !pendingSplitFocus.isEmpty else { return nil }
        let resolved = Self.resolveSplitFocus(
            pending: pendingSplitFocus,
            layout: target,
            now: Date(),
            isMapped: { surfaceID in
                self.panelBySurfaceID[surfaceID].map { workspace.panels[$0] != nil } ?? false
            }
        )
        pendingSplitFocus = resolved.remaining
        return resolved.focus.flatMap { panelBySurfaceID[$0] }
    }

    // MARK: - Pure helpers (unit-tested)

    nonisolated static let splitFocusLifetime: TimeInterval = 10

    /// A split this viewer asked the host for with focus.
    struct PendingSplitFocus: Equatable {
        let source: Data
        var known: Set<Data>
        let requestedAt: Date
    }

    /// Settles pending focused splits against one applied layout, oldest
    /// first. A request settles when the pane it added is in `layout` and
    /// mapped; that pane joins every other request's `known`, so two splits
    /// of one source sent before either push arrives each settle on their
    /// own pane. A pane found but unmapped is still withheld from newer
    /// requests in this pass, so it cannot hide the newer request's pane.
    /// The newest settled request wins focus and drops the older requests
    /// still pending, so their panes never take focus back from it. A
    /// request stays while its pane is missing or unmapped (attach failed, a
    /// retry pass will spawn it) and lapses after `splitFocusLifetime`.
    nonisolated static func resolveSplitFocus(
        pending: [PendingSplitFocus],
        layout: Termmesh_Peer_V1_WorkspaceLayout,
        now: Date,
        isMapped: (Data) -> Bool
    ) -> (focus: Data?, remaining: [PendingSplitFocus]) {
        var focus: Data?
        var claimed = Set<Data>()
        var found = Set<Data>()
        var remaining: [PendingSplitFocus] = []
        for request in pending where now.timeIntervalSince(request.requestedAt) < splitFocusLifetime {
            let added = splitAddedSurface(
                source: request.source, known: request.known.union(found), in: layout
            )
            if let added { found.insert(added) }
            if let added, isMapped(added) {
                claimed.insert(added)
                focus = added
                remaining.removeAll()
            } else {
                remaining.append(request)
            }
        }
        for index in remaining.indices { remaining[index].known.formUnion(claimed) }
        return (focus, remaining)
    }

    /// The pane a split of `source` added. The host puts a split's new pane
    /// beside the pane it split, so every pane a split of `source` added is
    /// a leaf hanging off the path from the root to `source`, the newest
    /// deepest. Returns the shallowest such leaf `known` did not hold, which
    /// is the oldest unclaimed split's pane.
    nonisolated static func splitAddedSurface(
        source: Data,
        known: Set<Data>,
        in layout: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Data? {
        guard case .split(let split) = layout.node else { return nil }
        for (onPath, offPath) in [(split.first, split.second), (split.second, split.first)] {
            guard preorderLeaves(onPath).contains(where: { leaf in
                mirroredTabs(of: leaf).contains { $0.surfaceID == source }
            }) else { continue }
            if case .pane(let pane) = offPath.node,
               !pane.surfaceID.isEmpty, !known.contains(pane.surfaceID) {
                return pane.surfaceID
            }
            return splitAddedSurface(source: source, known: known, in: onPath)
        }
        return nil
    }

    nonisolated static func preorderLeaves(
        _ node: Termmesh_Peer_V1_WorkspaceLayout
    ) -> [Termmesh_Peer_V1_WorkspacePane] {
        switch node.node {
        case .pane(let pane): return [pane]
        case .split(let split):
            return preorderLeaves(split.first) + preorderLeaves(split.second)
        case .none: return []
        }
    }

    nonisolated static func firstLeaf(
        _ node: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspacePane? {
        preorderLeaves(node).first
    }

    /// One host tab to mirror, with the pane geometry its attach needs.
    struct MirroredTab: Equatable {
        let surfaceID: Data
        let title: String
        let cols: UInt32
        let rows: UInt32
        /// The host daemon's id for a daemon-owned pane; empty otherwise.
        /// `surfaceID` stays the host app's id, which the mirror keys and
        /// forwards by.
        var sessionOwnerSurfaceID = Data()
        /// Where the terminal runs when the host only relays it; nil for the
        /// host's own terminals.
        var origin: Termmesh_Peer_V1_PaneOrigin?
    }

    /// Mappings to move to a new host app id: a relaunched host app lists its
    /// daemon-owned panes under new app ids, while the daemon's id, which the
    /// panel is attached on, stays the same. Moving the mapping keeps the
    /// panel and its relay; otherwise the old id is closed as dropped and the
    /// same shell is attached again in a new panel.
    nonisolated static func sessionOwnerRekeys(
        targetTabs: [MirroredTab],
        panelBySurfaceID: [Data: UUID],
        attachedSurfaceID: (UUID) -> Data?
    ) -> [(old: Data, new: Data)] {
        let targetIDs = Set(targetTabs.map(\.surfaceID))
        var candidates: [Data: Data] = [:]
        for (surfaceID, panelId) in panelBySurfaceID where !targetIDs.contains(surfaceID) {
            if let attached = attachedSurfaceID(panelId) { candidates[attached] = surfaceID }
        }
        var moves: [(old: Data, new: Data)] = []
        for tab in targetTabs where !tab.sessionOwnerSurfaceID.isEmpty
            && panelBySurfaceID[tab.surfaceID] == nil {
            if let old = candidates.removeValue(forKey: tab.sessionOwnerSurfaceID) {
                moves.append((old: old, new: tab.surfaceID))
            }
        }
        return moves
    }

    /// Every tab of a host pane, in host order. A host that predates
    /// `tabs` sends only the active `surface_id`, which is then the pane's
    /// one tab; the active tab is kept even if a push omits it from `tabs`.
    nonisolated static func mirroredTabs(
        of pane: Termmesh_Peer_V1_WorkspacePane
    ) -> [MirroredTab] {
        var seen = Set<Data>()
        var out: [MirroredTab] = []
        func add(
            _ surfaceID: Data, _ title: String, _ sessionOwnerSurfaceID: Data,
            _ origin: Termmesh_Peer_V1_PaneOrigin?
        ) {
            guard !surfaceID.isEmpty, seen.insert(surfaceID).inserted else { return }
            out.append(MirroredTab(
                surfaceID: surfaceID, title: title, cols: pane.cols, rows: pane.rows,
                sessionOwnerSurfaceID: sessionOwnerSurfaceID, origin: origin
            ))
        }
        let paneOrigin = pane.hasOrigin ? pane.origin : nil
        for tab in pane.tabs {
            let isActive = tab.surfaceID == pane.surfaceID
            add(
                tab.surfaceID,
                isActive ? pane.title : tab.title,
                tab.sessionOwnerSurfaceID.isEmpty && isActive
                    ? pane.sessionOwnerSurfaceID : tab.sessionOwnerSurfaceID,
                tab.hasOrigin ? tab.origin : (isActive ? paneOrigin : nil)
            )
        }
        add(pane.surfaceID, pane.title, pane.sessionOwnerSurfaceID, paneOrigin)
        return out
    }

    /// `layout` without the tabs in `surfaceIDs`, folded the way the host
    /// folds a side with nothing left. A pane whose active tab goes keeps its
    /// other tabs under the first of them, as the host serves such a pane.
    /// Nil when nothing is left.
    nonisolated static func withoutSurfaces(
        _ surfaceIDs: Set<Data>,
        in layout: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspaceLayout? {
        guard !surfaceIDs.isEmpty else { return layout }
        switch layout.node {
        case .pane(let pane)?:
            var kept = pane
            kept.tabs = pane.tabs.filter { !surfaceIDs.contains($0.surfaceID) }
            if surfaceIDs.contains(pane.surfaceID) {
                guard let next = kept.tabs.first else { return nil }
                kept.surfaceID = next.surfaceID
                kept.title = next.title
                kept.sessionOwnerSurfaceID = next.sessionOwnerSurfaceID
                if next.hasOrigin { kept.origin = next.origin } else { kept.clearOrigin() }
            }
            var result = Termmesh_Peer_V1_WorkspaceLayout()
            result.pane = kept
            return result
        case .split(let split)?:
            let first = split.hasFirst ? withoutSurfaces(surfaceIDs, in: split.first) : nil
            let second = split.hasSecond ? withoutSurfaces(surfaceIDs, in: split.second) : nil
            switch (first, second) {
            case (nil, nil):
                return nil
            case (let only?, nil), (nil, let only?):
                return only
            case (let first?, let second?):
                var kept = split
                kept.first = first
                kept.second = second
                var result = Termmesh_Peer_V1_WorkspaceLayout()
                result.split = kept
                return result
            }
        case nil:
            return layout
        }
    }

    /// The refusals that still hold for `layout`. One the host stopped
    /// listing needs no more memory, and one listed under another daemon
    /// surface than the one refused is asked for again.
    nonisolated static func stillRefused(
        _ refused: [Data: Data],
        in layout: Termmesh_Peer_V1_WorkspaceLayout
    ) -> [Data: Data] {
        guard !refused.isEmpty else { return refused }
        let listed = preorderLeaves(layout).flatMap(mirroredTabs(of:))
        return refused.filter { surfaceID, owner in
            listed.contains { $0.surfaceID == surfaceID && $0.sessionOwnerSurfaceID == owner }
        }
    }

    /// Every surface the mirror must map for `layout`.
    nonisolated static func mirroredSurfaceIDs(
        _ layout: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Set<Data> {
        Set(preorderLeaves(layout).flatMap(mirroredTabs(of:)).map(\.surfaceID))
    }

    /// Whether a local selection must be sent. Only a selection of the host's
    /// confirmed active tab with nothing unconfirmed is skipped. While a
    /// request is unconfirmed every selection is sent, the same tab included:
    /// that request may have failed or its confirming push may be lost, and
    /// re-selecting is how the user retries.
    nonisolated static func activationNeedsRequest(
        selected: Data,
        hostActive: Data,
        pending: Data?
    ) -> Bool {
        pending != nil || hostActive != selected
    }

    /// Requests keyed by a pane's old active tab are settled once a push
    /// moves that pane's active tab; requests for unchanged panes remain.
    nonisolated static func unsettledActivations(
        _ pending: [Data: Data],
        hostActives: Set<Data>
    ) -> [Data: Data] {
        pending.filter { hostActives.contains($0.key) }
    }

    nonisolated static func sameTabs(
        _ a: Termmesh_Peer_V1_WorkspacePane,
        _ b: Termmesh_Peer_V1_WorkspacePane
    ) -> Bool {
        mirroredTabs(of: a).map(\.surfaceID) == mirroredTabs(of: b).map(\.surfaceID)
    }

    /// True when every target leaf already has a mirrored local panel.
    /// The no-op/divider-only fast paths in `reconcile` must only fire
    /// when this holds — otherwise a leaf whose attach failed on a
    /// prior pass (see the `missing` loop above) would never get
    /// retried, because an identical subsequent host push would keep
    /// short-circuiting before Phase A/B ever runs again.
    nonisolated static func allTargetLeavesMapped(
        _ leaves: [Termmesh_Peer_V1_WorkspacePane],
        panelBySurfaceID: [Data: UUID]
    ) -> Bool {
        leaves.allSatisfy { leaf in
            mirroredTabs(of: leaf).allSatisfy { panelBySurfaceID[$0.surfaceID] != nil }
        }
    }

    nonisolated static func ghostPanelIDs(
        everMapped: Set<UUID>,
        existing: Set<UUID>,
        panelBySurfaceID: [Data: UUID],
        pendingStale: [UUID]
    ) -> Set<UUID> {
        everMapped
            .intersection(existing)
            .subtracting(panelBySurfaceID.values)
            .subtracting(pendingStale)
    }

    /// A ghost still points at a host surface, which a mapped pane may also
    /// show, so forwarding its close could close that surface on the host.
    /// A panel queued for B3b is a mirror pane mid-replacement, and closing it
    /// means closing its terminal, as it always did.
    nonisolated static func forwardsClose(
        panelId: UUID,
        panelBySurfaceID: [Data: UUID],
        pendingStale: [UUID]
    ) -> Bool {
        panelBySurfaceID.values.contains(panelId) || pendingStale.contains(panelId)
    }

    func forwardsClose(panelId: UUID) -> Bool {
        Self.forwardsClose(panelId: panelId, panelBySurfaceID: panelBySurfaceID, pendingStale: pendingStalePanelIds)
    }

    func isGhost(panelId: UUID) -> Bool {
        guard let workspace else { return false }
        return ghostPanelIDs(in: workspace).contains(panelId)
    }

    func ghostPanelIDs(in workspace: Workspace) -> Set<UUID> {
        Self.ghostPanelIDs(
            everMapped: everMappedPanelIDs,
            existing: Set(workspace.panels.keys),
            panelBySurfaceID: panelBySurfaceID,
            pendingStale: pendingStalePanelIds
        )
    }

    /// Surface ids whose mapped panel no longer exists in the workspace.
    ///
    /// Pure so the sweep can be tested without a live mirror: the condition it
    /// exists for — host still reporting a surface whose local pane is gone —
    /// is not reachable from a unit test any other way.
    nonisolated static func orphanedSurfaceIDs(
        panelBySurfaceID: [Data: UUID],
        livePanelIDs: Set<UUID>
    ) -> [Data] {
        panelBySurfaceID.compactMap { livePanelIDs.contains($0.value) ? nil : $0.key }
    }

    /// Structure + each pane's active tab and ordered tab list + divider
    /// ratios (ε) all match — nothing to do. Title-only changes are
    /// equivalent (pane titles flow through the relay byte stream, not the
    /// layout).
    nonisolated static func layoutsEquivalent(
        _ a: Termmesh_Peer_V1_WorkspaceLayout,
        _ b: Termmesh_Peer_V1_WorkspaceLayout,
        epsilon: Double = 0.005
    ) -> Bool {
        switch (a.node, b.node) {
        case (.pane(let pa), .pane(let pb)):
            return pa.surfaceID == pb.surfaceID && sameTabs(pa, pb)
        case (.split(let sa), .split(let sb)):
            return sa.orientation == sb.orientation
                && abs(sa.dividerPosition - sb.dividerPosition) <= epsilon
                && layoutsEquivalent(sa.first, sb.first, epsilon: epsilon)
                && layoutsEquivalent(sa.second, sb.second, epsilon: epsilon)
        default:
            return false
        }
    }

    /// Same shape + same leaves and tabs (+ stable split ids); only divider
    /// ratios may differ. Ported from the relay window's
    /// isDividerOnlyDelta, minus title comparisons (titles ride the byte
    /// stream).
    nonisolated static func isDividerOnlyDelta(
        _ a: Termmesh_Peer_V1_WorkspaceLayout,
        _ b: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Bool {
        switch (a.node, b.node) {
        case (.pane(let pa), .pane(let pb)):
            return pa.surfaceID == pb.surfaceID && sameTabs(pa, pb)
        case (.split(let sa), .split(let sb)):
            return sa.orientation == sb.orientation
                && !sa.splitID.isEmpty
                && sa.splitID == sb.splitID
                && isDividerOnlyDelta(sa.first, sb.first)
                && isDividerOnlyDelta(sa.second, sb.second)
        default:
            return false
        }
    }

    /// Same shape, split ids, dividers and tabs; only which tab is active
    /// changed, and only to a tab the pane already had. Selecting locally is
    /// then the whole update: no pane respawns and no split is rebuilt. A
    /// changed split id needs the full path, which rebuilds `hostSplitToLocal`.
    nonisolated static func isSelectionOnlyDelta(
        _ a: Termmesh_Peer_V1_WorkspaceLayout,
        _ b: Termmesh_Peer_V1_WorkspaceLayout,
        epsilon: Double = 0.005
    ) -> Bool {
        func walk(_ a: Termmesh_Peer_V1_WorkspaceLayout, _ b: Termmesh_Peer_V1_WorkspaceLayout) -> Bool? {
            switch (a.node, b.node) {
            case (.pane(let pa), .pane(let pb)):
                guard sameTabs(pa, pb),
                      mirroredTabs(of: pa).contains(where: { $0.surfaceID == pb.surfaceID })
                else { return nil }
                return pa.surfaceID != pb.surfaceID
            case (.split(let sa), .split(let sb)):
                guard sa.orientation == sb.orientation,
                      sa.splitID == sb.splitID,
                      abs(sa.dividerPosition - sb.dividerPosition) <= epsilon,
                      let first = walk(sa.first, sb.first),
                      let second = walk(sa.second, sb.second)
                else { return nil }
                return first || second
            default:
                return nil
            }
        }
        return walk(a, b) == true
    }

    /// Lockstep walk of the host layout and the freshly-rebuilt local
    /// tree (shape-isomorphic by construction). Mismatched shapes just
    /// stop descending — the next reconcile self-heals.
    nonisolated static func walkParallel(
        host: Termmesh_Peer_V1_WorkspaceLayout,
        local: ExternalTreeNode,
        visit: (Termmesh_Peer_V1_WorkspaceSplit, UUID) -> Void
    ) {
        guard case .split(let hostSplit) = host.node,
              case .split(let localSplit) = local,
              let localId = UUID(uuidString: localSplit.id)
        else { return }
        visit(hostSplit, localId)
        walkParallel(host: hostSplit.first, local: localSplit.first, visit: visit)
        walkParallel(host: hostSplit.second, local: localSplit.second, visit: visit)
    }

    /// Outbound divider diff: walk the last host layout against the
    /// live local tree; visit every shape-matched split pair, flag any
    /// shape divergence (someone mutated the tree outside the
    /// reconciler → caller resyncs).
    nonisolated static func walkParallelSplits(
        host: Termmesh_Peer_V1_WorkspaceLayout,
        local: ExternalTreeNode,
        visit: (Termmesh_Peer_V1_WorkspaceSplit, ExternalSplitNode) -> Void,
        onMismatch: () -> Void
    ) {
        switch (host.node, local) {
        case (.pane, .pane):
            return
        case (.split(let hostSplit), .split(let localSplit)):
            visit(hostSplit, localSplit)
            walkParallelSplits(host: hostSplit.first, local: localSplit.first,
                               visit: visit, onMismatch: onMismatch)
            walkParallelSplits(host: hostSplit.second, local: localSplit.second,
                               visit: visit, onMismatch: onMismatch)
        default:
            onMismatch()
        }
    }

    nonisolated static func walkHostSplits(
        _ node: Termmesh_Peer_V1_WorkspaceLayout,
        visit: (Termmesh_Peer_V1_WorkspaceSplit) -> Void
    ) {
        guard case .split(let split) = node.node else { return }
        visit(split)
        walkHostSplits(split.first, visit: visit)
        walkHostSplits(split.second, visit: visit)
    }

    /// First 4 bytes of a surface id as hex — the short form peer log lines
    /// use to name a surface without spelling out its full identity.
    nonisolated static func surfaceMarker(_ surfaceID: Data) -> String {
        surfaceID.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// Compact structural fingerprint for debug/e2e assertions.
    nonisolated static func shapeHash(_ node: Termmesh_Peer_V1_WorkspaceLayout) -> String {
        switch node.node {
        case .pane(let pane):
            return "p[\(surfaceMarker(pane.surfaceID))]"
        case .split(let split):
            let o = split.orientation.hasPrefix("h") ? "h" : "v"
            return "\(o)(\(shapeHash(split.first)),\(shapeHash(split.second)))"
        case .none:
            return "∅"
        }
    }

    nonisolated static func surfaceInfo(fromTab tab: MirroredTab) -> Termmesh_Peer_V1_SurfaceInfo {
        var info = Termmesh_Peer_V1_SurfaceInfo()
        info.surfaceID = tab.surfaceID
        info.title = tab.title
        info.cols = tab.cols
        info.rows = tab.rows
        info.attachable = true
        return info
    }
}
