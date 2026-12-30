import AppKit
import Bonsplit
import PeerProto

/// What to do with a web link a program in a pane asked to open.
enum PeerLinkRoute: Equatable {
    /// Open the link as it is.
    case direct(URL)
    /// The link names the pane's own machine: connect `port` first.
    case loopback(url: URL, port: Int)
    case refused

    /// `localhost`, `127.x.x.x`, `::1` and `0.0.0.0` in a remote pane mean the
    /// machine the program runs on.
    static func of(_ value: String) -> PeerLinkRoute {
        guard case .allow(let url) = UntrustedURL(value).decision,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else { return .refused }
        let name = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let octets = name.split(separator: ".", omittingEmptySubsequences: false)
        let isLoopback = name == "localhost" || name.hasSuffix(".localhost")
            || name == "::1" || name == "::" || name == "0.0.0.0"
            || (octets.count == 4 && octets[0] == "127" && octets.allSatisfy { UInt8($0) != nil })
        guard isLoopback else { return .direct(url) }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else { return .refused }
        return .loopback(url: url, port: port)
    }

    /// `url` as this Mac reaches it through a forward on 127.0.0.1:`port`.
    /// Names that resolve to 127.0.0.1 stay, so cookies and OAuth callbacks
    /// registered for `localhost` or `127.0.0.1` keep matching.
    static func localURL(for url: URL, port: Int) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let host = (parts.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host.contains(":") || host == "0.0.0.0" || (host.hasPrefix("127.") && host != "127.0.0.1") {
            parts.host = "localhost"
        }
        if parts.port != nil || port != (parts.scheme?.lowercased() == "https" ? 443 : 80) {
            parts.port = port
        }
        return parts.url
    }
}

/// When a link opens without a question.
enum PeerLinkConsent {
    /// A link opens without a question this long after the user clicked or
    /// typed in the pane that asked for it.
    static let gestureWindow: TimeInterval = 5

    /// `sinceInput`: seconds since the last click and the last key press.
    static func isRecent(sinceInput: [TimeInterval]) -> Bool {
        sinceInput.contains { $0 < gestureWindow }
    }

    /// `portApproved`: the user agreed to connect this port before.
    static func asksFirst(
        _ route: PeerLinkRoute, gesture: Bool, paneIsOnThisMac: Bool, portApproved: Bool
    ) -> Bool {
        if paneIsOnThisMac { return false }
        if case .loopback = route { return !(gesture && portApproved) }
        return !gesture
    }
}

/// Opens links from panes on this Mac. A link to the pane's own machine goes
/// through an SSH forward that lives as long as the host connection.
@MainActor
final class PeerLinkOpener {
    static let shared = PeerLinkOpener()

    struct Host: Hashable {
        let target: String
        let port: Int?
    }

    private struct ForwardKey: Hashable {
        let host: Host
        let remotePort: Int
    }

    private var forwards: [ForwardKey: PeerLinkForward] = [:]
    /// Forwards on their way up, with the links that arrived meanwhile.
    private var starting: [ForwardKey: [URL]] = [:]
    /// Leases that use each host. Two daemons on one machine are two leases.
    private var holders: [Host: Set<ObjectIdentifier>] = [:]
    /// Ports the user agreed to connect, until the app quits.
    private var approved: Set<ForwardKey> = []
    private var isAsking = false

