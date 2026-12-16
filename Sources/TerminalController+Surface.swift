import AppKit
import Foundation
import Bonsplit
import WebKit

/// Timeout for v2MainExec calls in surface.send_text.
/// Raised from 2.0 s to 5.0 s so that 10+ simultaneous agent sends don't time out
/// while waiting for the GCD main queue to drain.
private let kSendTextMainExecTimeout: TimeInterval = 5.0

extension TerminalController {
    // MARK: - V2 Surface Methods

    func v2ResolveWorkspace(params: [String: Any], tabManager: TabManager) -> Workspace? {
        if let wsId = v2UUID(params, "workspace_id") {
            return tabManager.tabs.first(where: { $0.id == wsId })
        }
        if let surfaceId = v2UUID(params, "surface_id") ?? v2UUID(params, "tab_id") {
            return tabManager.tabs.first(where: { $0.panels[surfaceId] != nil })
        }
        guard let wsId = tabManager.selectedTabId else { return nil }
        return tabManager.tabs.first(where: { $0.id == wsId })
    }

    func v2SurfaceList(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var payload: [String: Any]?
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else { return }

            // Map panel_id -> pane_id and index/selection within that pane.
            var paneByPanelId: [UUID: UUID] = [:]
            var indexInPaneByPanelId: [UUID: Int] = [:]
            var selectedInPaneByPanelId: [UUID: Bool] = [:]
            for paneId in ws.bonsplitController.allPaneIds {
                let tabs = ws.bonsplitController.tabs(inPane: paneId)
                let selected = ws.bonsplitController.selectedTab(inPane: paneId)
                for (idx, tab) in tabs.enumerated() {
                    guard let panelId = ws.panelIdFromSurfaceId(tab.id) else { continue }
                    paneByPanelId[panelId] = paneId.id
                    indexInPaneByPanelId[panelId] = idx
                    selectedInPaneByPanelId[panelId] = (tab.id == selected?.id)
                }
            }

            let focusedSurfaceId = ws.focusedPanelId
            let panels = self.orderedPanels(in: ws)
            let surfaces: [[String: Any]] = panels.enumerated().map { index, panel in
                let paneUUID = paneByPanelId[panel.id]
                let item: [String: Any] = [
                    "id": panel.id.uuidString,
                    "ref": self.v2Ref(kind: .surface, uuid: panel.id),
                    "index": index,
                    "type": panel.panelType.rawValue,
                    "title": ws.panelTitle(panelId: panel.id) ?? panel.displayTitle,
                    "focused": panel.id == focusedSurfaceId,
                    "pane_id": self.v2OrNull(paneUUID?.uuidString),
                    "pane_ref": self.v2Ref(kind: .pane, uuid: paneUUID),
                    "index_in_pane": self.v2OrNull(indexInPaneByPanelId[panel.id]),
                    "selected_in_pane": self.v2OrNull(selectedInPaneByPanelId[panel.id]),
                    "directory": self.v2OrNull(ws.panelDirectories[panel.id])
                ]
                return item
            }

            payload = [
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "surfaces": surfaces
            ]
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }

