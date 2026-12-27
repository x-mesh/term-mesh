import AppKit
import Bonsplit
import Foundation

/// Makes an image or file paste work in a remote pane.
///
/// Pasting a picture locally is really a file paste: the clipboard image is
/// written to a temp file and the PATH is what lands in the terminal, because
/// that is what a CLI agent can act on. Over a relay that breaks — the path
/// arrives on the peer, the file does not, and the agent reports a missing
/// file. The bytes have to travel with it.
///
/// Deliberately a transfer, not a sync: one direction, at the moment of the
/// paste, to a fresh name every time. There is no shared state to reconcile and
/// so no conflict to resolve — the whole class of problem a mirrored folder
/// creates simply does not arise here.
enum RemotePasteTransfer {
    struct Destination: Equatable, Sendable {
        let sshTarget: String
        let port: Int?
        let identityFile: String?
        /// Extra ssh options placed before the target. Empty for a peer
        /// pane; a login typed into a local pane carries its own
        /// (`PaneSSHSession`).
        var options: [String] = []
        /// The agent socket of the user's own ssh: read from the ssh process
        /// when macOS allows it, else reported by the pane's shell
        /// integration (`PaneSSHSession`). Nil uses the app's own
        /// `SSH_AUTH_SOCK` or an `IdentityAgent` from the user's ssh config.
        var authSocket: String? = nil
        /// Whether file operations switch to the account a system
        /// term-meshd service names. True for a peer pane, which that
        /// service hosts; a plain ssh login owns its files as the login
        /// account.
        var usesServiceAccount: Bool = true
    }

    /// `script` as the remote command for `destination`.
    static func remoteCommand(_ script: String, for destination: Destination) -> String {
        destination.usesServiceAccount
            ? serviceAccountCommand(script)
            : "exec /bin/sh -c \(shellQuote(script))"
    }

    /// The environment for an ssh child dialing `destination`, or nil to
    /// inherit the app's.
    static func environment(for destination: Destination) -> [String: String]? {
        guard let socket = destination.authSocket, !socket.isEmpty else { return nil }
        var environment = ProcessInfo.processInfo.environment
        environment["SSH_AUTH_SOCK"] = socket
        return environment
    }

    /// Resolve a scratch directory that both the SSH login and the peer pane
    /// can see. A system service with `PrivateTmp=true` gets a private /tmp
    /// (and /var/tmp), so either of those silently produces a path that exists
    /// for SSH and is missing from the pane. The connecting account's cache is
    /// shared across both processes when the installer keeps their identities
    /// aligned. `serviceAccountCommand` also switches a root SSH login
    /// to an explicitly selected system-service account before touching it.
    static let remoteDirectoryScript =
        #"umask 077; d="${XDG_CACHE_HOME:-$HOME/.cache}/term-mesh/paste"; mkdir -p "$d" && chmod 700 "$d" && printf %s "$d""#
    static let remoteDirectoryCommand = serviceAccountCommand(remoteDirectoryScript)

    /// The peer to send a paste to, or nil when the pane is local.
    ///
    /// The pane being pasted into decides, not the connection roster. Asking
    /// "is any peer connected" answers a different question and gets the
    /// common case wrong: with one relay open, a paste into an ordinary local
    /// pane would be shipped away and pasted back as a path that exists only
    /// on the peer. A pane knows its own host, so ask the pane.
    @MainActor
    static func destination(for context: GhosttySurfaceCallbackContext) -> Destination? {
        // Relay-window panes live outside every tabManager workspace, so the
        // panel lookup below cannot see them; their host is the window's own
        // connection. The debug single-pane relay window has no ssh target by
        // construction, which reads as local — the right fallback, since
        // there is nowhere to send the bytes.
        if let window = context.surfaceView?.window {
            if let controller = window.windowController as? PeerRelayWorkspaceWindowController {
                return destination(from: controller.connectionInfo)
            }
            if window.windowController is PeerRelayWindowController { return nil }
        }

        let panel = terminalPanel(for: context)
        if let session = panel?.peerPaneSession {
            guard let tunnel = session.lease.tunnel, !tunnel.sshTarget.isEmpty else { return nil }
            return Destination(
                sshTarget: tunnel.sshTarget,
                port: tunnel.port,
                identityFile: tunnel.identityFile
            )
        }
        // A local pane whose foreground is an ssh login the user typed:
        // the paste follows that login to its host.
        return PaneSSHSession.destination(for: panel?.surface ?? context.terminalSurface)
    }

