import AppKit
import Foundation
import Bonsplit

extension TerminalController {
    // MARK: - V2 Workspace Methods

    func v2WorkspaceList(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var workspaces: [[String: Any]] = []
        v2MainSync {
            workspaces = tabManager.tabs.enumerated().map { index, ws in
                return [
                    "id": ws.id.uuidString,
                    "ref": v2Ref(kind: .workspace, uuid: ws.id),
                    "index": index,
                    "title": ws.title,
                    "custom_title": v2OrNull(ws.customTitle),
                    "agent_title": v2OrNull(ws.agentTitle),
                    "claude_auto_name_eligible": ws.canAutoNameFromClaude,
                    "selected": ws.id == tabManager.selectedTabId,
                    "pinned": ws.isPinned
                ]
            }
        }

        let windowId = v2ResolveWindowId(tabManager: tabManager)
        return .ok([
            "window_id": v2OrNull(windowId?.uuidString),
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "workspaces": workspaces
        ])
    }
    func v2WorkspaceCreate(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        let cwd = params["cwd"] as? String
        let command = params["command"] as? String
        let title = params["title"] as? String
        let forceWorktree = params["worktree"] as? Bool ?? false

        var newId: UUID?
        var preCreatedWorktree: WorktreeInfo?
        let shouldFocus = v2FocusAllowed()
        #if DEBUG
        let startedAt = ProcessInfo.processInfo.systemUptime
        #endif

        // Only manually create a worktree when forceWorktree is requested AND the global
        // worktree toggle is OFF — if it's already ON, addWorkspace handles creation itself.
        if forceWorktree, let effectiveCwd = cwd, !TermMeshDaemon.shared.worktreeEnabled {
            let result = TermMeshDaemon.shared.createWorktreeWithError(repoPath: effectiveCwd, branch: nil)
            if case .success(let info) = result {
                preCreatedWorktree = info
            }
        }

        let effectiveCwd = preCreatedWorktree?.path ?? cwd

        v2MainSync {
            // A workspace that starts in a command runs it in the app's own
            // shell; a plain one follows the setting for new terminals.
            let ws = command == nil
                ? tabManager.addUserWorkspace(workingDirectory: effectiveCwd, select: shouldFocus)
                : tabManager.addWorkspace(
                    workingDirectory: effectiveCwd,
                    select: shouldFocus,
                    command: command
                )
            newId = ws.id
            if command != nil, !shouldFocus {
                pinWorkspaceUntilCommandSurfaceRealized(ws, on: tabManager)
            }
            if let wt = preCreatedWorktree {
                ws.worktreeName = wt.name
                ws.worktreeRepoPath = TermMeshDaemon.shared.findGitRoot(from: cwd ?? "")
            }
            if let title = title {
                tabManager.setCustomTitle(tabId: ws.id, title: title)
            } else if let wt = preCreatedWorktree {
                tabManager.setCustomTitle(tabId: ws.id, title: "[\(wt.branch)]")
            }
        }
        #if DEBUG
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0
        dlog(
            "socket.workspace.create focus=\(shouldFocus ? 1 : 0) cwd=\(effectiveCwd ?? "nil") worktree=\(forceWorktree) ms=\(String(format: "%.2f", elapsedMs)) main=\(Thread.isMainThread ? 1 : 0)"
        )
        #endif

        guard let newId else {
            return .err(code: "internal_error", message: "Failed to create workspace", data: nil)
        }
        let windowId = v2ResolveWindowId(tabManager: tabManager)
        var result: [String: Any] = [
            "window_id": v2OrNull(windowId?.uuidString),
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "workspace_id": newId.uuidString,
            "workspace_ref": v2Ref(kind: .workspace, uuid: newId)
        ]
        if let wt = preCreatedWorktree {
            result["worktree_name"] = wt.name
            result["worktree_branch"] = wt.branch
            result["worktree_path"] = wt.path
        }
        return .ok(result)
    }

