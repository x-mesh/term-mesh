import Foundation
import AppKit
import Bonsplit

// MARK: - BonsplitDelegate

extension Workspace: BonsplitDelegate {
    @MainActor
    func confirmClosePanel(for tabId: TabID) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Close tab?"
        alert.informativeText = "This will close the current tab."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")

        // Prefer a sheet if we can find a window, otherwise defer until one appears.
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            // Guard against the continuation hanging forever if the sheet is never dismissed
            // (e.g. window deallocated without calling the completion handler). Both closures
            // run on @MainActor so `resumed` is accessed without races.
            var resumed = false
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { response in
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 10_000_000_000) // 10 s timeout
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

    /// Apply the side-effects of selecting a tab (unfocus others, focus this panel, update state).
    /// bonsplit doesn't always emit didSelectTab for programmatic selection paths (e.g. createTab).
    func applyTabSelection(tabId: TabID, inPane pane: PaneID) {
        pendingTabSelection = (tabId: tabId, pane: pane)
        guard !isApplyingTabSelection else { return }
        isApplyingTabSelection = true
        defer {
            isApplyingTabSelection = false
            pendingTabSelection = nil
        }

        var iterations = 0
        while let request = pendingTabSelection {
            pendingTabSelection = nil
            iterations += 1
            if iterations > 8 { break }
            applyTabSelectionNow(tabId: request.tabId, inPane: request.pane)
        }
    }

    func applyTabSelectionNow(tabId: TabID, inPane pane: PaneID) {
        let previousFocusedPanelId = focusedPanelId
        if bonsplitController.allPaneIds.contains(pane) {
            if bonsplitController.focusedPaneId != pane {
                bonsplitController.focusPane(pane)
            }
            if bonsplitController.tabs(inPane: pane).contains(where: { $0.id == tabId }),
               bonsplitController.selectedTab(inPane: pane)?.id != tabId {
                bonsplitController.selectTab(tabId)
            }
        }

        let focusedPane: PaneID
        let selectedTabId: TabID
        if let currentPane = bonsplitController.focusedPaneId,
           let currentTabId = bonsplitController.selectedTab(inPane: currentPane)?.id {
            focusedPane = currentPane
            selectedTabId = currentTabId
        } else if bonsplitController.tabs(inPane: pane).contains(where: { $0.id == tabId }) {
            focusedPane = pane
            selectedTabId = tabId
            bonsplitController.focusPane(focusedPane)
            bonsplitController.selectTab(selectedTabId)
        } else {
            return
        }

        // Focus the selected panel
        guard let panelId = panelIdFromSurfaceId(selectedTabId),
              let panel = panels[panelId] else {
            return
        }
        refreshDominantRemoteHostKeyCache(focusedPanelId: panelId)

        if shouldTreatCurrentEventAsExplicitFocusIntent() {
            markExplicitFocusIntent(on: panelId)
        }

        syncPinnedStateForTab(selectedTabId, panelId: panelId)
        syncUnreadBadgeStateForPanel(panelId)

        // Unfocus all other panels
        for (id, p) in panels where id != panelId {
            p.unfocus()
        }

        panel.focus()
        if let terminalPanel = panel as? TerminalPanel {
            rememberTerminalConfigInheritanceSource(terminalPanel)
        }
        let cursorJumpSource = cursorJumpLastFocusedPanelId
        cursorJumpLastFocusedPanelId = panelId
        recentlyFocusedPanelIds.removeAll { $0 == panelId || panels[$0] == nil }
        recentlyFocusedPanelIds.insert(panelId, at: 0)
        playPaneCursorJump(fromPanelId: cursorJumpSource, toPanelId: panelId, inPane: focusedPane)
        let isManuallyUnread = manualUnreadPanelIds.contains(panelId)
        let markedAt = manualUnreadMarkedAt[panelId]
        if Self.shouldClearManualUnread(
            previousFocusedPanelId: previousFocusedPanelId,
            nextFocusedPanelId: panelId,
            isManuallyUnread: isManuallyUnread,
            markedAt: markedAt
        ) {
            triggerFocusFlash(panelId: panelId)
            let clearDelay = Self.manualUnreadClearDelayAfterFocusFlash
            if clearDelay <= 0 {
                clearManualUnread(panelId: panelId)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + clearDelay) { [weak self] in
                    self?.clearManualUnread(panelId: panelId)
                }
            }
        }

        // Update current directory if this is a terminal
        if let dir = panelDirectories[panelId] {
            currentDirectory = dir
        }
        gitBranch = panelGitBranches[panelId]
        scheduleRemotePaneLocationRefresh(panelId: panelId, reason: .focused)

