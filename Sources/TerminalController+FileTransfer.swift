import Foundation

extension TerminalController {
    /// `file.copy`: copy a file into a pane's current directory.
    ///
    /// Without `from_surface`, `path` is an absolute path on this Mac.
    /// With it, `path` is on that pane's host, relative paths resolving from
    /// its current directory. Runs on the socket client's own thread: only
    /// the pane lookup touches the main actor, and the copy itself can take
    /// minutes. Never focuses anything.
    func dispatchFileCopy(params: [String: Any], id: Any?) -> String {
        guard let path = v2String(params, "path") else {
            return v2Error(id: id, code: "invalid_params", message: "Missing path")
        }
        guard params["to_surface"] != nil else {
            return v2Error(id: id, code: "invalid_params", message: "Missing to_surface")
        }
        guard let targetId = v2UUID(params, "to_surface") else {
            return v2Error(id: id, code: "not_found", message: "Unknown to_surface")
        }
        let sourceId = v2UUID(params, "from_surface")
        if params["from_surface"] != nil, sourceId == nil {
            return v2Error(id: id, code: "not_found", message: "Unknown from_surface")
        }
        if sourceId == nil, !path.hasPrefix("/") {
            return v2Error(id: id, code: "invalid_params", message: "path must be absolute without from_surface")
        }
        let cap = v2Int(params, "cap_bytes").map(Int64.init) ?? PaneFileTransfer.defaultCapBytes
        guard cap > 0 else {
            return v2Error(id: id, code: "invalid_params", message: "cap_bytes must be positive")
        }

        let semaphore = DispatchSemaphore(value: 0)
        var resolved: Result<(PaneFileTransfer.Location, PaneFileTransfer.Location), PaneFileTransfer.Failure>
            = .failure(.paneNotFound)
        let task = Task { @MainActor in
            defer { semaphore.signal() }
            let source: Result<PaneFileTransfer.Location, PaneFileTransfer.Failure>
            if let sourceId {
                source = await PaneFileTransfer.location(ofPanel: sourceId)
            } else {
                source = .success(PaneFileTransfer.Location(endpoint: .local, directory: "/"))
            }
            let target = await PaneFileTransfer.location(ofPanel: targetId)
            resolved = source.flatMap { from in target.map { (from, $0) } }
        }
        if semaphore.wait(timeout: .now() + 20) == .timedOut {
            task.cancel()
            return v2Error(id: id, code: "timeout", message: "The pane's host did not answer in time")
        }

        let outcome = resolved.flatMap { source, target in
            PaneFileTransfer.copy(path: path, from: source, to: target, cap: cap)
        }
        switch outcome {
        case .success(let placed):
            return v2Ok(id: id, result: [
                "path": placed.path,
                "bytes": placed.bytes,
                "host": placed.host,
            ])
        case .failure(let failure):
            return v2Error(id: id, code: failure.code, message: failure.message)
        }
    }

    #if DEBUG
    /// `debug.link_open`: record the links panes ask to open instead of opening
    /// them (`record`), answer the questions with yes (`accept`), say whether the
    /// user just acted in the pane (`gesture`, null for the real answer), and
    /// report links and questions together with the running port forwards.
    func v2DebugLinkOpen(params: [String: Any]) -> V2CallResult {
        var status: [String: Any]?
        let completed = v2MainExec {
            let opener = PeerLinkOpener.shared
            if let record = params["record"] as? Bool { opener.debugRecordsLinks = record }
            if let accept = params["accept"] as? Bool { opener.debugAccepts = accept }
            if let gesture = params["gesture"] { opener.debugGesture = gesture as? Bool }
            status = opener.debugStatus()
        }
        guard completed, let status else { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return .ok(status)
    }

    /// `debug.terminal.paste`: run a pane's own paste binding, the path
    /// Cmd+V takes, so a test reaches the clipboard handling without
    /// keystrokes or focus. `as_file` runs Paste as File instead.
    func v2DebugTerminalPaste(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        var outcome: Bool?
        let completed = v2MainExec {
            guard let panel = self.v2ResolveWorkspace(params: params, tabManager: tabManager)?
                .terminalPanel(for: surfaceId) else { return }
            if (params["as_file"] as? Bool) == true {
                panel.surface.pasteAsFile()
                outcome = true
            } else {
                outcome = panel.performBindingAction("paste_from_clipboard")
            }
        }
        guard completed else { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        guard let outcome else { return .err(code: "not_found", message: "No such terminal surface", data: nil) }
        return .ok(["pasted": outcome])
    }
    #endif
}