    func open(_ value: String, session: PeerPaneSession) {
        let route = PeerLinkRoute.of(value)
        let isOnThisMac = session.originSpec.targetsThisMac
        #if DEBUG
        let gesture = debugGesture ?? Self.userJustActed(in: session)
        dlog("link.open route=\(route) gesture=\(gesture) host=\(session.lease.key)")
        #else
        let gesture = Self.userJustActed(in: session)
        #endif
        switch route {
        case .refused:
            RemoteWorkLog.info("Link from \(session.lease.key) refused: not a web link")
        case .direct(let url):
            openDirect(url, askFirst: PeerLinkConsent.asksFirst(
                route, gesture: gesture, paneIsOnThisMac: isOnThisMac, portApproved: false
            ))
        case .loopback(let url, _) where isOnThisMac:
            openDirect(url, askFirst: false)
        case .loopback(let url, let port):
            guard let tunnel = session.lease.tunnel, !tunnel.sshTarget.isEmpty else {
                return show(
                    title: String(localized: "This link points to the remote machine"),
                    message: String(localized: "This pane has no SSH connection to open it through: \(Self.display(url))")
                )
            }
            let host = Host(target: tunnel.sshTarget, port: tunnel.port)
            holders[host, default: []].insert(ObjectIdentifier(session.lease))
            let key = ForwardKey(host: host, remotePort: port)
            if !PeerLinkConsent.asksFirst(
                route, gesture: gesture, paneIsOnThisMac: false, portApproved: approved.contains(key)
            ) {
                connect(key, identityFile: tunnel.identityFile, urls: [url])
                return
            }
            ask(
                title: String(localized: "Open port \(String(port)) of \(host.target) on this Mac?"),
                message: String(localized: "A program on \(host.target) wants to open this link. term-mesh connects the port over SSH until you disconnect the host.")
                    + "\n\n" + Self.display(url),
                action: String(localized: "Connect and Open")
            ) { [weak self] in
                self?.approved.insert(key)
                self?.connect(key, identityFile: tunnel.identityFile, urls: [url])
            }
        }
    }

    /// A pane without a host connection of its own, such as one in a relay
    /// window. Only links that do not name the remote machine can open.
    func openWithoutRoute(_ value: String) {
        switch PeerLinkRoute.of(value) {
        case .direct(let url): openDirect(url, askFirst: true)
        case .loopback(let url, _):
            show(
                title: String(localized: "This link points to the remote machine"),
                message: String(localized: "This pane has no SSH connection to open it through: \(Self.display(url))")
            )
        case .refused: break
        }
    }

    /// The host connection ended. Its forwards end with the last lease.
    func leaseEnded(_ lease: PeerPaneHostLease) {
        let id = ObjectIdentifier(lease)
        for host in holders.keys where holders[host]?.remove(id) != nil && holders[host]?.isEmpty == true {
            holders[host] = nil
            stopForwards { $0.host == host }
        }
    }

    func stopAll() {
        stopForwards { _ in true }
    }

    private func stopForwards(where matches: (ForwardKey) -> Bool) {
        for key in forwards.keys.filter(matches) {
            forwards.removeValue(forKey: key)?.stop()
        }
    }

    // MARK: - Forwarding

    private func connect(_ key: ForwardKey, identityFile: String?, urls: [URL], localPort: Int? = nil) {
        if let forward = forwards[key], forward.isRunning {
            return openForwarded(urls, port: forward.localPort)
        }
        if let waiting = starting[key] {
            starting[key] = waiting + urls.filter { !waiting.contains($0) }
            return
        }
        starting[key] = urls
        let wanted = localPort ?? key.remotePort
        Task {
            if localPort == nil, let owner = await PeerLinkForward.listener(on: wanted) {
                let other = forwards.first { $0.value.isRunning && $0.value.localPort == wanted }?.key.host.target
                let waiting = starting.removeValue(forKey: key) ?? urls
                return askForAnotherPort(key, identityFile: identityFile, urls: waiting, usedBy: other ?? owner)
            }
            defer { starting[key] = nil }
            do {
                let forward = try await PeerLinkForward.start(
                    target: key.host.target, sshPort: key.host.port, identityFile: identityFile,
                    remotePort: key.remotePort, localPort: wanted
                )
                guard holders[key.host] != nil else { return forward.stop() }
                forwards[key] = forward
                RemoteWorkLog.info("Link forward up: 127.0.0.1:\(wanted) -> \(key.host.target):\(key.remotePort)")
                openForwarded(starting[key] ?? urls, port: wanted)
            } catch {
                RemoteWorkLog.info("Link forward failed: \(key.host.target):\(key.remotePort) \(error)")
                show(
                    title: String(localized: "Could not open port \(String(key.remotePort)) of \(key.host.target)"),
                    message: error.localizedDescription
                )
            }
        }
    }

