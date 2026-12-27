import AppKit
import Foundation

/// Copies one file into a pane's current directory, on whichever machine the
/// pane runs.
///
/// This app is the relay. It already reaches every peer over SSH, so the
/// bytes go source → this Mac → destination and two peers never need SSH
/// trust between themselves. Local panes take the same path through
/// `/bin/sh`, which keeps one placement script for both sides.
///
/// Like `RemotePasteTransfer` this is a one-shot copy, not a sync. It never
/// overwrites: a name already taken gets `-1`, `-2`, … before its extension.
enum PaneFileTransfer {
    enum Endpoint: Equatable, Sendable {
        case local
        case ssh(RemotePasteTransfer.Destination)

        var hostLabel: String {
            switch self {
            case .local: return "local"
            case .ssh(let destination): return destination.sshTarget
            }
        }
    }

    /// A directory on a host: where a pane is, or where a source path is
    /// resolved from.
    struct Location: Equatable, Sendable {
        let endpoint: Endpoint
        let directory: String
    }

    struct Placed: Equatable, Sendable {
        let path: String
        let bytes: Int64
        let host: String
    }

    enum Failure: Error, Equatable {
        case paneNotFound
        case unsupportedPane(String)
        case noDirectory
        case invalidName(String)
        case sourceMissing(String)
        case notARegularFile(String)
        case sourceUnreadable(String)
        case tooLarge(bytes: Int64, cap: Int64)
        case destinationUnavailable(String)
        case incomplete(expected: Int64)
        case transport(String)

        /// Socket error code. Matches the v2 vocabulary where one exists.
        var code: String {
            switch self {
            case .paneNotFound: return "not_found"
            case .unsupportedPane, .noDirectory: return "unavailable"
            case .invalidName, .notARegularFile: return "invalid_params"
            case .sourceMissing: return "not_found"
            case .sourceUnreadable: return "permission_denied"
            case .tooLarge: return "too_large"
            case .destinationUnavailable: return "unavailable"
            case .incomplete, .transport: return "transfer_failed"
            }
        }

        var message: String {
            switch self {
            case .paneNotFound: return "No such terminal pane"
            case .unsupportedPane(let why): return why
            case .noDirectory: return "The pane has not reported its current directory"
            case .invalidName(let name): return "Cannot use \"\(name)\" as a file name"
            case .sourceMissing(let path): return "No such file: \(path)"
            case .notARegularFile(let path): return "Not a regular file (folders are not supported yet): \(path)"
            case .sourceUnreadable(let path): return "Cannot read \(path)"
            case .tooLarge(let bytes, let cap): return "File is \(bytes) bytes; the limit is \(cap)"
            case .destinationUnavailable(let directory): return "Cannot write into \(directory)"
            case .incomplete(let expected): return "The copy stopped before all \(expected) bytes arrived"
            case .transport(let detail): return detail
            }
        }
    }

    static let defaultCapBytes: Int64 = 2 << 30

    // MARK: - Names