        // Post notification
        NotificationCenter.default.post(
            name: .ghosttyDidFocusSurface,
            object: nil,
            userInfo: [
                GhosttyNotificationKey.tabId: self.id,
                GhosttyNotificationKey.surfaceId: panelId
            ]
        )
    }

    /// Moves a copy of the cursor from the pane that had focus to the one that
    /// has it now. A tab switch inside one pane does not play it.
    private func playPaneCursorJump(fromPanelId: UUID?, toPanelId: UUID, inPane pane: PaneID) {
        // Session restore and focus repair move focus too; only a key press or
        // click the user made should animate.
        let style = PaneCursorJumpSettings.style()
        guard style != .off,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let fromPanelId, fromPanelId != toPanelId else { return }
        guard shouldTreatCurrentEventAsExplicitFocusIntent() || Self.isSimulatedPaneJumpInput else {
            #if DEBUG
            dlog("pane.cursorJump skip=notUserInput event=\(String(describing: NSApp.currentEvent?.type.rawValue))")
            #endif
            return
        }
        guard paneId(forPanelId: fromPanelId) != pane else {
            #if DEBUG
            dlog("pane.cursorJump skip=samePane")
            #endif
            return
        }
        guard let source = (panels[fromPanelId] as? TerminalPanel)?.hostedView,
              let window = source.window,
              let from = source.cursorRectInWindow() else {
            #if DEBUG
            dlog("pane.cursorJump skip=noSource from=\(fromPanelId.uuidString.prefix(5))")
            #endif
            return
        }
        // The destination may still be attaching (a new split), so read its
        // cursor after this turn's layout.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let target = (self.panels[toPanelId] as? TerminalPanel)?.hostedView,
                  target.window === window,
                  let to = target.cursorRectInWindow() else {
                #if DEBUG
                dlog("pane.cursorJump skip=noTarget to=\(toPanelId.uuidString.prefix(5))")
                #endif
                return
            }
            #if DEBUG
            dlog("pane.cursorJump from=\(from) to=\(to)")
            #endif
            PaneCursorJumpOverlay.play(
                style,
                in: window,
                from: from,
                to: to,
                sourceCard: Self.paneCardRectInWindow(source),
                card: Self.paneCardRectInWindow(target),
                color: Self.paneCursorJumpColor(),
                arrival: PaneCursorJumpArrival.current()
            )
        }
    }

    private static var isSimulatedPaneJumpInput: Bool {
        #if DEBUG
        PaneCursorJumpDebug.isSimulatedInputRecent
        #else
        false
        #endif
    }

    /// The whole card around a terminal, tab bar included. Only surfaces in
    /// the window portal sit in a card.
    private static func paneCardRectInWindow(_ surface: GhosttySurfaceScrollView) -> CGRect? {
        guard let host = surface.superview as? WindowTerminalHostView else { return nil }
        return host.convert(CardRingGeometry.cardFrame(forSurfaceFrame: surface.frame), to: nil)
    }

    /// Ghostty draws the cursor in the cell's foreground color unless one is
    /// configured; Settings › Cursor Color is the configured one term-mesh knows.
    private static func paneCursorJumpColor() -> NSColor {
        if let hex = UserDefaults.standard.string(forKey: TerminalSettingsOverride.cursorColorKey),
           let color = NSColor(hex: hex) {
            return color
        }
        return GhosttyApp.shared.defaultForegroundColor
    }

    func beginNonFocusSplitFocusReassert(
        preferredPanelId: UUID,
        splitPanelId: UUID
    ) -> UInt64 {
        nonFocusSplitFocusReassertGeneration &+= 1
        let generation = nonFocusSplitFocusReassertGeneration
        pendingNonFocusSplitFocusReassert = PendingNonFocusSplitFocusReassert(
            generation: generation,
            preferredPanelId: preferredPanelId,
            splitPanelId: splitPanelId
        )
        return generation
    }

    func matchesPendingNonFocusSplitFocusReassert(
        generation: UInt64,
        preferredPanelId: UUID,
        splitPanelId: UUID
    ) -> Bool {
        guard let pending = pendingNonFocusSplitFocusReassert else { return false }
        return pending.generation == generation &&
            pending.preferredPanelId == preferredPanelId &&
            pending.splitPanelId == splitPanelId
    }

    func clearNonFocusSplitFocusReassert(generation: UInt64? = nil) {
        guard let pending = pendingNonFocusSplitFocusReassert else { return }
        if let generation, pending.generation != generation { return }
        pendingNonFocusSplitFocusReassert = nil
    }

    func shouldTreatCurrentEventAsExplicitFocusIntent() -> Bool {
        guard let eventType = NSApp.currentEvent?.type else { return false }
        switch eventType {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp, .keyDown, .keyUp, .scrollWheel,
             .gesture, .magnify, .rotate, .swipe:
            return true
        default:
            return false
        }
    }

    func markExplicitFocusIntent(on panelId: UUID) {
        guard let pending = pendingNonFocusSplitFocusReassert,
              pending.splitPanelId == panelId else {
            return
        }
        pendingNonFocusSplitFocusReassert = nil
    }

    func splitTabBar(_ controller: BonsplitController, shouldCloseTab tab: Bonsplit.Tab, inPane pane: PaneID) -> Bool {
        func recordPostCloseSelection() {
            let tabs = controller.tabs(inPane: pane)
            guard let idx = tabs.firstIndex(where: { $0.id == tab.id }) else {
                postCloseSelectTabId.removeValue(forKey: tab.id)
                return
            }

            let target: TabID? = {
                if idx + 1 < tabs.count { return tabs[idx + 1].id }
                if idx > 0 { return tabs[idx - 1].id }
                return nil
            }()

            if let target {
                postCloseSelectTabId[tab.id] = target
            } else {
                postCloseSelectTabId.removeValue(forKey: tab.id)
            }
        }

        if forceCloseTabIds.contains(tab.id) {
            stageClosedBrowserRestoreSnapshotIfNeeded(for: tab, inPane: pane)
            recordPostCloseSelection()
            return true
        }

        // Live mirror: a user tab-close of a mirror pane forwards to the
        // host; the host's layout push performs the actual removal. The
        // reconciler's own closes carry forceCloseTabIds (handled above), so
        // they never reach this branch. A ghost closes here without
        // confirmation, as in `closePanel`.
        if mirrorForwardsLocalActions, let peerMirror {
            guard let panelId = panelIdFromSurfaceId(tab.id) else { return false }
            if peerMirror.forwardsClose(panelId: panelId) {
                peerMirror.forwardClose(panelId: panelId)
                return false
            }
            if peerMirror.isGhost(panelId: panelId) {
                stageClosedBrowserRestoreSnapshotIfNeeded(for: tab, inPane: pane)
                recordPostCloseSelection()
                return true
            }
        }

        if let panelId = panelIdFromSurfaceId(tab.id),
           pinnedPanelIds.contains(panelId) {
            clearStagedClosedBrowserRestoreSnapshot(for: tab.id)
            NSSound.beep()
            return false
        }

        // Check if the panel needs close confirmation
        guard let panelId = panelIdFromSurfaceId(tab.id),
              let terminalPanel = terminalPanel(for: panelId) else {
            stageClosedBrowserRestoreSnapshotIfNeeded(for: tab, inPane: pane)
            recordPostCloseSelection()
            return true
        }

        // If confirmation is required, Bonsplit will call into this delegate and we must return false.
        // Show an app-level confirmation, then re-attempt the close with forceCloseTabIds to bypass
        // this gating on the second pass.
        // A daemon-owned shell is asked about first: only the daemon knows
        // whether it is running something.
        let asksDaemon = terminalPanel.daemonOwnedSurfaceSpec != nil
        if asksDaemon || terminalPanel.needsConfirmClose() {
            clearStagedClosedBrowserRestoreSnapshot(for: tab.id)
            if pendingCloseConfirmTabIds.contains(tab.id) {
                return false
            }

            pendingCloseConfirmTabIds.insert(tab.id)
            let tabId = tab.id
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    defer { self.pendingCloseConfirmTabIds.remove(tabId) }

                    // If the tab disappeared while we were scheduling, do nothing.
                    guard self.panelIdFromSurfaceId(tabId) != nil else { return }

                    await DaemonOwnedPanes.refreshBusy(for: terminalPanel)
                    if !asksDaemon || terminalPanel.needsConfirmClose() {
                        let confirmed = await self.confirmClosePanel(for: tabId)
                        guard confirmed else { return }
                    }

                    self.forceCloseTabIds.insert(tabId)
                    self.bonsplitController.closeTab(tabId)
                }
            }

            return false
        }

        clearStagedClosedBrowserRestoreSnapshot(for: tab.id)
        recordPostCloseSelection()
        return true
    }

    func splitTabBar(_ controller: BonsplitController, didCloseTab tabId: TabID, fromPane pane: PaneID) {
        invalidateSidebarBranchDirectoryEntriesCache()
        // Live mirror self-heal: a close that reached the tree outside
        // the reconciler (force-close paths bypass the shouldCloseTab
        // veto) diverged from the host — snap back on the next tick.
        // Reconciler closes run under isApplyingRemoteLayout; forwarded
        // closes never mutate locally.
        if mirrorForwardsLocalActions {
            peerMirror?.scheduleResync()
        }
        forceCloseTabIds.remove(tabId)
        let selectTabId = postCloseSelectTabId.removeValue(forKey: tabId)
        let closedBrowserRestoreSnapshot = pendingClosedBrowserRestoreSnapshots.removeValue(forKey: tabId)

        // Clean up our panel
        guard let panelId = panelIdFromSurfaceId(tabId) else {
            #if DEBUG
            NSLog("[Workspace] didCloseTab: no panelId for tabId")
            #endif
            scheduleTerminalGeometryReconcile()
            scheduleFocusReconcile()
            return
        }

        #if DEBUG
        NSLog("[Workspace] didCloseTab panelId=\(panelId) remainingPanels=\(panels.count - 1) remainingPanes=\(controller.allPaneIds.count)")
        #endif

        let isDetaching = detachingTabIds.remove(tabId) != nil
        let panel = panels[panelId]

        #if DEBUG
        // Leak instrumentation: which teardown branch a close takes. The `close`
        // branch (else) is the only one that calls panel.close()→releaseGhosttySurfaceAsync.
        // isDetaching=true OR panelNil=true means ghostty_surface_free is never triggered here.
        dlog("didCloseTab.branch tab=\(tabId.uuid.uuidString.prefix(8)) panel=\(panelId.uuidString.prefix(8)) isDetaching=\(isDetaching) panelNil=\(panel == nil) pendingDetached=\(pendingDetachedSurfaces.count) panelType=\(panel.map { String(describing: type(of: $0)) } ?? "nil")")
        #endif

        if isDetaching, let panel {
            let browserPanel = panel as? BrowserPanel
            pendingDetachedSurfaces[tabId] = DetachedSurfaceTransfer(
                panelId: panelId,
                panel: panel,
                title: resolvedPanelTitle(panelId: panelId, fallback: panel.displayTitle),
                icon: (panel as? TerminalPanel)?.agentCLI?.symbolName ?? panel.displayIcon,
                iconImageData: browserPanel?.faviconPNGData
                    ?? (panel as? TerminalPanel)?.agentCLI?.iconPNGData,
                kind: surfaceKind(for: panel),
                isLoading: browserPanel?.isLoading ?? false,
                isPinned: pinnedPanelIds.contains(panelId),
                directory: panelDirectories[panelId],
                cachedTitle: panelTitles[panelId],
                customTitle: panelCustomTitles[panelId],
                manuallyUnread: manualUnreadPanelIds.contains(panelId)
            )
        } else {
            if let closedBrowserRestoreSnapshot {
                onClosedBrowserPanel?(closedBrowserRestoreSnapshot)
            }
            unexposeForClosingPanel(panelId)
            panel?.close()
            AutoReplyPoller.shared.forget(panelId: panelId)
            PeerHostCoordinator.shared.invalidateTapHub(forSurfaceId: panelId)
        }

        // Clean up TerminalController singleton state for this surface to prevent memory leaks.
        // The tabId is the bonsplit tab ID which maps to the surface UUID used by v2 browser APIs.
        TerminalController.shared.v2CleanupSurface(tabId.uuid)
        TerminalController.shared.v2CleanupSurface(panelId)

        panels.removeValue(forKey: panelId)
        retrievalStore.removeBinding(panelID: panelId)
        surfaceIdToPanelId.removeValue(forKey: tabId)
        panelDirectories.removeValue(forKey: panelId)
        panelGitBranches.removeValue(forKey: panelId)
        forgetRemotePaneLocation(panelId: panelId)
        panelTitles.removeValue(forKey: panelId)
        panelCustomTitles.removeValue(forKey: panelId)
        panelProgramStatuses.removeValue(forKey: panelId)
        pinnedPanelIds.remove(panelId)
        manualUnreadPanelIds.remove(panelId)
        manualUnreadMarkedAt.removeValue(forKey: panelId)
        panelSubscriptions.removeValue(forKey: panelId)
        surfaceTTYNames.removeValue(forKey: panelId)
        surfaceListeningPorts.removeValue(forKey: panelId)
        PortScanner.shared.unregisterPanel(workspaceId: id, panelId: panelId)
        terminalInheritanceFontPointsByPanelId.removeValue(forKey: panelId)
        if lastTerminalConfigInheritancePanelId == panelId {
            lastTerminalConfigInheritancePanelId = nil
        }

        // Keep the workspace invariant: always retain at least one real panel.
        // This prevents runtime close callbacks from ever collapsing into a tabless workspace.
        if panels.isEmpty {
            if isPeerMirror, peerMirror?.remoteLayoutIsEmpty == true {
                scheduleTerminalGeometryReconcile()
                scheduleFocusReconcile()
                return
            }
            // The pane that takes the last tab's place is a new terminal
            // like any other: it follows the setting for new terminals.
            let replacement: TerminalPanel
            if DaemonOwnedPanes.applies(to: self),
               let emptyPane = bonsplitController.allPaneIds.first,
               let opened = DaemonOwnedPanes.openTab(in: self, pane: emptyPane, focus: false) {
                replacement = opened
            } else {
                replacement = createReplacementTerminalPanel()
            }
            if let replacementTabId = surfaceIdFromPanelId(replacement.id),
               let replacementPane = bonsplitController.allPaneIds.first {
                bonsplitController.focusPane(replacementPane)
                bonsplitController.selectTab(replacementTabId)
                applyTabSelection(tabId: replacementTabId, inPane: replacementPane)
            }
            scheduleTerminalGeometryReconcile()
            scheduleFocusReconcile()
            return
        }

        if let selectTabId,
           bonsplitController.allPaneIds.contains(pane),
           bonsplitController.tabs(inPane: pane).contains(where: { $0.id == selectTabId }),
           bonsplitController.focusedPaneId == pane {
            // Keep selection/focus convergence in the same close transaction to avoid a transient
            // frame where the pane has no selected content.
            bonsplitController.selectTab(selectTabId)
            applyTabSelection(tabId: selectTabId, inPane: pane)
        } else if let focusedPane = bonsplitController.focusedPaneId,
                  let focusedTabId = bonsplitController.selectedTab(inPane: focusedPane)?.id {
            // When closing the last tab in a pane, Bonsplit may focus a different pane and skip
            // emitting didSelectTab. Re-apply the focused selection so sidebar state stays in sync.
            applyTabSelection(tabId: focusedTabId, inPane: focusedPane)
        }

        if bonsplitController.allPaneIds.contains(pane) {
            normalizePinnedTabs(in: pane)
        } else {
            // Closing a pane's last tab removes the pane without didClosePane.
            equalizeSplitsAfterPaneClose()
        }
        scheduleTerminalGeometryReconcile()
        scheduleFocusReconcile()
        postPeerLayoutChange()
    }

    func splitTabBar(_ controller: BonsplitController, didSelectTab tab: Bonsplit.Tab, inPane pane: PaneID) {
        applyTabSelection(tabId: tab.id, inPane: pane)
        if mirrorForwardsLocalActions, let panelId = panelIdFromSurfaceId(tab.id) {
            peerMirror?.forwardActivateTab(panelId: panelId)
        }
        // The proto's WorkspacePane only carries the selected tab's
        // surface_id, so a tab selection change effectively rewrites
        // the pane's surface in the relay client's view.
        postPeerLayoutChange()
        PeerTitlebarAccentController.refresh()
    }

    func splitTabBar(_ controller: BonsplitController, didMoveTab tab: Bonsplit.Tab, fromPane source: PaneID, toPane destination: PaneID) {
        invalidateSidebarBranchDirectoryEntriesCache()
        // Live mirror self-heal: moveTab has NO veto hook, so a user tab
        // drag can mutate the mirrored tree directly. Snap back to the
        // last authoritative layout. Reconciler-driven moves run under
        // isApplyingRemoteLayout and skip this.
        if mirrorForwardsLocalActions {
            peerMirror?.scheduleResync()
        }
#if DEBUG
        let movedPanel = panelIdFromSurfaceId(tab.id)?.uuidString.prefix(5) ?? "unknown"
        dlog(
            "split.moveTab panel=\(movedPanel) " +
            "from=\(source.id.uuidString.prefix(5)) to=\(destination.id.uuidString.prefix(5)) " +
            "sourceTabs=\(controller.tabs(inPane: source).count) destTabs=\(controller.tabs(inPane: destination).count)"
        )
#endif
        if !isApplyingProjectPresentationLayout {
            applyTabSelection(tabId: tab.id, inPane: destination)
        }
        normalizePinnedTabs(in: source)
        normalizePinnedTabs(in: destination)
        scheduleTerminalGeometryReconcile()
        scheduleFocusReconcile()
    }

    func splitTabBar(_ controller: BonsplitController, didReorderTab tab: Bonsplit.Tab, inPane pane: PaneID) {
        invalidateSidebarBranchDirectoryEntriesCache()
    }

    func splitTabBar(_ controller: BonsplitController, didFocusPane pane: PaneID) {
        // When a pane is focused, focus its selected tab's panel
        guard let tab = controller.selectedTab(inPane: pane) else { return }
#if DEBUG
        FocusLogStore.shared.append(
            "Workspace.didFocusPane paneId=\(pane.id.uuidString) tabId=\(tab.id) focusedPane=\(controller.focusedPaneId?.id.uuidString ?? "nil")"
        )
#endif
        applyTabSelection(tabId: tab.id, inPane: pane)

        // Apply window background for terminal
        if let panelId = panelIdFromSurfaceId(tab.id),
           let terminalPanel = panels[panelId] as? TerminalPanel {
            terminalPanel.applyWindowBackgroundIfActive()
        }
        // Titlebar accent follows the focused pane's host (remote pane
        // → host gradient, local pane → none).
        PeerTitlebarAccentController.refresh()
        TeamOrchestrator.shared.scheduleProjectPresentationLayoutSaveIfNeeded(workspace: self)
    }

    func splitTabBar(_ controller: BonsplitController, didClosePane paneId: PaneID) {
        invalidateSidebarBranchDirectoryEntriesCache()
        let closedPanelIds = pendingPaneClosePanelIds.removeValue(forKey: paneId.id) ?? []
        if !closedPanelIds.isEmpty {
            for panelId in closedPanelIds {
                unexposeForClosingPanel(panelId)
                panels[panelId]?.close()
                // Mirror the cleanup applied in didCloseTab (non-detach) and
                // TabManager.closeWorkspace so a single-pane Bonsplit close
                // doesn't leak AutoReplyPoller state or a PtyTapHub strong ref.
                AutoReplyPoller.shared.forget(panelId: panelId)
                PeerHostCoordinator.shared.invalidateTapHub(forSurfaceId: panelId)
                // Clean up TerminalController state for both the bonsplit surface
                // ID and the panel UUID (mirrors didCloseTab lines 349-350).
                if let surfaceTabId = surfaceIdToPanelId.first(where: { $0.value == panelId })?.key {
                    TerminalController.shared.v2CleanupSurface(surfaceTabId.uuid)
                }
                TerminalController.shared.v2CleanupSurface(panelId)
                panels.removeValue(forKey: panelId)
                panelDirectories.removeValue(forKey: panelId)
                panelGitBranches.removeValue(forKey: panelId)
                forgetRemotePaneLocation(panelId: panelId)
                panelTitles.removeValue(forKey: panelId)
                panelCustomTitles.removeValue(forKey: panelId)
                panelProgramStatuses.removeValue(forKey: panelId)
                pinnedPanelIds.remove(panelId)
                manualUnreadPanelIds.remove(panelId)
                panelSubscriptions.removeValue(forKey: panelId)
                surfaceTTYNames.removeValue(forKey: panelId)
                surfaceListeningPorts.removeValue(forKey: panelId)
                PortScanner.shared.unregisterPanel(workspaceId: id, panelId: panelId)
            }

            let closedSet = Set(closedPanelIds)
            surfaceIdToPanelId = surfaceIdToPanelId.filter { !closedSet.contains($0.value) }
            recomputeListeningPorts()

            if let focusedPane = bonsplitController.focusedPaneId,
               let focusedTabId = bonsplitController.selectedTab(inPane: focusedPane)?.id {
                applyTabSelection(tabId: focusedTabId, inPane: focusedPane)
            } else {
                scheduleFocusReconcile()
            }
        }

        equalizeSplitsAfterPaneClose()
        scheduleTerminalGeometryReconcile()
        scheduleFocusReconcile()
        // A mirror reconcile collapses and rebuilds the whole tree; it glows
        // the pane it spawned itself once the rebuild is done.
        if !isApplyingPeerMirrorLayout, let survivor = bonsplitController.focusedPaneId {
            playPaneTransitionGlow(in: survivor, afterSlide: false)
        }
    }

    /// Live mirror: bonsplit-UI splits (tab-bar buttons, drag-to-edge)
    /// forward to the host instead of splitting locally. Programmatic
    /// splits from the reconciler run under isApplyingRemoteLayout and
    /// pass through. No panel exists before this veto on the UI paths,
    /// so nothing leaks.
    func splitTabBar(_ controller: BonsplitController, shouldSplitPane pane: PaneID, orientation: SplitOrientation) -> Bool {
        if mirrorForwardsLocalActions {
            if let tab = controller.selectedTab(inPane: pane),
               let panelId = panelIdFromSurfaceId(tab.id)
            {
                peerMirror?.forwardSplit(panelId: panelId, orientation: orientation)
            }
            return false
        }
        return true
    }

    /// Live mirror: bonsplit-originated tab creation forwards as a
    /// host-side new-tab. The reconciler's newRemoteTerminalTab runs
    /// under isApplyingRemoteLayout and passes through.
    func splitTabBar(_ controller: BonsplitController, shouldCreateTab tab: Bonsplit.Tab, inPane pane: PaneID) -> Bool {
        if mirrorForwardsLocalActions {
            if let selected = controller.selectedTab(inPane: pane),
               let panelId = panelIdFromSurfaceId(selected.id)
            {
                peerMirror?.forwardNewTab(panelId: panelId)
            }
            return false
        }
        return true
    }

    func splitTabBar(_ controller: BonsplitController, shouldClosePane pane: PaneID) -> Bool {
        // Live mirror: forward the pane's selected tab close to the
        // host; the layout push removes the pane when its last surface
        // goes.
        if mirrorForwardsLocalActions {
            if let tab = controller.selectedTab(inPane: pane),
               let panelId = panelIdFromSurfaceId(tab.id)
            {
                peerMirror?.forwardClose(panelId: panelId)
            }
            return false
        }
        // Check if any panel in this pane needs close confirmation
        let tabs = controller.tabs(inPane: pane)
        for tab in tabs {
            if forceCloseTabIds.contains(tab.id) { continue }
            if let panelId = panelIdFromSurfaceId(tab.id),
               let terminalPanel = terminalPanel(for: panelId),
               terminalPanel.needsConfirmClose() {
                pendingPaneClosePanelIds.removeValue(forKey: pane.id)
                return false
            }
        }
        pendingPaneClosePanelIds[pane.id] = tabs.compactMap { panelIdFromSurfaceId($0.id) }
        return true
    }

    func splitTabBar(_ controller: BonsplitController, didSplitPane originalPane: PaneID, newPane: PaneID, orientation: SplitOrientation) {
        invalidateSidebarBranchDirectoryEntriesCache()
        if !isApplyingPeerMirrorLayout {
            playPaneTransitionGlow(in: newPane, afterSlide: true)
        }
#if DEBUG
        let panelKindForTab: (TabID) -> String = { tabId in
            guard let panelId = self.panelIdFromSurfaceId(tabId),
                  let panel = self.panels[panelId] else { return "placeholder" }
            if panel is TerminalPanel { return "terminal" }
            if panel is BrowserPanel { return "browser" }
            return String(describing: type(of: panel))
        }
        let paneKindSummary: (PaneID) -> String = { paneId in
            let tabs = controller.tabs(inPane: paneId)
            guard !tabs.isEmpty else { return "-" }
            return tabs.map { tab in
                String(panelKindForTab(tab.id).prefix(1))
            }.joined(separator: ",")
        }
        let originalSelectedKind = controller.selectedTab(inPane: originalPane).map { panelKindForTab($0.id) } ?? "none"
        let newSelectedKind = controller.selectedTab(inPane: newPane).map { panelKindForTab($0.id) } ?? "none"
        dlog(
            "split.didSplit original=\(originalPane.id.uuidString.prefix(5)) new=\(newPane.id.uuidString.prefix(5)) " +
            "orientation=\(orientation) programmatic=\(isProgrammaticSplit ? 1 : 0) " +
            "originalTabs=\(controller.tabs(inPane: originalPane).count) newTabs=\(controller.tabs(inPane: newPane).count) " +
            "originalSelected=\(originalSelectedKind) newSelected=\(newSelectedKind) " +
            "originalKinds=[\(paneKindSummary(originalPane))] newKinds=[\(paneKindSummary(newPane))]"
        )
#endif
        // Only auto-create a terminal if the split came from bonsplit UI.
        // Programmatic splits via newTerminalSplit() set isProgrammaticSplit and handle their own panels.
        guard !isProgrammaticSplit else {
            normalizePinnedTabs(in: originalPane)
            normalizePinnedTabs(in: newPane)
            scheduleTerminalGeometryReconcile()
            return
        }

        // If the new pane already has a tab, this split moved an existing tab (drag-to-split).
        //
        // In the "drag the only tab to split edge" case, bonsplit inserts a placeholder "Empty"
        // tab in the source pane to avoid leaving it tabless. In term-mesh, this is undesirable:
        // it creates a pane with no real surfaces and leaves an "Empty" tab in the tab bar.
        //
        // Replace placeholder-only source panes with a real terminal surface, then drop the
        // placeholder tabs so the UI stays consistent and pane lists don't contain empties.
        if !controller.tabs(inPane: newPane).isEmpty {
            let originalTabs = controller.tabs(inPane: originalPane)
            let hasRealSurface = originalTabs.contains { panelIdFromSurfaceId($0.id) != nil }
#if DEBUG
            dlog(
                "split.didSplit.drag original=\(originalPane.id.uuidString.prefix(5)) " +
                "new=\(newPane.id.uuidString.prefix(5)) originalTabs=\(originalTabs.count) " +
                "newTabs=\(controller.tabs(inPane: newPane).count) hasRealSurface=\(hasRealSurface ? 1 : 0) " +
                "originalKinds=[\(paneKindSummary(originalPane))] newKinds=[\(paneKindSummary(newPane))]"
            )
#endif
            if !hasRealSurface {
                let placeholderTabs = originalTabs.filter { panelIdFromSurfaceId($0.id) == nil }
#if DEBUG
                dlog(
                    "split.placeholderRepair pane=\(originalPane.id.uuidString.prefix(5)) " +
                    "action=reusePlaceholder placeholderCount=\(placeholderTabs.count)"
                )
#endif
                if let replacementTab = placeholderTabs.first {
                    // Keep the existing placeholder tab identity and replace only the panel mapping.
                    // This avoids an extra create+close tab churn that can transiently render an
                    // empty pane during drag-to-split of a single-tab pane.
                    let inheritedConfig = inheritedTerminalConfig(inPane: originalPane)

                    let replacementPanel = TerminalPanel(
                        workspaceId: id,
                        context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
                        configTemplate: inheritedConfig,
                        portOrdinal: portOrdinal
                    )
                    panels[replacementPanel.id] = replacementPanel
                    panelTitles[replacementPanel.id] = replacementPanel.displayTitle
                    seedTerminalInheritanceFontPoints(panelId: replacementPanel.id, configTemplate: inheritedConfig)
                    surfaceIdToPanelId[replacementTab.id] = replacementPanel.id

                    bonsplitController.updateTab(
                        replacementTab.id,
                        title: replacementPanel.displayTitle,
                        icon: .some(replacementPanel.displayIcon),
                        iconImageData: .some(nil),
                        kind: .some(SurfaceKind.terminal),
                        hasCustomTitle: false,
                        isDirty: replacementPanel.isDirty,
                        showsNotificationBadge: false,
                        isLoading: false,
                        isPinned: false
                    )

                    for extraPlaceholder in placeholderTabs.dropFirst() {
                        bonsplitController.closeTab(extraPlaceholder.id)
                    }
                } else {
#if DEBUG
                    dlog(
                        "split.placeholderRepair pane=\(originalPane.id.uuidString.prefix(5)) " +
                        "fallback=createTerminalAndDropPlaceholders"
                    )
#endif
                    _ = newTerminalSurface(inPane: originalPane, focus: false)
                    for tab in controller.tabs(inPane: originalPane) {
                        if panelIdFromSurfaceId(tab.id) == nil {
                            bonsplitController.closeTab(tab.id)
                        }
                    }
                }
            }
            normalizePinnedTabs(in: originalPane)
            normalizePinnedTabs(in: newPane)
            scheduleTerminalGeometryReconcile()
            return
        }

        // Get the focused terminal in the original pane to inherit config from
        guard let sourceTabId = controller.selectedTab(inPane: originalPane)?.id,
              let sourcePanelId = panelIdFromSurfaceId(sourceTabId),
              terminalPanel(for: sourcePanelId) != nil else { return }

#if DEBUG
        dlog(
            "split.didSplit.autoCreate pane=\(newPane.id.uuidString.prefix(5)) " +
            "fromPane=\(originalPane.id.uuidString.prefix(5)) sourcePanel=\(sourcePanelId.uuidString.prefix(5))"
        )
#endif

        let inheritedConfig = inheritedTerminalConfig(
            preferredPanelId: sourcePanelId,
            inPane: originalPane
        )

        let daemonWait = DaemonOwnedPanes.applies(to: self) ? DaemonOwnedPanes.PaneWait.forNewShell() : nil
        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: inheritedConfig,
            portOrdinal: portOrdinal,
            command: daemonWait?.command,
            environment: daemonWait?.environment ?? [:],
            manualIO: daemonWait?.manualIO
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        guard let newTabId = bonsplitController.createTab(
            title: newPanel.displayTitle,
            icon: newPanel.displayIcon,
            kind: SurfaceKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false,
            inPane: newPane
        ) else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            terminalInheritanceFontPointsByPanelId.removeValue(forKey: newPanel.id)
            return
        }

        surfaceIdToPanelId[newTabId] = newPanel.id
        normalizePinnedTabs(in: newPane)
        if let daemonWait {
            DaemonOwnedPanes.fill(
                newPanel,
                startingIn: DaemonOwnedPanes.startDirectory(in: self, nextTo: sourcePanelId),
                nextTo: DaemonOwnedPanes.directorySource(in: self, nextTo: sourcePanelId),
                wait: daemonWait,
                in: self
            )
        }