    private func askForAnotherPort(_ key: ForwardKey, identityFile: String?, urls: [URL], usedBy: String) {
        ask(
            title: String(localized: "Port \(String(key.remotePort)) is already in use on this Mac"),
            message: String(localized: "\(usedBy) uses it. The link can open on another port, but a sign-in that returns to port \(String(key.remotePort)) will not work."),
            action: String(localized: "Open on Another Port")
        ) { [weak self] in
            guard let port = PeerPortForwardPlan.availableLocalPort() else { return }
            self?.connect(key, identityFile: identityFile, urls: urls, localPort: Int(port))
        }
    }

    private func openForwarded(_ urls: [URL], port: Int) {
        urls.compactMap { PeerLinkRoute.localURL(for: $0, port: port) }.forEach(launch)
    }

    private func openDirect(_ url: URL, askFirst: Bool) {
        guard askFirst else { return launch(url) }
        ask(
            title: String(localized: "A program in a pane wants to open a link"),
            message: Self.display(url),
            action: String(localized: "Open Link")
        ) { [weak self] in self?.launch(url) }
    }

    private func launch(_ url: URL) {
        #if DEBUG
        if debugRecordsLinks {
            debugOpened.append(url.absoluteString)
            return
        }
        #endif
        _ = NSWorkspace.shared.open(url)
    }

    // MARK: - Questions

    /// The click or key press comes from the system's event record, not from
    /// the bytes sent to the pane: a remote program can make the terminal
    /// answer a query, which looks like input to every later layer.
    private static func userJustActed(in session: PeerPaneSession) -> Bool {
        guard NSApp.isActive,
              let view = NSApp.keyWindow?.firstResponder as? GhosttyNSView,
              let id = view.terminalSurface?.id,
              PaneFileTransfer.terminalPanel(id: id)?.1.peerPaneSession === session else { return false }
        return PeerLinkConsent.isRecent(sinceInput: [CGEventType.leftMouseUp, .keyDown].map {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
        })
    }

    private static func display(_ url: URL) -> String {
        let text = UntrustedURL(url.absoluteString).displayString
        return text.count > 300 ? text.prefix(300) + "…" : text
    }

    private func ask(title: String, message: String, action: String, then run: @escaping @MainActor () -> Void) {
        #if DEBUG
        if debugRecordsLinks {
            debugQuestions.append(title)
            if debugAccepts { run() }
            return
        }
        #endif
        // One question at a time: a program that keeps asking must not stack
        // sheets over the user's work.
        guard !isAsking, let window = Self.hostWindow else {
            RemoteWorkLog.info("Link question dropped: \(title)")
            return
        }
        isAsking = true
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                self?.isAsking = false
                if response == .alertFirstButtonReturn { run() }
            }
        }
    }

    private func show(title: String, message: String) {
        #if DEBUG
        if debugRecordsLinks {
            debugQuestions.append(title + ": " + message)
            return
        }
        #endif
        guard let window = Self.hostWindow else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.beginSheetModal(for: window)
    }

    private static var hostWindow: NSWindow? {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
            ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
        return window?.attachedSheet == nil ? window : nil
    }

    #if DEBUG
    /// Set by `debug.link_open`: record what would open and what would be
    /// asked, so a test needs neither a browser nor a click.
    var debugRecordsLinks = false
    var debugAccepts = false
    /// Stands in for the click or key press, which a socket cannot make.
    var debugGesture: Bool?
    private var debugOpened: [String] = []
    private var debugQuestions: [String] = []

    func debugStatus() -> [String: Any] {
        [
            "opened": debugOpened,
            "questions": debugQuestions,
            "forwards": forwards.filter { $0.value.isRunning }.map {
                ["host": $0.key.host.target, "remote_port": $0.key.remotePort,
                 "local_port": $0.value.localPort, "pid": Int($0.value.pid)] as [String: Any]
            },
        ]
    }
    #endif
}