    /// A focus-neutral workspace is not normally mounted, so its terminal view
    /// never enters a window and Ghostty cannot create the surface that runs
    /// `command`. Keep it mounted only until that first surface exists.
    private func pinWorkspaceUntilCommandSurfaceRealized(
        _ workspace: Workspace,
        on tabManager: TabManager
    ) {
        guard !tabManager.workspaceHasReportablePane(workspace.id) else { return }
        guard !tabManager.surfaceRealizationPins.contains(workspace.id) else { return }

        let workspaceID = workspace.id
        tabManager.pinWorkspaceForSurfaceRealization(workspaceID)
        Task { @MainActor [weak tabManager, weak workspace] in
            defer { tabManager?.unpinWorkspaceForSurfaceRealization(workspaceID) }
            let deadline = Date().addingTimeInterval(
                GhosttyPaneSurfaceProvider.surfaceRealizationPinTimeout
            )
            while Date() < deadline {
                try? await Task.sleep(for: GhosttyPaneSurfaceProvider.surfaceRealizationPollInterval)
                guard let tabManager, let workspace else { return }
                guard tabManager.tabs.contains(where: { $0.id == workspaceID }) else { return }
                if tabManager.workspaceHasReportablePane(workspaceID) { return }
                for panel in workspace.panels.values {
                    guard let terminal = panel as? TerminalPanel else { continue }
                    terminal.surface.requestBackgroundSurfaceStartIfNeeded(
                        reason: "workspaceCreateCommand"
                    )
                }
            }
            RemoteWorkLog.info(
                "Workspace \(workspaceID.uuidString.prefix(8)) did not start its queued command "
                    + "surface within \(Int(GhosttyPaneSurfaceProvider.surfaceRealizationPinTimeout))s"
            )
        }
    }

    func v2WorkspaceSelect(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let wsId = v2UUID(params, "workspace_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid workspace_id", data: nil)
        }

        var success = false
        v2MainSync {
            if let ws = tabManager.tabs.first(where: { $0.id == wsId }) {
                v2MaybeFocusWindow(for: tabManager)
                v2MaybeSelectWorkspace(tabManager, workspace: ws)
                success = true
            }
        }

