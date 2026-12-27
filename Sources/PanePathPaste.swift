import AppKit
import Foundation

/// Pastes a file path that was copied in a terminal pane as the file itself.
///
/// A copied path names a file on the machine of the pane it was copied in.
/// Pasted into a pane on another machine the text alone names nothing, or
/// names an unrelated file that happens to have the same path. So a copy
/// records which pane it came from, and a paste fetches the file from there.
///
/// Cmd+V does this in a pane that runs a coding agent, which needs a file it
/// can read. In a shell it pastes the text; Paste as File (Cmd+Option+V)
/// brings the file into the pane's current directory.
enum PanePathPaste {
    /// The pane a copied path came from, on the pasteboard beside its text.
    ///
    /// Any app can write this pasteboard type, so it only counts with this
    /// launch's token, like `PaneFileTransfer.Reference`.
    struct Origin: Codable, Equatable {
        let sourcePanelId: UUID
        var token: UUID = PaneFileTransfer.Reference.launchToken

        static let pasteboardType = NSPasteboard.PasteboardType("com.termmesh.pane-copy-origin")

        /// Add the origin to `text`, just written to `pasteboard`, when the
        /// text is a path. Other copies carry nothing extra.
        func add(to pasteboard: NSPasteboard, for text: String) {
            guard PanePathPaste.path(fromCopied: text, allowingRootFile: true) != nil,
                  let data = try? JSONEncoder().encode(self) else { return }
            pasteboard.addTypes([Self.pasteboardType], owner: nil)
            pasteboard.setData(data, forType: Self.pasteboardType)
        }

        static func read(from pasteboard: NSPasteboard) -> Origin? {
            guard let data = pasteboard.data(forType: pasteboardType),
                  let origin = try? JSONDecoder().decode(Origin.self, from: data),
                  origin.token == PaneFileTransfer.Reference.launchToken else { return nil }
            return origin
        }
    }

    private static let longestPath = 4096

    /// The one absolute or `~/` path that copied text consists of, or nil.
    ///
    /// The first name must be followed by another one, so `/review src/a` is
    /// a slash command and not a path. `allowingRootFile` drops that rule for
    /// callers where the user asked for a file, so `/vmlinuz` counts too.
    /// A program that wraps its own output breaks a long path into lines,
    /// which are joined again when none of them holds a space.
    static func path(fromCopied text: String, allowingRootFile: Bool = false) -> String? {
        guard text.utf8.count <= longestPath else { return nil }
        let lines = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.count > 1 {
            guard lines.allSatisfy({ !$0.isEmpty && !$0.contains(" ") }) else { return nil }
        }
        guard let path = PaneFileTransfer.path(fromSelection: lines.joined()),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        if path.hasPrefix("~/") { return path.count > 2 ? path : nil }
        guard path.hasPrefix("/"), !path.hasPrefix("//") else { return nil }
        if allowingRootFile { return path.count > 1 ? path : nil }
        let firstWord = path.dropFirst().prefix { $0 != " " }
        return firstWord.contains("/") ? path : nil
    }

    // MARK: - Cmd+V

    enum Decision {
        /// Paste the clipboard text as it is.
        case text
        /// Paste what this returns once it is ready, or the text when nil.
        case deferred(@MainActor () async -> String?)
    }

    /// What Cmd+V does with `pasteboard` in a pane, or nil when it holds a
    /// file of this Mac, which `RemotePasteTransfer` sends to a remote pane.
    @MainActor
    static func decision(for pasteboard: NSPasteboard, intoPanel targetPanelId: UUID) -> Decision? {
        if let reference = PaneFileTransfer.Reference.read(from: pasteboard) {
            return .deferred {
                let text = await PaneFileTransfer.pasteText(for: reference, intoPanel: targetPanelId)
                if text == nil { NSSound.beep() }
                return text
            }
        }
        guard GhosttyPasteboardHelper.holdsPlainText(pasteboard) else { return nil }
        guard let (_, target) = PaneFileTransfer.terminalPanel(id: targetPanelId),
              let cli = target.agentCLI, takesFiles(cli) else { return .text }
        // A path copied outside a pane is a path on this Mac.
        guard let origin = Origin.read(from: pasteboard) else { return nil }
        guard let path = pasteboard.string(forType: .string).flatMap({ path(fromCopied: $0) }) else {
            // A slash command or a file in `/`. The old transfer looks for it
            // on this Mac, which is right only for a pane of this Mac.
            return PaneFileTransfer.endpoint(ofPanel: origin.sourcePanelId) == .success(.local) ? nil : .text
        }
        guard origin.sourcePanelId != targetPanelId,
              needsCopy(from: origin.sourcePanelId, to: targetPanelId) else { return .text }
        return .deferred {
            let outcome = await bring(
                path, copiedIn: origin.sourcePanelId, toPanel: targetPanelId, placement: .pasteCache
            )
            switch outcome {
            case .success(let placed):
                return GhosttyNSView.escapeDropForShell(placed)
            case .failure(let failure):
                RemoteWorkLog.info("Copied path pasted as text: \(failure.message)")
                // Text that only looked like a file is an ordinary paste.
                switch failure {
                case .sourceMissing, .notARegularFile: break
                default: NSSound.beep()
                }
                return nil
            }
        }
    }