    /// The file name to create, or nil when `name` cannot be one. A leading
    /// `-` is dropped so the name never reads as an option to a later
    /// command an agent runs on it.
    static func sanitizedName(_ name: String) -> String? {
        guard !name.contains("/"), !name.contains("\0"),
              !name.contains("\n"), !name.contains("\r") else { return nil }
        let trimmed = String(name.drop(while: { $0 == "-" }))
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return nil }
        return trimmed
    }

    private static let compoundExtensions = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst"]

    /// Where a collision suffix goes: `a.txt` → `a` + `.txt`,
    /// `archive.tar.gz` → `archive` + `.tar.gz`, `.env` → `.env` + "".
    static func collisionParts(of name: String) -> (stem: String, ext: String) {
        let lower = name.lowercased()
        for ext in compoundExtensions where lower.hasSuffix(ext) && name.count > ext.count {
            return (String(name.dropLast(ext.count)), String(name.suffix(ext.count)))
        }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }

    /// The path a terminal selection names, or nil when it cannot name one.
    ///
    /// A selection is whatever the user dragged over: surrounding blanks, a
    /// quoted path, or the backslash-escaped form a dropped path is pasted in
    /// (`drop\ me.txt`). Each is reduced to the plain path.
    static func path(fromSelection text: String) -> String? {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, !path.contains("\n"), !path.contains("\r") else { return nil }
        for quote in ["'", "\""] where path.count >= 2 && path.hasPrefix(quote) && path.hasSuffix(quote) {
            return String(path.dropFirst().dropLast())
        }
        var unescaped = ""
        var escaping = false
        for character in path {
            if escaping {
                unescaped.append(character)
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                unescaped.append(character)
            }
        }
        path = unescaped
        return path.isEmpty ? nil : path
    }

    /// `path` as an absolute path on the source host. A `~/` path stays as it
    /// is: only that host knows its home directory (`shellPath`).
    static func resolvedPath(_ path: String, from directory: String) -> String {
        if path.hasPrefix("/") || path.hasPrefix("~/") { return path }
        return directory.hasSuffix("/") ? directory + path : directory + "/" + path
    }

    // MARK: - Scripts

    /// `path` as one shell word; `~/` becomes the home directory of the host
    /// that runs the script.
    private static func shellPath(_ path: String) -> String {
        path.hasPrefix("~/")
            ? "\"$HOME\"/" + RemotePasteTransfer.shellQuotePath(String(path.dropFirst(2)))
            : RemotePasteTransfer.shellQuotePath(path)
    }

    /// Exit 3: missing, 4: not a regular file, 5: unreadable. Prints the size.
    static func probeScript(path: String) -> String {
        let p = shellPath(path)
        return "p=\(p); [ -e \"$p\" ] || exit 3; [ -f \"$p\" ] || exit 4; [ -r \"$p\" ] || exit 5; wc -c < \"$p\""
    }

    static func readScript(path: String) -> String {
        "exec cat -- \(shellPath(path))"
    }

    /// Reads exactly `bytes` from stdin into `directory` and prints the
    /// final absolute path.
    ///
    /// The bytes land in a temp file first and are hard-linked to the final
    /// name: `ln` fails instead of replacing an existing file, so the check
    /// and the claim are one step. `mktemp` creates the temp file
    /// exclusively: a fixed name could be planted as a symlink in a shared
    /// directory such as /tmp and make a root copy write through it. The
    /// temp file starts 0600, so it gets the mode the umask would give. File systems without hard links fall back
    /// to a noclobber redirect. A short stream (the source vanished or the
    /// connection dropped) exits 8 and leaves nothing behind.
    /// A directory whose path holds a line break exits 9 before anything is
    /// written: the reported path could not be told apart from the line that
    /// ends it, and a caller that pastes it would type the break as Return.
    /// Exit 3: directory missing or not writable, 5: no free name, 6: write
    /// failed, 8: wrong byte count, 9: line break in the directory path.
    static func placementScript(directory: String, name: String, bytes: Int64) -> String {
        let (stem, ext) = collisionParts(of: name)
        let q = RemotePasteTransfer.shellQuotePath
        return """
        d=\(q(directory)); n=\(q(name)); stem=\(q(stem)); ext=\(q(ext)); want=\(bytes)
        cd -- "$d" 2>/dev/null && [ -w . ] || exit 3
        nl='
        '
        here=$(pwd -P; printf x); here=${here%?x}
        case "$d$here" in *"$nl"*) exit 9;; esac
        t=$(mktemp ./.tm-incoming.XXXXXX) || exit 6
        trap 'rm -f -- "$t"' 0
        trap 'exit 1' 1 2 15
        chmod "$(printf '%o' $((0666 & ~0$(umask))))" "$t" || exit 6
        head -c $((want + 1)) > "$t" || exit 6
        got=$(wc -c < "$t" | tr -d ' ')
        [ "$got" -eq "$want" ] || exit 8
        i=0
        while :; do
          if ln -- "$t" "$n" 2>/dev/null; then break; fi
          if [ ! -e "$n" ] && [ ! -h "$n" ]; then
            if (set -C; cat -- "$t" > "$n") 2>/dev/null; then break; fi
            [ -e "$n" ] || [ -h "$n" ] || exit 6
          fi
          i=$((i + 1)); [ "$i" -le 999 ] || exit 5
          n="$stem-$i$ext"
        done
        printf '%s/%s\\n' "$here" "$n"
        """
    }

    // MARK: - Transfer

    /// Copy `path` (absolute, or relative to `source.directory`) into
    /// `target.directory`, as `name` or else under its own name. Blocking:
    /// call it off the main thread.
    static func copy(
        path: String,
        from source: Location,
        to target: Location,
        name: String? = nil,
        cap: Int64 = defaultCapBytes,
        timeout: TimeInterval = transferTimeout
    ) -> Result<Placed, Failure> {
        let sourcePath = resolvedPath(path, from: source.directory)
        let rawName = name ?? (sourcePath as NSString).lastPathComponent
        guard let name = sanitizedName(rawName) else { return .failure(.invalidName(rawName)) }

        let started = Date()
        let probe = run(probeScript(path: sourcePath), on: source.endpoint)
        let bytes: Int64
        switch probe.status {
        case 0:
            guard let size = Int64(probe.output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return .failure(.transport("Could not read the size of \(sourcePath)"))
            }
            bytes = size
        case 3: return .failure(.sourceMissing(sourcePath))
        case 4: return .failure(.notARegularFile(sourcePath))
        case 5: return .failure(.sourceUnreadable(sourcePath))
        default: return .failure(.transport(transportDetail(probe, host: source.endpoint)))
        }
        guard bytes <= cap else { return .failure(.tooLarge(bytes: bytes, cap: cap)) }

        guard let reader = process(readScript(path: sourcePath), on: source.endpoint),
              let writer = process(
                  placementScript(directory: target.directory, name: name, bytes: bytes),
                  on: target.endpoint
              )
        else { return .failure(.transport("Invalid SSH settings")) }
        let stream = Pipe()
        let readerErrors = Pipe(), writerOutput = Pipe(), writerErrors = Pipe()
        reader.standardInput = FileHandle.nullDevice
        reader.standardOutput = stream
        reader.standardError = readerErrors
        writer.standardInput = stream
        writer.standardOutput = writerOutput
        writer.standardError = writerErrors
        do {
            try writer.run()
            do {
                try reader.run()
            } catch {
                writer.terminate()
                throw error
            }
        } catch {
            return .failure(.transport("Could not start the copy: \(error.localizedDescription)"))
        }
        // Both children hold their own copies now. Ours must close, or the
        // writer never sees end-of-file and a dead writer never stops the
        // reader with SIGPIPE.
        try? stream.fileHandleForWriting.close()
        try? stream.fileHandleForReading.close()
        let deadline = stopAfter(timeout, [writer, reader])

        let placedOutput = String(decoding: writerOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let writerDetail = String(decoding: writerErrors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let readerDetail = String(decoding: readerErrors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        writer.waitUntilExit()
        reader.waitUntilExit()
        deadline.cancel()
        if deadline.fired {
            return .failure(.transport(
                "The copy did not finish within \(Int(timeout / 60)) minutes and was stopped"
            ))
        }

        switch writer.terminationStatus {
        case 0:
            let placed = placedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard placed.hasPrefix("/"), !placed.contains("\n") else {
                return .failure(.transport("The destination did not report where the file landed"))
            }
            RemoteWorkLog.infoOffMain(
                "Copied \(name) (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))) "
                    + "\(source.endpoint.hostLabel) → \(target.endpoint.hostLabel):\(placed) "
                    + "in \(String(format: "%.1fs", Date().timeIntervalSince(started)))"
            )
            return .success(Placed(path: placed, bytes: bytes, host: target.endpoint.hostLabel))
        case 3: return .failure(.destinationUnavailable(target.directory))
        case 8:
            // The writer only sees a short stream; the reader's own error,
            // when it has one, says why.
            let why = readerDetail.trimmingCharacters(in: .whitespacesAndNewlines)
            return why.isEmpty || reader.terminationStatus == 0
                ? .failure(.incomplete(expected: bytes))
                : .failure(.transport(lastLine(why)))
        case 5: return .failure(.transport("No free name for \(name) in \(target.directory)"))
        case 6: return .failure(.destinationUnavailable(target.directory))
        case 9: return .failure(.transport("Cannot copy into a folder whose path contains a line break: \(target.directory)"))
        default:
            let why = lastLine(writerDetail.trimmingCharacters(in: .whitespacesAndNewlines))
            return .failure(.transport(why.isEmpty
                ? "Copy to \(target.endpoint.hostLabel) failed (exit \(writer.terminationStatus))"
                : why))
        }
    }

    // MARK: - Processes

    /// How long one copy may run, the same as `tm-agent file`'s wait. A
    /// stream that stalls with the connection still up would otherwise hold
    /// both children, the socket client's thread, and the destination's temp
    /// file forever.
    static let transferTimeout: TimeInterval = 30 * 60

    final class Deadline {
        private let lock = NSLock()
        private var cancelled = false
        private var didFire = false
        // Weak, because the timer keeps this object until it runs: strong
        // references would hold every finished copy's processes and pipes
        // for the whole timeout.
        private let processes: [() -> Process?]

        fileprivate init(_ processes: [Process]) {
            self.processes = processes.map { process in { [weak process] in process } }
        }

        /// Whether the timeout stopped a process that was still running.
        var fired: Bool { lock.lock(); defer { lock.unlock() }; return didFire }

        func cancel() { lock.lock(); cancelled = true; lock.unlock() }

        fileprivate func fire() {
            lock.lock()
            defer { lock.unlock() }
            guard !cancelled else { return }
            for process in processes.compactMap({ $0() }) where process.isRunning {
                process.terminate()
                didFire = true
            }
        }
    }

    static func stopAfter(_ timeout: TimeInterval, _ processes: [Process]) -> Deadline {
        let deadline = Deadline(processes)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            deadline.fire()
        }
        return deadline
    }

    /// SSH gives up dialing after this long instead of holding the socket
    /// client's thread on an unreachable peer.
    private static let connectTimeoutSeconds = 15

    static func process(_ script: String, on endpoint: Endpoint) -> Process? {
        let process = Process()
        switch endpoint {
        case .local:
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
        case .ssh(let destination):
            guard let arguments = RemotePasteTransfer.sshArguments(
                to: destination,
                command: RemotePasteTransfer.remoteCommand(script, for: destination)
            ) else { return nil }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            if let environment = RemotePasteTransfer.environment(for: destination) {
                process.environment = environment
            }
            // ServerAlive ends a copy whose connection died without a reset,
            // which would otherwise wait for the transfer timeout.
            process.arguments = [
                "-o", "ConnectTimeout=\(connectTimeoutSeconds)",
                "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4",
            ] + arguments
        }
        return process
    }

    struct Outcome {
        let status: Int32
        let output: String
        let errors: String
    }

    static func run(_ script: String, on endpoint: Endpoint) -> Outcome {
        guard let process = process(script, on: endpoint) else {
            return Outcome(status: -1, output: "", errors: "Invalid SSH settings")
        }
        let output = Pipe(), errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return Outcome(status: -1, output: "", errors: error.localizedDescription)
        }
        let out = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return Outcome(status: process.terminationStatus, output: out, errors: err)
    }

    private static func transportDetail(_ outcome: Outcome, host: Endpoint) -> String {
        let why = lastLine(outcome.errors.trimmingCharacters(in: .whitespacesAndNewlines))
        return why.isEmpty ? "Could not reach \(host.hostLabel) (exit \(outcome.status))" : why
    }

    private static func lastLine(_ text: String) -> String {
        text.split(separator: "\n").last.map(String.init) ?? text
    }

    // MARK: - Clipboard

    /// A file in a pane, put on the clipboard by "Copy Selected Path". The
    /// plain-text flavour is the absolute path, so pasting outside term-mesh
    /// still gives the path; a term-mesh pane reads the reference instead.
    ///
    /// Any app can write this pasteboard type, so a reference only counts
    /// when it carries this launch's token: otherwise a planted reference
    /// would copy a file the user never chose from one of their hosts to
    /// another on the next Cmd+V.
    struct Reference: Codable, Equatable {
        let sourcePanelId: UUID
        let path: String
        var token: UUID = Reference.launchToken

        static let pasteboardType = NSPasteboard.PasteboardType("com.termmesh.pane-file-reference")
        static let launchToken = UUID()

        func write(to pasteboard: NSPasteboard) {
            pasteboard.clearContents()
            pasteboard.declareTypes([Self.pasteboardType, .string], owner: nil)
            pasteboard.setString(path, forType: .string)
            if let data = try? JSONEncoder().encode(self) {
                pasteboard.setData(data, forType: Self.pasteboardType)
            }
        }

        static func read(from pasteboard: NSPasteboard) -> Reference? {
            guard let data = pasteboard.data(forType: pasteboardType),
                  let reference = try? JSONDecoder().decode(Reference.self, from: data),
                  reference.token == launchToken,
                  reference.path.hasPrefix("/") || reference.path.hasPrefix("~/"),
                  !reference.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { return nil }
            return reference
        }
    }

    /// Whether a file must be copied for `target` to open it: a pane on the
    /// source's own host reads the original path.
    static func needsCopy(from source: Location, to target: Location) -> Bool {
        source.endpoint != target.endpoint
    }

    /// The text to paste for `reference` into a pane: a path that exists on
    /// that pane's host, shell-escaped. A pane on another host gets the file
    /// copied into its current directory first. Nil when that failed; the
    /// reason is logged.
    @MainActor
    static func pasteText(for reference: Reference, intoPanel targetPanelId: UUID) async -> String? {
        let source = await location(ofPanel: reference.sourcePanelId)
        let target = await location(ofPanel: targetPanelId)
        let outcome: Result<String, Failure>
        switch (source, target) {
        case (.failure(let failure), _), (_, .failure(let failure)):
            outcome = .failure(failure)
        case (.success(let from), .success(let to)) where !needsCopy(from: from, to: to):
            outcome = .success(reference.path)
        case (.success(let from), .success(let to)):
            outcome = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: copy(path: reference.path, from: from, to: to).map(\.path))
                }
            }
        }
        switch outcome {
        case .success(let path):
            return GhosttyNSView.escapeDropForShell(path)
        case .failure(let failure):
            RemoteWorkLog.info("Pasted file not copied: \(failure.message)")
            return nil
        }
    }

    // MARK: - Panes

    /// The machine a terminal pane's shell runs on.
    @MainActor
    static func endpoint(ofPanel panelId: UUID) -> Result<Endpoint, Failure> {
        guard let (_, panel) = terminalPanel(id: panelId) else { return .failure(.paneNotFound) }
        return endpoint(of: panel)
    }

    @MainActor
    private static func endpoint(of panel: TerminalPanel) -> Result<Endpoint, Failure> {
        // A shell this Mac's daemon owns also has a session, but runs here.
        guard panel.shellRunsOnAnotherMachine else {
            if panel.peerPaneSession == nil, let login = PaneSSHSession.destination(for: panel.surface) {
                return .success(.ssh(login))
            }
            return .success(.local)
        }
        guard let session = panel.peerPaneSession else {
            return .failure(.unsupportedPane("This remote pane is not connected"))
        }
        guard let tunnel = session.lease.tunnel, !tunnel.sshTarget.isEmpty else {
            return .failure(.unsupportedPane("This remote pane has no SSH route to copy files over"))
        }
        return .success(.ssh(RemotePasteTransfer.Destination(
            sshTarget: tunnel.sshTarget,
            port: tunnel.port,
            identityFile: tunnel.identityFile
        )))
    }

    /// Where a terminal pane is right now. A remote pane's directory is asked
    /// of its host each time: the cached sidebar value can be minutes old.
    @MainActor
    static func location(ofPanel panelId: UUID) async -> Result<Location, Failure> {
        guard let found = terminalPanel(id: panelId) else { return .failure(.paneNotFound) }
        let (workspace, panel) = found
        let endpoint: Endpoint
        switch Self.endpoint(of: panel) {
        case .success(let found): endpoint = found
        case .failure(let failure): return .failure(failure)
        }
        guard let session = panel.peerPaneSession else {
            if case .ssh(let destination) = endpoint {
                return await loginDirectory(of: destination)
            }
            guard let directory = workspace.panelDirectories[panelId], directory.hasPrefix("/") else {
                return .failure(.noDirectory)
            }
            return .success(Location(endpoint: .local, directory: directory))
        }
        let wanted = session.originSurface.surfaceID
        do {
            let surfaces = try await PeerPaneSession.listSurfaces(on: session.lease)
            guard let directory = surfaces.first(where: { $0.surfaceID == wanted })?.cwd,
                  directory.hasPrefix("/") else { return .failure(.noDirectory) }
            return .success(Location(endpoint: endpoint, directory: directory))
        } catch {
            return .failure(.transport("Could not ask \(endpoint.hostLabel) for the pane's directory: \(error.localizedDescription)"))
        }
    }

    /// The login directory of an ssh session typed into a local pane.
    ///
    /// The remote shell's own directory is not knowable from here: its OSC 7
    /// is refused as untrusted, and this Mac cannot see processes on the
    /// host. A side-channel command starts where a login does, so files land
    /// in the account's home and are pasted as absolute paths.
    static func loginDirectory(of destination: RemotePasteTransfer.Destination) async -> Result<Location, Failure> {
        let endpoint = Endpoint.ssh(destination)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = run("pwd -P", on: endpoint)
                let directory = outcome.output.trimmingCharacters(in: .whitespacesAndNewlines)
                guard outcome.status == 0 else {
                    // ssh's own line ends in a period; the hint adds its own.
                    var detail = transportDetail(outcome, host: endpoint)
                    while detail.hasSuffix(".") { detail.removeLast() }
                    continuation.resume(returning: .failure(.transport(
                        "Could not reach \(destination.sshTarget) without a prompt: \(detail). "
                            + "Load the key into ssh-agent or enable ControlMaster for this host."
                    )))
                    return
                }
                guard directory.hasPrefix("/"), !directory.contains("\n") else {
                    continuation.resume(returning: .failure(.noDirectory))
                    return
                }
                continuation.resume(returning: .success(Location(endpoint: endpoint, directory: directory)))
            }
        }
    }

    /// Copy `path` from a pane into a folder on this Mac and show it in
    /// Finder. The user picked both in a menu action, so revealing the file
    /// is the answer they are waiting for.
    @MainActor
    static func fetch(
        path: String,
        fromPanel panelId: UUID,
        into directory: String,
        window: NSWindow?,
        completion: @escaping @MainActor () -> Void
    ) {
        Task { @MainActor in
            let source = await location(ofPanel: panelId)
            let target = Location(endpoint: .local, directory: directory)
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = source.flatMap { copy(path: path, from: $0, to: target) }
                DispatchQueue.main.async {
                    completion()
                    switch outcome {
                    case .success(let placed):
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: placed.path)])
                    case .failure(let failure):
                        RemoteWorkLog.info("File not fetched from pane: \(failure.message)")
                        if let window { presentFailure([failure.message], in: window) } else { NSSound.beep() }
                    }
                }
            }
        }
    }

    @MainActor
    static func presentFailure(_ messages: [String], in window: NSWindow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = LanguageSettings.localized("File not copied")
        alert.informativeText = messages.joined(separator: "\n")
        alert.beginSheetModal(for: window)
    }

    @MainActor
    static func terminalPanel(id panelId: UUID) -> (Workspace, TerminalPanel)? {
        guard let app = AppDelegate.shared else { return nil }
        for windowContext in app.mainWindowContexts.values {
            for workspace in windowContext.tabManager.tabs {
                if let panel = workspace.terminalPanel(for: panelId) { return (workspace, panel) }
            }
        }
        return nil
    }
}
