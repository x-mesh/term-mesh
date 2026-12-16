import AppKit
import Bonsplit
import Foundation

enum TabTearOffDecision: Equatable {
    case refuse(reason: String)
    /// The only surface of the only workspace: every window keeps one, so nothing moves.
    case noop
    case copyViewer
    case moveWorkspace
    case moveSurface
}

enum TabTearOffPolicy {
    static func decide(
        isMirrorWorkspace: Bool,
        isRelayViewer: Bool,
        surfaceCountInWorkspace: Int,
        workspaceCountInWindow: Int
    ) -> TabTearOffDecision {
        if isMirrorWorkspace {
            return .refuse(reason: "mirror workspace tabs cannot leave their workspace")
        }
        if isRelayViewer {
            return .copyViewer
        }
        if surfaceCountInWorkspace <= 1 {
            return workspaceCountInWindow <= 1 ? .noop : .moveWorkspace
        }
        return .moveSurface
    }

    /// The main window a drop lands in. `topmost` is the window at the drop point,
    /// nil when it belongs to another app; a sheet or child window over a main
    /// window belongs to that window. Generic so tests need no real NSWindow.
    static func dropTargetMainWindow<Window: AnyObject>(
        topmost: Window?,
        parent: (Window) -> Window?,
        isMainWindow: (Window) -> Bool
    ) -> Window? {
        var window = topmost
        while let current = window, let next = parent(current) {
            window = next
        }
        return window.flatMap { isMainWindow($0) ? $0 : nil }
    }

    /// Frame edges count as inside: a drop exactly on a window border is not a tear-off.
    static func isOutsideAllWindows(point: NSPoint, windowFrames: [NSRect]) -> Bool {
        !windowFrames.contains { frame in
            point.x >= frame.minX && point.x <= frame.maxX
                && point.y >= frame.minY && point.y <= frame.maxY
        }
    }

    /// What the drag image says once the pointer is outside every window.
    static func dragBadge(for decision: TabTearOffDecision) -> TabTearOffBadge {
        switch decision {
        case .refuse:
            return TabTearOffBadge(text: LanguageSettings.localized("Can't Open in a New Window"), systemImage: "nosign")
        case .noop:
            return TabTearOffBadge(text: LanguageSettings.localized("Can't Move a Window's Last Workspace"), systemImage: "nosign")
        case .copyViewer, .moveWorkspace, .moveSurface:
            return TabTearOffBadge(text: LanguageSettings.localized("Open in New Window"), systemImage: "macwindow.badge.plus")
        }
    }

    /// Top-left of a window of `size` at `point`, kept inside `visibleFrame`.
    static func windowFrame(size: NSSize, topLeft point: NSPoint, visibleFrame: NSRect) -> NSRect {
        let width = min(size.width, visibleFrame.width)
        let height = min(size.height, visibleFrame.height)
        let x = min(max(point.x, visibleFrame.minX), visibleFrame.maxX - width)
        let top = min(max(point.y, visibleFrame.minY + height), visibleFrame.maxY)
        return NSRect(x: x, y: top - height, width: width, height: height)
    }
}

struct TabTearOffBadge: Equatable {
    let text: String
    let systemImage: String
}

struct TabTearOffResult: Equatable {
    enum Outcome: String {
        case refused
        case noop
        case movedSurface = "moved_surface"
        case movedWorkspace = "moved_workspace"
        case viewerCopyStarted = "viewer_copy_started"
    }

    var outcome: Outcome
    var reason: String?
    var windowId: UUID?
    var workspaceId: UUID?

    static func refused(_ reason: String) -> TabTearOffResult {
        TabTearOffResult(outcome: .refused, reason: reason)
    }
}

extension AppDelegate {
    @MainActor
    func isOutsideAllAppWindows(_ screenPoint: NSPoint) -> Bool {
        TabTearOffPolicy.isOutsideAllWindows(
            point: screenPoint,
            windowFrames: NSApp.windows.filter(\.isVisible).map(\.frame)
        )
    }

