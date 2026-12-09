import Darwin
import Foundation

/// The SSH login a local pane is running in its foreground, so a file pasted
/// or dropped into it can follow to that host.
///
/// A pane opened on this Mac stays a local pane after the user types
/// `ssh host` in it: the app has no tunnel of its own to that host, and the
/// remote shell's OSC 7 is refused as untrusted. The pane's foreground process
/// is the one piece of ground truth left, and its argv says where it went.
///
/// The copy runs as a second, separate `/usr/bin/ssh` built from that argv,
/// never through the user's terminal stream. It reads the same ssh config, so
/// a running ControlMaster is reused (with `ControlMaster=no` the client
/// attaches to an existing master and never becomes one, so a password or 2FA
/// login is not asked for again). Without a master, `BatchMode=yes` connects
/// only when keys or the agent can authenticate, and fails instead of
/// prompting where nobody can answer.
///
/// The agent is one the app can see: its own `SSH_AUTH_SOCK`, or an
/// `IdentityAgent` in the ssh config. An agent known only to the pane's shell
/// (`eval "$(ssh-agent)"`, or `SSH_AUTH_SOCK` exported in a shell rc) is not
/// reachable: macOS hides the environment of platform binaries such as
/// `/usr/bin/ssh` from other processes. A non-platform ssh (Homebrew OpenSSH)
/// exposes it, and then it is used.
///
/// A second hop typed inside the remote shell is out of reach: this Mac only
/// sees the first ssh process.
enum PaneSSHSession {
    /// Options with a value, per ssh(1). `-o` and friends take the next
    /// argument or the rest of the same one (`-p22`).
    private static let optionsWithValue: Set<Character> = Set("BbcDEeFIiJLlmOoPpQRSWw")
    /// Connection options worth keeping: they decide which host, account,
    /// key, config and jump route the user's login used.
    private static let keptOptionsWithValue: Set<Character> = Set("BbcFIiJlmoPpS")
    private static let keptFlags: Set<Character> = Set("46CKk")
    /// Paths ssh resolves against its own working directory.
    private static let pathOptions: Set<Character> = Set("FIiS")
    /// Invocations that are not a login session: a stdio proxy, a control
    /// command, a config or version query, a forwarding-only connection, or
    /// one that went to the background.
    private static let notASession: Set<Character> = Set("NWOGVQf")

    /// Set first because ssh keeps the first value it gets for an option, so
    /// these win over the user's own `-o` and config. They make the copy a
    /// quiet, non-interactive side channel: no prompt, no new master, no
    /// forwards that would collide with the login's, no TTY and no
    /// RemoteCommand that would replace the transfer command.
    static let sideChannelOptions: [String] = [
        "-o", "BatchMode=yes",
        "-o", "ControlMaster=no",
        "-o", "ConnectTimeout=15",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=4",
        "-o", "ClearAllForwardings=yes",
        "-o", "RequestTTY=no",
        "-o", "RemoteCommand=none",
        "-o", "PermitLocalCommand=no",
        "-o", "ForwardX11=no",
        "-o", "ForwardAgent=no",
    ]

    struct Invocation: Equatable {
        let target: String
        /// The user's connection options, relative paths made absolute.
        let options: [String]
    }

    /// The host and connection options of an ssh argv, or nil when it is not
    /// an interactive login this Mac can reach again. `arguments[0]` is the
    /// program name.
    static func parse(arguments: [String], workingDirectory: String?) -> Invocation? {
        var options: [String] = []
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--" {
                index += 1
                break
            }
            guard argument.hasPrefix("-"), argument.count > 1 else { break }
            let letters = Array(argument.dropFirst())
            var position = 0
            while position < letters.count {
                let letter = letters[position]
                if notASession.contains(letter) { return nil }
                guard optionsWithValue.contains(letter) else {
                    if keptFlags.contains(letter) { options.append("-\(letter)") }
                    position += 1
                    continue
                }
                var value: String
                if position + 1 < letters.count {
                    value = String(letters[(position + 1)...])
                } else {
                    index += 1
                    guard index < arguments.count else { return nil }
                    value = arguments[index]
                }
                if keptOptionsWithValue.contains(letter) {
                    if pathOptions.contains(letter) {
                        value = absolutePath(value, in: workingDirectory)
                    }
                    options += ["-\(letter)", value]
                }
                break
            }
            index += 1
        }
        guard index < arguments.count else { return nil }
        let target = arguments[index]
        guard RemotePasteTransfer.validTarget(target) else { return nil }
        return Invocation(target: target, options: options)
    }

    private static func absolutePath(_ value: String, in directory: String?) -> String {
        guard !value.hasPrefix("/"), !value.hasPrefix("~"), value != "none",
              let directory, directory.hasPrefix("/") else { return value }
        return directory.hasSuffix("/") ? directory + value : directory + "/" + value
    }

    /// Where a file for this pane should go, from the pane's foreground
    /// process group, or nil when that is not an ssh login.
    static func destination(foregroundProcessGroup: UInt64) -> RemotePasteTransfer.Destination? {
        guard let pid = PeerAttachRedraw.signalTarget(foregroundProcessGroup: foregroundProcessGroup),
              let executable = CodexLeaderThreadLocator.executablePath(pid: pid),
              (executable as NSString).lastPathComponent == "ssh",
              let image = CodexLeaderThreadLocator.processImage(pid: pid),
              let invocation = parse(arguments: image.arguments, workingDirectory: workingDirectory(pid: pid))
        else { return nil }
        return RemotePasteTransfer.Destination(
            sshTarget: invocation.target,
            port: nil,
            identityFile: nil,
            options: sideChannelOptions + invocation.options,
            authSocket: image.environment["SSH_AUTH_SOCK"],
            usesServiceAccount: false
        )
    }

    /// The destination for a pane's live surface, or nil.
    @MainActor
    static func destination(for surface: TerminalSurface?) -> RemotePasteTransfer.Destination? {
        guard let runtime = surface?.surface else { return nil }
        return destination(foregroundProcessGroup: ghostty_surface_foreground_pid(runtime))
    }

    private static func workingDirectory(pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }
}