    @MainActor
    private static func destination(from info: PeerRelayConnectionInfo) -> Destination? {
        guard let target = info.sshTarget, !target.isEmpty else { return nil }
        return Destination(
            sshTarget: target,
            port: info.sshPort,
            identityFile: info.identityFile
        )
    }

    /// The panel that owns `context`'s surface, searched across every window.
    ///
    /// The surface's tab id is not trusted as an index: moving a pane between
    /// workspaces leaves the context's cached id behind, and a miss here would
    /// silently downgrade a remote pane to a local paste. Scanning every
    /// workspace is a handful of dictionary lookups on a single paste.
    @MainActor
    private static func terminalPanel(for context: GhosttySurfaceCallbackContext) -> TerminalPanel? {
        guard let app = AppDelegate.shared else { return nil }
        for windowContext in app.mainWindowContexts.values {
            for workspace in windowContext.tabManager.tabs {
                if let panel = workspace.terminalPanel(for: context.surfaceId) { return panel }
            }
        }
        return nil
    }

    /// Whether `text` is a local file path this machine produced for a paste.
    ///
    /// Both clipboard paths take this shape: a Finder file URL, and the temp
    /// file an image paste writes. Anything else — ordinary text — is left
    /// alone, which is why a normal paste keeps working untouched.
    static func localPath(from text: String) -> String? {
        let unescaped = text.replacingOccurrences(of: "\\", with: "")
        guard unescaped.hasPrefix("/"),
              !unescaped.contains("\n"),
              FileManager.default.fileExists(atPath: unescaped) else { return nil }
        return unescaped
    }

    /// Copy `localPath` to `sshTarget` and return the path it now has there.
    ///
    /// Blocking on purpose: the caller is Ghostty's clipboard request, which
    /// keeps its state alive until completed, and it runs off the main thread.
    /// A failed copy returns nil so the caller can fall back to pasting the
    /// original text rather than silently pasting nothing.
    static func send(localPath: String, to destination: Destination) -> String? {
        let sshTarget = destination.sshTarget
        if let problem = settingsProblem(in: destination) {
            RemoteWorkLog.infoOffMain("Paste not sent: invalid SSH settings for \(sshTarget): \(problem)")
            return nil
        }
        guard let directoryArguments = sshArguments(
            to: destination,
            command: remoteCommand(remoteDirectoryScript, for: destination)
        ) else { return nil }
        let name = uniqueName(for: localPath)
        let label = (localPath as NSString).lastPathComponent
        let started = Date()
        RemoteWorkLog.debugOffMain("Sending \(label) (\(describeSize(of: localPath))) → \(sshTarget)")

        guard let remoteDirectory = capture(
            "/usr/bin/ssh", directoryArguments, environment: environment(for: destination)
        ),
              validRemoteDirectory(remoteDirectory) else {
            log("mkdir failed on \(sshTarget)")
            RemoteWorkLog.infoOffMain(destination.usesServiceAccount
                ? "Paste failed: could not create a shared cache on \(sshTarget)"
                : "Paste failed: could not reach \(sshTarget) without a prompt. "
                    + "Load the key into ssh-agent or enable ControlMaster for this host.")
            return nil
        }
        let remotePath = "\(remoteDirectory)/\(name)"
        guard sendFile(localPath, to: remotePath, using: destination) else {
            log("stream failed \(localPath) -> \(sshTarget)")
            RemoteWorkLog.infoOffMain("Paste failed: could not copy \(label) to \(sshTarget)")
            return nil
        }
        log("sent \(localPath) -> \(sshTarget):\(remotePath)")
        // The elapsed time is here because this blocks the paste: a picture
        // that takes four seconds to land reads as the terminal being frozen,
        // and this is the line that explains it.
        RemoteWorkLog.infoOffMain(
            "Pasted \(label) (\(describeSize(of: localPath))) → \(sshTarget):\(remotePath) in \(elapsed(since: started))"
        )
        return remotePath
    }