    /// Opens one more viewer of a relay panel's host surface in a new window and
    /// leaves the panel where it is. Unlike `tearOffSurface` this is allowed for
    /// a mirror workspace's panel (a sidebar pane row): a copy never changes the
    /// mirror's host-owned layout.
    @MainActor
    func tearOffViewerCopy(panelId: UUID, dropPoint: NSPoint?) -> TabTearOffResult {
        guard let source = locateSurface(surfaceId: panelId),
              let sourceWorkspace = source.tabManager.tabs.first(where: { $0.id == source.workspaceId }),
              let session = (sourceWorkspace.panels[panelId] as? TerminalPanel)?.peerPaneSession else {
            return .refused("relay viewer not found")
        }
        tearOffViewerCopy(
            of: session,
            sourcePanelId: panelId,
            sourceWorkspace: sourceWorkspace,
            sourceFrame: mainWindow(for: source.windowId)?.frame,
            dropPoint: dropPoint
        )
        return TabTearOffResult(outcome: .viewerCopyStarted)
    }

    /// Finishes a sidebar workspace-row drag that no drop target accepted.
    /// Outside every window it opens a new window; over another main window
    /// (its terminal area, which takes no sidebar drop) it moves the workspace
    /// into that window, as a drop on that window's sidebar would.
    @MainActor
    func finishUnacceptedWorkspaceDrag(workspaceId: UUID, dropPoint: NSPoint) -> TabTearOffResult {
        if isOutsideAllAppWindows(dropPoint) {
            return tearOffWorkspace(workspaceId: workspaceId, dropPoint: dropPoint)
        }
        return moveWorkspace(workspaceId: workspaceId, toWindowAt: dropPoint)
    }