    /// Whether the foreground app of a pane is a coding agent. The other
    /// reported apps (editors, multiplexers, runtimes) take text.
    static func takesFiles(_ cli: TerminalAgentCLI) -> Bool {
        WorkspaceTeamAdoptDraft.agentCLIs.contains(cli.rawValue)
    }

    @MainActor
    private static func needsCopy(from sourcePanelId: UUID, to targetPanelId: UUID) -> Bool {
        guard case .success(let source) = PaneFileTransfer.endpoint(ofPanel: sourcePanelId),
              case .success(let target) = PaneFileTransfer.endpoint(ofPanel: targetPanelId)
        else { return true }
        return source != target
    }

    // MARK: - Paste as File

    /// The path "Paste as File" would bring, or nil when `pasteboard` names
    /// no file.
    static func filePath(on pasteboard: NSPasteboard) -> String? {
        guard GhosttyPasteboardHelper.holdsPlainText(pasteboard) else { return nil }
        return pasteboard.string(forType: .string).flatMap { path(fromCopied: $0, allowingRootFile: true) }
    }

    // MARK: - Transfer

    enum Placement {
        /// The per-user paste cache, under a name no other paste has. A
        /// program can put a path on the clipboard, so a plain Cmd+V must not
        /// create a file it named in the user's project.
        case pasteCache
        case currentDirectory
    }

    /// The path on the target pane's host that names the file `path` names in
    /// the pane it was copied in. The file is copied when the hosts differ.
    /// A nil source is this Mac.
    @MainActor
    static func bring(
        _ path: String,
        copiedIn sourcePanelId: UUID?,
        toPanel targetPanelId: UUID,
        placement: Placement
    ) async -> Result<String, PaneFileTransfer.Failure> {
        if sourcePanelId == targetPanelId { return .success(path) }
        let source: PaneFileTransfer.Endpoint
        switch sourcePanelId.map(PaneFileTransfer.endpoint(ofPanel:)) ?? .success(.local) {
        case .success(let endpoint): source = endpoint
        case .failure(.paneNotFound):
            return .failure(.unsupportedPane("The pane this path was copied from is closed"))
        case .failure(let failure): return .failure(failure)
        }
        let target: PaneFileTransfer.Endpoint
        switch PaneFileTransfer.endpoint(ofPanel: targetPanelId) {
        case .success(let endpoint): target = endpoint
        case .failure(let failure): return .failure(failure)
        }
        guard source != target else { return .success(path) }

        let from = PaneFileTransfer.Location(endpoint: source, directory: "/")
        switch placement {
        case .currentDirectory:
            switch await PaneFileTransfer.location(ofPanel: targetPanelId) {
            case .success(let to):
                return await offMain { PaneFileTransfer.copy(path: path, from: from, to: to).map(\.path) }
            case .failure(let failure):
                return .failure(failure)
            }
        case .pasteCache:
            return await offMain { copyToPasteCache(path, from: from, on: target) }
        }
    }

    static func copyToPasteCache(
        _ path: String,
        from source: PaneFileTransfer.Location,
        on target: PaneFileTransfer.Endpoint
    ) -> Result<String, PaneFileTransfer.Failure> {
        let cache = PaneFileTransfer.run(RemotePasteTransfer.remoteDirectoryScript, on: target)
        guard cache.status == 0, cache.output.hasPrefix("/"), !cache.output.contains("\n") else {
            return .failure(.destinationUnavailable("the paste cache on \(target.hostLabel)"))
        }
        return PaneFileTransfer.copy(
            path: path,
            from: source,
            to: PaneFileTransfer.Location(endpoint: target, directory: cache.output),
            name: RemotePasteTransfer.uniqueName(for: path)
        ).map(\.path)
    }

    private static func offMain<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}
