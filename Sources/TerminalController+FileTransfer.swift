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
}