    @MainActor
    func moveWorkspace(workspaceId: UUID, toWindowAt screenPoint: NSPoint) -> TabTearOffResult {
        let topmost = NSApp.window(withWindowNumber: NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0))
        let target = TabTearOffPolicy.dropTargetMainWindow(
            topmost: topmost,
            parent: { $0.sheetParent ?? $0.parent },
            isMainWindow: { self.mainWindowContexts[ObjectIdentifier($0)] != nil }
        ).flatMap { mainWindowContexts[ObjectIdentifier($0)] }
        return Self.moveWorkspace(
            workspaceId,
            from: tabManagerFor(tabId: workspaceId),
            toWindow: target.map { ($0.windowId, $0.tabManager) }
        )
    }

    /// The state-changing part of `moveWorkspace(workspaceId:toWindowAt:)`, with
    /// the windows already resolved so it can be tested without a drag session.
    @MainActor
    static func moveWorkspace(
        _ workspaceId: UUID,
        from source: TabManager?,
        toWindow destination: (windowId: UUID, tabManager: TabManager)?
    ) -> TabTearOffResult {
        guard let destination else { return .refused("no main window at drop point") }
        guard let source else { return .refused("workspace not found") }
        guard source !== destination.tabManager else { return TabTearOffResult(outcome: .noop) }
        guard SidebarWorkspaceWindowMover.move(tabId: workspaceId, from: source, to: destination.tabManager) else {
            return .refused("failed to move workspace")
        }
        return TabTearOffResult(outcome: .movedWorkspace, windowId: destination.windowId, workspaceId: workspaceId)
    }

    /// Moves a whole workspace (a local or remote sidebar row) into a new
    /// window. The only workspace of a window stays: every window keeps one.
    @MainActor
    func tearOffWorkspace(workspaceId: UUID, dropPoint: NSPoint?) -> TabTearOffResult {
        guard let manager = tabManagerFor(tabId: workspaceId),
              let workspace = manager.tabs.first(where: { $0.id == workspaceId }) else {
            return .refused("workspace not found")
        }
        guard manager.tabs.count > 1 else { return TabTearOffResult(outcome: .noop) }
        return tearOffWorkspace(
            workspace,
            from: manager,
            sourceFrame: windowId(for: manager).flatMap { mainWindow(for: $0) }?.frame,
            dropPoint: dropPoint,
            focus: true
        )
    }

    /// What tearing `panelId` off would do, for the drag image; nil when the panel is gone.
    @MainActor
    func tearOffDecision(panelId: UUID) -> TabTearOffDecision? {
        guard let source = locateSurface(surfaceId: panelId),
              let sourceWorkspace = source.tabManager.tabs.first(where: { $0.id == source.workspaceId }),
              let panel = sourceWorkspace.panels[panelId] else { return nil }
        return TabTearOffPolicy.decide(
            isMirrorWorkspace: sourceWorkspace.mirrorForwardsLocalActions,
            isRelayViewer: (panel as? TerminalPanel)?.copyableRelaySession != nil,
            surfaceCountInWorkspace: sourceWorkspace.panels.count,
            workspaceCountInWindow: source.tabManager.tabs.count
        )
    }

    @MainActor
    func tearOffSurface(panelId: UUID, dropPoint: NSPoint?, focus: Bool) -> TabTearOffResult {
        guard let source = locateSurface(surfaceId: panelId),
              let sourceWorkspace = source.tabManager.tabs.first(where: { $0.id == source.workspaceId }),
              let panel = sourceWorkspace.panels[panelId],
              let decision = tearOffDecision(panelId: panelId) else {
            return .refused("surface not found")
        }
#if DEBUG
        dlog("tearOff.decide panel=\(panelId.uuidString.prefix(5)) decision=\(decision)")
#endif
        let sourceFrame = mainWindow(for: source.windowId)?.frame

        switch decision {
        case .refuse(let reason):
            return .refused(reason)
        case .noop:
            return TabTearOffResult(outcome: .noop)
        case .copyViewer:
            guard let sourceSession = (panel as? TerminalPanel)?.copyableRelaySession else {
                return .refused("relay viewer has no session")
            }
            tearOffViewerCopy(
                of: sourceSession,
                sourcePanelId: panelId,
                sourceWorkspace: sourceWorkspace,
                sourceFrame: sourceFrame,
                dropPoint: dropPoint
            )
            return TabTearOffResult(outcome: .viewerCopyStarted)
        case .moveWorkspace:
            return tearOffWorkspace(
                sourceWorkspace,
                from: source.tabManager,
                sourceFrame: sourceFrame,
                dropPoint: dropPoint,
                focus: focus
            )
        case .moveSurface:
            return tearOffPanel(
                panelId,
                from: sourceWorkspace,
                sourceFrame: sourceFrame,
                dropPoint: dropPoint,
                focus: focus
            )
        }
    }

    @MainActor
    private func tearOffPanel(
        _ panelId: UUID,
        from sourceWorkspace: Workspace,
        sourceFrame: NSRect?,
        dropPoint: NSPoint?,
        focus: Bool
    ) -> TabTearOffResult {
        let sourcePane = sourceWorkspace.paneId(forPanelId: panelId)
        let sourceIndex = sourceWorkspace.indexInPane(forPanelId: panelId)
        guard let transfer = sourceWorkspace.detachSurface(panelId: panelId) else {
            return .refused("failed to detach surface")
        }

        let windowId = createTearOffWindow(sourceFrame: sourceFrame, dropPoint: dropPoint)
        guard let destination = tabManagerFor(windowId: windowId),
              let placeholderWorkspace = destination.tabs.first,
              let destinationPane = placeholderWorkspace.bonsplitController.focusedPaneId
                ?? placeholderWorkspace.bonsplitController.allPaneIds.first else {
            reattach(transfer, to: sourceWorkspace, pane: sourcePane, index: sourceIndex, focus: focus)
            _ = closeMainWindow(windowId: windowId)
            return .refused("new window has no pane")
        }

        let placeholderPanelIds = Set(placeholderWorkspace.panels.keys)
        guard placeholderWorkspace.attachDetachedSurface(transfer, inPane: destinationPane, focus: true) != nil else {
            reattach(transfer, to: sourceWorkspace, pane: sourcePane, index: sourceIndex, focus: focus)
            _ = closeMainWindow(windowId: windowId)
            return .refused("failed to attach surface to the new window")
        }

        for placeholderId in placeholderPanelIds {
            // The move already succeeded; a leftover shell is visible to the user, not lost work.
            let closed = placeholderWorkspace.closePanel(placeholderId, force: true)
#if DEBUG
            if !closed { dlog("tearOff.placeholderCloseFailed panel=\(placeholderId.uuidString.prefix(5))") }
#endif
        }

        return TabTearOffResult(
            outcome: .movedSurface,
            windowId: windowId,
            workspaceId: placeholderWorkspace.id
        )
    }

    /// A relay viewer shows a host-owned surface, so tearing it off opens one more
    /// viewer in a new window and leaves the original in place, as a drop into
    /// another workspace does. The window is created only after the attach succeeds.
    @MainActor
    private func tearOffViewerCopy(
        of sourceSession: PeerPaneSession,
        sourcePanelId: UUID,
        sourceWorkspace: Workspace,
        sourceFrame: NSRect?,
        dropPoint: NSPoint?
    ) {
        Task { @MainActor [weak self, weak sourceWorkspace] in
            let session: PeerPaneSession
            do {
                session = try await PeerPaneSession.attach(
                    lease: sourceSession.lease,
                    surface: sourceSession.originSurface,
                    title: sourceSession.surfaceTitle,
                    spec: sourceSession.originSpec,
                    manualIO: sourceSession.copyUsesManualIO
                )
            } catch {
                RemoteWorkLog.info("Remote pane tear-off failed: \(error.localizedDescription)")
                return
            }
            guard let self, let sourceWorkspace, sourceWorkspace.panels[sourcePanelId] != nil else {
                session.teardown()
                RemoteWorkLog.info("Remote pane tear-off dropped because the source tab closed during attach.")
                return
            }

            let windowId = self.createTearOffWindow(sourceFrame: sourceFrame, dropPoint: dropPoint)
            guard let destination = self.tabManagerFor(windowId: windowId),
                  let workspace = destination.tabs.first,
                  let pane = workspace.bonsplitController.focusedPaneId
                    ?? workspace.bonsplitController.allPaneIds.first else {
                session.teardown()
                _ = self.closeMainWindow(windowId: windowId)
                RemoteWorkLog.info("Remote pane tear-off failed because the new window has no pane.")
                return
            }

            let placeholderPanelIds = Set(workspace.panels.keys)
            guard Workspace.finalizeExternalRemotePaneDrop(
                isDestinationWritable: !workspace.mirrorForwardsLocalActions,
                place: {
                    workspace.placeExternalRemotePane(
                        session: session,
                        destination: .insert(targetPane: pane, targetIndex: nil)
                    )
                },
                teardown: { session.teardown() }
            ) else {
                _ = self.closeMainWindow(windowId: windowId)
                RemoteWorkLog.info("Remote pane tear-off failed to place the viewer.")
                return
            }
            for placeholderId in placeholderPanelIds {
                let closed = workspace.closePanel(placeholderId, force: true)
#if DEBUG
                if !closed { dlog("tearOff.placeholderCloseFailed panel=\(placeholderId.uuidString.prefix(5))") }
#endif
            }
        }
    }

    @MainActor
    private func tearOffWorkspace(
        _ workspace: Workspace,
        from sourceManager: TabManager,
        sourceFrame: NSRect?,
        dropPoint: NSPoint?,
        focus: Bool
    ) -> TabTearOffResult {
        let sourceIndex = sourceManager.tabs.firstIndex(where: { $0.id == workspace.id })
        guard let detached = sourceManager.detachWorkspace(tabId: workspace.id) else {
            return .refused("failed to detach workspace")
        }

        let windowId = createTearOffWindow(sourceFrame: sourceFrame, dropPoint: dropPoint)
        guard let destination = tabManagerFor(windowId: windowId) else {
            sourceManager.attachWorkspace(detached, at: sourceIndex, select: focus)
            _ = closeMainWindow(windowId: windowId)
            return .refused("new window has no tab manager")
        }

        let placeholders = destination.tabs
        destination.attachWorkspace(detached, select: true)
        for placeholder in placeholders {
            destination.closeWorkspace(placeholder)
        }

        return TabTearOffResult(
            outcome: .movedWorkspace,
            windowId: windowId,
            workspaceId: detached.id
        )
    }

    @MainActor
    private func reattach(
        _ transfer: Workspace.DetachedSurfaceTransfer,
        to workspace: Workspace,
        pane: PaneID?,
        index: Int?,
        focus: Bool
    ) {
        let rollbackPane = pane.flatMap { sp in workspace.bonsplitController.allPaneIds.first(where: { $0 == sp }) }
            ?? workspace.bonsplitController.focusedPaneId
            ?? workspace.bonsplitController.allPaneIds.first
        guard let rollbackPane,
              workspace.attachDetachedSurface(transfer, inPane: rollbackPane, atIndex: index, focus: focus) != nil else {
#if DEBUG
            dlog("tearOff.rollbackFailed panel=\(transfer.panelId.uuidString.prefix(5))")
#endif
            return
        }
    }

    @MainActor
    private func createTearOffWindow(sourceFrame: NSRect?, dropPoint: NSPoint?) -> UUID {
        let windowId = createMainWindow()
        guard let window = mainWindow(for: windowId) else { return windowId }
        let size = sourceFrame?.size ?? window.frame.size
        if let dropPoint,
           let screen = NSScreen.screens.first(where: { NSMouseInRect(dropPoint, $0.frame, false) }) ?? NSScreen.main {
            window.setFrame(
                TabTearOffPolicy.windowFrame(size: size, topLeft: dropPoint, visibleFrame: screen.visibleFrame),
                display: true
            )
        } else {
            window.setContentSize(window.contentRect(forFrameRect: NSRect(origin: .zero, size: size)).size)
            window.center()
        }
        return windowId
    }
}