#if DEBUG
        dlog(
            "split.didSplit.autoCreate.done pane=\(newPane.id.uuidString.prefix(5)) " +
            "panel=\(newPanel.id.uuidString.prefix(5))"
        )
#endif

        // `createTab` selects the new tab but does not emit didSelectTab; schedule an explicit
        // selection so our focus/unfocus logic runs after this delegate callback returns.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.bonsplitController.focusedPaneId == newPane {
                self.bonsplitController.selectTab(newTabId)
            }
            self.scheduleTerminalGeometryReconcile()
            self.scheduleFocusReconcile()
        }
    }

    func splitTabBar(_ controller: BonsplitController, didRequestNewTab kind: String, inPane pane: PaneID) {
        switch kind {
        case "browser":
            _ = newBrowserSurface(inPane: pane)
        default:
            if DaemonOwnedPanes.applies(to: self) {
                DaemonOwnedPanes.openTab(in: self, pane: pane)
            } else {
                _ = newTerminalSurface(inPane: pane)
            }
        }
    }

    func splitTabBar(_ controller: BonsplitController, didRequestTabContextAction action: TabContextAction, for tab: Bonsplit.Tab, inPane pane: PaneID) {
        switch action {
        case .rename:
            promptRenamePanel(tabId: tab.id)
        case .clearName:
            guard let panelId = panelIdFromSurfaceId(tab.id) else { return }
            setPanelCustomTitle(panelId: panelId, title: nil)
        case .closeToLeft:
            closeTabs(tabIdsToLeft(of: tab.id, inPane: pane))
        case .closeToRight:
            closeTabs(tabIdsToRight(of: tab.id, inPane: pane))
        case .closeOthers:
            closeTabs(tabIdsToCloseOthers(of: tab.id, inPane: pane))
        case .newTerminalToRight:
            createTerminalToRight(of: tab.id, inPane: pane)
        case .newBrowserToRight:
            createBrowserToRight(of: tab.id, inPane: pane)
        case .reload:
            guard let panelId = panelIdFromSurfaceId(tab.id),
                  let browser = browserPanel(for: panelId) else { return }
            browser.reload()
        case .duplicate:
            duplicateBrowserToRight(anchorTabId: tab.id, inPane: pane)
        case .togglePin:
            guard let panelId = panelIdFromSurfaceId(tab.id) else { return }
            let shouldPin = !pinnedPanelIds.contains(panelId)
            setPanelPinned(panelId: panelId, pinned: shouldPin)
        case .markAsUnread:
            guard let panelId = panelIdFromSurfaceId(tab.id) else { return }
            markPanelUnread(panelId)
        case .toggleZoom:
            // Route through Workspace.togglePaneZoom so portal visibility for
            // non-zoomed terminals is handled; it toggles the focused pane, so
            // focus the requesting pane first.
            bonsplitController.focusPane(pane)
            togglePaneZoom()
        case .move, .moveToLeftPane, .moveToRightPane, .markAsRead:
            break
        }
    }

    func splitTabBar(_ controller: BonsplitController, didChangeGeometry snapshot: LayoutSnapshot) {
        _ = snapshot
        // Geometry changes are already reflected in the existing portal
        // hierarchy. Bumping every panel's reattach token here invalidates the
        // SwiftUI graph, which can produce another geometry callback and turn
        // host+relay size arbitration into a CPU-heavy feedback loop.
        scheduleTerminalGeometryReconcile(reattachViews: false)
        scheduleFocusReconcile()
        postPeerLayoutChange()
        // Live mirror: a user divider drag surfaces here — diff the
        // current tree's ratios against the last host layout and
        // forward the changed splits (debounced). Reconciler-driven
        // geometry runs under isApplyingRemoteLayout / fromExternal and
        // never reaches the forward.
        if mirrorForwardsLocalActions {
            peerMirror?.handleLocalGeometryChange()
        }
        TeamOrchestrator.shared.scheduleProjectPresentationLayoutSaveIfNeeded(workspace: self)
    }

    /// Notify any peer-federation observers (PeerServer broadcast) so
    /// attached clients can patch their NSSplitView trees in place
    /// instead of going stale or needing a reconnect. Called from
    /// every bonsplit delegate event that can change what a relay
    /// client should render: split tree changes, tab selection, tab
    /// close.
    ///
    /// Not `fileprivate`: `TabManager.closeWorkspace`'s last-tab
    /// self-heal branch also calls this directly on a just-created
    /// replacement workspace — that workspace's own bonsplit delegate
    /// callbacks never fire during `Workspace.init()` (the delegate is
    /// wired up after `self` exists), so without an explicit call here
    /// a self-healed workspace would never announce itself to already
    /// attached peers.
    func postPeerLayoutChange() {
        NotificationCenter.default.post(
            name: .peerWorkspaceLayoutDidChange,
            object: nil,
            userInfo: ["workspaceID": self.id]
        )
    }

    // No post-close polling refresh loop: we rely on view invariants and Ghostty's wakeups.
}