        let windowId = v2ResolveWindowId(tabManager: tabManager)
        return success
            ? .ok([
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": wsId.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: wsId)
            ])
            : .err(code: "not_found", message: "Workspace not found", data: [
                "workspace_id": wsId.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: wsId)
            ])
    }
    func v2WorkspaceCurrent(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        var wsId: UUID?
        v2MainSync {
            wsId = tabManager.selectedTabId
        }
        guard let wsId else {
            return .err(code: "not_found", message: "No workspace selected", data: nil)
        }
        let windowId = v2ResolveWindowId(tabManager: tabManager)
        return .ok([
            "window_id": v2OrNull(windowId?.uuidString),
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "workspace_id": wsId.uuidString,
            "workspace_ref": v2Ref(kind: .workspace, uuid: wsId)
        ])
    }

    func v2WorkspaceSidebarState(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        // Main copies the workspace state; the git processes run on this
        // thread afterwards. They used to run inside the main block, so a
        // slow or large `git status` stopped the app for as long as it took.
        var payload: [String: Any]?
        var gitDirectory = ""
        var cachedGit: String?
        weak var workspace: Workspace?
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, tabManager: tabManager) else { return }
            workspace = ws
            gitDirectory = ws.currentDirectory
            cachedGit = ws.gitBranch.map { "\($0.branch)\($0.isDirty ? " dirty" : " clean")" }
            var result: [String: Any] = [
                "tab": ws.id.uuidString,
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "cwd": ws.currentDirectory
            ]

            if let focused = ws.focusedPanelId {
                result["focused_panel"] = focused.uuidString
                result["focused_panel_ref"] = v2Ref(kind: .surface, uuid: focused)
                result["focused_cwd"] = ws.panelDirectories[focused] ?? "unknown"
            } else {
                result["focused_panel"] = "unknown"
                result["focused_cwd"] = "unknown"
            }

            result["ports"] = ws.listeningPorts.isEmpty ? "none" : ws.listeningPorts.map(String.init)
            if let progress = ws.progress {
                let label = progress.label ?? ""
                result["progress"] = "\(String(format: "%.2f", progress.value)) \(label)"
                    .trimmingCharacters(in: .whitespaces)
            } else {
                result["progress"] = "none"
            }
            result["status_count"] = ws.statusEntries.count
            result["log_count"] = ws.logEntries.count
            if let dominant = ws.dominantProgramStatus {
                result["program_status"] = Self.v2ProgramStatusPayload(dominant)
            } else {
                result["program_status"] = NSNull()
            }
            result["program_statuses"] = ws.panelProgramStatuses
                .sorted { $0.key.uuidString < $1.key.uuidString }
                .map { surfaceId, status -> [String: Any] in
                    var entry = Self.v2ProgramStatusPayload(status)
                    entry["surface_id"] = surfaceId.uuidString
                    entry["surface_ref"] = v2Ref(kind: .surface, uuid: surfaceId)
                    return entry
                }
            payload = result
        }

        guard var payload else {
            return .err(code: "not_found", message: "Workspace not found", data: nil)
        }
        payload["git_branch"] = Self.sidebarGitBranchLabel(
            cached: cachedGit,
            directory: gitDirectory,
            lookup: Self.sidebarGitBranch(in:),
            currentDirectory: { v2MainSync { workspace?.currentDirectory } }
        )
        return .ok(payload)
    }

    /// Runs `lookup` for `directory`, then asks for the workspace's directory
    /// again. git's answer is used only when the workspace is still there;
    /// `currentDirectory` returns nil when the workspace closed meanwhile.
    nonisolated static func sidebarGitBranchLabel(
        cached: String?,
        directory: String,
        lookup: (String) -> (branch: String, isDirty: Bool)?,
        currentDirectory: () -> String?
    ) -> String {
        let live = lookup(directory)
        let stillThere = live != nil && currentDirectory() == directory
        return sidebarGitLabel(cached: cached, live: live, directoryUnchanged: stillThere)
    }

    /// The `git_branch` value: git's answer when the workspace is still in the
    /// directory git ran in, else the branch the workspace last recorded. A
    /// workspace that moved while git ran has left the directory git describes.
    nonisolated static func sidebarGitLabel(
        cached: String?,
        live: (branch: String, isDirty: Bool)?,
        directoryUnchanged: Bool
    ) -> String {
        if let live, directoryUnchanged {
            return "\(live.branch)\(live.isDirty ? " dirty" : " clean")"
        }
        return cached ?? "none"
    }

    private static func v2ProgramStatusPayload(_ status: SurfaceProgramStatus) -> [String: Any] {
        [
            "state": status.state.wireName,
            "kind": status.kind.map { $0.wireName as Any } ?? NSNull(),
            "app": status.app.map { $0 as Any } ?? NSNull(),
        ]
    }

    /// The branch checked out in `directory` and whether its tree has changes,
    /// or nil when it is not a git work tree on a branch. Runs git, so call it
    /// off the main thread.
    nonisolated static func sidebarGitBranch(in directory: String) -> (branch: String, isDirty: Bool)? {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        guard let branchRun = runGit(["branch", "--show-current"], in: trimmed),
              branchRun.status == 0 else { return nil }
        let branch = (String(data: branchRun.output, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty else { return nil }

        // One changed path is enough to call the tree dirty, so stop reading
        // there instead of holding every line of a large status in memory.
        guard let statusRun = runGit(["status", "--porcelain", "--short"], in: trimmed, stopAtFirstContent: true) else {
            return (branch, false)
        }
        return (branch, statusRun.output.contains(where: { !isASCIIWhitespace($0) }))
    }

    private nonisolated static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// Reads git's output before waiting for it to exit. Waiting first stops
    /// both sides for good once the output fills the pipe (64 KB): git blocks
    /// on the write and nothing reads.
    ///
    /// With `stopAtFirstContent`, reading stops at the first chunk that holds
    /// a non-whitespace byte: git is terminated, the rest of its output is
    /// dropped, and `output` holds only what was read. The exit status is then
    /// the termination's, not git's.
    private nonisolated static func runGit(
        _ arguments: [String],
        in directory: String,
        stopAtFirstContent: Bool = false
    ) -> (status: Int32, output: Data)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let handle = pipe.fileHandleForReading
        var output = Data()
        var stopped = false
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }  // end of file
            output.append(chunk)
            if stopAtFirstContent, chunk.contains(where: { !isASCIIWhitespace($0) }) {
                stopped = true
                break
            }
        }
        if stopped {
            process.terminate()
            // Closing the read end makes any write git still attempts fail
            // with SIGPIPE, so it cannot block on a pipe nobody drains.
            try? handle.close()
        }
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }

    func v2WorkspaceClose(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let wsId = v2UUID(params, "workspace_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid workspace_id", data: nil)
        }

        var found = false
        v2MainSync {
            if let ws = tabManager.tabs.first(where: { $0.id == wsId }) {
                tabManager.closeWorkspace(ws)
                found = true
            }
        }

        let windowId = v2ResolveWindowId(tabManager: tabManager)
        return found
            ? .ok([
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": wsId.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: wsId)
            ])
            : .err(code: "not_found", message: "Workspace not found", data: [
                "workspace_id": wsId.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: wsId)
            ])
    }
    func v2WorkspaceMoveToWindow(params: [String: Any]) -> V2CallResult {
        guard let wsId = v2UUID(params, "workspace_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid workspace_id", data: nil)
        }
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }
        let focus = v2FocusAllowed(requested: v2Bool(params, "focus") ?? true)

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to move workspace", data: nil)
        v2MainSync {
            guard let srcTM = AppDelegate.shared?.tabManagerFor(tabId: wsId) else {
                result = .err(code: "not_found", message: "Workspace not found", data: ["workspace_id": wsId.uuidString])
                return
            }
            guard let dstTM = AppDelegate.shared?.tabManagerFor(windowId: windowId) else {
                result = .err(code: "not_found", message: "Window not found", data: ["window_id": windowId.uuidString])
                return
            }
            guard let ws = srcTM.detachWorkspace(tabId: wsId) else {
                result = .err(code: "not_found", message: "Workspace not found", data: ["workspace_id": wsId.uuidString])
                return
            }

            dstTM.attachWorkspace(ws, select: focus)
            if focus {
                _ = AppDelegate.shared?.focusMainWindow(windowId: windowId)
                setActiveTabManager(dstTM)
            }
            result = .ok([
                "workspace_id": wsId.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: wsId),
                "window_id": windowId.uuidString,
                "window_ref": v2Ref(kind: .window, uuid: windowId)
            ])
        }
        return result
    }
    func v2WorkspaceReorder(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let workspaceId = v2UUID(params, "workspace_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid workspace_id", data: nil)
        }

        let index = v2Int(params, "index")
        let beforeId = v2UUID(params, "before_workspace_id")
        let afterId = v2UUID(params, "after_workspace_id")

        let targetCount = (index != nil ? 1 : 0) + (beforeId != nil ? 1 : 0) + (afterId != nil ? 1 : 0)
        if targetCount != 1 {
            return .err(
                code: "invalid_params",
                message: "Specify exactly one target: index, before_workspace_id, or after_workspace_id",
                data: nil
            )
        }

        var moved = false
        var newIndex: Int?
        v2MainSync {
            if let index {
                moved = tabManager.reorderWorkspace(tabId: workspaceId, toIndex: index)
            } else {
                moved = tabManager.reorderWorkspace(tabId: workspaceId, before: beforeId, after: afterId)
            }
            newIndex = tabManager.tabs.firstIndex(where: { $0.id == workspaceId })
        }

        guard moved else {
            return .err(code: "not_found", message: "Workspace not found", data: ["workspace_id": workspaceId.uuidString])
        }

        let windowId = v2ResolveWindowId(tabManager: tabManager)
        return .ok([
            "workspace_id": workspaceId.uuidString,
            "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceId),
            "window_id": v2OrNull(windowId?.uuidString),
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "index": v2OrNull(newIndex)
        ])
    }
    func v2WorkspaceRename(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let workspaceId = v2UUID(params, "workspace_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid workspace_id", data: nil)
        }
        let source = v2String(params, "source") ?? "user"
        guard source == "user" || source == "agent" else {
            return .err(code: "invalid_params", message: "source must be \"user\" or \"agent\"", data: nil)
        }
        let setClaudeAutoName = params["claude_auto_name_enabled"] as? Bool
        let conditional = (params["claude_auto_name_if_unnamed"] as? Bool) == true
        let clear = (params["clear"] as? Bool) == true
        if clear, source != "agent" {
            return .err(code: "invalid_params", message: "clear is only valid with source \"agent\"", data: nil)
        }
        let title = (v2String(params, "title") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if setClaudeAutoName != nil {
            guard source == "user", !clear, !conditional, title.isEmpty else {
                return .err(code: "invalid_params", message: "Auto-name settings take no title", data: nil)
            }
        } else if clear != title.isEmpty {
            return .err(
                code: "invalid_params",
                message: clear ? "clear takes no title" : "Missing or invalid title",
                data: nil
            )
        }

        if conditional && (source != "agent" || clear || !Workspace.isClaudeAutoName(title)) {
            return .err(code: "invalid_params", message: "Auto-name requires 2–4 lowercase hyphenated words", data: nil)
        }

        var renamed = false
        var titleApplied = false
        var effectiveTitle = title
        var customTitle: String?
        var agentTitle: String?
        v2MainSync {
            guard let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else { return }
            if let setClaudeAutoName {
                tabManager.setClaudeAutoName(for: workspace, enabled: setClaudeAutoName)
            } else if conditional {
                titleApplied = tabManager.applyClaudeAutoName(title, to: workspace)
            } else if source == "agent" {
                tabManager.setAgentTitle(tabId: workspaceId, title: clear ? nil : title)
                titleApplied = true
            } else {
                tabManager.setCustomTitle(tabId: workspaceId, title: title)
                titleApplied = true
            }
            effectiveTitle = workspace.title
            customTitle = workspace.customTitle
            agentTitle = workspace.agentTitle
            renamed = true
        }

        guard renamed else {
            return .err(code: "not_found", message: "Workspace not found", data: [
                "workspace_id": workspaceId.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceId)
            ])
        }

        let windowId = v2ResolveWindowId(tabManager: tabManager)
        return .ok([
            "workspace_id": workspaceId.uuidString,
            "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceId),
            "window_id": v2OrNull(windowId?.uuidString),
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "title": effectiveTitle,
            "source": source,
            "title_applied": titleApplied,
            "custom_title": v2OrNull(customTitle),
            "agent_title": v2OrNull(agentTitle)
        ])
    }
    func v2WorkspaceNext(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var result: V2CallResult = .err(code: "not_found", message: "No workspace selected", data: nil)
        v2MainSync {
            guard tabManager.selectedTabId != nil else { return }
            v2MaybeFocusWindow(for: tabManager)
            tabManager.selectNextTab()
            guard let workspaceId = tabManager.selectedTabId else { return }
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            result = .ok([
                "workspace_id": workspaceId.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceId),
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId)
            ])
        }
        return result
    }

    func v2WorkspacePrevious(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var result: V2CallResult = .err(code: "not_found", message: "No workspace selected", data: nil)
        v2MainSync {
            guard tabManager.selectedTabId != nil else { return }
            v2MaybeFocusWindow(for: tabManager)
            tabManager.selectPreviousTab()
            guard let workspaceId = tabManager.selectedTabId else { return }
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            result = .ok([
                "workspace_id": workspaceId.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceId),
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId)
            ])
        }
        return result
    }

    func v2WorkspaceLast(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var result: V2CallResult = .err(code: "not_found", message: "No previous workspace in history", data: nil)
        v2MainSync {
            guard let before = tabManager.selectedTabId else { return }
            v2MaybeFocusWindow(for: tabManager)
            tabManager.navigateBack()
            guard let after = tabManager.selectedTabId, after != before else { return }
            let windowId = v2ResolveWindowId(tabManager: tabManager)
            result = .ok([
                "workspace_id": after.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: after),
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId)
            ])
        }
        return result
    }

    func v2WorkspaceAction(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let action = v2ActionKey(params) else {
            return .err(code: "invalid_params", message: "Missing action", data: nil)
        }

        let supportedActions = [
            "pin", "unpin", "rename", "clear_name",
            "move_up", "move_down", "move_top",
            "close_others", "close_above", "close_below",
            "mark_read", "mark_unread"
        ]

        var result: V2CallResult = .err(code: "invalid_params", message: "Unknown workspace action", data: [
            "action": action,
            "supported_actions": supportedActions
        ])

        v2MainSync {
            let requestedWorkspaceId = v2UUID(params, "workspace_id") ?? tabManager.selectedTabId
            guard let workspaceId = requestedWorkspaceId,
                  let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }

            let windowId = v2ResolveWindowId(tabManager: tabManager)

            @MainActor
            func closeWorkspaces(_ workspaces: [Workspace]) -> Int {
                var closed = 0
                for candidate in workspaces where candidate.id != workspace.id {
                    let existedBefore = tabManager.tabs.contains(where: { $0.id == candidate.id })
                    guard existedBefore else { continue }
                    tabManager.closeWorkspace(candidate)
                    if !tabManager.tabs.contains(where: { $0.id == candidate.id }) {
                        closed += 1
                    }
                }
                return closed
            }

            @MainActor
            func finish(_ extras: [String: Any] = [:]) {
                var payload: [String: Any] = [
                    "action": action,
                    "workspace_id": workspace.id.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: workspace.id),
                    "window_id": v2OrNull(windowId?.uuidString),
                    "window_ref": v2Ref(kind: .window, uuid: windowId)
                ]
                for (key, value) in extras {
                    payload[key] = value
                }
                result = .ok(payload)
            }

            switch action {
            case "pin":
                tabManager.setPinned(workspace, pinned: true)
                finish(["pinned": true])

            case "unpin":
                tabManager.setPinned(workspace, pinned: false)
                finish(["pinned": false])

            case "rename":
                guard let titleRaw = v2String(params, "title"),
                      !titleRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    result = .err(code: "invalid_params", message: "Missing or invalid title", data: nil)
                    return
                }
                let title = titleRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                tabManager.setCustomTitle(tabId: workspace.id, title: title)
                finish(["title": title])

            case "clear_name":
                tabManager.clearCustomTitle(tabId: workspace.id)
                finish(["title": workspace.title])

            case "move_up":
                guard let currentIndex = tabManager.tabs.firstIndex(where: { $0.id == workspace.id }) else {
                    result = .err(code: "not_found", message: "Workspace not found", data: nil)
                    return
                }
                _ = tabManager.reorderWorkspace(tabId: workspace.id, toIndex: max(currentIndex - 1, 0))
                finish(["index": v2OrNull(tabManager.tabs.firstIndex(where: { $0.id == workspace.id }))])

            case "move_down":
                guard let currentIndex = tabManager.tabs.firstIndex(where: { $0.id == workspace.id }) else {
                    result = .err(code: "not_found", message: "Workspace not found", data: nil)
                    return
                }
                _ = tabManager.reorderWorkspace(tabId: workspace.id, toIndex: min(currentIndex + 1, tabManager.tabs.count - 1))
                finish(["index": v2OrNull(tabManager.tabs.firstIndex(where: { $0.id == workspace.id }))])

            case "move_top":
                tabManager.moveTabToTop(workspace.id)
                finish(["index": v2OrNull(tabManager.tabs.firstIndex(where: { $0.id == workspace.id }))])

            case "close_others":
                let candidates = tabManager.tabs.filter { $0.id != workspace.id && !$0.isPinned }
                let closed = closeWorkspaces(candidates)
                finish(["closed": closed])

            case "close_above":
                guard let index = tabManager.tabs.firstIndex(where: { $0.id == workspace.id }) else {
                    result = .err(code: "not_found", message: "Workspace not found", data: nil)
                    return
                }
                let candidates = Array(tabManager.tabs.prefix(index)).filter { !$0.isPinned }
                let closed = closeWorkspaces(candidates)
                finish(["closed": closed])

            case "close_below":
                guard let index = tabManager.tabs.firstIndex(where: { $0.id == workspace.id }) else {
                    result = .err(code: "not_found", message: "Workspace not found", data: nil)
                    return
                }
                let candidates: [Workspace]
                if index + 1 < tabManager.tabs.count {
                    candidates = Array(tabManager.tabs.suffix(from: index + 1)).filter { !$0.isPinned }
                } else {
                    candidates = []
                }
                let closed = closeWorkspaces(candidates)
                finish(["closed": closed])

            case "mark_read":
                AppDelegate.shared?.notificationStore?.markRead(forTabId: workspace.id)
                finish()

            case "mark_unread":
                AppDelegate.shared?.notificationStore?.markUnread(forTabId: workspace.id)
                finish()

            default:
                result = .err(code: "invalid_params", message: "Unknown workspace action", data: [
                    "action": action,
                    "supported_actions": supportedActions
                ])
            }
        }

        return result
    }

    func v2TabAction(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let action = v2ActionKey(params) else {
            return .err(code: "invalid_params", message: "Missing action", data: nil)
        }

        let supportedActions = [
            "rename", "clear_name",
            "close_left", "close_right", "close_others",
            "new_terminal_right", "new_browser_right",
            "reload", "duplicate",
            "pin", "unpin", "mark_read", "mark_unread"
        ]

        var result: V2CallResult = .err(code: "invalid_params", message: "Unknown tab action", data: [
            "action": action,
            "supported_actions": supportedActions
        ])

        v2MainSync {
            guard let workspace = v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let allowFocusMutation = v2FocusAllowed()

            let surfaceId = v2UUID(params, "surface_id") ?? v2UUID(params, "tab_id") ?? workspace.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused tab", data: nil)
                return
            }
            guard workspace.panels[surfaceId] != nil else {
                result = .err(code: "not_found", message: "Tab not found", data: [
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                    "tab_id": surfaceId.uuidString,
                    "tab_ref": v2TabRef(uuid: surfaceId)
                ])
                return
            }

            let windowId = v2ResolveWindowId(tabManager: tabManager)

            @MainActor
            func finish(_ extras: [String: Any] = [:]) {
                var payload: [String: Any] = [
                    "action": action,
                    "window_id": v2OrNull(windowId?.uuidString),
                    "window_ref": v2Ref(kind: .window, uuid: windowId),
                    "workspace_id": workspace.id.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: workspace.id),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                    "tab_id": surfaceId.uuidString,
                    "tab_ref": v2TabRef(uuid: surfaceId)
                ]
                if let paneId = workspace.paneId(forPanelId: surfaceId)?.id {
                    payload["pane_id"] = paneId.uuidString
                    payload["pane_ref"] = v2Ref(kind: .pane, uuid: paneId)
                } else {
                    payload["pane_id"] = NSNull()
                    payload["pane_ref"] = NSNull()
                }
                for (key, value) in extras {
                    payload[key] = value
                }
                result = .ok(payload)
            }

            @MainActor
            func insertionIndexToRight(anchorTabId: TabID, inPane paneId: PaneID) -> Int {
                let tabs = workspace.bonsplitController.tabs(inPane: paneId)
                guard let anchorIndex = tabs.firstIndex(where: { $0.id == anchorTabId }) else { return tabs.count }
                let pinnedCount = tabs.reduce(into: 0) { count, tab in
                    if let panelId = workspace.panelIdFromSurfaceId(tab.id),
                       workspace.isPanelPinned(panelId) {
                        count += 1
                    }
                }
                let rawTarget = min(anchorIndex + 1, tabs.count)
                return max(rawTarget, pinnedCount)
            }

            @MainActor
            func closeTabs(_ tabIds: [TabID]) -> (closed: Int, skippedPinned: Int) {
                var closed = 0
                var skippedPinned = 0
                for tabId in tabIds {
                    guard let panelId = workspace.panelIdFromSurfaceId(tabId) else { continue }
                    if workspace.isPanelPinned(panelId) {
                        skippedPinned += 1
                        continue
                    }
                    if workspace.panels.count <= 1 {
                        break
                    }
                    if workspace.closePanel(panelId, force: true) {
                        closed += 1
                    }
                }
                return (closed, skippedPinned)
            }

            switch action {
            case "rename":
                guard let titleRaw = v2String(params, "title"),
                      !titleRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    result = .err(code: "invalid_params", message: "Missing or invalid title", data: nil)
                    return
                }
                let title = titleRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                workspace.setPanelCustomTitle(panelId: surfaceId, title: title)
                finish(["title": title])

            case "clear_name":
                workspace.setPanelCustomTitle(panelId: surfaceId, title: nil)
                finish()

            case "pin":
                workspace.setPanelPinned(panelId: surfaceId, pinned: true)
                finish(["pinned": true])

            case "unpin":
                workspace.setPanelPinned(panelId: surfaceId, pinned: false)
                finish(["pinned": false])

            case "mark_read", "mark_as_read":
                workspace.markPanelRead(surfaceId)
                finish()

            case "mark_unread", "mark_as_unread":
                workspace.markPanelUnread(surfaceId)
                finish()

            case "reload", "reload_tab":
                guard let browserPanel = workspace.browserPanel(for: surfaceId) else {
                    result = .err(code: "invalid_state", message: "Reload is only available for browser tabs", data: nil)
                    return
                }
                browserPanel.reload()
                finish()

            case "duplicate", "duplicate_tab":
                guard let anchorTabId = workspace.surfaceIdFromPanelId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId),
                      let browserPanel = workspace.browserPanel(for: surfaceId) else {
                    result = .err(code: "invalid_state", message: "Duplicate is only available for browser tabs", data: nil)
                    return
                }

                let targetIndex = insertionIndexToRight(anchorTabId: anchorTabId, inPane: paneId)
                guard let newPanel = workspace.newBrowserSurface(
                    inPane: paneId,
                    url: browserPanel.currentURL,
                    focus: allowFocusMutation
                ) else {
                    result = .err(code: "internal_error", message: "Failed to duplicate tab", data: nil)
                    return
                }
                _ = workspace.reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
                finish([
                    "created_surface_id": newPanel.id.uuidString,
                    "created_surface_ref": v2Ref(kind: .surface, uuid: newPanel.id),
                    "created_tab_id": newPanel.id.uuidString,
                    "created_tab_ref": v2TabRef(uuid: newPanel.id)
                ])

            case "new_terminal_right", "new_terminal_to_right", "new_terminal_tab_to_right":
                guard let anchorTabId = workspace.surfaceIdFromPanelId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Tab pane not found", data: nil)
                    return
                }

                let targetIndex = insertionIndexToRight(anchorTabId: anchorTabId, inPane: paneId)
                guard let newPanel = DaemonOwnedPanes.terminalTab(in: workspace, pane: paneId, focus: allowFocusMutation) else {
                    result = .err(code: "internal_error", message: "Failed to create tab", data: nil)
                    return
                }
                _ = workspace.reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
                finish([
                    "created_surface_id": newPanel.id.uuidString,
                    "created_surface_ref": v2Ref(kind: .surface, uuid: newPanel.id),
                    "created_tab_id": newPanel.id.uuidString,
                    "created_tab_ref": v2TabRef(uuid: newPanel.id)
                ])

            case "new_browser_right", "new_browser_to_right", "new_browser_tab_to_right":
                guard let anchorTabId = workspace.surfaceIdFromPanelId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Tab pane not found", data: nil)
                    return
                }

                let urlRaw = v2String(params, "url")
                let url = urlRaw.flatMap { URL(string: $0) }
                if urlRaw != nil && url == nil {
                    result = .err(code: "invalid_params", message: "Invalid URL", data: ["url": v2OrNull(urlRaw)])
                    return
                }

                let targetIndex = insertionIndexToRight(anchorTabId: anchorTabId, inPane: paneId)
                guard let newPanel = workspace.newBrowserSurface(inPane: paneId, url: url, focus: allowFocusMutation) else {
                    result = .err(code: "internal_error", message: "Failed to create tab", data: nil)
                    return
                }
                _ = workspace.reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
                finish([
                    "created_surface_id": newPanel.id.uuidString,
                    "created_surface_ref": v2Ref(kind: .surface, uuid: newPanel.id),
                    "created_tab_id": newPanel.id.uuidString,
                    "created_tab_ref": v2TabRef(uuid: newPanel.id)
                ])

            case "close_left", "close_to_left":
                guard let anchorTabId = workspace.surfaceIdFromPanelId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Tab pane not found", data: nil)
                    return
                }
                let tabs = workspace.bonsplitController.tabs(inPane: paneId)
                guard let index = tabs.firstIndex(where: { $0.id == anchorTabId }) else {
                    result = .err(code: "not_found", message: "Tab not found in pane", data: nil)
                    return
                }
                let targetIds = Array(tabs.prefix(index).map(\.id))
                let closeResult = closeTabs(targetIds)
                finish(["closed": closeResult.closed, "skipped_pinned": closeResult.skippedPinned])

            case "close_right", "close_to_right":
                guard let anchorTabId = workspace.surfaceIdFromPanelId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Tab pane not found", data: nil)
                    return
                }
                let tabs = workspace.bonsplitController.tabs(inPane: paneId)
                guard let index = tabs.firstIndex(where: { $0.id == anchorTabId }) else {
                    result = .err(code: "not_found", message: "Tab not found in pane", data: nil)
                    return
                }
                let targetIds = (index + 1 < tabs.count) ? Array(tabs.suffix(from: index + 1).map(\.id)) : []
                let closeResult = closeTabs(targetIds)
                finish(["closed": closeResult.closed, "skipped_pinned": closeResult.skippedPinned])

            case "close_others", "close_other_tabs":
                guard let anchorTabId = workspace.surfaceIdFromPanelId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Tab pane not found", data: nil)
                    return
                }
                let targetIds = workspace.bonsplitController.tabs(inPane: paneId)
                    .map(\.id)
                    .filter { $0 != anchorTabId }
                let closeResult = closeTabs(targetIds)
                finish(["closed": closeResult.closed, "skipped_pinned": closeResult.skippedPinned])

            default:
                result = .err(code: "invalid_params", message: "Unknown tab action", data: [
                    "action": action,
                    "supported_actions": supportedActions
                ])
            }
        }

        return result
    }

}