        guard let payload else {
            return .err(code: "not_found", message: "Workspace not found", data: nil)
        }
        var out = payload
        let windowId = v2ResolveWindowId(tabManager: tabManager)
        out["window_id"] = v2OrNull(windowId?.uuidString)
        out["window_ref"] = v2Ref(kind: .window, uuid: windowId)
        return .ok(out)
    }

    func v2SurfaceCurrent(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var payload: [String: Any]?
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else { return }

            // Focus can be transiently nil during startup/reparenting; fall back to first
            // ordered panel so callers always get a usable current surface.
            let surfaceId = ws.focusedPanelId ?? self.orderedPanels(in: ws).first?.id
            let paneId = surfaceId.flatMap { ws.paneId(forPanelId: $0)?.id }
            let windowId = self.v2ResolveWindowId(tabManager: tabManager)

            payload = [
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": self.v2OrNull(paneId?.uuidString),
                "pane_ref": self.v2Ref(kind: .pane, uuid: paneId),
                "surface_id": self.v2OrNull(surfaceId?.uuidString),
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId),
                "surface_type": self.v2OrNull(surfaceId.flatMap { ws.panels[$0]?.panelType.rawValue })
            ]
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }

        guard let payload else {
            return .err(code: "not_found", message: "Workspace not found", data: nil)
        }
        return .ok(payload)
    }

    func v2SurfaceFocus(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid surface_id", data: nil)
        }

        var result: V2CallResult = .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }

            self.v2MaybeFocusWindow(for: tabManager)
            self.v2MaybeSelectWorkspace(tabManager, workspace: ws)

            guard ws.panels[surfaceId] != nil else {
                result = .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
                return
            }

            ws.focusPanel(surfaceId)
            result = .ok(["workspace_id": ws.id.uuidString, "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId), "window_id": self.v2OrNull(self.v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": self.v2Ref(kind: .window, uuid: self.v2ResolveWindowId(tabManager: tabManager))])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

    func v2SurfaceSplit(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let directionStr = v2String(params, "direction"),
              let direction = parseSplitDirection(directionStr) else {
            return .err(code: "invalid_params", message: "Missing or invalid direction (left|right|up|down)", data: nil)
        }
        let panelType = v2PanelType(params, "type") ?? .terminal
        let urlStr = v2String(params, "url")
        let url = urlStr.flatMap { URL(string: $0) }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to create split", data: nil)
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            self.v2MaybeFocusWindow(for: tabManager)
            self.v2MaybeSelectWorkspace(tabManager, workspace: ws)

            let targetSurfaceId: UUID? = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let targetSurfaceId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }
            guard ws.panels[targetSurfaceId] != nil else {
                result = .err(code: "not_found", message: "Surface not found", data: ["surface_id": targetSurfaceId.uuidString])
                return
            }

            // Branch on panel type: browser splits use newBrowserSplit, terminal uses DaemonOwnedPanes.terminalSplit.
            let newIdOpt: UUID?
            if panelType == .browser {
                newIdOpt = ws.newBrowserSplit(
                    from: targetSurfaceId,
                    orientation: direction.orientation,
                    insertFirst: direction.insertFirst,
                    url: url,
                    focus: self.v2FocusAllowed()
                )?.id
            } else {
                newIdOpt = DaemonOwnedPanes.terminalSplit(
                    in: ws,
                    from: targetSurfaceId,
                    orientation: direction.orientation,
                    insertFirst: direction.insertFirst,
                    focus: self.v2FocusAllowed()
                )?.id
            }
            if let newId = newIdOpt {
                let paneUUID = ws.paneId(forPanelId: newId)?.id
                let windowId = self.v2ResolveWindowId(tabManager: tabManager)
                result = .ok([
                    "window_id": self.v2OrNull(windowId?.uuidString),
                    "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                    "workspace_id": ws.id.uuidString,
                    "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                    "pane_id": self.v2OrNull(paneUUID?.uuidString),
                    "pane_ref": self.v2Ref(kind: .pane, uuid: paneUUID),
                    "surface_id": newId.uuidString,
                    "surface_ref": self.v2Ref(kind: .surface, uuid: newId),
                    "type": self.v2OrNull(ws.panels[newId]?.panelType.rawValue)
                ])
            } else {
                result = .err(code: "internal_error", message: "Failed to create split", data: nil)
            }
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }
    func v2SurfaceCreate(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        let panelType = v2PanelType(params, "type") ?? .terminal
        let urlStr = v2String(params, "url")
        let url = urlStr.flatMap { URL(string: $0) }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to create surface", data: nil)
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            self.v2MaybeFocusWindow(for: tabManager)
            self.v2MaybeSelectWorkspace(tabManager, workspace: ws)

            let paneUUID = self.v2UUID(params, "pane_id")
            let paneId: PaneID? = {
                if let paneUUID {
                    return ws.bonsplitController.allPaneIds.first(where: { $0.id == paneUUID })
                }
                return ws.bonsplitController.focusedPaneId
            }()

            guard let paneId else {
                result = .err(code: "not_found", message: "Pane not found", data: nil)
                return
            }

            let newPanelId: UUID?
            if panelType == .browser {
                newPanelId = ws.newBrowserSurface(inPane: paneId, url: url, focus: self.v2FocusAllowed())?.id
            } else {
                newPanelId = DaemonOwnedPanes.terminalTab(in: ws, pane: paneId, focus: self.v2FocusAllowed())?.id
            }

            guard let newPanelId else {
                result = .err(code: "internal_error", message: "Failed to create surface", data: nil)
                return
            }

            let windowId = self.v2ResolveWindowId(tabManager: tabManager)
            result = .ok([
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": paneId.id.uuidString,
                "pane_ref": self.v2Ref(kind: .pane, uuid: paneId.id),
                "surface_id": newPanelId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: newPanelId),
                "type": panelType.rawValue
            ])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

    func v2SurfaceClose(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        let closePane = (params["close_pane"] as? Bool) ?? false

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to close surface", data: nil)
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }

            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }

            guard ws.panels[surfaceId] != nil else {
                result = .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
                return
            }

            if ws.panels.count <= 1 {
                result = .err(code: "invalid_state", message: "Cannot close the last surface", data: nil)
                return
            }

            // Socket API must be non-interactive: bypass close-confirmation gating.
            if closePane, let paneId = ws.paneId(forPanelId: surfaceId) {
                // Close all surfaces in this pane so the pane itself collapses.
                let tabsInPane = ws.bonsplitController.tabs(inPane: paneId)
                for tab in tabsInPane {
                    if let pid = ws.panelIdFromSurfaceId(tab.id) {
                        _ = ws.closePanel(pid, force: true)
                    }
                }
            } else {
                _ = ws.closePanel(surfaceId, force: true)
            }
            result = .ok(["workspace_id": ws.id.uuidString, "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId), "window_id": self.v2OrNull(self.v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": self.v2Ref(kind: .window, uuid: self.v2ResolveWindowId(tabManager: tabManager))])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

    func v2SurfaceDragToSplit(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid surface_id", data: nil)
        }
        guard let directionStr = v2String(params, "direction"),
              let direction = parseSplitDirection(directionStr) else {
            return .err(code: "invalid_params", message: "Missing or invalid direction (left|right|up|down)", data: nil)
        }

        let orientation: SplitOrientation = direction.isHorizontal ? .horizontal : .vertical
        let insertFirst = (direction == .left || direction == .up)

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to move surface", data: nil)
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            guard let bonsplitTabId = ws.surfaceIdFromPanelId(surfaceId) else {
                result = .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
                return
            }
            guard let newPaneId = ws.bonsplitController.splitPane(
                orientation: orientation,
                movingTab: bonsplitTabId,
                insertFirst: insertFirst
            ) else {
                result = .err(code: "internal_error", message: "Failed to split pane", data: nil)
                return
            }
            let windowId = self.v2ResolveWindowId(tabManager: tabManager)
            result = .ok([
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId),
                "pane_id": newPaneId.id.uuidString,
                "pane_ref": self.v2Ref(kind: .pane, uuid: newPaneId.id)
            ])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

    func v2SurfaceMove(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid surface_id", data: nil)
        }

        let requestedPaneUUID = v2UUID(params, "pane_id")
        let requestedWorkspaceUUID = v2UUID(params, "workspace_id")
        let requestedWindowUUID = v2UUID(params, "window_id")
        let beforeSurfaceId = v2UUID(params, "before_surface_id")
        let afterSurfaceId = v2UUID(params, "after_surface_id")
        let explicitIndex = v2Int(params, "index")
        let focus = v2FocusAllowed(requested: v2Bool(params, "focus") ?? true)

        let anchorCount = (beforeSurfaceId != nil ? 1 : 0) + (afterSurfaceId != nil ? 1 : 0)
        if anchorCount > 1 {
            return .err(code: "invalid_params", message: "Specify at most one of before_surface_id or after_surface_id", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to move surface", data: nil)
        let completed = v2MainExec(timeout: 5) {
            guard let app = AppDelegate.shared else {
                result = .err(code: "unavailable", message: "AppDelegate not available", data: nil)
                return
            }

            guard let source = app.locateSurface(surfaceId: surfaceId),
                  let sourceWorkspace = source.tabManager.tabs.first(where: { $0.id == source.workspaceId }) else {
                result = .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
                return
            }

            let sourcePane = sourceWorkspace.paneId(forPanelId: surfaceId)
            let sourceIndex = sourceWorkspace.indexInPane(forPanelId: surfaceId)

            var targetWindowId = source.windowId
            var targetTabManager = source.tabManager
            var targetWorkspace = sourceWorkspace
            var targetPane = sourcePane ?? sourceWorkspace.bonsplitController.focusedPaneId ?? sourceWorkspace.bonsplitController.allPaneIds.first
            var targetIndex = explicitIndex

            if let anchorSurfaceId = beforeSurfaceId ?? afterSurfaceId {
                guard let anchor = app.locateSurface(surfaceId: anchorSurfaceId),
                      let anchorWorkspace = anchor.tabManager.tabs.first(where: { $0.id == anchor.workspaceId }),
                      let anchorPane = anchorWorkspace.paneId(forPanelId: anchorSurfaceId),
                      let anchorIndex = anchorWorkspace.indexInPane(forPanelId: anchorSurfaceId) else {
                    result = .err(code: "not_found", message: "Anchor surface not found", data: ["surface_id": anchorSurfaceId.uuidString])
                    return
                }
                targetWindowId = anchor.windowId
                targetTabManager = anchor.tabManager
                targetWorkspace = anchorWorkspace
                targetPane = anchorPane
                targetIndex = (beforeSurfaceId != nil) ? anchorIndex : (anchorIndex + 1)
            } else if let paneUUID = requestedPaneUUID {
                guard let located = self.v2LocatePane(paneUUID) else {
                    result = .err(code: "not_found", message: "Pane not found", data: ["pane_id": paneUUID.uuidString])
                    return
                }
                targetWindowId = located.windowId
                targetTabManager = located.tabManager
                targetWorkspace = located.workspace
                targetPane = located.paneId
            } else if let workspaceUUID = requestedWorkspaceUUID {
                guard let tm = app.tabManagerFor(tabId: workspaceUUID),
                      let ws = tm.tabs.first(where: { $0.id == workspaceUUID }) else {
                    result = .err(code: "not_found", message: "Workspace not found", data: ["workspace_id": workspaceUUID.uuidString])
                    return
                }
                targetTabManager = tm
                targetWorkspace = ws
                targetWindowId = app.windowId(for: tm) ?? targetWindowId
                targetPane = ws.bonsplitController.focusedPaneId ?? ws.bonsplitController.allPaneIds.first
            } else if let windowUUID = requestedWindowUUID {
                guard let tm = app.tabManagerFor(windowId: windowUUID) else {
                    result = .err(code: "not_found", message: "Window not found", data: ["window_id": windowUUID.uuidString])
                    return
                }
                targetWindowId = windowUUID
                targetTabManager = tm
                guard let selectedWorkspaceId = tm.selectedTabId,
                      let ws = tm.tabs.first(where: { $0.id == selectedWorkspaceId }) else {
                    result = .err(code: "not_found", message: "Target window has no selected workspace", data: ["window_id": windowUUID.uuidString])
                    return
                }
                targetWorkspace = ws
                targetPane = ws.bonsplitController.focusedPaneId ?? ws.bonsplitController.allPaneIds.first
            }

            guard let destinationPane = targetPane else {
                result = .err(code: "not_found", message: "No destination pane", data: nil)
                return
            }

            if targetWorkspace.id == sourceWorkspace.id {
                guard sourceWorkspace.moveSurface(panelId: surfaceId, toPane: destinationPane, atIndex: targetIndex, focus: focus) else {
                    result = .err(code: "internal_error", message: "Failed to move surface", data: nil)
                    return
                }
                result = .ok([
                    "window_id": targetWindowId.uuidString,
                    "window_ref": self.v2Ref(kind: .window, uuid: targetWindowId),
                    "workspace_id": targetWorkspace.id.uuidString,
                    "workspace_ref": self.v2Ref(kind: .workspace, uuid: targetWorkspace.id),
                    "pane_id": destinationPane.id.uuidString,
                    "pane_ref": self.v2Ref(kind: .pane, uuid: destinationPane.id),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId)
                ])
                return
            }

            guard let transfer = sourceWorkspace.detachSurface(panelId: surfaceId) else {
                result = .err(code: "internal_error", message: "Failed to detach surface", data: nil)
                return
            }

            if targetWorkspace.attachDetachedSurface(transfer, inPane: destinationPane, atIndex: targetIndex, focus: focus) == nil {
                // Roll back to source workspace if attach fails.
                let rollbackPane = sourcePane.flatMap { sp in sourceWorkspace.bonsplitController.allPaneIds.first(where: { $0 == sp }) }
                    ?? sourceWorkspace.bonsplitController.focusedPaneId
                    ?? sourceWorkspace.bonsplitController.allPaneIds.first
                if let rollbackPane {
                    _ = sourceWorkspace.attachDetachedSurface(transfer, inPane: rollbackPane, atIndex: sourceIndex, focus: focus)
                }
                result = .err(code: "internal_error", message: "Failed to attach surface to destination", data: nil)
                return
            }

            if focus {
                self.v2MaybeFocusWindow(for: targetTabManager)
                self.v2MaybeSelectWorkspace(targetTabManager, workspace: targetWorkspace)
            }

            result = .ok([
                "window_id": targetWindowId.uuidString,
                "window_ref": self.v2Ref(kind: .window, uuid: targetWindowId),
                "workspace_id": targetWorkspace.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: targetWorkspace.id),
                "pane_id": destinationPane.id.uuidString,
                "pane_ref": self.v2Ref(kind: .pane, uuid: destinationPane.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId)
            ])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }

        return result
    }

    func v2SurfaceTearOff(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid surface_id", data: nil)
        }
        let x = (params["x"] as? NSNumber)?.doubleValue
        let y = (params["y"] as? NSNumber)?.doubleValue
        if (x == nil) != (y == nil) {
            return .err(code: "invalid_params", message: "Specify both x and y, or neither", data: nil)
        }
        let dropPoint = x.flatMap { x in y.map { NSPoint(x: x, y: $0) } }
        let focus = v2FocusAllowed(requested: v2Bool(params, "focus") ?? false)

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to tear off surface", data: nil)
        // Main actor: the tear-off creates an NSWindow and mutates Bonsplit trees in two windows.
        let completed = v2MainExec(timeout: 5) {
            guard let app = AppDelegate.shared else {
                result = .err(code: "unavailable", message: "AppDelegate not available", data: nil)
                return
            }
            let outcome = app.tearOffSurface(panelId: surfaceId, dropPoint: dropPoint, focus: focus)
            var payload: [String: Any] = [
                "outcome": outcome.outcome.rawValue,
                "surface_id": surfaceId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId)
            ]
            if let reason = outcome.reason { payload["reason"] = reason }
            if let windowId = outcome.windowId {
                payload["window_id"] = windowId.uuidString
                payload["window_ref"] = self.v2Ref(kind: .window, uuid: windowId)
            }
            if let workspaceId = outcome.workspaceId {
                payload["workspace_id"] = workspaceId.uuidString
                payload["workspace_ref"] = self.v2Ref(kind: .workspace, uuid: workspaceId)
            }
            result = .ok(payload)
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

    func v2SurfaceReorder(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid surface_id", data: nil)
        }

        let index = v2Int(params, "index")
        let beforeSurfaceId = v2UUID(params, "before_surface_id")
        let afterSurfaceId = v2UUID(params, "after_surface_id")
        let targetCount = (index != nil ? 1 : 0) + (beforeSurfaceId != nil ? 1 : 0) + (afterSurfaceId != nil ? 1 : 0)
        if targetCount != 1 {
            return .err(code: "invalid_params", message: "Specify exactly one of index, before_surface_id, or after_surface_id", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to reorder surface", data: nil)
        let completed = v2MainExec(timeout: 2) {
            guard let app = AppDelegate.shared,
                  let located = app.locateSurface(surfaceId: surfaceId),
                  let ws = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
                  let sourcePane = ws.paneId(forPanelId: surfaceId) else {
                result = .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
                return
            }

            let targetIndex: Int
            if let index {
                targetIndex = index
            } else if let beforeSurfaceId {
                guard let anchorPane = ws.paneId(forPanelId: beforeSurfaceId),
                      anchorPane == sourcePane,
                      let anchorIndex = ws.indexInPane(forPanelId: beforeSurfaceId) else {
                    result = .err(code: "invalid_params", message: "Anchor surface must be in the same pane", data: nil)
                    return
                }
                targetIndex = anchorIndex
            } else if let afterSurfaceId {
                guard let anchorPane = ws.paneId(forPanelId: afterSurfaceId),
                      anchorPane == sourcePane,
                      let anchorIndex = ws.indexInPane(forPanelId: afterSurfaceId) else {
                    result = .err(code: "invalid_params", message: "Anchor surface must be in the same pane", data: nil)
                    return
                }
                targetIndex = anchorIndex + 1
            } else {
                result = .err(code: "invalid_params", message: "Missing reorder target", data: nil)
                return
            }

            guard ws.reorderSurface(panelId: surfaceId, toIndex: targetIndex) else {
                result = .err(code: "internal_error", message: "Failed to reorder surface", data: nil)
                return
            }

            result = .ok([
                "window_id": located.windowId.uuidString,
                "window_ref": self.v2Ref(kind: .window, uuid: located.windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": sourcePane.id.uuidString,
                "pane_ref": self.v2Ref(kind: .pane, uuid: sourcePane.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId)
            ])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }

        return result
    }
    func v2SurfaceRefresh(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        var result: V2CallResult = .ok(["refreshed": 0])
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            var refreshedCount = 0
            for panel in ws.panels.values {
                if let terminalPanel = panel as? TerminalPanel {
                    terminalPanel.surface.forceRefresh()
                    refreshedCount += 1
                }
            }
            let windowId = self.v2ResolveWindowId(tabManager: tabManager)
            result = .ok(["window_id": self.v2OrNull(windowId?.uuidString), "window_ref": self.v2Ref(kind: .window, uuid: windowId), "workspace_id": ws.id.uuidString, "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id), "refreshed": refreshedCount])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

    /// Hard blank-pane recovery: forces one unrealize/realize transaction on the target
    /// terminal's renderer (swap chain + IOSurface rebuild; PTY/terminal state/scrollback
    /// untouched). Targets `surface_id` when given, else the workspace's focused panel.
    /// Runs on main: it is a low-frequency surface-manipulation command, not telemetry.
    func v2SurfaceRebuildRenderer(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        var result: V2CallResult = .err(code: "internal_error", message: "Failed to rebuild renderer", data: nil)
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }
            guard let terminalPanel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceId.uuidString])
                return
            }
            let accepted = terminalPanel.surface.rebuildRenderer()
            if accepted { terminalPanel.surface.forceRefresh() }
            result = .ok([
                "surface_id": surfaceId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "rebuilt": accepted
            ])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

    func v2SurfaceHealth(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var payload: [String: Any]?
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else { return }
            let panels = self.orderedPanels(in: ws)
            let items: [[String: Any]] = panels.enumerated().map { index, panel in
                var inWindow: Any = NSNull()
                var portal: Any = NSNull()
                var viewDepth: Any = NSNull()
                var started: Any = NSNull()
                if let tp = panel as? TerminalPanel {
                    inWindow = tp.surface.isViewInWindow
                    portal = self.isPortalHosted(tp.hostedView)
                    viewDepth = self.viewDepth(of: tp.hostedView)
                    started = tp.surface.surface != nil
                } else if let bp = panel as? BrowserPanel {
                    inWindow = bp.webView.window != nil
                }
                return [
                    "index": index,
                    "id": panel.id.uuidString,
                    "ref": self.v2Ref(kind: .surface, uuid: panel.id),
                    "type": panel.panelType.rawValue,
                    "in_window": inWindow,
                    "portal": portal,
                    "view_depth": viewDepth,
                    "started": started
                ]
            }
            let windowId = self.v2ResolveWindowId(tabManager: tabManager)
            payload = [
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "surfaces": items,
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId)
            ]
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }

        guard let payload else {
            return .err(code: "not_found", message: "Workspace not found", data: nil)
        }
        return .ok(payload)
    }

    func v2SurfaceSendText(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let text = params["text"] as? String else {
            return .err(code: "invalid_params", message: "Missing text", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to send text", data: nil)
        let completed = v2MainExec(timeout: kSendTextMainExecTimeout) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }
            guard let terminalPanel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceId.uuidString])
                return
            }
            #if DEBUG
            let sendStart = ProcessInfo.processInfo.systemUptime
            #endif
            let queued: Bool
            if let surface = terminalPanel.surface.surface {
                self.sendSocketText(text, surface: surface)
                // Ensure we present a new frame after injecting input so snapshot-based tests (and
                // socket-driven agents) can observe the updated terminal without requiring a focus
                // change to trigger a draw.
                terminalPanel.surface.forceRefresh()
                queued = false
            } else {
                // Avoid blocking the main actor waiting for view/surface attachment.
                terminalPanel.sendText(text)
                terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
                queued = true
            }
            #if DEBUG
            let sendMs = (ProcessInfo.processInfo.systemUptime - sendStart) * 1000.0
            dlog(
                "socket.surface.send_text workspace=\(ws.id.uuidString.prefix(8)) surface=\(surfaceId.uuidString.prefix(8)) queued=\(queued ? 1 : 0) chars=\(text.count) ms=\(String(format: "%.2f", sendMs))"
            )
            #endif
            result = .ok([
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId),
                "queued": queued,
                "window_id": self.v2OrNull(self.v2ResolveWindowId(tabManager: tabManager)?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: self.v2ResolveWindowId(tabManager: tabManager))
            ])
        }
        if !completed {
            #if DEBUG
            dlog("[v2SurfaceSendText] TIMEOUT: main queue saturated, text+Enter dropped (timeout=\(kSendTextMainExecTimeout)s text=\(text.prefix(60).debugDescription))")
            #endif
            return .err(code: "timeout", message: "Main thread busy (IME or modal UI active)", data: nil)
        }
        return result
    }

    /// Submit one complete turn to an interactive terminal CLI. The app owns
    /// text + Return as one operation so the mobile chat path never races a
    /// separate key request against an unfinished paste.
    func v2SurfaceSendTurn(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let text = params["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .err(code: "invalid_params", message: "Missing text", data: nil)
        }
        var result: V2CallResult = .err(code: "internal_error", message: "Failed to submit turn", data: nil)
        let completed = v2MainExec(timeout: kSendTextMainExecTimeout) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId, let panel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Surface is not a terminal", data: nil)
                return
            }
            guard panel.sendIMETextPreservingNewlines(text, withReturn: true) else {
                result = .err(code: "internal_error", message: "Terminal rejected the turn", data: nil)
                return
            }
            let queued = panel.surface.surface == nil
            if queued {
                panel.surface.requestBackgroundSurfaceStartIfNeeded()
            } else {
                panel.surface.forceRefresh()
            }
            result = .ok(["surface_id": surfaceId.uuidString, "submitted": true, "queued": queued])
        }
        return completed ? result : .err(code: "timeout", message: "Main thread busy", data: nil)
    }

    func v2SurfaceSendKey(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let key = v2String(params, "key") else {
            return .err(code: "invalid_params", message: "Missing key", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to send key", data: nil)
        let completed = v2MainExec {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }
            guard let terminalPanel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceId.uuidString])
                return
            }
            guard let queuedText = Self.queuedTextForNamedKey(key) else {
                result = .err(code: "invalid_params", message: "Unknown key", data: ["key": key])
                return
            }
            let queued: Bool
            if let surface = terminalPanel.surface.surface {
                guard self.sendNamedKey(surface, keyName: key) else {
                    result = .err(code: "internal_error", message: "Failed to send key", data: ["key": key])
                    return
                }
                terminalPanel.surface.forceRefresh()
                queued = false
            } else {
                // Typed input, not sendText: a paste replaces control bytes
                // such as ^D, ^C and ESC with spaces, so the key never arrives.
                terminalPanel.surface.sendTypedInput(Data(queuedText.utf8))
                terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
                queued = true
            }
            result = .ok(["workspace_id": ws.id.uuidString, "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId), "queued": queued, "window_id": self.v2OrNull(self.v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": self.v2Ref(kind: .window, uuid: self.v2ResolveWindowId(tabManager: tabManager))])
        }
        if !completed {
            return .err(code: "timeout", message: "Main thread busy (IME or modal UI active)", data: nil)
        }
        return result
    }

    func v2SurfaceClearHistory(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to clear history", data: nil)
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }
            guard let terminalPanel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceId.uuidString])
                return
            }

            guard terminalPanel.performBindingAction("clear_screen") else {
                result = .err(code: "not_supported", message: "clear_screen binding action is unavailable", data: nil)
                return
            }

            terminalPanel.surface.forceRefresh()
            let windowId = self.v2ResolveWindowId(tabManager: tabManager)
            result = .ok([
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId),
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId)
            ])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }

        return result
    }

    /// `peer.surface.transcript`: ask the host that owns this relay pane for
    /// the pane's agent transcript.
    ///
    /// A relay pane mirrors a surface on another host, so its session log
    /// lives there and this machine's daemon has no route to that host. The
    /// pane's own relay session does. It must be that session: the host
    /// authorizes the read by the surfaces the asking connection attached, so
    /// a fresh connection would be refused with the same credentials.
    func dispatchPeerSurfaceTranscript(params: [String: Any], id: Any?) -> String {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return v2Error(id: id, code: "unavailable", message: "TabManager not available")
        }
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return v2Error(id: id, code: "invalid_params", message: "Missing surface_id")
        }
        let limit = max(1, min(v2Int(params, "limit") ?? 200, 2000))

        var panelExists = false
        var relay: PeerRelaySession?
        let resolved = v2MainExec {
            guard let panel = self.v2ResolveWorkspace(params: params, tabManager: tabManager)?
                .terminalPanel(for: surfaceId)
            else { return }
            panelExists = true
            relay = panel.peerPaneSession?.relaySession
        }
        guard resolved else {
            return v2Error(id: id, code: "timeout", message: "Main thread busy")
        }
        // `not_found` is reserved for a surface that is gone: the listener
        // drops the mobile exposure when it sees that code (`app_call`). A
        // pane that exists but mirrors nothing — a torn-down relay, a stale
        // record — must not cost the user their exposure.
        guard panelExists else {
            return v2Error(id: id, code: "not_found", message: "No such surface")
        }
        guard let relay else {
            return v2Error(
                id: id, code: "unavailable", message: "This surface is not a remote pane"
            )
        }

        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<String?, Error> = .success(nil)
        let task = Task {
            defer { semaphore.signal() }
            do {
                outcome = .success(try await relay.requestSurfaceTranscript(limit: limit))
            } catch {
                outcome = .failure(error)
            }
        }
        if semaphore.wait(timeout: .now() + 12) == .timedOut {
            task.cancel()
            return v2Error(id: id, code: "timeout", message: "The host did not answer in time")
        }

        switch outcome {
        case .failure(let error as PeerSurfaceTranscriptFailure):
            // The host's own wording: only it knows whether the session was
            // unreadable or this connection never attached that surface.
            return v2Error(
                id: id,
                code: error.code.isEmpty ? "host_error" : error.code,
                message: error.message
            )
        case .failure(let error):
            return v2Error(id: id, code: "host_error", message: String(describing: error))
        case .success(nil):
            return v2Error(
                id: id, code: "unavailable", message: "This pane has no live relay session"
            )
        case .success(.some(let json)):
            guard let data = json.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else {
                return v2Error(
                    id: id, code: "host_error", message: "The host answered with unreadable JSON"
                )
            }
            return v2Ok(id: id, result: object)
        }
    }

    func v2SurfaceReadText(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var includeScrollback = v2Bool(params, "scrollback") ?? false
        let lineLimit = v2Int(params, "lines")
        if let lineLimit, lineLimit <= 0 {
            return .err(code: "invalid_params", message: "lines must be greater than 0", data: nil)
        }
        if lineLimit != nil {
            includeScrollback = true
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to read terminal text", data: nil)
        let completed = v2MainExec {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }

            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }
            guard let terminalPanel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceId.uuidString])
                return
            }
            guard terminalPanel.surface.surface != nil else {
                result = self.v2TerminalSurfaceUnavailable(
                    terminalPanel: terminalPanel, surfaceId: surfaceId
                )
                return
            }

            let response = self.readTerminalTextBase64(
                terminalPanel: terminalPanel,
                includeScrollback: includeScrollback,
                lineLimit: lineLimit
            )
            guard response.hasPrefix("OK ") else {
                result = .err(code: "internal_error", message: response, data: nil)
                return
            }
            let base64 = String(response.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            let decoded = Data(base64Encoded: base64).flatMap { String(data: $0, encoding: .utf8) }
            guard let text = decoded ?? (base64.isEmpty ? "" : nil) else {
                result = .err(code: "internal_error", message: "Failed to decode terminal text", data: nil)
                return
            }

            let windowId = self.v2ResolveWindowId(tabManager: tabManager)
            result = .ok([
                "text": text,
                "base64": base64,
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId),
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId)
            ])
        }
        if !completed {
            return .err(code: "timeout", message: "Main thread busy (IME or modal UI active)", data: nil)
        }
        return result
    }

    /// `surface.read_screen_grid`: Ghostty's render-grid frame for mobile
    /// mirrors (`ghostty_surface_render_grid_json_v2`, cmux fork): the active
    /// area plus up to `scrollback_lines` history rows as styled spans
    /// (`row_spans` / `scrollback_spans` referencing `styles`), the cursor,
    /// and terminal modes. Anchored to the active area so the frame does not
    /// depend on this surface's scroll position. Plain readers keep
    /// `surface.read_text`.
    func v2SurfaceReadScreenGrid(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        let scrollbackLines = v2Int(params, "scrollback_lines") ?? 200
        guard (0...2000).contains(scrollbackLines) else {
            return .err(code: "invalid_params", message: "scrollback_lines must be between 0 and 2000", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to read screen grid", data: nil)
        let completed = v2MainExec {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }
            guard let terminalPanel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceId.uuidString])
                return
            }
            guard let surface = terminalPanel.surface.surface else {
                result = self.v2TerminalSurfaceUnavailable(
                    terminalPanel: terminalPanel, surfaceId: surfaceId
                )
                return
            }
            let idString = surfaceId.uuidString
            let exported: ghostty_string_s = idString.withCString { cstr in
                ghostty_surface_render_grid_json_v2(
                    surface, cstr, UInt(idString.utf8.count), UInt64(0), UInt(scrollbackLines),
                    /* include_theme */ false, /* anchor_active */ true
                )
            }
            defer { ghostty_string_free(exported) }
            guard let ptr = exported.ptr, exported.len > 0 else {
                result = .err(code: "internal_error", message: "Render grid export returned nothing", data: nil)
                return
            }
            let raw = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
            let data = Data(buffer: UnsafeBufferPointer(start: raw, count: Int(exported.len)))
            guard let grid = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                result = .err(code: "internal_error", message: "Render grid export is not a JSON object", data: nil)
                return
            }
            result = .ok([
                "grid": grid,
                "surface_id": surfaceId.uuidString,
                "workspace_id": ws.id.uuidString
            ])
        }
        if !completed {
            return .err(code: "timeout", message: "Main thread busy (IME or modal UI active)", data: nil)
        }
        return result
    }

    /// Ghostty answers an empty string for a cluster outside 1...128 bytes
    /// (`ghostty/src/apprt/embedded.zig`), which would surface as `internal_error`
    /// after a main-queue hop; reject it here instead.
    nonisolated static let fontResolveMaxTextBytes = 128

    nonisolated static func fontResolveInputError(byteCount: Int, width: Int) -> String? {
        guard (1...fontResolveMaxTextBytes).contains(byteCount) else {
            return "text must be 1...\(fontResolveMaxTextBytes) UTF-8 bytes"
        }
        guard (1...2).contains(width) else { return "width must be 1 or 2" }
        return nil
    }

    /// `surface.font_resolve`: which face Ghostty picks for `text` on this
    /// surface (`ghostty_surface_font_resolve_json`): PostScript name, family and
    /// source (`primary`, `discovered`, `codepoint-map`, ...). Read-only; it
    /// never changes focus.
    func v2SurfaceFontResolve(params: [String: Any]) -> V2CallResult {
        guard let text = params["text"] as? String else {
            return .err(code: "invalid_params", message: "text is required", data: nil)
        }
        let width = v2Int(params, "width") ?? 2
        let textByteCount = text.utf8.count
        if let message = Self.fontResolveInputError(byteCount: textByteCount, width: width) {
            return .err(code: "invalid_params", message: message, data: nil)
        }
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        let bold = v2Bool(params, "bold") ?? false
        let italic = v2Bool(params, "italic") ?? false

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to resolve font", data: nil)
        // Main: the ghostty_surface_t is only guaranteed alive while the panel is, and panels are owned by the main actor.
        let completed = v2MainExec {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            guard let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }
            guard let terminalPanel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Surface is not a terminal", data: ["surface_id": surfaceId.uuidString])
                return
            }
            guard let surface = terminalPanel.surface.surface else {
                result = self.v2TerminalSurfaceUnavailable(terminalPanel: terminalPanel, surfaceId: surfaceId)
                return
            }
            let exported: ghostty_string_s = text.withCString { cstr in
                ghostty_surface_font_resolve_json(
                    surface, cstr, UInt(textByteCount), bold, italic, UInt8(width)
                )
            }
            defer { ghostty_string_free(exported) }
            guard let ptr = exported.ptr, exported.len > 0 else {
                result = .err(code: "internal_error", message: "Font resolve returned nothing", data: nil)
                return
            }
            let raw = UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self)
            let data = Data(buffer: UnsafeBufferPointer(start: raw, count: Int(exported.len)))
            guard let resolved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                result = .err(code: "internal_error", message: "Font resolve is not a JSON object", data: nil)
                return
            }
            result = .ok([
                "resolved": resolved,
                "surface_id": surfaceId.uuidString,
                "workspace_id": ws.id.uuidString
            ])
        }
        if !completed {
            return .err(code: "timeout", message: "Main thread busy (IME or modal UI active)", data: nil)
        }
        return result
    }

    /// Nil here is a normal lifecycle state: SwiftUI may have created a panel
    /// model before Ghostty mounts it, and a remote pane may still be waiting
    /// for its relay helper. Callers can retry; reporting `internal_error` made
    /// an expected pending state look like a server defect.
    private func v2TerminalSurfaceUnavailable(
        terminalPanel: TerminalPanel, surfaceId: UUID
    ) -> V2CallResult {
        let policy = Self.terminalSurfaceUnavailablePolicy(
            relayStartupState: terminalPanel.peerPaneSession?.relayStartupState
        )
        var data: [String: Any] = [
            "surface_id": surfaceId.uuidString,
            "retryable": policy.retryable,
            "startup_state": policy.startupState,
        ]
        if let session = terminalPanel.peerPaneSession {
            data["relay_startup_state"] = session.relayStartupState.rawValue
            data["pane_health"] = session.paneHealth.rawValue
        }
        return .err(
            code: policy.code,
            message: "Terminal surface is not mounted yet",
            data: data
        )
    }

    struct TerminalSurfaceUnavailablePolicy: Equatable, Sendable {
        let code: String
        let retryable: Bool
        let startupState: String
    }

    nonisolated static func terminalSurfaceUnavailablePolicy(
        relayStartupState: PeerPaneSession.RelayStartupState?
    ) -> TerminalSurfaceUnavailablePolicy {
        TerminalSurfaceUnavailablePolicy(
            code: "unavailable", retryable: true,
            startupState: relayStartupState?.rawValue ?? "mounting"
        )
    }

    func readTerminalTextBase64(terminalPanel: TerminalPanel, includeScrollback: Bool = false, lineLimit: Int? = nil) -> String {
        guard let surface = terminalPanel.surface.surface else { return "ERROR: Terminal surface not found" }

        let pointTag: ghostty_point_tag_e = includeScrollback ? GHOSTTY_POINT_SCREEN : GHOSTTY_POINT_VIEWPORT
        let topLeft = ghostty_point_s(
            tag: pointTag,
            coord: GHOSTTY_POINT_COORD_TOP_LEFT,
            x: 0,
            y: 0
        )
        let bottomRight = ghostty_point_s(
            tag: pointTag,
            coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
            x: 0,
            y: 0
        )
        let selection = ghostty_selection_s(
            top_left: topLeft,
            bottom_right: bottomRight,
            rectangle: true
        )
        var text = ghostty_text_s()

        guard ghostty_surface_read_text(surface, selection, &text) else {
            return "ERROR: Failed to read terminal text"
        }
        defer {
            ghostty_surface_free_text(surface, &text)
        }

        let rawData: Data
        if let ptr = text.text, text.text_len > 0 {
            rawData = Data(bytes: ptr, count: Int(text.text_len))
        } else {
            rawData = Data()
        }

        var output = String(decoding: rawData, as: UTF8.self)
        if let lineLimit {
            output = tailTerminalLines(output, maxLines: lineLimit)
        }

        let base64 = output.data(using: .utf8)?.base64EncodedString() ?? ""
        return "OK \(base64)"
    }

    func v2SurfaceTriggerFlash(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to trigger flash", data: nil)
        let completed = v2MainExec(timeout: 2) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }

            // Only explicit focus-intent commands may mutate selection state.
            self.v2MaybeFocusWindow(for: tabManager)
            self.v2MaybeSelectWorkspace(tabManager, workspace: ws)

            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused surface", data: nil)
                return
            }
            guard ws.panels[surfaceId] != nil else {
                result = .err(code: "not_found", message: "Surface not found", data: ["surface_id": surfaceId.uuidString])
                return
            }

            ws.triggerFocusFlash(panelId: surfaceId)
            result = .ok(["workspace_id": ws.id.uuidString, "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId), "window_id": self.v2OrNull(self.v2ResolveWindowId(tabManager: tabManager)?.uuidString), "window_ref": self.v2Ref(kind: .window, uuid: self.v2ResolveWindowId(tabManager: tabManager))])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

}