    // MARK: - Internals

    /// A name that cannot collide with an earlier paste, so a second paste of
    /// the same picture never lands on a file an agent is still reading.
    static func uniqueName(for path: String) -> String {
        let base = (path as NSString).lastPathComponent
        let stamp = UInt64(Date().timeIntervalSince1970 * 1000)
        return "\(stamp)-\(base)"
    }

    /// The file's size for the log line, or "unknown size" when it cannot be
    /// read — a size that cannot be told is not worth failing a paste over.
    private static func describeSize(of path: String) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let bytes = attributes[.size] as? NSNumber else { return "unknown size" }
        return ByteCountFormatter.string(fromByteCount: bytes.int64Value, countStyle: .file)
    }

    private static func elapsed(since start: Date) -> String {
        String(format: "%.1fs", Date().timeIntervalSince(start))
    }

    private static let targetPunctuation: Set<Unicode.Scalar> = [".", "_", "-", "@", "[", "]", ":"]

    // Explicit scalar ranges instead of a CharacterSet allowlist: in the
    // Release app build that allowlist rejected every valid host name
    // (reproduced 2026-09-29), while Debug and isolated -O builds accepted it.
    static func validTarget(_ target: String) -> Bool {
        !target.isEmpty
            && !target.hasPrefix("-")
            && target.unicodeScalars.allSatisfy { scalar in
                ("a"..."z").contains(scalar)
                    || ("A"..."Z").contains(scalar)
                    || ("0"..."9").contains(scalar)
                    || targetPunctuation.contains(scalar)
            }
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// `path` as one shell word written in ASCII only.
    ///
    /// `Process` hands its arguments over in decomposed form, so a Korean or
    /// accented name put in a script directly reaches a Linux host as other
    /// bytes than the file's name. Octal escapes keep the exact bytes.
    static func shellQuotePath(_ path: String) -> String {
        var word = "", ascii = "", escapes = ""
        func flush() {
            if !ascii.isEmpty { word += shellQuote(ascii); ascii = "" }
            if !escapes.isEmpty { word += "\"$(printf '\(escapes)')\""; escapes = "" }
        }
        for scalar in path.unicodeScalars {
            if scalar.isASCII {
                if !escapes.isEmpty { flush() }
                ascii.unicodeScalars.append(scalar)
            } else {
                if !ascii.isEmpty { flush() }
                for byte in String(scalar).utf8 { escapes += "\\" + String(byte, radix: 8) }
            }
        }
        flush()
        return word.isEmpty ? "''" : word
    }

    private static func validRemoteDirectory(_ value: String) -> Bool {
        value.hasPrefix("/") && !value.contains("\n") && !value.contains("\0")
    }

    /// Reads exactly `bytes` from stdin and places them at `remotePath`.
    ///
    /// The bytes land in a `mktemp` file beside the final path and are moved
    /// there only once all of them arrived, so a dropped connection or a
    /// failed write never leaves a truncated file under the name that gets
    /// pasted. Any other exit, a signal included, removes the temp file.
    static func receiveScript(remotePath: String, bytes: Int64) -> String {
        """
        umask 077
        p=\(shellQuotePath(remotePath)); want=\(bytes)
        t=$(mktemp "$p.XXXXXX") || exit 1
        trap 'rm -f -- "$t"' 0
        trap 'exit 1' 1 2 13 15
        cat > "$t" || exit 1
        got=$(wc -c < "$t" | tr -d ' ')
        [ "$got" -eq "$want" ] || exit 1
        mv -f -- "$t" "$p" || exit 1
        trap - 0
        """
    }

    /// Stream over ssh instead of handing a quoted remote path to scp. Modern
    /// scp switches between legacy shell parsing and SFTP across OS versions;
    /// stdin + a shell script has one meaning on all supported peers.
    private static func sendFile(
        _ localPath: String,
        to remotePath: String,
        using destination: Destination
    ) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: localPath),
              let bytes = (attributes[.size] as? NSNumber)?.int64Value,
              let input = FileHandle(forReadingAtPath: localPath) else { return false }
        defer { try? input.close() }
        guard let arguments = sshArguments(
            to: destination,
            command: remoteCommand(receiveScript(remotePath: remotePath, bytes: bytes), for: destination)
        ) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = arguments
        if let environment = environment(for: destination) { process.environment = environment }
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Build one SSH argv for every phase of the transfer so cache creation
    /// and byte streaming cannot disagree about port or identity.
    static func sshArguments(to destination: Destination, command: String) -> [String]? {
        guard settingsProblem(in: destination) == nil else { return nil }

        var arguments = destination.options
        if let port = destination.port {
            arguments += ["-p", String(port)]
        }
        if let identityFile = destination.identityFile {
            arguments += ["-i", (identityFile as NSString).expandingTildeInPath]
        }
        arguments += ["--", destination.sshTarget, command]
        return arguments
    }

    /// Which SSH setting keeps `destination` from being dialed, with its
    /// value, or nil when all of them are usable. A bare "invalid SSH
    /// settings" left a failing paste with three suspects and nothing to act
    /// on. The host name is spelled as code points because the character
    /// that fails it can be invisible.
    static func settingsProblem(in destination: Destination) -> String? {
        if !validTarget(destination.sshTarget) {
            let codePoints = destination.sshTarget.unicodeScalars
                .map { String(format: "U+%04X", $0.value) }
                .joined(separator: " ")
            return "host name [\(codePoints)]"
        }
        do {
            if let port = destination.port { try PeerSSHTunnel.validatePort(port) }
            if let identityFile = destination.identityFile {
                try PeerSSHTunnel.validateIdentityFile(identityFile)
            }
        } catch PeerSSHTunnelError.invalidArgument(let reason) {
            return reason
        } catch {
            return String(describing: error)
        }
        return nil
    }

    private static func capture(
        _ executable: String,
        _ arguments: [String],
        environment: [String: String]? = nil
    ) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    /// A direct root SSH login normally stays root. Only when the installed
    /// system unit explicitly names another User= do file operations switch
    /// to that account, matching the pane without running the daemon itself
    /// through sudo. Non-root and user-service connections stay untouched.
    /// Run a file operation as the account that owns the remote pane.
    ///
    /// Leader prompt staging shares this identity resolution with paste
    /// transfer so the two paths cannot disagree about a system service's
    /// `User=` account.
    static func serviceAccountCommand(_ command: String) -> String {
        let quoted = shellQuote(command)
        return "u=$(systemctl show -p User --value term-meshd.service 2>/dev/null || true); "
            + "[ -n \"$u\" ] || u=$(id -un); "
            + "if [ \"$(id -u)\" -eq 0 ] && [ \"$u\" != root ]; then "
            + "h=$(getent passwd \"$u\" | awk -F: '{print $6}'); [ -n \"$h\" ] || exit 127; "
            + "command -v runuser >/dev/null 2>&1 || exit 127; "
            + "exec runuser -u \"$u\" -- env HOME=\"$h\" XDG_CACHE_HOME= /bin/sh -c \(quoted); "
            + "else exec /bin/sh -c \(quoted); fi"
    }

    private static func log(_ message: String) {
        #if DEBUG
        dlog("paste.remote.\(message)")
        #endif
    }
}
