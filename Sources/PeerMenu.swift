//  Phase C-3b-β + C-3c.2α: DEBUG-only hook that lets a developer exercise
//  the Swift peer-federation client from inside term-mesh.app without
//  touching any terminal UI yet.
//
//  Flow:
//   1. Menu item → NSAlert prompt for socket path.
//   2. Connect + handshake + list (from C-3b-β).
//   3. Attach to the first surface (C-3c.2α).
//   4. Open a `PeerConsoleWindow`:
//        - NSTextView (read-only) streams raw PtyData bytes as UTF-8. No
//          ANSI escape processing — the user sees the raw tty stream,
//          which is the point: it proves bytes are flowing into the GUI
//          process and rendering on-screen.
//        - NSTextField below lets the developer type a line and hit
//          Enter; it gets sent as an Input frame, field clears.
//        - Closing the window sends Goodbye and tears down the transport.

import AppKit
import Bonsplit
import Darwin
import Network
import PeerProto

/// Resources a Force Disconnect asked to close. Pane sessions, live mirrors,
/// and standalone relay/console windows have different recovery costs, so a
/// destructive socket response must not collapse them into one opaque count.
struct PeerForceDisconnectCounts: Equatable, Sendable {
    let total: Int
    let panes: Int
    let mirrors: Int
    let relayWindows: Int
    let other: Int

    nonisolated static func classify(
        targetIDs: Set<ObjectIdentifier>,
        paneIDs: Set<ObjectIdentifier>,
        mirrorIDs: Set<ObjectIdentifier>,
        relayWindowIDs: Set<ObjectIdentifier>
    ) -> Self {
        let panes = targetIDs.intersection(paneIDs).count
        let mirrors = targetIDs.intersection(mirrorIDs).count
        let relayWindows = targetIDs.intersection(relayWindowIDs).count
        let classified = paneIDs.union(mirrorIDs).union(relayWindowIDs)
        return Self(
            total: targetIDs.count, panes: panes, mirrors: mirrors,
            relayWindows: relayWindows,
            other: targetIDs.subtracting(classified).count
        )
    }
}

/// The parts of an `NWPath` whose change strands an established ssh tunnel.
struct PeerNetworkPathSnapshot: Equatable, Sendable {
    let isSatisfied: Bool
    let interfaces: [String]
    let gateways: [String]

    init(isSatisfied: Bool, interfaces: [String], gateways: [String]) {
        self.isSatisfied = isSatisfied
        self.interfaces = interfaces
        self.gateways = gateways
    }

    init(_ path: NWPath) {
        self.init(
            isSatisfied: path.status == .satisfied,
            interfaces: path.availableInterfaces.map(\.name).sorted(),
            gateways: path.gateways.map { "\($0)" }.sorted()
        )
    }
}

@MainActor
enum PeerMenu {
    static func item() -> NSMenuItem {
        let item = NSMenuItem(
            title: LanguageSettings.localized("Connect to Peer…"),
            action: #selector(PeerClientCoordinator.promptAndRun(_:)),
            keyEquivalent: ""
        )
        item.target = PeerClientCoordinator.shared
        return item
    }

    static func relayWorkspaceItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: LanguageSettings.localized("Connect to Peer Workspace via Ghostty Relay…"),
            action: #selector(PeerClientCoordinator.promptAndRunRelayWorkspace(_:)),
            keyEquivalent: ""
        )
        item.target = PeerClientCoordinator.shared
        return item
    }

    /// The sidebar-first replacement for the legacy SSH connect dialog:
    /// opens the saved-host editor sheet in the main window's sidebar.
    static func addRemoteHostItem() -> NSMenuItem {
        let title = LanguageSettings.localized("Peer Hosts")
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.delegate = PeerClientCoordinator.shared
        item.submenu = submenu
        PeerClientCoordinator.shared.populatePeerHostsMenu(submenu)
        return item
    }

    static func connectionsItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: LanguageSettings.localized("Show Peer Connections…"),
            action: #selector(PeerClientCoordinator.showConnections(_:)),
            keyEquivalent: ""
        )
        item.target = PeerClientCoordinator.shared
        return item
    }

}

@MainActor
final class PeerClientCoordinator: NSObject, NSMenuDelegate {
    static let shared = PeerClientCoordinator()
    private static let setupReadTimeoutSeconds: TimeInterval = 10

    /// Posted whenever the active-relays roster changes (open / close).
    /// `PeerConnectionsController` listens to refresh its table.
    static let relaysDidChangeNotification = Notification.Name("PeerClientCoordinatorRelaysDidChange")

    /// Holding onto the window controllers here keeps their reader Tasks
    /// alive; dropping the reference would cancel the stream.
    private var openConsoles: [PeerConsoleWindowController] = []
    private var openRelays: [PeerRelayWindowController] = []
    private var openWorkspaceRelays: [PeerRelayWorkspaceWindowController] = []
    /// Active SSH tunnels keyed by the controller they back. The
    /// tunnel must outlive the relay window; dropped tunnels yank the
    /// forwarded socket out from under the relay sessions.
    private var sshTunnels: [ObjectIdentifier: PeerSSHTunnel] = [:]
    private var activeConnectionFlows: Set<ConnectionFlow> = []
    private var savedRunnerStatuses: [UUID: PeerSavedRunnerStatus] = [:]
    private var savedRunnerProfilesInFlight: Set<UUID> = []
    private var networkPathMonitor: NWPathMonitor?
    private var lastNetworkPath: PeerNetworkPathSnapshot?
    private var networkPathRecoveryTask: Task<Void, Never>?
    private var automaticReconnectTask: Task<Void, Never>?
    private var sleepObservers: [NSObjectProtocol] = []
    private var isSystemAsleep = false
    /// `ssh -G` resolved once per host: it is a local process, but the parked
    /// pass runs every 15s for as long as a host stays away.
    private var parkedHostProbeTargets: [PeerPaneHostKey: PeerHostReachabilityProbe.Resolution] = [:]
    /// A host that answers on its ssh port but still fails to rebuild (auth
    /// broken, daemon socket gone) is retried less and less often, as the
    /// sidebar's Retry is, instead of getting a new ssh every pass.
    private var parkedReattachBackoff: [PeerPaneHostKey: ParkedReattachBackoff] = [:]

    struct ParkedReattachBackoff: Equatable {
        var attempts: Int
        var notBefore: Date
    }

    static let savedRunnerStatusDidChangeNotification =
        Notification.Name("PeerSavedRunnerStatusDidChange")

    private enum ConnectionFlow: Hashable {
        case console(String)
        case relayPane(String)
        case workspace(String)
        case workspaceSSH(target: String, remote: String)

        var displayName: String {
            switch self {
            case .console(let path):
                return "peer console at \(path)"
            case .relayPane(let path):
                return "peer relay at \(path)"
            case .workspace(let path):
                return "peer workspace at \(path)"
            case .workspaceSSH(let target, let remote):
                return "SSH peer workspace \(target):\(remote)"
            }
        }
    }

    /// Snapshot of every active peer connection for the Connections
    /// panel. Returned in open-order. Exposes value types rather than
    /// controllers so external observers don't grow a dependency on
    /// AppKit window-controller internals.
    func activeConnections() -> [PeerRelayConnectionInfo] {
        let infos = (openConsoles.map { $0.connectionInfo }
            + openRelays.map { $0.connectionInfo }
            + openWorkspaceRelays.map { $0.connectionInfo }
            + openPaneSessions.map { $0.connectionInfo }
            + openWorkspaceMirrors.map { $0.connectionInfo })
            .sorted { $0.connectedAt < $1.connectedAt }
#if DEBUG
        dlog("peer.connections.active count=\(infos.count) consoles=\(openConsoles.count) relays=\(openRelays.count) workspaces=\(openWorkspaceRelays.count)")
        for info in infos {
            dlog("peer.connections.active row kind=\(info.kind.rawValue) host=\(info.hostDisplay) ssh=\(info.sshTarget ?? "nil") target=\(info.targetTitle)")
        }
#endif
        return infos
    }

    /// Classify a frozen connection roster before asynchronous close requests
    /// start removing controllers from the coordinator. This distinguishes a
    /// live mirror from a workspace relay window even though both render as
    /// `PeerRelayConnectionInfo.Kind.workspace`.
    func forceDisconnectCounts(
        for ids: Set<ObjectIdentifier>
    ) -> PeerForceDisconnectCounts {
        PeerForceDisconnectCounts.classify(
            targetIDs: ids,
            paneIDs: Set(openPaneSessions.map { ObjectIdentifier($0) }),
            mirrorIDs: Set(openWorkspaceMirrors.map { ObjectIdentifier($0) }),
            relayWindowIDs: Set(
                openConsoles.map { ObjectIdentifier($0) }
                    + openRelays.map { ObjectIdentifier($0) }
                    + openWorkspaceRelays.map { ObjectIdentifier($0) }
            )
        )
    }

    /// Disconnect (close) the relay window matching `id`. No-op when
    /// the controller has already been released or removed from the
    /// roster — safer than indexing by row position.
    func disconnect(id: ObjectIdentifier) {
        if let ctrl = openWorkspaceRelays.first(where: { ObjectIdentifier($0) == id }) {
            ctrl.window?.performClose(nil)
            return
        }
        if let ctrl = openRelays.first(where: { ObjectIdentifier($0) == id }) {
            ctrl.window?.performClose(nil)
            return
        }
        if let ctrl = openConsoles.first(where: { ObjectIdentifier($0) == id }) {
            ctrl.window?.performClose(nil)
            return
        }
        if let session = openPaneSessions.first(where: { ObjectIdentifier($0) == id }) {
            // Prefer closing the hosting pane (which tears the session
            // down through TerminalPanel.close()); fall back to a bare
            // teardown when the pane hook is gone.
            if let closePane = session.requestPaneClose {
                closePane()
            } else {
                session.teardown()
            }
            return
        }
        if let mirror = openWorkspaceMirrors.first(where: { ObjectIdentifier($0) == id }) {
            // Closing the workspace tab tears everything down through
            // TabManager.closeWorkspace → panel closes + mirror teardown.
            if let workspace = mirror.workspace,
               let tabManager = AppDelegate.shared?.tabManagerFor(tabId: workspace.id)
            {
                tabManager.closeWorkspace(workspace)
            } else {
                mirror.teardown()
            }
        }
    }

    // MARK: - Remote pane roster (Phase 1 remote pane primitive)

    /// Main-window remote panes, kept in the same roster that feeds the
    /// Connections panel and the sidebar's Remote Hosts section. Strong
    /// references are safe: `PeerPaneSession.teardown()` always
    /// deregisters, and the hosting TerminalPanel always tears down on
    /// close.
    private var openPaneSessions: [PeerPaneSession] = []

    #if DEBUG
    var replacementConsumersForTests: [PeerPaneHostKey: [@MainActor (PeerPaneHostLease) -> Void]] = [:]
    #endif

    func registerPaneSession(_ session: PeerPaneSession) {
        guard !openPaneSessions.contains(where: { $0 === session }) else { return }
        openPaneSessions.append(session)
        postRelaysChanged()
    }

    func deregisterPaneSession(_ session: PeerPaneSession) {
        let before = openPaneSessions.count
        openPaneSessions.removeAll { $0 === session }
        guard openPaneSessions.count != before else { return }
        postRelaysChanged()
    }

    /// Route the registry's own lease replacement through the same reattach
    /// path Disconnect Host → Connect uses. `acquire` retires a dead tunnel
    /// on its own; without this the panes, mirrors and sidebar row that held
    /// that lease are stranded on it while a replacement they never hear
    /// about carries the host.
    func installHostTransportReplacementHooks() {
        let registry = PeerPaneHostRegistry.shared
        registry.hostTransportWillRetire = { [weak self] key in
            self?.preparePanesForHostDisconnect(key, keepingTunnelRecovery: true)
        }
        registry.hostTransportDidReplace = { [weak self] key, lease in
            guard let self else { return }
            let registry = PeerPaneHostRegistry.shared
            let reservations = self.openPaneSessions.filter { $0.lease.key == key && !$0.isTorndown }.count
                + self.openWorkspaceMirrors.filter { $0.lease.key == key && !$0.isTornDown }.count
            #if DEBUG
            let testConsumers = self.replacementConsumersForTests[key] ?? []
            let reservationCount = reservations + testConsumers.count
            #else
            let reservationCount = reservations
            #endif
            // Queue every consumer's retain before callbacks can release or disconnect.
            for _ in 0..<reservationCount { registry.retain(lease) }
            defer { for _ in 0..<reservationCount { registry.release(lease) } }
            #if DEBUG
            for consume in testConsumers { consume(lease) }
            #endif
            self.resumePanesAfterHostReconnect(key)
            RemoteHostStore.shared.adoptReplacementTransport(hostKey: key, lease: lease)
        }
        registry.hostTransportReplacementAbandoned = { [weak self] key in
            guard let self else { return }
            for session in self.openPaneSessions where session.lease.key == key && !session.isTorndown {
                guard Self.abandonsParkOnFailedReplacement(
                    awaitsTunnelRecovery: session.awaitsTunnelRecovery
                ) else { continue }
                session.relaySession.abandonTransportReplacement()
            }
        }
    }

    /// Any acquire can retire a dead tunnel — a wake, a network change, the
    /// session-owner probe — and so can the automatic Retry for a failed row;
    /// each runs the same preparation a user disconnect does. Only the user
    /// (Disconnect Host, or pressing Retry) may clear the mark that a failed
    /// tunnel parked the pane; anything automatic must keep it, or the pane
    /// loses its claim to the automatic reattach.
    nonisolated static func keepsTunnelRecoveryMark(
        awaitsTunnelRecovery: Bool,
        preparationIsAutomatic: Bool
    ) -> Bool {
        awaitsTunnelRecovery && preparationIsAutomatic
    }

    /// A replacement that fails while the host is still unreachable says
    /// nothing new about a pane parked because its tunnel gave up. Ending it
    /// there closed the Project leader the park exists to keep; it stays
    /// parked for the reattach pass instead. Other parked panes keep the
    /// existing contract: an abandoned replacement ends them on their banner.
    nonisolated static func abandonsParkOnFailedReplacement(awaitsTunnelRecovery: Bool) -> Bool {
        !awaitsTunnelRecovery
    }

    /// Judge every pooled lease after a wake and replace the dead ones.
    ///
    /// Sleep is where a tunnel's own reconnect budget runs out. Nothing asks
    /// the pool about that host until the next acquire, and a host only the
    /// sidebar is watching never acquires again — its row stays connected on
    /// a tunnel that is gone until a roster read fails on it. One temporary
    /// acquire per pooled lease runs the judgment `acquire` applies on
    /// demand: a tunnel still restarting is joined, a dead one is retired and
    /// replaced, and the replacement reaches panes, mirrors and the sidebar
    /// through the registry hooks. A tunnel that is up is left alone — ssh's
    /// own keepalive settles a half-dead one within 45s of waking, and an
    /// end-to-end probe here would read a cold post-wake network as death.
    @discardableResult
    func recoverPeerTransportsAfterWake(reason: String = "wake") async -> Int {
        let registry = PeerPaneHostRegistry.shared
        var replaced = 0
        for (key, lease) in registry.pooledLeases() {
            let verdict = registry.liveness(of: lease)
            guard verdict != .usable,
                  registry.activeLease(forKey: key) === lease
            else { continue }
            // A tunnel still retrying would otherwise wait out its current
            // sleep, up to 30 seconds, before trying the network that just
            // came back. Joining the restart below does not shorten it.
            if verdict == .waitForRestart {
                lease.tunnel?.wakeBackoff()
            }
            // Replacing a tunnel that gave up, while its host still cannot
            // be reached, only retires it and fails: every pane parked on it
            // pays for an ssh that could not work. Ask the host first; a
            // ProxyCommand host has no hop to ask and is tried as before.
            if verdict == .dead, let probe = await probeTarget(for: key, spec: lease.spec),
               !(await PeerHostReachabilityProbe.isReachable(probe)) {
                continue
            }
            do {
                let current = try await registry.acquire(lease.spec, waiter: UUID(), background: true)
                registry.release(current)
                if current !== lease { replaced += 1 }
            } catch {
                RemoteWorkLog.info(
                    "Could not replace the SSH tunnel to \(key.shortLabel) after \(reason): \(error)"
                )
            }
        }
        #if DEBUG
        dlog("wakeRecovery.peer reason=\(reason) replaced=\(replaced)")
        #endif
        return replaced
    }

    /// Wake is not the only moment a tunnel dies with nothing left to
    /// replace it. A network that drops or changes while the Mac stays
    /// awake leaves the tunnel's own retry budget to run out (12 attempts,
    /// about seven minutes), after which it sits in `.failed` and every
    /// pane, mirror and sidebar row on it waits for a Retry nobody presses.
    /// Run the wake judgment when the local network changes, and press Retry
    /// for a failed host once it answers again.
    func startPeerTransportRecoveryTriggers() {
        guard networkPathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let snapshot = PeerNetworkPathSnapshot(path)
            Task { @MainActor in self?.networkPathDidUpdate(snapshot) }
        }
        monitor.start(queue: DispatchQueue(label: "term-mesh.peer.network-path", qos: .utility))
        networkPathMonitor = monitor

        // Timers already stop while the Mac sleeps; this also covers the
        // dark wakes in between, when no host is worth probing.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        sleepObservers = [
            workspaceCenter.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.isSystemAsleep = true }
            },
            workspaceCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isSystemAsleep = false
                    self?.scheduleAutomaticReconnectPass(after: Self.afterWakePassDelayNanoseconds)
                }
            },
        ]
        scheduleAutomaticReconnectPass(after: Self.automaticReconnectIntervalNanoseconds)
    }

    /// The probe is a TCP connect with no process behind it, so a short fixed
    /// interval costs little and bounds the recovery delay once a host is back.
    private static let automaticReconnectIntervalNanoseconds: UInt64 = 15_000_000_000

    /// Same grace the wake path gives the network before ssh meets it.
    private static let networkSettleNanoseconds: UInt64 = 3_000_000_000

    /// AppDelegate's wake recovery acquires first: its 3s grace plus a tunnel
    /// start of up to 15s. Pressing Retry inside that window would retire the
    /// lease that acquire is replacing.
    private static let afterWakePassDelayNanoseconds: UInt64 = 20_000_000_000

    nonisolated static func shouldRunAutomaticReconnectPass(
        isSystemAsleep: Bool,
        networkPath: PeerNetworkPathSnapshot?
    ) -> Bool {
        !isSystemAsleep && networkPath?.isSatisfied != false
    }

    /// One loop, restarted rather than duplicated: a network change or wake
    /// moves the next pass forward instead of adding a second loop.
    private func scheduleAutomaticReconnectPass(after delay: UInt64) {
        automaticReconnectTask?.cancel()
        automaticReconnectTask = Task { @MainActor [weak self] in
            var wait = delay
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: wait)
                guard let self, !Task.isCancelled else { return }
                wait = Self.automaticReconnectIntervalNanoseconds
                guard Self.shouldRunAutomaticReconnectPass(
                    isSystemAsleep: self.isSystemAsleep, networkPath: self.lastNetworkPath
                ) else { continue }
                // Parked panes first: rebuilding the row's own tunnel here
                // reaches the sidebar through the replacement hook, which
                // leaves the row pass nothing to Retry.
                await self.reattachPanesParkedOnFailedTunnels()
                guard !Task.isCancelled else { return }
                await RemoteHostStore.shared.runAutomaticReconnectPass()
            }
        }
    }

    /// Panes parked because their tunnel gave up, including those no sidebar
    /// row retries for: a Project's leader and agents ride the host's
    /// session-owner daemon, a different tunnel from the row's. Rebuild that
    /// tunnel only once its host answers, so an unreachable host costs no
    /// ssh, then move the parked panes onto it where they stand.
    @discardableResult
    func reattachPanesParkedOnFailedTunnels() async -> Int {
        let registry = PeerPaneHostRegistry.shared
        var specs: [PeerPaneHostKey: PeerPaneHostSpec] = [:]
        for session in openPaneSessions where session.awaitsTunnelRecovery && !session.isTorndown {
            specs[session.lease.key] = session.originSpec
        }
        // A host nothing waits on any more starts the next incident fresh:
        // its ssh config may have changed in between.
        let waiting = Set(specs.keys)
        for key in Self.hostKeysToForget(remembered: parkedHostProbeTargets.keys, waiting: waiting) {
            parkedHostProbeTargets[key] = nil
        }
        for key in Self.hostKeysToForget(remembered: parkedReattachBackoff.keys, waiting: waiting) {
            parkedReattachBackoff[key] = nil
        }
        var reattached = 0
        for (key, spec) in specs {
            guard case .ssh = spec else { continue }
            if let lease = registry.activeLease(forKey: key), registry.liveness(of: lease) == .usable {
                reattached += resumePanesAfterHostReconnect(key)
                continue
            }
            guard Self.mayAttemptParkedReattach(parkedReattachBackoff[key], at: Date()) else { continue }
            guard let probe = await probeTarget(for: key, spec: spec),
                  await PeerHostReachabilityProbe.isReachable(probe)
            else { continue }
            // A wake or network change cancels this loop to run its own
            // acquire; one more here would retire the lease it is replacing.
            guard !Task.isCancelled else { return reattached }
            do {
                let lease = try await registry.acquire(spec, waiter: UUID(), background: true)
                reattached += resumePanesAfterHostReconnect(key)
                registry.release(lease)
                parkedReattachBackoff[key] = nil
                parkedHostProbeTargets[key] = nil
            } catch is CancellationError {
                // A wake or network change took over; the host did not fail.
                return reattached
            } catch {
                parkedReattachBackoff[key] = Self.parkedReattachBackoff(
                    afterFailureFollowing: parkedReattachBackoff[key], at: Date()
                )
                RemoteWorkLog.info(
                    "Could not rebuild the SSH tunnel to \(key.shortLabel) for paused panes: \(error)"
                )
            }
        }
        return reattached
    }

    /// The first hop to probe for an ssh host, resolved once per incident.
    /// A failed `ssh -G` is not remembered, so the next pass asks again.
    private func probeTarget(for key: PeerPaneHostKey, spec: PeerPaneHostSpec) async -> PeerHostProbeTarget? {
        guard case let .ssh(target, _, port, _) = spec else { return nil }
        if let cached = parkedHostProbeTargets[key] { return cached.target }
        let resolution = await PeerHostReachabilityProbe.resolve(sshTarget: target, port: port)
        if Self.remembersProbeResolution(resolution) {
            parkedHostProbeTargets[key] = resolution
        }
        return resolution.target
    }

    /// A ProxyCommand host stays unprobeable for the whole incident, so that
    /// verdict is kept like a target is; only a failed `ssh -G` is asked again.
    nonisolated static func remembersProbeResolution(_ resolution: PeerHostReachabilityProbe.Resolution) -> Bool {
        resolution != .unresolved
    }

    nonisolated static func mayAttemptParkedReattach(_ backoff: ParkedReattachBackoff?, at now: Date) -> Bool {
        guard let backoff else { return true }
        return now >= backoff.notBefore
    }

    nonisolated static func parkedReattachBackoff(
        afterFailureFollowing previous: ParkedReattachBackoff?,
        at now: Date
    ) -> ParkedReattachBackoff {
        let attempts = (previous?.attempts ?? 0) + 1
        return ParkedReattachBackoff(
            attempts: attempts,
            notBefore: now.addingTimeInterval(
                RemoteHostStore.automaticReconnectBackoffSeconds(afterAttempts: attempts)
            )
        )
    }

    /// Hosts whose remembered probe or backoff no pane waits on any more.
    nonisolated static func hostKeysToForget<Keys: Sequence>(
        remembered: Keys,
        waiting: Set<PeerPaneHostKey>
    ) -> [PeerPaneHostKey] where Keys.Element == PeerPaneHostKey {
        remembered.filter { !waiting.contains($0) }
    }

    private func networkPathDidUpdate(_ snapshot: PeerNetworkPathSnapshot) {
        let previous = lastNetworkPath
        lastNetworkPath = snapshot
        guard Self.shouldRecoverTransports(afterNetworkPath: previous, changedTo: snapshot) else { return }
        #if DEBUG
        dlog("peer.networkPath.changed interfaces=\(snapshot.interfaces) gateways=\(snapshot.gateways.count)")
        #endif
        networkPathRecoveryTask?.cancel()
        // Same reason as after wake: no Retry while this acquire is in flight.
        automaticReconnectTask?.cancel()
        networkPathRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.networkSettleNanoseconds)
            guard let self, !Task.isCancelled else { return }
            await self.recoverPeerTransportsAfterWake(reason: "network change")
            self.scheduleAutomaticReconnectPass(after: 0)
        }
    }

    /// The first report is the network the app launched on, not a change.
    /// After that, a path that becomes usable again or moves to different
    /// interfaces or gateways (Wi-Fi to Ethernet, a VPN coming up) has
    /// invalidated whatever route the existing tunnels were using.
    nonisolated static func shouldRecoverTransports(
        afterNetworkPath previous: PeerNetworkPathSnapshot?,
        changedTo current: PeerNetworkPathSnapshot
    ) -> Bool {
        guard current.isSatisfied, let previous else { return false }
        return !previous.isSatisfied
            || previous.interfaces != current.interfaces
            || previous.gateways != current.gateways
    }

    /// Mark every pane on this host as intentionally disconnected before the
    /// shared tunnel is stopped. Direct hosts have no tunnel, so stop each
    /// owned relay transport explicitly; in both cases the pane object stays.
    @discardableResult
    func preparePanesForHostDisconnect(
        _ hostKey: PeerPaneHostKey,
        keepingTunnelRecovery: Bool = false
    ) -> Int {
        let sessions = openPaneSessions.filter { $0.lease.key == hostKey }
        let stopRelay: Bool
        if case .direct = hostKey { stopRelay = true } else { stopRelay = false }
        for session in sessions {
            session.prepareForHostTransportDisconnect(
                stopRelay: stopRelay,
                tunnelGaveUp: Self.keepsTunnelRecoveryMark(
                    awaitsTunnelRecovery: session.awaitsTunnelRecovery,
                    preparationIsAutomatic: keepingTunnelRecovery
                )
            )
        }
        // A pane whose surface the host refused stays on its banner and will
        // not reattach (`PeerPaneSession.hostReconnectReattach`); counting it
        // would promise a reattach that never happens.
        return sessions.filter { !$0.relaySession.hostNoLongerOffersSurface }.count
    }

    /// A pane preserved by a deliberate disconnect is reattached when its host
    /// comes back — and only then. A pane that lost its transport by accident
    /// already has recovery of its own, and a torn-down one has nothing left
    /// to reattach.
    static func shouldReattachAfterHostReconnect(
        leaseKey: PeerPaneHostKey,
        reconnectedHost: PeerPaneHostKey,
        hostTransportWasDisconnected: Bool,
        isTorndown: Bool
    ) -> Bool {
        leaseKey == reconnectedHost && hostTransportWasDisconnected && !isTorndown
    }

    /// The other half of `preparePanesForHostDisconnect`. Panes kept across a
    /// Disconnect Host are live views of a transport that no longer exists;
    /// this is the moment one can be made real again. Terminal and agent panes
    /// rebuild against the replacement lease; mirrors replace their shared
    /// subscription and reconcile all panes from the host layout.
    @discardableResult
    func resumePanesAfterHostReconnect(_ hostKey: PeerPaneHostKey) -> Int {
        guard let replacement = PeerPaneHostRegistry.shared.activeLease(forKey: hostKey) else {
            return 0
        }
        var reattached = 0
        for mirror in openWorkspaceMirrors
        where mirror.spec.hostKey == hostKey && mirror.resumeAfterHostReconnect(using: replacement) {
            reattached += 1
        }
        let sessions = openPaneSessions.filter {
            Self.shouldReattachAfterHostReconnect(
                leaseKey: $0.lease.key,
                reconnectedHost: hostKey,
                hostTransportWasDisconnected: $0.hostTransportWasDisconnected,
                isTorndown: $0.isTorndown
            )
        }
        for session in sessions where session.requestHostReconnectReattach != nil {
            session.requestHostReconnectReattach?()
            reattached += 1
        }
        #if DEBUG
        if !sessions.isEmpty {
            dlog("peer.pane.reattachAfterReconnect key=\(hostKey) panes=\(sessions.count) agent=\(reattached)")
        }
        #endif
        return reattached
    }

    /// Reconnect for a pane parked on a retired transport. A replacement may
    /// already be pooled (reached by a path that did not announce it), may
    /// need acquiring, or may be unreachable under this pane's host key. The
    /// first two move every parked pane on the host; in the last case the
    /// park is abandoned so the pane takes the ordinary disconnected path,
    /// whose Reconnect rebuilds it.
    func reconnectParkedPane(_ session: PeerPaneSession) async {
        let registry = PeerPaneHostRegistry.shared
        let key = session.lease.key
        var acquired: PeerPaneHostLease?
        if registry.activeLease(forKey: key) == nil {
            do {
                acquired = try await registry.acquire(session.originSpec)
            } catch {
                RemoteWorkLog.info(
                    "Could not reach \(key.shortLabel) for a paused pane: \(error)"
                )
            }
        }
        resumePanesAfterHostReconnect(key)
        // Held until the panes above took their own refs, so a lease nobody
        // moved onto is the only one this release can stop.
        if let acquired { registry.release(acquired) }
        if !session.isTorndown, session.relaySession.isAwaitingTransportReplacement {
            session.relaySession.abandonTransportReplacement()
        }
    }

    // MARK: - Live workspace mirrors (Phase 2B)

    private var openWorkspaceMirrors: [PeerWorkspaceMirrorController] = []

    func registerWorkspaceMirror(_ mirror: PeerWorkspaceMirrorController) {
        guard !openWorkspaceMirrors.contains(where: { $0 === mirror }) else { return }
        openWorkspaceMirrors.append(mirror)
        postRelaysChanged()
    }

    func deregisterWorkspaceMirror(_ mirror: PeerWorkspaceMirrorController) {
        let before = openWorkspaceMirrors.count
        openWorkspaceMirrors.removeAll { $0 === mirror }
        guard openWorkspaceMirrors.count != before else { return }
        postRelaysChanged()
    }

    func workspaceMirror(forWorkspaceId id: UUID) -> PeerWorkspaceMirrorController? {
        openWorkspaceMirrors.first { $0.workspace?.id == id }
    }

    enum WorkspaceMirrorPrunePolicy {
        static func shouldPrune(
            isTornDown: Bool,
            workspaceID: UUID?,
            contextContainsWorkspace: (UUID) -> Bool
        ) -> Bool {
            guard !isTornDown else { return false }
            guard let workspaceID else { return true }
            return !contextContainsWorkspace(workspaceID)
        }
    }

    /// Resolve an open live mirror by its host-owned identity, wherever in
    /// this app it lives. Sidebar presentation uses this to show remote state
    /// without treating the backing Workspace as a local card.
    ///
    /// App-wide on purpose: a terminal's new window is a new shell, not a
    /// copy of the old one. One app holds one view of a host workspace, and
    /// another window's click goes to it — mirroring is for crossing a
    /// machine boundary, which another window of the same app never does.
    func mirroredWorkspace(
        forHostKey hostKey: PeerPaneHostKey,
        hostWorkspaceID: Data
    ) -> Workspace? {
        openWorkspaceMirrors.first { mirror in
            guard !mirror.isTornDown,
                  mirror.lease.key == hostKey,
                  mirror.matchesHostWorkspaceID(hostWorkspaceID),
                  let workspace = mirror.workspace
            else { return false }
            // A Workspace no window holds is not somewhere to go. Its window
            // went away without the mirror being torn down, and calling that
            // "already open" made the host workspace impossible to reopen at
            // all: the dedupe in openWorkspaceAsMirror refused to make a
            // second mirror, while revealLocalWorkspace had no window to
            // raise and returned in silence. Every click did nothing.
            return AppDelegate.shared?.contextContainingTabId(workspace.id) != nil
        }?.workspace
    }

    /// Tear down mirrors whose Workspace no longer belongs to any window.
    ///
    /// Registration outlives the window in that case — nothing on the window's
    /// way out tells the coordinator — so the entry would otherwise sit there
    /// forever, holding a lease and answering questions about a view that no
    /// longer exists. Called when a mirror is about to be opened, which is
    /// both the moment a stale entry starts mattering and a user action rather
    /// than a render pass.
    @discardableResult
    func pruneOrphanedWorkspaceMirrors() -> Int {
        let orphans = openWorkspaceMirrors.filter { mirror in
            WorkspaceMirrorPrunePolicy.shouldPrune(
                isTornDown: mirror.isTornDown,
                workspaceID: mirror.workspace?.id,
                contextContainsWorkspace: { workspaceID in
                    AppDelegate.shared?.contextContainingTabId(workspaceID) != nil
                }
            )
        }
        guard !orphans.isEmpty else { return 0 }
        for mirror in orphans {
#if DEBUG
            dlog("peer.mirror.prune host=\(mirror.lease.key) workspace=\(mirror.workspace?.id.uuidString.prefix(5) ?? "nil")")
#endif
            mirror.teardown()
            openWorkspaceMirrors.removeAll { $0 === mirror }
        }
        postRelaysChanged()
        return orphans.count
    }

    func workspaceMirrorIdentityDidChange() {
        postRelaysChanged()
    }

    fileprivate func postRelaysChanged() {
#if DEBUG
        dlog("peer.connections.post consoles=\(openConsoles.count) relays=\(openRelays.count) workspaces=\(openWorkspaceRelays.count)")
#endif
        NotificationCenter.default.post(name: Self.relaysDidChangeNotification, object: self)
    }

    private func beginConnectionFlow(_ flow: ConnectionFlow) -> Bool {
        guard !activeConnectionFlows.contains(flow) else {
            showAlert(
                title: LanguageSettings.localized("Connection Already in Progress"),
                body: String(
                    format: LanguageSettings.localized("term-mesh is already connecting to %@."),
                    flow.displayName
                )
            )
            return false
        }
        activeConnectionFlows.insert(flow)
        return true
    }

    private func finishConnectionFlow(_ flow: ConnectionFlow) {
        activeConnectionFlows.remove(flow)
    }

    /// Posted by menu entries that want the saved-host editor; the
    /// sidebar's Remote Hosts section listens and presents its sheet.
    static let addRemoteHostRequestedNotification =
        Notification.Name("PeerAddRemoteHostRequested")

    /// Menu-bar / main-menu entry point for adding a saved host. The
    /// editor sheet lives in the main window's sidebar, so activate the
    /// app first (explicit user intent from a menu — not a socket
    /// command, so the focus policy allows it).
    @objc func addRemoteHost(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(
            name: Self.addRemoteHostRequestedNotification, object: nil
        )
    }

    func populatePeerHostsMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let add = NSMenuItem(
            title: LanguageSettings.localized("Add Peer Host…"),
            action: #selector(addRemoteHost(_:)),
            keyEquivalent: ""
        )
        add.target = self
        menu.addItem(add)

        let profiles = PeerHostProfileStore.shared.savedRunnerProfiles
        guard !profiles.isEmpty else { return }
        menu.addItem(.separator())
        for profile in profiles {
            guard let runner = profile.savedRunner else { continue }
            let item = NSMenuItem(
                title: String(
                    format: LanguageSettings.localized("Run %@ · %@"),
                    profile.effectiveDisplayName,
                    runner.surface.cwd
                ),
                action: #selector(runSavedProfileFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = profile.id.uuidString
            item.isEnabled = !savedRunnerProfilesInFlight.contains(profile.id)
            menu.addItem(item)
        }
    }

    @objc private func runSavedProfileFromMenu(_ sender: NSMenuItem) {
        guard let rawID = sender.representedObject as? String,
              let id = UUID(uuidString: rawID),
              let profile = PeerHostProfileStore.shared.profile(id: id)
        else { return }
        Task { await openSavedRunner(profile: profile) }
    }

    /// Picker-free saved MachineProfile launch. Stage updates contain only
    /// allowlisted machine/cwd/error fields, so UI and diagnostics never echo
    /// executable arguments, identity-file contents, or SSH stderr.
    func openSavedRunner(profile: PeerHostProfile) async {
        guard savedRunnerProfilesInFlight.insert(profile.id).inserted else {
            return
        }
        defer { savedRunnerProfilesInFlight.remove(profile.id) }
        await performOpenSavedRunner(profile: profile)
    }

    private func performOpenSavedRunner(profile: PeerHostProfile) async {
        guard let runner = profile.savedRunner else { return }
        let machine = profile.effectiveDisplayName
        let cwd = runner.surface.cwd
        var stage: PeerSavedRunnerStage = .probe
        updateSavedRunnerStatus(profileID: profile.id, stage: stage, machine: machine, cwd: cwd)

        let resolvedSocket: String
        do {
            let probed = try await PeerSocketProber.probe(
                sshTarget: profile.sshTarget,
                port: profile.sshPort,
                identityFile: profile.identityFile
            )
            resolvedSocket = profile.remoteSocket.isEmpty ? probed : profile.remoteSocket
        } catch {
            failSavedRunner(
                profileID: profile.id, stage: stage, machine: machine, cwd: cwd,
                code: Self.safeProbeErrorCode(error), context: "SSH or daemon socket probe failed"
            )
            return
        }
        guard !Task.isCancelled else {
            failSavedRunner(
                profileID: profile.id, stage: stage, machine: machine, cwd: cwd,
                code: "CANCELLED", context: "Launch cancelled"
            )
            return
        }

        let hostSpec = PeerPaneHostSpec.ssh(
            target: profile.sshTarget,
            remoteSockPath: resolvedSocket,
            port: profile.sshPort,
            identityFile: profile.identityFile
        )
        stage = .lease
        updateSavedRunnerStatus(profileID: profile.id, stage: stage, machine: machine, cwd: cwd)
        let lease: PeerPaneHostLease
        do {
            lease = try await PeerPaneHostRegistry.shared.acquire(hostSpec)
        } catch {
            failSavedRunner(
                profileID: profile.id, stage: stage, machine: machine, cwd: cwd,
                code: "TUNNEL_FAILED", context: "SSH tunnel could not be established"
            )
            return
        }

        let registry = PeerPaneHostRegistry.shared
        guard !Task.isCancelled else {
            registry.release(lease)
            failSavedRunner(
                profileID: profile.id, stage: stage, machine: machine, cwd: cwd,
                code: "CANCELLED", context: "Launch cancelled"
            )
            return
        }
        guard let workspace = Self.currentWorkspaceForPaneOpen() else {
            registry.release(lease)
            failSavedRunner(
                profileID: profile.id, stage: .openPane, machine: machine, cwd: cwd,
                code: "NO_ACTIVE_WORKSPACE", context: "Open a terminal workspace first"
            )
            return
        }

        stage = .ensure
        updateSavedRunnerStatus(profileID: profile.id, stage: stage, machine: machine, cwd: cwd)
        let ensured: (session: PeerPaneSession, outcome: PeerEnsureSurfaceOutcome)
        do {
            ensured = try await PeerPaneSession.ensureAndAttach(
                lease: lease,
                surfaceSpec: runner.surface,
                attachment: runner.attachment,
                hostSpec: hostSpec,
                onEnsured: {
                    stage = .attach
                    self.updateSavedRunnerStatus(
                        profileID: profile.id, stage: stage,
                        machine: machine, cwd: cwd
                    )
                }
            )
        } catch {
            registry.release(lease)
            let safe = Self.safeRunnerError(error, fallbackStage: stage)
            failSavedRunner(
                profileID: profile.id, stage: safe.stage, machine: machine, cwd: cwd,
                code: safe.code, context: safe.context
            )
            return
        }
        guard !Task.isCancelled else {
            ensured.session.teardown()
            registry.release(lease)
            failSavedRunner(
                profileID: profile.id, stage: stage, machine: machine, cwd: cwd,
                code: "CANCELLED", context: "Launch cancelled"
            )
            return
        }
        registry.release(lease)

        guard workspace.openRemotePane(
            session: ensured.session,
            lifetime: runner.attachment.lifetime
        ) != nil else {
            ensured.session.teardown()
            failSavedRunner(
                profileID: profile.id, stage: .openPane, machine: machine, cwd: cwd,
                code: "PANE_OPEN_FAILED", context: "No focused terminal pane is available"
            )
            return
        }
        PeerHostProfileStore.shared.recordConnection(
            sshTarget: profile.sshTarget, resolvedSocket: resolvedSocket
        )
        updateSavedRunnerStatus(
            profileID: profile.id, stage: .ready, machine: machine, cwd: cwd,
            context: Self.ensureResultName(ensured.outcome.result)
        )
    }

    func savedRunnerStatus(profileID: UUID) -> PeerSavedRunnerStatus? {
        savedRunnerStatuses[profileID]
    }

    private func updateSavedRunnerStatus(
        profileID: UUID,
        stage: PeerSavedRunnerStage,
        machine: String,
        cwd: String,
        code: String? = nil,
        context: String? = nil
    ) {
        savedRunnerStatuses[profileID] = PeerSavedRunnerStatus(
            stage: stage, machine: machine, cwd: cwd,
            errorCode: code, safeContext: context
        )
        NotificationCenter.default.post(
            name: Self.savedRunnerStatusDidChangeNotification,
            object: self,
            userInfo: ["profileID": profileID]
        )
        #if DEBUG
        dlog("peer.runner.stage stage=\(stage.rawValue) machine=\(machine) cwd=\(cwd) code=\(code ?? "none")")
        #endif
    }

    private func failSavedRunner(
        profileID: UUID,
        stage: PeerSavedRunnerStage,
        machine: String,
        cwd: String,
        code: String,
        context: String
    ) {
        updateSavedRunnerStatus(
            profileID: profileID, stage: stage, machine: machine, cwd: cwd,
            code: code, context: context
        )
        showAlert(
            title: LanguageSettings.localized("Remote Runner Failed"),
            body: String(
                format: LanguageSettings.localized("Stage: %@\nMachine: %@\nCWD: %@\nError: %@\n%@"),
                stage.rawValue, machine, cwd, code, context
            )
        )
    }

    private static func safeProbeErrorCode(_ error: Error) -> String {
        guard let probeError = error as? PeerSocketProbeError else {
            return "PROBE_FAILED"
        }
        switch probeError {
        case .noSocketFound: return "DAEMON_UNAVAILABLE"
        case .timedOut: return "PROBE_TIMEOUT"
        case .sshFailed: return "SSH_FAILED"
        case .invalidResult: return "REMOTE_SOCKET_INVALID"
        case .spawnFailed: return "SSH_SPAWN_FAILED"
        }
    }

    static func safeRunnerError(
        _ error: Error,
        fallbackStage: PeerSavedRunnerStage
    ) -> (stage: PeerSavedRunnerStage, code: String, context: String) {
        if case RelayError.capabilityUnavailable = error {
            return (.ensure, "CAPABILITY_UNAVAILABLE", "Host does not support surface.ensure.v1")
        }
        if case RelayError.ensureRejected(let code, let wireStage, _) = error {
            let stage: PeerSavedRunnerStage = wireStage == "attach" ? .attach : .ensure
            return (stage, code, sanitizedRunnerContext(for: code))
        }
        if case PeerSessionError.attachRejected = error {
            return (.attach, "ATTACH_REJECTED", "Host rejected the exact surface attachment")
        }
        if case RelayError.surfaceIDMismatch = error {
            return (.attach, "SURFACE_ID_MISMATCH", "Host attached a different surface id")
        }
        if error is CancellationError {
            return (fallbackStage, "CANCELLED", "Launch cancelled")
        }
        let code = fallbackStage == .ensure
            ? "ENSURE_TRANSPORT_FAILED"
            : "ATTACH_FAILED"
        return (fallbackStage, code, "Peer request failed")
    }

    /// Deterministic UI allowlist for daemon failures. Peer-provided
    /// `safe_context` is intentionally never returned: the peer is a trust
    /// boundary and can put executable arguments, stderr, or secrets in that
    /// field despite the protocol contract.
    static func sanitizedRunnerContext(for code: String) -> String {
        switch code {
        case "INVALID_REQUEST", "REQUEST_TOO_LARGE":
            return "The saved runner specification is invalid"
        case "DUPLICATE_REQUEST_ID":
            return "The request identifier was already used"
        case "CWD_NOT_FOUND":
            return "The configured working directory does not exist"
        case "CWD_NOT_DIRECTORY":
            return "The configured working directory is not a directory"
        case "CWD_PERMISSION_DENIED", "CWD_ERROR":
            return "The configured working directory cannot be accessed"
        case "COMMAND_NOT_FOUND":
            return "The configured executable does not exist"
        case "COMMAND_PERMISSION_DENIED":
            return "The configured executable cannot be launched"
        case "COMMAND_EXITED", "COMMAND_SIGNALED":
            return "The remote process stopped during startup"
        case "COMMAND_EXEC_ERROR", "EXEC_HANDSHAKE_TRUNCATED",
             "EXEC_HANDSHAKE_INVALID_STAGE", "EXEC_HANDSHAKE_TIMEOUT":
            return "The remote process could not complete startup"
        case "SPEC_CONFLICT":
            return "This runner key already has a different specification"
        case "MALFORMED_RESPONSE":
            return "The host returned an invalid ensure response"
        case "INTERNAL", "ENSURE_FAILED":
            return "The host could not ensure the remote runner"
        default:
            return "The remote runner request failed"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Peer Hosts" else { return }
        populatePeerHostsMenu(menu)
    }

    private static func ensureResultName(
        _ result: Termmesh_Peer_V1_EnsureSurfaceResult
    ) -> String {
        switch result {
        case .created: return "CREATED"
        case .reused: return "REUSED"
        case .recreated: return "RECREATED"
        case .specConflict: return "SPEC_CONFLICT"
        case .failed: return "FAILED"
        case .unspecified: return "UNSPECIFIED"
        case .UNRECOGNIZED(let raw): return "UNRECOGNIZED_\(raw)"
        }
    }

    @objc func showConnections(_ sender: Any?) {
        PeerConnectionsController.shared.showAndFocus()
    }

    /// Open a workspace relay window initiated from the sidebar.
    /// Registers the controller in the shared roster so the Connections
    /// panel and `RemoteHostStore` both see it.
    func openWorkspaceRelayForSidebar(
        hostSockPath: String,
        workspace: Termmesh_Peer_V1_Workspace,
        hostDisplayName: String?
    ) {
        let controller = PeerRelayWorkspaceWindowController(
            hostSockPath: hostSockPath,
            workspace: workspace,
            hostDisplayName: hostDisplayName
        )
        openWorkspaceRelays.append(controller)
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.openWorkspaceRelays.removeAll { $0 === controller }
            self.postRelaysChanged()
        }
        controller.show()
        postRelaysChanged()
    }

    /// Shared tail of the SSH workspace-relay connect flow — optional
    /// socket auto-detect, tunnel bring-up, recent-host bookkeeping,
    /// workspace relay window. The legacy connect dialog is gone
    /// (sidebar-first UX); kept for programmatic callers and future
    /// sidebar "open in relay window against a fresh tunnel" flows.
    /// `remote` may be empty: the socket path is then resolved on the
    /// remote host via `PeerSocketProber`.
    @MainActor
    private func connectWorkspaceSSH(target: String, remote: String) async {
        // Keyed by target + remote-as-typed; an empty remote still dedupes
        // concurrent auto-detect submissions for the same target.
        let flow = ConnectionFlow.workspaceSSH(target: target, remote: remote)
        guard beginConnectionFlow(flow) else { return }
        defer { finishConnectionFlow(flow) }

        var remote = remote
        if remote.isEmpty {
            do {
                remote = try await PeerSocketProber.probe(sshTarget: target)
            } catch {
                self.showAlert(
                    title: LanguageSettings.localized("Socket Auto-Detect Failed"),
                    body: Self.probeFailureBody(error, target: target)
                )
                return
            }
        }

        let tunnel = PeerSSHTunnel(
            sshTarget: target,
            remoteSockPath: remote,
            dashboardRemotePort: PeerFederationSettings.forwardDashboard
                ? PeerFederationSettings.remoteDashboardPort
                : nil
        )
        do {
            try await tunnel.start()
        } catch {
            self.showAlert(title: LanguageSettings.localized("SSH Tunnel Failed"),
                           body: String(describing: error))
            return
        }
        // Tunnel is up — remember the host (with the *resolved* socket
        // path) so the next connect dialog and the recent-hosts menu
        // have it ready.
        PeerFederationSettings.rememberRecentHost(
            .init(sshTarget: target, remoteSocket: remote)
        )
        PeerHostProfileStore.shared.recordConnection(
            sshTarget: target, resolvedSocket: remote
        )
        await self.openWorkspaceRelay(
            hostSockPath: tunnel.localSockPath,
            titleSuffix: " · \(target)",
            tunnel: tunnel
        )
    }

    // MARK: - Remote pane flow (Phase 1 remote pane primitive)

    /// SSH variant of the pane flow: resolve the socket (auto-detect
    /// when the field was empty), lease the host (shared tunnel), then
    /// open one chosen surface as a pane in the current workspace.
    private func connectRemotePaneSSH(target: String, remote: String) async {
        let flow = ConnectionFlow.workspaceSSH(target: target, remote: remote)
        guard beginConnectionFlow(flow) else { return }
        defer { finishConnectionFlow(flow) }

        var remote = remote
        if remote.isEmpty {
            do {
                remote = try await PeerSocketProber.probe(sshTarget: target)
            } catch {
                self.showAlert(
                    title: LanguageSettings.localized("Socket Auto-Detect Failed"),
                    body: Self.probeFailureBody(error, target: target)
                )
                return
            }
        }
        let opened = await openRemotePaneFlow(
            spec: .ssh(target: target, remoteSockPath: remote, port: nil, identityFile: nil)
        )
        if opened {
            PeerFederationSettings.rememberRecentHost(
                .init(sshTarget: target, remoteSocket: remote)
            )
            PeerHostProfileStore.shared.recordConnection(
                sshTarget: target, resolvedSocket: remote
            )
        }
    }

    /// Sidebar entry — open a chosen surface as a pane in the current
    /// workspace using an explicit host spec. SSH hosts pass `.ssh(...)`
    /// so the pane leases its own tunnel and survives the origin relay
    /// closing plus reconnects (the tunnel's ephemeral local socket is
    /// re-derived per reconnect); direct hosts pass `.direct(...)` and
    /// still ride the shared live socket.
    func openRemotePane(spec: PeerPaneHostSpec) async {
        await openRemotePaneFlow(spec: spec)
    }

    /// Sidebar workspace-row entry — same tail as `openRemotePane`, but
    /// the surface candidates are resolved from a single remote
    /// workspace's layout tree instead of the host's flat surface list.
    func openWorkspaceSurfaceAsPane(spec: PeerPaneHostSpec, workspaceID: Data, surfaceID: Data? = nil) async {
        await openRemotePaneFlow(spec: spec, workspaceID: workspaceID, surfaceID: surfaceID)
    }

    func openPaletteRemoteShell(_ shell: PaletteRemoteShell) async {
        guard let host = RemoteHostStore.shared.paletteShellHost(shell) else {
            showAlert(
                title: LanguageSettings.localized("Pane Unavailable"),
                body: LanguageSettings.localized("This remote pane is no longer available on the host.")
            )
            return
        }
        await openRemotePaneFlow(
            spec: host.paneHostSpec, workspaceID: shell.workspaceID,
            surfaceID: shell.surfaceID, paletteShell: shell
        )
    }

    private static func verifyPaletteShell(
        _ shell: PaletteRemoteShell, on lease: PeerPaneHostLease
    ) async throws -> Termmesh_Peer_V1_SurfaceInfo? {
        let connection = try await PeerRelaySession.connectAndList(hostSockPath: lease.hostSockPath)
        defer { Task { await connection.cancel() } }
        guard connection.hostInstanceID == shell.hostInstanceID,
              let surface = connection.surfaces.first(where: { $0.surfaceID == shell.surfaceID }),
              PaletteRemoteShell.accepts(surface)
        else { return nil }
        await connection.transport.setReadTimeoutSeconds(setupReadTimeoutSeconds)
        let roster = try await connection.session.listWorkspaces()
        guard let workspace = roster.first(where: { $0.workspaceID == shell.workspaceID }),
              workspace.hasLayout, peerSurfaceIDs(workspace.layout).contains(shell.surfaceID),
              RemoteHostStore.shared.paletteShellHost(shell) != nil else { return nil }
        return surface
    }

    /// Shared tail: lease → list surfaces → pick → attach → split into
    /// the current workspace. Returns true when a pane actually opened.
    /// Balances the browse ref on every exit; an attached pane holds its
    /// own lease ref until teardown.
    ///
    /// `workspaceID` nil (host context menu) resolves candidates from the
    /// host's flat `ListSurfaces` roster, filtered to `attachable`. Set
    /// (workspace-row entry) it resolves candidates from that one
    /// workspace's layout tree via a fresh `ListWorkspaces` round-trip —
    /// `SurfaceInfo` carries no workspace id, so a flat surface list can't
    /// be scoped after the fact.
    ///
    /// `surfaceID` set (sidebar pane row) attaches exactly that surface with
    /// no picker, and fails when the host no longer lists it as attachable.
    @discardableResult
    private func openRemotePaneFlow(
        spec: PeerPaneHostSpec,
        workspaceID: Data? = nil,
        surfaceID: Data? = nil,
        besidePanel sourcePanelId: UUID? = nil,
        paletteShell: PaletteRemoteShell? = nil
    ) async -> Bool {
        // A direct connection back into this app is not a remote pane.  Apart
        // from wasting a relay, it creates a self-attach loop whose output is
        // fed back into the same Ghostty surface.  Cross-host re-export is
        // blocked at the provider as well; this catches the local fast path
        // before a connection is even opened.
        guard !spec.targetsLocalPeerServer else {
            self.showAlert(
                title: LanguageSettings.localized("Cannot Attach Local Peer"),
                body: LanguageSettings.localized("Choose a different peer host; a terminal cannot be attached to itself.")
            )
            return false
        }
        let lease: PeerPaneHostLease
        do {
            lease = try await PeerPaneHostRegistry.shared.acquire(spec)
        } catch {
            self.showAlert(title: LanguageSettings.localized("Peer Connection Failed"), body: String(describing: error))
            return false
        }
        let registry = PeerPaneHostRegistry.shared

        let surfaces: [Termmesh_Peer_V1_SurfaceInfo]
        // Daemon-owned leaves of a workspace roster: app surface id → the
        // host daemon's id, attached on its session-owner socket.
        var sessionOwnerSurfaceIDs: [Data: Data] = [:]
        var sessionHostSockPath = ""
        do {
            if let paletteShell {
                surfaces = try await Self.verifyPaletteShell(paletteShell, on: lease).map { [$0] } ?? []
            } else if let workspaceID {
                guard let roster = try await Self.leafSurfaces(forWorkspace: workspaceID, lease: lease) else {
                    // Stale sidebar row: the workspace was deleted (or
                    // never existed on this host) between the click and
                    // this round-trip. No-op with an error rather than
                    // falling back to some other workspace's panes.
                    registry.release(lease)
                    self.showAlert(
                        title: LanguageSettings.localized("Workspace Unavailable"),
                        body: LanguageSettings.localized("This remote workspace is no longer available on the host.")
                    )
                    return false
                }
                surfaces = roster.surfaces
                sessionOwnerSurfaceIDs = roster.sessionOwnerSurfaceIDs
                sessionHostSockPath = roster.sessionHostSockPath
            } else {
                surfaces = try await PeerPaneSession.listSurfaces(on: lease)
            }
        } catch {
            registry.release(lease)
            self.showAlert(title: LanguageSettings.localized("Surface List Failed"), body: String(describing: error))
            return false
        }
        let attachable = surfaces.filter { $0.attachable }
        guard !attachable.isEmpty else {
            registry.release(lease)
            self.showAlert(
                title: LanguageSettings.localized("No Attachable Surfaces"),
                body: workspaceID == nil
                    ? LanguageSettings.localized("The host reports no surfaces that allow per-surface attach.")
                    : LanguageSettings.localized("This workspace has no panes to attach.")
            )
            return false
        }

        let chosen: Termmesh_Peer_V1_SurfaceInfo?
        if let surfaceID {
            guard let match = attachable.first(where: { $0.surfaceID == surfaceID }) else {
                registry.release(lease)
                self.showAlert(
                    title: LanguageSettings.localized("Pane Unavailable"),
                    body: LanguageSettings.localized("This remote pane is no longer available on the host.")
                )
                return false
            }
            chosen = match
        } else if attachable.count == 1 {
            chosen = attachable[0]
        } else {
            // Multi-candidate picker: backfill workspace names on the flat
            // host-level roster before showing it. ListSurfaces never
            // carries a workspace id, so `workspaceName` is always empty
            // coming from that RPC — the workspace-scoped roster (from
            // `leafSurfaces`) already has it stamped and skips this. A
            // failed/old-host lookup just leaves names blank; it must
            // never block the picker itself.
            let candidates: [Termmesh_Peer_V1_SurfaceInfo]
            if workspaceID == nil {
                let names = await Self.surfaceWorkspaceNames(lease: lease)
                candidates = names.isEmpty ? attachable : attachable.map { s in
                    guard s.workspaceName.isEmpty, let name = names[s.surfaceID] else { return s }
                    var stamped = s
                    stamped.workspaceName = name
                    return stamped
                }
            } else {
                candidates = attachable
            }
            chosen = await promptForSurfaceSelection(from: candidates)
        }
        guard let chosen else {
            registry.release(lease)
            return false
        }

        // No lifetime prompt. It used to sit here as a second modal right after
        // the surface picker, and it never earned the step: the choice does not
        // decide whether the remote PTY survives. That is settled on the host
        // by the lifetime it gave the surface when it spawned it: a declared or
        // durable (`workspace.durable.v1`) shell outlives its last viewer, and
        // only a temporary one is reaped, after a grace period
        // (`reap_if_abandoned` in the daemon's peer/connection.rs). In a
        // mirrored workspace the local
        // close forwards upstream long before any lifetime check runs
        // (`Workspace+BonsplitDelegate`'s `mirrorForwardsLocalActions` branch
        // returns first).
        //
        // `.temporary` is the default, applied silently instead of asked. A
        // one-shot/container lifetime (mesh) belongs here later as an explicit
        // option, not as a question on every single open.
        let lifetime: RemotePaneLifetime = .temporary

        guard let workspace = sourcePanelId.flatMap(Self.workspaceContaining(panelId:))
            ?? Self.currentWorkspaceForPaneOpen()
        else {
            registry.release(lease)
            self.showAlert(
                title: LanguageSettings.localized("No Active Workspace"),
                body: LanguageSettings.localized("Open a terminal workspace first, then add the remote pane.")
            )
            return false
        }
        // A live mirror follows its host's layout and refuses local splits
        // (`newTerminalSplit` beeps), which used to surface after the attach
        // as a misleading "no focused terminal pane" alert.
        guard !workspace.mirrorForwardsLocalActions else {
            registry.release(lease)
            self.showAlert(
                title: LanguageSettings.localized("Select a Local Workspace"),
                body: LanguageSettings.localized("A live remote workspace follows its host's layout, so a pane cannot be added to it. Select a local workspace, then try again.")
            )
            return false
        }

        let session: PeerPaneSession
        do {
            if let ownerSurfaceID = sessionOwnerSurfaceIDs[chosen.surfaceID] {
                session = try await PeerPaneSession.attachRosterLeaf(
                    lease: lease,
                    surface: chosen,
                    sessionOwnerSurfaceID: ownerSurfaceID,
                    sessionHostSockPath: sessionHostSockPath,
                    title: chosen.title.isEmpty ? chosen.workspaceName : chosen.title,
                    spec: spec,
                    manualIO: RelayManualIO.isEnabled
                )
            } else {
                session = try await PeerPaneSession.attach(
                    lease: lease,
                    surface: chosen,
                    title: chosen.title.isEmpty ? chosen.workspaceName : chosen.title,
                    spec: spec,
                    manualIO: RelayManualIO.isEnabled,
                    expectedHostInstanceID: paletteShell?.hostInstanceID
                )
            }
        } catch {
            registry.release(lease)
            self.showAlert(title: LanguageSettings.localized("Attach Failed"), body: String(describing: error))
            return false
        }
        // Browse ref done — the pane session holds its own ref now.
        registry.release(lease)

        // An agent surface renders as a native AgentPanel, never a terminal
        // pane — `openRemotePane` refuses it by contract. This routing is
        // what makes the picker row usable at all: without it a successful
        // attach was immediately torn down behind a "no focused terminal
        // pane" alert that had nothing to do with the cause. The attach
        // above already selected callback delivery from the same
        // surfaceType, which is what `openRemoteAgentPane` requires.
        let openedPane = SessionHostPanes.isAgentSurfaceType(chosen.surfaceType)
            ? workspace.openRemoteAgentPane(session: session) != nil
            : workspace.openRemotePane(
                session: session,
                from: sourcePanelId.flatMap { workspace.panels[$0] == nil ? nil : $0 },
                lifetime: lifetime
            ) != nil
        guard openedPane else {
            session.teardown()
            self.showAlert(
                title: LanguageSettings.localized("Pane Open Failed"),
                body: LanguageSettings.localized("No focused terminal pane to split from in the current workspace.")
            )
            return false
        }
        #if DEBUG
        let surfaceHex = chosen.surfaceID.prefix(4).map { String(format: "%02x", $0) }.joined()
        dlog("peer.sidebar.openAsPane host=\(spec.hostKey) workspaceScoped=\(workspaceID != nil) surface=\(surfaceHex)")
        #endif
        return true
    }

    /// Resolve the surfaces belonging to `workspaceID` via a fresh
    /// `ListWorkspaces` round-trip on `lease`'s host (mirrors the
    /// connect/list/cancel shape `openRemoteWorkspaceMirror` already
    /// uses). Returns nil — not an empty array — when the workspace isn't
    /// in the roster, so the caller can tell "gone" apart from "empty".
    private static func leafSurfaces(
        forWorkspace workspaceID: Data,
        lease: PeerPaneHostLease
    ) async throws -> (
        surfaces: [Termmesh_Peer_V1_SurfaceInfo],
        sessionOwnerSurfaceIDs: [Data: Data],
        sessionHostSockPath: String
    )? {
        let conn = try await PeerRelaySession.connect(hostSockPath: lease.hostSockPath)
        let workspaces: [Termmesh_Peer_V1_Workspace]
        do {
            workspaces = lease.spec.attachableWorkspaces(
                try await conn.session.listWorkspaces(),
                sessionHostSockPath: conn.sessionHostSockPath
            )
        } catch {
            await conn.cancel()
            throw error
        }
        await conn.cancel()
        guard let match = workspaces.first(where: { $0.workspaceID == workspaceID }) else {
            return nil
        }
        // Stamp the owning workspace's title onto each synthetic
        // SurfaceInfo so the picker can show it and the attach-title
        // fallback (chosen.workspaceName when a leaf's own title is
        // empty) still resolves to something useful.
        let leaves = collectLeafPanes(match.layout)
        var sessionOwnerSurfaceIDs: [Data: Data] = [:]
        for leaf in leaves where !leaf.sessionOwnerSurfaceID.isEmpty {
            sessionOwnerSurfaceIDs[leaf.surfaceID] = leaf.sessionOwnerSurfaceID
        }
        let surfaces = leaves.map { leaf in
            var info = surfaceInfo(fromLeaf: leaf)
            info.workspaceName = match.title
            return info
        }
        return (surfaces, sessionOwnerSurfaceIDs, conn.sessionHostSockPath)
    }

    /// Best-effort surface_id → owning-workspace-title map, built from a
    /// fresh `ListWorkspaces` round-trip. Backfills `workspaceName` on the
    /// flat host-level `ListSurfaces` roster, which never carries it
    /// (daemon doesn't populate that field on that RPC). Never throws — a
    /// stale/old host or a transient RPC error just means no names get
    /// backfilled; the caller falls back to the un-annotated roster
    /// rather than the picker failing outright.
    private static func surfaceWorkspaceNames(lease: PeerPaneHostLease) async -> [Data: String] {
        do {
            let conn = try await PeerRelaySession.connect(hostSockPath: lease.hostSockPath)
            let workspaces: [Termmesh_Peer_V1_Workspace]
            do {
                workspaces = try await conn.session.listWorkspaces()
            } catch {
                await conn.cancel()
                throw error
            }
            await conn.cancel()
            var names: [Data: String] = [:]
            for ws in workspaces where !ws.title.isEmpty {
                for leaf in collectLeafPanes(ws.layout) {
                    names[leaf.surfaceID] = ws.title
                }
            }
            return names
        } catch {
            #if DEBUG
            dlog("peer.sidebar.surfaceWorkspaceNames failed error=\(error)")
            #endif
            return [:]
        }
    }

    /// The workspace that holds `panelId`, in any main window.
    private static func workspaceContaining(panelId: UUID) -> Workspace? {
        for context in AppDelegate.shared?.mainWindowContexts.values.map({ $0 }) ?? [] {
            if let workspace = context.tabManager.tabs.first(where: { $0.panels[panelId] != nil }) {
                return workspace
            }
        }
        return nil
    }

    private static func currentWorkspaceForPaneOpen() -> Workspace? {
        // NSApp.delegate is the SwiftUI adaptor shim, not our type —
        // AppDelegate.shared is the canonical accessor.
        AppDelegate.shared?.tabManager?.selectedWorkspace
    }

    // MARK: - Remote workspace mirror (Phase 2A — snapshot placement)

    /// Mirror opens currently in flight, keyed by host key description —
    /// a double click must not materialize two copies.
    private var mirrorOpensInFlight: Set<String> = []

    /// Open a host workspace as a NEW main-window workspace: read its
    /// split tree once and materialize one Phase-1 remote pane per leaf
    /// in the same shape (orientation + divider ratios). Layout is
    /// local-owned afterwards — this is the snapshot model; live
    /// host↔local layout sync is Phase 2B.
    /// Command palette pane row on a host workspace: go to that pane. Opens
    /// the workspace as a live mirror (or selects the mirror that is already
    /// open) and focuses the mirror pane showing `surfaceID`. When the pane
    /// is gone from the host by the time the mirror opens, the workspace
    /// stays selected and nothing else happens.
    func openRemoteWorkspaceMirrorFocusing(
        spec: PeerPaneHostSpec,
        workspaceID: Data,
        surfaceID: Data
    ) async {
        await openRemoteWorkspaceMirror(spec: spec, workspaceID: workspaceID, live: true, select: true)
        guard let workspace = mirroredWorkspace(forHostKey: spec.hostKey, hostWorkspaceID: workspaceID),
              let panelID = workspace.peerMirror?.panelBySurfaceID[surfaceID],
              let manager = AppDelegate.shared?.tabManagerFor(tabId: workspace.id)
        else {
            RemoteWorkLog.info("Palette: pane not in the mirrored workspace; selected the workspace only")
            return
        }
        manager.focusTab(workspace.id, surfaceId: panelID, suppressFlash: true)
    }

    func openRemoteWorkspaceMirror(
        spec: PeerPaneHostSpec,
        workspaceID: Data?,
        pickFirstWithoutPrompt: Bool = false,
        live: Bool = true,
        /// `false` from the socket path — see `openRemotePaneHeadless`. The
        /// sidebar keeps selecting, because a click there IS focus intent.
        select: Bool = true,
        /// `false` from the socket path. `showAlert` presents an NSAlert, which
        /// activates the app — so a failing socket command would steal focus
        /// from whatever the user is typing in, even with `select: false`.
        /// Failures go to RemoteWorkLog instead, which the drawer surfaces.
        alertOnFailure: Bool = true
    ) async {
        func reportFailure(_ title: String, _ body: String) {
            if alertOnFailure {
                self.showAlert(title: title, body: body)
            } else {
                RemoteWorkLog.info("\(title): \(body)")
            }
        }

        // The window this open lands in: the sidebar row was just clicked, so
        // the active manager IS the clicking window's. Captured once up front
        // — the awaits below can change which window is frontmost, and the
        // workspace must be created where the user clicked, not wherever
        // focus drifted to.
        let targetTabManager = AppDelegate.shared?.tabManager

        // Live-mirror dedupe, APP-WIDE: one app holds one view of a host
        // workspace, whichever window it lives in. A click in another window
        // used to materialize a second mirror there (b581635a), which read as
        // a broken copy of the first — a terminal's new window is a new
        // shell, not a clone. Mirrors are for crossing a machine boundary;
        // within one app the answer to "show me that workspace" is to go to
        // where it already is.
        // Drop registrations whose window is gone before asking whether this
        // workspace is already mirrored, so a stale one cannot answer yes.
        pruneOrphanedWorkspaceMirrors()

        if live, let workspaceID,
           let mirrorWorkspace = mirroredWorkspace(
               forHostKey: spec.hostKey,
               hostWorkspaceID: workspaceID
           ) {
            // Gated by `select` so the socket path still refuses to move the
            // user's focus — cross-window focus doubly so.
            if select {
                revealLocalWorkspace(id: mirrorWorkspace.id)
            }
            #if DEBUG
            dlog("peer.mirror.dedupe host=\(spec.hostKey) appWide=1")
            #endif
            return
        }

        // In-flight guard, app-wide per (host, workspace) to match the
        // dedupe's scope: any window double-clicking coalesces, and two
        // windows racing to open the same workspace produce one mirror —
        // the loser's next click lands in the dedupe above.
        let flowKey = "\(spec.hostKey.description)#\(workspaceID?.base64EncodedString() ?? "pick")"
        guard !mirrorOpensInFlight.contains(flowKey) else { return }
        mirrorOpensInFlight.insert(flowKey)
        defer { mirrorOpensInFlight.remove(flowKey) }

        let registry = PeerPaneHostRegistry.shared
        let lease: PeerPaneHostLease
        do {
            lease = try await registry.acquire(spec)
        } catch {
            reportFailure("Peer Connection Failed", String(describing: error))
            return
        }

        let conn: PeerRelayConnection
        do {
            conn = try await PeerRelaySession.connect(hostSockPath: lease.hostSockPath)
        } catch {
            registry.release(lease)
            reportFailure("Peer Connection Failed", String(describing: error))
            return
        }

        let workspaces: [Termmesh_Peer_V1_Workspace]
        do {
            // Live mirror needs the host to support workspace-lifecycle RPCs
            // and the layout-changed / WorkspaceRemoved push it subscribes to
            // (`workspace.lifecycle.v1`). An older host (e.g. a term-meshd that
            // predates that capability) still completes the handshake, so the
            // mirror used to build the workspace and only fail later inside
            // `start()` when it hit the missing subscription — leaving a dead
            // first-pane-only workspace behind on every retry (the duplicate-
            // zombie accumulation the user hit against a 0.72.0 host). Refuse
            // up front, before any workspace is materialized, with an
            // actionable "update the host" message.
            if live, !conn.hostCapabilities.has(PeerCapability.workspaceLifecycleV1) {
                // The serving process can be term-meshd OR an app-hosted
                // server — both answer `hostAppVersion` now — so the label
                // must not attribute the version to the daemon by name.
                let ver = conn.hostAppVersion.map { "term-mesh host \($0)" }
                    ?? "an older term-mesh build"
                await conn.cancel()
                registry.release(lease)
                reportFailure(
                    "Host Too Old for Live Mirror",
                    "This host is running \(ver), which doesn't support "
                        + "live workspace mirroring (needs workspace.lifecycle.v1). "
                        + "Update term-mesh on the host and reconnect."
                )
                return
            }
            do {
                workspaces = spec.attachableWorkspaces(
                    try await conn.session.listWorkspaces(),
                    sessionHostSockPath: conn.sessionHostSockPath
                )
            } catch {
                await conn.cancel()
                throw error
            }
            await conn.cancel()
        } catch {
            registry.release(lease)
            reportFailure("Workspace List Failed", String(describing: error))
            return
        }
        guard !workspaces.isEmpty else {
            registry.release(lease)
            reportFailure(
                "No Workspaces",
                "The host reports no workspaces (older hosts may not expose layouts)."
            )
            return
        }

        let chosen: Termmesh_Peer_V1_Workspace?
        if let workspaceID {
            chosen = workspaces.first { $0.workspaceID == workspaceID } ?? workspaces.first
        } else if workspaces.count == 1 || pickFirstWithoutPrompt {
            chosen = workspaces[0]
        } else {
            chosen = await promptForWorkspaceSelection(from: workspaces)
        }
        guard let chosen else {
            registry.release(lease)
            return
        }

        // A host workspace whose surfaces this app's own team spawned is that
        // team's home, not something to re-open as a raw mirror. The team's
        // window already shows those panes with their agent identity — native
        // panels included, which a daemon-layout mirror cannot reproduce,
        // because a pipe-transport member has no host surface at all. Go to
        // the team instead. (Another machine mirroring this workspace is
        // unaffected: its app has no such team.)
        if live,
           let teamWorkspaceID = Self.localTeamWorkspaceID(
               owningLeaves: Set(Self.collectLeafPanes(chosen.layout).map(\.surfaceID))
           ) {
            registry.release(lease)
            if select {
                revealLocalWorkspace(id: teamWorkspaceID)
            } else {
                RemoteWorkLog.info(
                    "Mirror skipped: workspace belongs to a local team (its panes are already open here)"
                )
            }
            #if DEBUG
            dlog("peer.mirror.teamHomeRedirect host=\(spec.hostKey)")
            #endif
            return
        }

        // The manager captured at entry — NOT a fresh read of the global,
        // which by now (post-await) tracks whichever window became frontmost.
        guard let tabManager = targetTabManager else {
            registry.release(lease)
            reportFailure("No Main Window", "Open a term-mesh window first.")
            return
        }

        // First leaf seeds the new workspace's initial pane; every other
        // leaf is split off recursively in the host tree's shape.
        // A freshly created (empty) workspace has no leaf yet — ask the
        // host to seed its first pane (NewTab targeted by workspace id,
        // workspace.lifecycle.v1 hosts spawn an ephemeral shell) and
        // re-list until it appears. Hosts that predate the field ignore
        // the request (F8) and we fall through to the alert.
        var resolved = chosen
        if Self.firstLeafPane(resolved.layout) == nil {
            resolved = await Self.seedEmptyWorkspace(chosen, lease: lease) ?? chosen
        }
        guard var firstLeaf = Self.firstLeafPane(resolved.layout) else {
            registry.release(lease)
            reportFailure("Empty Workspace", "The chosen workspace has no panes.")
            return
        }

        // A leaf whose shell ended with the host's daemon is refused as not
        // found, and a host that predates leaving such leaves out still lists
        // them. Seed the workspace with the next leaf instead of failing the
        // whole open on one of them.
        var refusedSurfaceIDs: [Data: Data] = [:]
        let firstSession: PeerPaneSession
        while true {
            do {
                firstSession = try await PeerPaneSession.attachRosterLeaf(
                    lease: lease,
                    surface: Self.surfaceInfo(fromLeaf: firstLeaf),
                    sessionOwnerSurfaceID: firstLeaf.sessionOwnerSurfaceID,
                    sessionHostSockPath: conn.sessionHostSockPath,
                    title: firstLeaf.title,
                    spec: spec,
                    manualIO: RelayManualIO.isEnabled
                )
                break
            } catch {
                if PaneOriginBlockReason.attachFailure(error) == .surfaceGone {
                    refusedSurfaceIDs[firstLeaf.surfaceID] = firstLeaf.sessionOwnerSurfaceID
                    if let rest = PeerWorkspaceMirrorController.withoutSurfaces(Set(refusedSurfaceIDs.keys), in: resolved.layout),
                       let next = Self.firstLeafPane(rest) {
                        resolved.layout = rest
                        firstLeaf = next
                        continue
                    }
                }
                registry.release(lease)
                reportFailure("Attach Failed", String(describing: error))
                return
            }
        }
        if !refusedSurfaceIDs.isEmpty {
            RemoteWorkLog.info(
                "Opened the mirror without \(refusedSurfaceIDs.count) pane(s) the host no longer has"
            )
        }

        let firstIO = firstSession.makePaneIO()
        let workspace = tabManager.addWorkspace(
            select: select,
            command: firstIO.command,
            environment: firstIO.environment,
            manualIO: firstIO.manualIO
        )
        let hostChip = PeerHostProfileStore.shared.displayLabel(for: spec.hostKey)
        // Distinct sidebar markers per mode — identical titles made the
        // two modes impossible to tell apart (or A/B test) in the tab
        // list: ⌁ = live host-synced mirror, ⧉ = detached layout copy.
        let mirrorBaseTitle = chosen.title.isEmpty ? "Workspace" : chosen.title
        workspace.title = live
            ? "\(mirrorBaseTitle) ⌁ \(hostChip)"
            : "\(mirrorBaseTitle) ⧉ \(hostChip) (copy)"
        guard let firstPanel = workspace.panels.values
            .compactMap({ $0 as? TerminalPanel }).first
        else {
            firstSession.teardown()
            registry.release(lease)
            reportFailure("Mirror Failed", "New workspace has no terminal panel.")
            return
        }
        if let manualIO = firstIO.manualIO { firstSession.connectManualIO(manualIO) }
        workspace.bindRemotePane(session: firstSession, to: firstPanel)

        if live {
            // Phase 2B live mirror: the controller owns the browse lease
            // ref from here (released in its teardown). Initial build
            // runs through the reconciler — one code path for open,
            // pushes, and reconnect.
            let mirror = PeerWorkspaceMirrorController(
                workspace: workspace,
                lease: lease,
                spec: spec,
                hostWorkspaceID: chosen.workspaceID,
                hostWorkspaceTitle: chosen.title
            )
            mirror.panelBySurfaceID[firstLeaf.surfaceID] = firstPanel.id
            mirror.hostRefusedSurfaceIDs = refusedSurfaceIDs
            workspace.peerMirror = mirror
            registerWorkspaceMirror(mirror)
            do {
                try await mirror.start()
            } catch is CancellationError {
                // Superseded, not failed: start()'s commit-point guard threw
                // because a host-reconnect resume moved this mirror onto a
                // replacement lease while the initial handshake was in
                // flight. The replacement owns the controller now — tearing
                // down here would destroy ITS live subscription and close
                // the workspace it just rebuilt, turning the guard's refusal
                // into the very clobber it exists to prevent.
                return
            } catch {
                // Mirror couldn't initialize (listWorkspaces / subscribe /
                // reconcile failed): `startReceiveLoop` never ran, so there is
                // no reconnect machinery — the workspace is a frozen zombie,
                // not a live mirror. Leaving it open made every retry stack
                // another dead workspace (the duplicate-pane accumulation).
                // Close it, matching the host-gone auto-close path, and
                // surface an actionable error.
                workspace.peerMirror = nil
                mirror.teardown()
                AppDelegate.shared?.tabManagerFor(tabId: workspace.id)?
                    .closeWorkspace(workspace)
                reportFailure(
                    "Live Mirror Failed",
                    "\(String(describing: error))\n\nThe workspace was closed. Reconnect to retry."
                )
                return
            }
            #if DEBUG
            dlog("peer.mirror.live.open host=\(spec.hostKey) workspace=\(chosen.title)")
            #endif
            return
        }

        await materializeLayout(
            resolved.layout, seed: firstPanel,
            workspace: workspace, lease: lease, spec: spec,
            sessionHostSockPath: conn.sessionHostSockPath
        )

        // Copy the host's divider ratios onto the (shape-identical by
        // construction) local tree. A skipped leaf breaks the shape
        // match — the walk just stops descending that branch.
        Self.applyDividerRatios(
            host: resolved.layout,
            local: workspace.bonsplitController.treeSnapshot(),
            controller: workspace.bonsplitController
        )

        // Browse ref done — each pane session holds its own lease ref.
        registry.release(lease)
        #if DEBUG
        dlog("peer.mirror.open host=\(spec.hostKey) workspace=\(chosen.title) leaves=\(Self.countLeafPanes(resolved.layout))")
        #endif
    }

    /// Pre-order split materialization: split the seed's region for the
    /// top split (new pane = second subtree's first leaf), then recurse
    /// into both regions. A failed leaf attach logs and skips its
    /// subtree — the rest of the workspace still opens.
    private func materializeLayout(
        _ node: Termmesh_Peer_V1_WorkspaceLayout,
        seed: TerminalPanel,
        workspace: Workspace,
        lease: PeerPaneHostLease,
        spec: PeerPaneHostSpec,
        sessionHostSockPath: String
    ) async {
        guard case .split(let split) = node.node else { return }
        guard let secondLeaf = Self.firstLeafPane(split.second) else {
            await materializeLayout(split.first, seed: seed, workspace: workspace, lease: lease, spec: spec,
                                    sessionHostSockPath: sessionHostSockPath)
            return
        }
        let session: PeerPaneSession
        do {
            session = try await PeerPaneSession.attachRosterLeaf(
                lease: lease,
                surface: Self.surfaceInfo(fromLeaf: secondLeaf),
                sessionOwnerSurfaceID: secondLeaf.sessionOwnerSurfaceID,
                sessionHostSockPath: sessionHostSockPath,
                title: secondLeaf.title,
                spec: spec,
                manualIO: RelayManualIO.isEnabled
            )
        } catch {
            NSLog("[peer-mirror] leaf attach failed, skipping subtree: %@", String(describing: error))
            await materializeLayout(split.first, seed: seed, workspace: workspace, lease: lease, spec: spec,
                                    sessionHostSockPath: sessionHostSockPath)
            return
        }
        let orientation = SplitOrientation(rawValue: split.orientation) ?? .horizontal
        guard let newPanel = workspace.openRemotePane(
            session: session, orientation: orientation, focus: false, from: seed.id
        ) else {
            session.teardown()
            NSLog("[peer-mirror] split failed, skipping subtree")
            await materializeLayout(split.first, seed: seed, workspace: workspace, lease: lease, spec: spec,
                                    sessionHostSockPath: sessionHostSockPath)
            return
        }
        await materializeLayout(split.first, seed: seed, workspace: workspace, lease: lease, spec: spec,
                                    sessionHostSockPath: sessionHostSockPath)
        await materializeLayout(split.second, seed: newPanel, workspace: workspace, lease: lease, spec: spec,
                                    sessionHostSockPath: sessionHostSockPath)
    }

    private static func applyDividerRatios(
        host: Termmesh_Peer_V1_WorkspaceLayout,
        local: ExternalTreeNode,
        controller: BonsplitController
    ) {
        guard case .split(let hostSplit) = host.node,
              case .split(let localSplit) = local
        else { return }
        if hostSplit.dividerPosition > 0, hostSplit.dividerPosition < 1,
           let splitId = UUID(uuidString: localSplit.id)
        {
            _ = controller.setDividerPosition(
                CGFloat(hostSplit.dividerPosition), forSplit: splitId
            )
        }
        applyDividerRatios(host: hostSplit.first, local: localSplit.first, controller: controller)
        applyDividerRatios(host: hostSplit.second, local: localSplit.second, controller: controller)
    }

    /// Ask the host to spawn the first pane of an empty workspace
    /// (NewTab targeted by workspace id), then poll the roster until
    /// the seeded pane shows up. Returns the refreshed workspace, or
    /// nil when the host never seeded one (old daemon — the field is
    /// ignored per F8 — or spawn failure); the caller falls back to
    /// its existing empty-workspace alert.
    private static func seedEmptyWorkspace(
        _ workspace: Termmesh_Peer_V1_Workspace,
        lease: PeerPaneHostLease
    ) async -> Termmesh_Peer_V1_Workspace? {
        do {
            let conn = try await PeerRelaySession.connect(hostSockPath: lease.hostSockPath)
            defer { Task { await conn.cancel() } }
            try await conn.session.requestNewTab(workspaceID: workspace.workspaceID)
            // The daemon applies NewTab asynchronously; poll until the
            // seeded pane appears (25 × 200ms = 5s), re-nudging with
            // another NewTab midway in case the first was dropped.
            for attempt in 0..<25 {
                try await Task.sleep(nanoseconds: 200_000_000)
                if attempt == 12 {
                    try? await conn.session.requestNewTab(workspaceID: workspace.workspaceID)
                }
                let workspaces = try await conn.session.listWorkspaces()
                if let updated = workspaces.first(where: { $0.workspaceID == workspace.workspaceID }),
                   firstLeafPane(updated.layout) != nil {
                    #if DEBUG
                    dlog("peer.mirror.seed ok workspace=\(workspace.title) attempt=\(attempt)")
                    #endif
                    return updated
                }
            }
            #if DEBUG
            dlog("peer.mirror.seed timeout workspace=\(workspace.title)")
            #endif
            return nil
        } catch {
            #if DEBUG
            dlog("peer.mirror.seed error workspace=\(workspace.title) error=\(error)")
            #endif
            return nil
        }
    }

    private static func firstLeafPane(
        _ node: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspacePane? {
        switch node.node {
        case .pane(let pane): return pane
        case .split(let split):
            return firstLeafPane(split.first) ?? firstLeafPane(split.second)
        case .none: return nil
        }
    }

    private static func countLeafPanes(_ node: Termmesh_Peer_V1_WorkspaceLayout) -> Int {
        switch node.node {
        case .pane: return 1
        case .split(let split):
            return countLeafPanes(split.first) + countLeafPanes(split.second)
        case .none: return 0
        }
    }

    /// All leaf panes in a workspace's layout tree, left-to-right —
    /// `firstLeafPane`'s sibling for callers that need the full roster
    /// (e.g. the workspace-scoped pane-open picker) rather than just one.
    private static func collectLeafPanes(
        _ node: Termmesh_Peer_V1_WorkspaceLayout
    ) -> [Termmesh_Peer_V1_WorkspacePane] {
        switch node.node {
        case .pane(let pane): return [pane]
        case .split(let split):
            return collectLeafPanes(split.first) + collectLeafPanes(split.second)
        case .none: return []
        }
    }

    /// The workspace of the local team that spawned any of these host
    /// surfaces, or nil when no team did. Leader and terminal members are
    /// remembered per-surface at spawn (`AgentMember.remoteSurfaceID`,
    /// `ManagedPeerSurfaceStore` with the leader's role); native pipe
    /// members have no host surface, so they neither match nor need to —
    /// their siblings do the identifying.
    private static func localTeamWorkspaceID(owningLeaves: Set<Data>) -> UUID? {
        guard !owningLeaves.isEmpty else { return nil }
        let orchestrator = TeamOrchestrator.shared
        for team in orchestrator.teams.values {
            let agentMatch = team.agents.contains { agent in
                agent.remoteSurfaceID.map(owningLeaves.contains) == true
            }
            if agentMatch {
                return team.leaderWorkspaceId ?? team.workspaceId
            }
        }
        if let teamName = ManagedPeerSurfaceStore.shared.teamName(
            forAnySurfaceID: owningLeaves
        ), let team = orchestrator.teams[teamName] {
            return team.leaderWorkspaceId ?? team.workspaceId
        }
        return nil
    }

    /// Select a workspace in whichever window holds it, and bring that
    /// window forward. Callers gate this on focus intent (`select`).
    private func revealLocalWorkspace(id: UUID) {
        guard let appDelegate = AppDelegate.shared,
              let tabManager = appDelegate.tabManagerFor(tabId: id),
              let workspace = tabManager.tabs.first(where: { $0.id == id })
        else { return }
        tabManager.selectWorkspace(workspace)
        if let windowId = appDelegate.windowId(for: tabManager),
           let window = appDelegate.mainWindow(for: windowId) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    /// AttachSurface only needs id + geometry; the layout leaf carries
    /// both, so the mirror never has to cross-reference ListSurfaces.
    private static func surfaceInfo(
        fromLeaf leaf: Termmesh_Peer_V1_WorkspacePane
    ) -> Termmesh_Peer_V1_SurfaceInfo {
        var info = Termmesh_Peer_V1_SurfaceInfo()
        info.surfaceID = leaf.surfaceID
        info.title = leaf.title
        info.cols = leaf.cols
        info.rows = leaf.rows
        info.cwd = leaf.cwd
        info.attachable = true
        return info
    }

    // MARK: - Headless peer open + status
    //
    // Not DEBUG-gated: the production `peer.*` socket commands are built on
    // these. The two raw-socket-path variants below stay test-only — they
    // bypass RemoteHostStore entirely, so they can observe no sidebar state.
    // MARK: - Remote pane debug hooks (tests_v2 socket e2e)

    /// Result of the last `debug.peer.open_remote_pane`, polled via
    /// `debug.peer.pane_status`. The open command is fire-and-forget
    /// because the flow is async and the socket handler must not block
    /// the main thread.
    private(set) var debugLastPaneOpenResult: [String: Any]?

    #if DEBUG
    /// Headless remote-pane open: no pickers, no alerts. With a nil
    /// sockPath, brings up the in-app peer server and mirrors one of
    /// this instance's own surfaces (loopback self-mirror). An sshTarget
    /// routes through the same ssh-tunnel spec the picker flow uses, so
    /// socket e2e can exercise a real remote host end to end.
    func debugOpenRemotePane(
        sockPath: String?, sshTarget: String? = nil, remoteSockPath: String? = nil, sshPort: Int? = nil
    ) {
        debugLastPaneOpenResult = nil
        Task { @MainActor in
            let spec: PeerPaneHostSpec
            if let target = sshTarget, !target.isEmpty {
                guard let remoteSock = remoteSockPath, !remoteSock.isEmpty else {
                    self.debugLastPaneOpenResult = ["ok": false, "error": "no_remote_sock_path"]
                    return
                }
                spec = .ssh(target: target, remoteSockPath: remoteSock, port: sshPort, identityFile: nil)
                return await debugOpenRemotePaneResolved(spec: spec)
            }
            var resolvedSock = sockPath
            if resolvedSock == nil {
                _ = await PeerHostCoordinator.shared.setRunning(true)
                // Launch-time auto-start may already own the transition. In
                // that case setRunning observes .starting and returns before
                // currentSocketPath is published; wait for that same bounded
                // startup instead of racing it into a false no_host_socket.
                for _ in 0..<40 where PeerHostCoordinator.shared.currentSocketPath == nil {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                resolvedSock = PeerHostCoordinator.shared.currentSocketPath
            }
            guard let hostSock = resolvedSock, !hostSock.isEmpty else {
                self.debugLastPaneOpenResult = ["ok": false, "error": "no_host_socket"]
                return
            }
            await debugOpenRemotePaneResolved(spec: .direct(sockPath: hostSock))
        }
    }
    #endif

    /// Headless open for the `peer.surface.open_pane` socket command: the
    /// sidebar's "Open Surface as Pane…" flow minus the picker, attaching the
    /// first attachable surface.
    ///
    /// Takes a fully-formed spec rather than `debugOpenRemotePane`'s loose
    /// ssh arguments, which hardcode `port: nil, identityFile: nil` and so
    /// silently ignore a saved profile's custom port or key. Outcome lands in
    /// `debugLastPaneOpenResult`, polled via `peer.pane.status`.
    /// `focus: false` for the socket path: `peer.surface.open_pane` is not a
    /// focus-intent method, and the socket focus policy says a non-focus
    /// command must leave the user's focus where it was — otherwise scripting
    /// a pane open yanks focus out from under whoever is typing.
    func openRemotePaneHeadless(spec: PeerPaneHostSpec, focus: Bool = true) {
        debugLastPaneOpenResult = nil
        Task { @MainActor in
            await debugOpenRemotePaneResolved(spec: spec, focus: focus)
        }
    }

    @MainActor
    private func debugOpenRemotePaneResolved(spec: PeerPaneHostSpec, focus: Bool = true) async {
            let registry = PeerPaneHostRegistry.shared
            do {
                let lease = try await registry.acquire(spec)
                do {
                    let surfaces = try await PeerPaneSession.listSurfaces(on: lease)
                    guard let chosen = surfaces.first(where: { $0.attachable }) else {
                        registry.release(lease)
                        self.debugLastPaneOpenResult = ["ok": false, "error": "no_attachable_surface"]
                        return
                    }
                    guard let workspace = Self.currentWorkspaceForPaneOpen() else {
                        registry.release(lease)
                        self.debugLastPaneOpenResult = ["ok": false, "error": "no_active_workspace"]
                        return
                    }
                    let session = try await PeerPaneSession.attach(
                        lease: lease,
                        surface: chosen,
                        title: chosen.title.isEmpty ? chosen.workspaceName : chosen.title,
                        spec: spec,
                        manualIO: RelayManualIO.isEnabled
                            && !SessionHostPanes.isAgentSurfaceType(chosen.surfaceType)
                    )
                    registry.release(lease)
                    // Same routing as the picker flow: an agent surface gets
                    // an AgentPanel — `openRemotePane` refuses it, and the
                    // refusal here surfaced as a bogus
                    // "no_focused_terminal_pane" after a successful attach.
                    let panelId: UUID? = SessionHostPanes.isAgentSurfaceType(chosen.surfaceType)
                        ? workspace.openRemoteAgentPane(session: session, focus: focus)?.id
                        : workspace.openRemotePane(session: session, focus: focus)?.id
                    guard let panelId else {
                        session.teardown()
                        self.debugLastPaneOpenResult = ["ok": false, "error": "no_focused_terminal_pane"]
                        return
                    }
                    self.debugLastPaneOpenResult = [
                        "ok": true,
                        "panel_id": panelId.uuidString,
                        "host_key": String(describing: session.lease.key),
                    ]
                } catch {
                    registry.release(lease)
                    self.debugLastPaneOpenResult = ["ok": false, "error": String(describing: error)]
                }
            } catch {
                self.debugLastPaneOpenResult = ["ok": false, "error": String(describing: error)]
            }
    }

    #if DEBUG
    /// Test-only headless workspace mirror: no pickers/alerts on the
    /// happy path (first workspace auto-picked). Outcome polled via
    /// `debug.peer.pane_status` — session count reflects mirrored
    /// leaves.
    func debugOpenWorkspaceMirror(sockPath: String?, live: Bool = false) {
        debugLastPaneOpenResult = nil
        Task { @MainActor in
            var resolvedSock = sockPath
            if resolvedSock == nil {
                _ = await PeerHostCoordinator.shared.setRunning(true)
                resolvedSock = PeerHostCoordinator.shared.currentSocketPath
            }
            guard let hostSock = resolvedSock, !hostSock.isEmpty else {
                self.debugLastPaneOpenResult = ["ok": false, "error": "no_host_socket"]
                return
            }
            let before = self.openPaneSessions.count
            // Mirror the currently-SELECTED workspace: hosts key
            // workspaces by raw UUID bytes, so the loopback e2e can
            // seed a specific workspace, select it, and mirror exactly
            // it — first-listed would race with session-restored tabs.
            let selectedID = (AppDelegate.shared?.tabManager?.selectedWorkspace?.id.uuid)
                .map { withUnsafeBytes(of: $0) { Data($0) } }
            await self.openRemoteWorkspaceMirror(
                spec: .direct(sockPath: hostSock),
                workspaceID: selectedID,
                pickFirstWithoutPrompt: true,
                live: live
            )
            let opened = self.openPaneSessions.count - before
            self.debugLastPaneOpenResult = [
                "ok": opened > 0,
                "mirror": true,
                "live": live,
                "panes_opened": opened,
            ]
        }
    }
    #endif

    /// Snapshot of live-mirror state for e2e assertions.
    func debugMirrorStatus(includeInputLatency: Bool = false) -> [String: Any] {
        [
            "mirrors": openWorkspaceMirrors.map { mirror -> [String: Any] in
                var entry: [String: Any] = [
                    "host_key": String(describing: mirror.spec.hostKey),
                    "subscription_alive": mirror.subscriptionAlive,
                    // Kept separate from subscription_alive on purpose: the
                    // reconnect defect was exactly the two disagreeing.
                    "receive_loop_active": mirror.isReceiveLoopActive,
                    "layout_recovery_generation": mirror.layoutRecoveryGeneration,
                    "applying": mirror.isApplyingRemoteLayout,
                    "leaf_count": mirror.panelBySurfaceID.count,
                    "host_refused_surface_count": mirror.hostRefusedSurfaceIDs.count,
                    "split_map_count": mirror.hostSplitToLocal.count,
                    "torn_down": mirror.isTornDown,
                    "origins": mirror.debugOrigins(),
                    "add_origin_pane": mirror.debugAddOriginPane,
                ]
                if let layout = mirror.lastAppliedLayout {
                    entry["shape"] = PeerWorkspaceMirrorController.shapeHash(layout)
                }
                if let workspaceId = mirror.workspace?.id.uuidString {
                    entry["workspace_id"] = workspaceId
                }
                switch mirror.layoutRecoveryState {
                case .opening:
                    entry["layout_recovery"] = [
                        "state": "opening", "missing_pane_count": 0,
                    ]
                case .degraded(let missingPaneCount, let attempt):
                    entry["layout_recovery"] = [
                        "state": "degraded",
                        "missing_pane_count": missingPaneCount,
                        "attempt": attempt,
                    ]
                case .ready:
                    entry["layout_recovery"] = [
                        "state": "ready", "missing_pane_count": 0,
                    ]
                case .failed(let missingPaneCount):
                    entry["layout_recovery"] = [
                        "state": "failed",
                        "missing_pane_count": missingPaneCount,
                    ]
                }
                // How the last resync classified what it found. Leaf counts
                // cannot witness this: keeping four live panes and respawning
                // four dead ones both settle at four leaves, and the whole
                // claim under test is which of the two happened.
                entry["resync"] = [
                    "kept": mirror.lastResyncKept,
                    "watching": mirror.lastResyncWatching,
                    "respawned": mirror.lastResyncRespawned,
                    "stranded_respawned": mirror.strandedPaneRespawnCount,
                    "wedged_replaced": mirror.wedgedPaneReplaceCount,
                ]
                entry["ghost_pane_closes"] = mirror.ghostPaneCloseCount
                entry["reconcile_passes_in_flight_peak"] = mirror.reconcilePassesInFlightPeak
                entry["dropped_pane_names"] = mirror.lastDroppedPaneNames
                entry["dropped_pane_reports"] = mirror.droppedPaneReportCount
                entry["dropped_pane_reports_after_reconnect"] =
                    mirror.droppedPaneReportsFromReconnectBaseline
                // Per-pane liveness, since `relay_startup_state` latching at
                // `started` for the life of the pane is precisely the trap
                // this data exists to make visible.
                entry["panes"] = mirror.panelBySurfaceID
                    .sorted { $0.key.lexicographicallyPrecedes($1.key) }
                    .map { surfaceID, panelId -> [String: Any] in
                        let panel = mirror.workspace?.terminalPanel(for: panelId)
                        let session = panel?.peerPaneSession
                        var row: [String: Any] = [
                            "child_process_exited": panel?.surface.childProcessExited() ?? false,
                            "surface_id": surfaceID.base64EncodedString(),
                            "panel_id": panelId.uuidString,
                            "relay_startup_state": session?.relayStartupState.rawValue ?? "none",
                            "relay_liveness": session?.relayLiveness.rawValue ?? "none",
                            "pane_health": session?.paneHealth.rawValue ?? "none",
                            "healthy": session?.paneHealth == .live,
                            "pane_torn_down": session?.isTorndown ?? true,
                        ]
                        // A daemon-owned leaf attaches on the host daemon:
                        // a different surface id on a different endpoint.
                        row["attached_surface_id"] = session?.originSurface.surfaceID.base64EncodedString() ?? ""
                        row["attached_host_key"] = session.map { String(describing: $0.lease.key) } ?? ""
                        row["io"] = session?.relaySession.ioSnapshot ?? [:]
                        if includeInputLatency {
                            row["input_latency"] = session?.relaySession.inputLatencySnapshot ?? [:]
                        }
                        return row
                    }
                return entry
            }
        ]
    }

    #if DEBUG
    /// Drop the first live mirror's layout subscription and nothing else.
    /// `openWorkspaceMirrors` stays private: the socket layer gets the two
    /// verbs it needs, not the collection.
    func debugRespawnAllMirrorPanes() -> Bool {
        openWorkspaceMirrors.first?.debugRespawnAllLikeStrandedDeadline() ?? false
    }

    func debugDropMirrorSubscription(holdReconnectSeconds: TimeInterval = 0) -> Bool {
        guard let mirror = openWorkspaceMirrors.first else { return false }
        mirror.debugDropSubscription(holdReconnectSeconds: holdReconnectSeconds)
        return true
    }

    func debugDropMirrorPaneTransport(
        surfaceID: Data?,
        mode: PeerWorkspaceMirrorController.DebugPaneTransportDrop = .drop
    ) -> (surface: String?, error: String?) {
        guard let mirror = openWorkspaceMirrors.first else {
            return (nil, "no live workspace mirror")
        }
        guard let target = surfaceID ?? mirror.debugMirroredSurfaceIDs().first else {
            return (nil, "mirror has no mapped surface")
        }
        guard mirror.debugDropPaneTransport(surfaceID: target, mode: mode) else {
            return (nil, "surface has no live owned pane transport")
        }
        return (target.base64EncodedString(), nil)
    }

    /// Tear down one mirrored pane's session, leaving its panel in the tree.
    /// A nil `surfaceID` takes the first mirrored surface in sorted order.
    func debugTeardownMirrorPaneSession(surfaceID: Data?) -> (surface: String?, error: String?) {
        guard let mirror = openWorkspaceMirrors.first else {
            return (nil, "no live workspace mirror")
        }
        guard let target = surfaceID ?? mirror.debugMirroredSurfaceIDs().first else {
            return (nil, "mirror has no mapped surface")
        }
        guard mirror.debugTeardownPaneSession(surfaceID: target) else {
            return (nil, "surface is not mirrored here")
        }
        return (target.base64EncodedString(), nil)
    }

    /// End one mirrored pane's relay, leaving its pane session intact.
    /// A nil `surfaceID` takes the first mirrored surface in sorted order.
    func debugEndMirrorPaneRelay(surfaceID: Data?) -> (surface: String?, error: String?) {
        guard let mirror = openWorkspaceMirrors.first else {
            return (nil, "no live workspace mirror")
        }
        guard let target = surfaceID ?? mirror.debugMirroredSurfaceIDs().first else {
            return (nil, "mirror has no mapped surface")
        }
        guard mirror.debugEndPaneRelay(surfaceID: target) else {
            return (nil, "surface is not mirrored here")
        }
        return (target.base64EncodedString(), nil)
    }
    #endif

    /// The terminal pane that shows `session`, and its workspace.
    private static func debugTerminalPane(for session: PeerPaneSession) -> (Workspace, TerminalPanel)? {
        for context in AppDelegate.shared?.mainWindowContexts.values.map({ $0 }) ?? [] {
            for workspace in context.tabManager.tabs {
                for case let panel as TerminalPanel in workspace.panels.values
                where panel.peerPaneSession === session {
                    return (workspace, panel)
                }
            }
        }
        return nil
    }

    /// Snapshot of remote-pane state for e2e assertions.
    func debugPaneStatus(includeInputLatency: Bool = false) -> [String: Any] {
        [
            // A loopback relay session names this id in the shared peer log,
            // which is how a test tells its own sessions from another app's.
            "local_peer_id_hex": PeerFederationSettings.peerIDHex,
            "pane_sessions": openPaneSessions.map { session in
                var row: [String: Any] = [
                    "host_key": String(describing: session.lease.key),
                    "title": session.surfaceTitle,
                    "surface_id": session.originSurface.surfaceID.base64EncodedString(),
                    // Empty from a host that predates the field.
                    "host_instance_id": session.relaySession.hostInstanceID
                        .map { String(format: "%02x", $0) }.joined(),
                    "torn_down": session.isTorndown,
                    // relaySocket (helper), manualSurface or callback.
                    "pty_delivery": String(describing: session.relaySession.ptyDelivery),
                    "relay_startup_state": session.relayStartupState.rawValue,
                    "relay_liveness": session.relayLiveness.rawValue,
                    "pane_health": session.paneHealth.rawValue,
                    "healthy": session.paneHealth == .live,
                ]
                // How the host said the shell ended, and what the pane shows
                // for it (terminal relay panes; see `Workspace.remotePaneExits`).
                let pane = Self.debugTerminalPane(for: session)
                // A host pane and a viewer's mirror of it attach the same
                // daemon surface, so only the panel tells their rows apart.
                row["panel_id"] = pane?.1.id.uuidString ?? NSNull()
                row["workspace_id"] = pane?.0.id.uuidString ?? NSNull()
                // The disconnect or exit banner the pane shows: its text and
                // buttons, or null when none shows.
                if let banner = pane?.1.hostedView.peerDisconnectBannerState {
                    row["banner"] = ["text": banner.text, "buttons": banner.buttons]
                } else {
                    row["banner"] = NSNull()
                }
                if let pane, let exit = pane.0.remotePaneExits[pane.1.id] {
                    row["ended_notice"] = exit.notice
                    row["surface_exit"] = [
                        "exit_code": Int(exit.exitCode),
                        "signal": Int(exit.signal),
                        "reason": exit.reason,
                    ]
                } else {
                    row["ended_notice"] = NSNull()
                }
                // Byte counters, so a blank pane can be adjudicated live
                // instead of by scraping logs after the fact: received==0
                // means nothing ever arrived from the host.
                row["io"] = session.relaySession.ioSnapshot
                row["relay_telemetry"] = session.relaySession.relayTelemetrySnapshot
                row["output_latency"] = session.relaySession.outputLatencySnapshot
                if includeInputLatency {
                    row["input_latency"] = session.relaySession.inputLatencySnapshot
                }
                return row
            },
            "lease_count": PeerPaneHostRegistry.shared.activeLeaseCount,
            "last_open_result": debugLastPaneOpenResult ?? NSNull(),
        ]
    }

    func diagnosticsPaneSnapshots() -> [RelayPaneSnapshot] {
        openPaneSessions.filter { !$0.isTorndown }.map { session in
            let health = session.relaySession.outputHealthSnapshot
            let hostResources = PeerHostStatsStore.shared.stats(for: session.lease.key)?.topologySnapshot
            let host = RemoteHostStore.shared.sortedHosts.first {
                $0.paneHostSpec.hostKey == session.lease.key
            }
            let workspace = host?.workspaces.first { workspace in
                workspace.panes.contains { $0.surfaceIDs.contains(session.originSurface.surfaceID) }
            }
            let rosterPane = workspace?.panes.first {
                $0.surfaceIDs.contains(session.originSurface.surfaceID)
            }
            let shortID = session.originSurface.surfaceID.prefix(4)
                .map { String(format: "%02x", $0) }.joined()
            let cwdName = rosterPane?.workingDirectoryName
                ?? (session.originSurface.cwd.isEmpty
                    ? nil
                    : (session.originSurface.cwd as NSString).lastPathComponent)
            return RelayPaneSnapshot(
                hostKey: session.lease.key.description,
                hostLabel: session.lease.key.shortLabel,
                title: session.surfaceTitle,
                surfaceID: session.originSurface.surfaceID.base64EncodedString(),
                startupState: session.relayStartupState.rawValue,
                liveness: session.relayLiveness.rawValue,
                health: session.paneHealth.rawValue,
                bytesReceived: health.bytesReceived,
                bytesDelivered: health.bytesDelivered,
                bytesDropped: health.bytesDropped,
                chunksReceived: health.chunksReceived,
                outputP95Ms: Self.nestedPercentile(
                    session.relaySession.outputLatencySnapshot,
                    section: "receive_to_feed", stage: nil, key: "p95_ms"
                ),
                inputP95Ms: Self.nestedPercentile(
                    session.relaySession.inputLatencySnapshot,
                    section: "total", stage: nil, key: "p95_ms"
                ),
                hostResources: hostResources,
                workspaceID: workspace?.id.base64EncodedString(),
                workspaceTitle: workspace?.title,
                workingDirectoryName: cwdName,
                surfaceShortID: shortID,
                lastHostByteUptimeNs: health.lastHostByteUptimeNs,
                hostKind: RelayConnectionDiagnostics.hostKind(
                    sessionOwnerSocket: host?.sessionHostRemoteSockPath,
                    servingSocket: host.map { host in
                        if case .ssh(_, let remoteSockPath, _, _) = host.paneHostSpec { return remoteSockPath }
                        return host.activeSockPath
                    }
                ),
                hostVersion: host?.servingAppVersion
            )
        }
    }

    nonisolated static func nestedPercentile(
        _ value: [String: Any], section: String, stage: String?, key: String
    ) -> Double? {
        guard let sectionValue = value[section] as? [String: Any] else { return nil }
        let values = stage.flatMap { sectionValue[$0] as? [String: Any] } ?? sectionValue
        return (values[key] as? NSNumber)?.doubleValue
    }


    /// Panels with a reconnect currently in flight — repeated banner
    /// clicks must not spawn concurrent reconnect tasks (double panes,
    /// double sessions).
    private var reconnectingPanelIds: Set<UUID> = []

    /// Which surface a terminal pane's reconnect banner should re-attach:
    /// the same id, or none. A title says nothing about which shell it is:
    /// after a host restart every fresh shell is called `shell`, and a match
    /// by title put the pane on one of them as if it were the one it lost.
    /// Agent surfaces are never candidates — reconnect replaces a TERMINAL
    /// pane, and an agent surface attached here would pick callback delivery
    /// only for `openRemotePane` to refuse it, tearing the fresh session down
    /// behind a "Reconnect Failed" alert. Pure so the match is testable
    /// without a live session.
    static func reconnectSurfaceMatch(
        surfaces: [Termmesh_Peer_V1_SurfaceInfo],
        wanted: Termmesh_Peer_V1_SurfaceInfo
    ) -> Termmesh_Peer_V1_SurfaceInfo? {
        surfaces.first {
            $0.surfaceID == wanted.surfaceID && $0.attachable
                && !SessionHostPanes.isAgentSurfaceType($0.surfaceType)
        }
    }

    /// Reconnect action for a remote pane's disconnect banner: re-lease
    /// the host, find the original surface again by its id,
    /// attach a fresh session, and swap the dead pane IN PLACE — the new
    /// pane splits off the dead one (so it lands adjacent, not wherever
    /// focus happens to be) and only then is the dead pane closed. Any
    /// failure before that leaves the old pane and its banner (with
    /// Retry) untouched.
    ///
    /// `alertsWhenSurfaceGone` is false for the rebuild nobody asked for
    /// after a host reconnect: several panes can lose their surfaces at
    /// once, and each would stack its own sheet. Their banners stay.
    func reconnectRemotePane(
        oldSession: PeerPaneSession,
        panelId: UUID,
        workspace: Workspace,
        alertsWhenSurfaceGone: Bool = true
    ) async {
        guard !reconnectingPanelIds.contains(panelId) else { return }
        reconnectingPanelIds.insert(panelId)
        defer { reconnectingPanelIds.remove(panelId) }

        let spec = oldSession.originSpec
        let wanted = oldSession.originSurface
        let attachedHostInstance = oldSession.relaySession.hostInstanceID
        // A surface refused after a retarget or a host restart proves the
        // transport is up — it answered. Refreshing would restart a tunnel
        // that sibling panes have just moved onto.
        if !oldSession.relaySession.hostNoLongerOffersSurface {
            await oldSession.refreshHostTransportForReconnect()
        }
        oldSession.teardown()

        let registry = PeerPaneHostRegistry.shared
        let lease: PeerPaneHostLease
        do {
            lease = try await registry.acquire(spec)
        } catch {
            self.showAlert(title: LanguageSettings.localized("Reconnect Failed"), body: String(describing: error))
            return
        }
        let surfaces: [Termmesh_Peer_V1_SurfaceInfo]
        let hostInstance: Data
        do {
            (surfaces, hostInstance) = try await PeerPaneSession.listSurfacesAndHostInstance(on: lease)
        } catch {
            registry.release(lease)
            self.showAlert(title: LanguageSettings.localized("Reconnect Failed"), body: String(describing: error))
            return
        }
        let match = Self.reconnectSurfaceMatch(surfaces: surfaces, wanted: wanted)
        guard let match else {
            registry.release(lease)
            guard alertsWhenSurfaceGone else { return }
            if PeerHostInstanceContinuity.compare(
                remembered: attachedHostInstance, observed: hostInstance
            ) == .restarted {
                self.showAlert(
                    title: LanguageSettings.localized("Host Restarted"),
                    body: LanguageSettings.localized(
                        "The host restarted, and the shell this pane was attached to has ended."
                    )
                )
            } else {
                self.showAlert(
                    title: LanguageSettings.localized("Surface Gone"),
                    body: LanguageSettings.localized("The remote surface no longer exists on the host.")
                )
            }
            return
        }
        let session: PeerPaneSession
        do {
            session = try await PeerPaneSession.attach(
                lease: lease,
                surface: match,
                title: match.title.isEmpty ? match.workspaceName : match.title,
                spec: spec,
                manualIO: PeerPaneSession.replacementUsesManualIO(
                    previous: oldSession.relaySession.ptyDelivery
                )
            )
        } catch {
            registry.release(lease)
            self.showAlert(title: LanguageSettings.localized("Reconnect Failed"), body: String(describing: error))
            return
        }
        registry.release(lease)

        // Replacement first, removal second: split the new pane off the
        // dead one so it inherits the slot's neighborhood, then close
        // the dead pane. If the split fails the old pane (and banner)
        // survive for another retry.
        let old = workspace.panels[panelId] as? TerminalPanel
        guard let replacement = workspace.openRemotePane(
            session: session,
            from: panelId,
            lifetime: old?.remotePaneLifetime ?? .temporary
        ) else {
            session.teardown()
            self.showAlert(
                title: LanguageSettings.localized("Reconnect Failed"),
                body: LanguageSettings.localized("Could not open a replacement pane in the workspace.")
            )
            return
        }
        // Closing the dead pane ends the shell it showed when the daemon owns
        // that shell for the user; the replacement shows it now.
        if let old {
            DaemonOwnedPanes.handOff(from: old, to: replacement, session: session, in: workspace)
        }
        _ = workspace.closePanel(panelId, force: true)
    }

    private static func probeFailureBody(_ error: Error, target: String) -> String {
        guard let probeError = error as? PeerSocketProbeError else {
            return String(describing: error)
        }
        switch probeError {
        case .noSocketFound:
            let candidates = PeerSocketProber.candidateSummary
                .map { "  • \($0)" }
                .joined(separator: "\n")
            return "Reached \(target), but no peer socket exists at any default location:\n\(candidates)\n\nIs term-meshd running on the host? Otherwise enter the socket path manually."
        case .sshFailed(_, let stderr):
            let detail = stderr.isEmpty ? "(no stderr)" : stderr
            return "Could not reach the host over ssh: \(detail)\n\nVerify that `ssh \(target)` works in a terminal."
        case .timedOut:
            return "The auto-detect probe timed out. Check the connection to \(target), or enter the socket path manually."
        case .invalidResult, .spawnFailed:
            return String(describing: probeError)
        }
    }

    /// Shared workflow: enumerate workspaces over a `PeerRelayConnection`
    /// rooted at `hostSockPath`, prompt for one when there are multiple,
    /// open a `PeerRelayWorkspaceWindowController` and own its lifetime.
    /// `tunnel` (when non-nil) is held alive until the controller closes
    /// and torn down on close.
    private func openWorkspaceRelay(hostSockPath: String,
                                    titleSuffix: String = "",
                                    tunnel: PeerSSHTunnel? = nil) async {
        let probe: PeerRelayConnection
        do {
            probe = try await PeerRelaySession.connect(hostSockPath: hostSockPath)
        } catch {
            tunnel?.stop()
            await MainActor.run {
                self.showAlert(title: LanguageSettings.localized("Peer Workspace Failed"),
                               body: String(describing: error))
            }
            return
        }
        let workspaces: [Termmesh_Peer_V1_Workspace]
        await probe.transport.setReadTimeoutSeconds(Self.setupReadTimeoutSeconds)
        do {
            workspaces = try await probe.session.listWorkspaces()
        } catch {
            await probe.transport.setReadTimeoutSeconds(nil)
            await probe.cancel()
            tunnel?.stop()
            await MainActor.run {
                self.showAlert(title: "Peer Workspace Failed",
                               body: String(
                                format: LanguageSettings.localized("listWorkspaces failed: %@"),
                                String(describing: error)
                               ))
            }
            return
        }
        await probe.transport.setReadTimeoutSeconds(nil)
        await probe.cancel()

        guard !workspaces.isEmpty else {
            tunnel?.stop()
            await MainActor.run {
                self.showAlert(title: "Peer Workspace Failed",
                               body: LanguageSettings.localized("Host did not return any workspaces."))
            }
            return
        }

        let chosen: Termmesh_Peer_V1_Workspace?
        if workspaces.count == 1 {
            chosen = workspaces[0]
        } else {
            chosen = await self.promptForWorkspaceSelection(from: workspaces)
        }
        guard let chosen else {
            tunnel?.stop()
            return
        }

        await MainActor.run {
            let controller = PeerRelayWorkspaceWindowController(
                hostSockPath: hostSockPath,
                workspace: chosen,
                hostDisplayName: probe.hostDisplayName
            )
            self.openWorkspaceRelays.append(controller)
#if DEBUG
            dlog("peer.connections.openWorkspaceRelay appended hasTunnel=\(tunnel != nil) host=\(hostSockPath) hostDisplay=\(probe.hostDisplayName) workspace=\(controller.connectionInfo.targetTitle)")
#endif
            if let tunnel {
                self.sshTunnels[ObjectIdentifier(controller)] = tunnel
                controller.attachTunnel(tunnel)
#if DEBUG
                dlog("peer.connections.openWorkspaceRelay attached tunnel sshTarget=\(tunnel.sshTarget)")
#endif
                if !titleSuffix.isEmpty {
                    controller.window?.title += titleSuffix
                }
            }
            controller.onClose = { [weak self, weak controller] in
                guard let self, let controller else { return }
                self.openWorkspaceRelays.removeAll { $0 === controller }
                if let stale = self.sshTunnels.removeValue(forKey: ObjectIdentifier(controller)) {
                    stale.stop()
                }
                self.postRelaysChanged()
            }
            controller.show()
            self.postRelaysChanged()
        }
    }

    @objc func promptAndRunRelayWorkspace(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = LanguageSettings.localized("Connect to Peer Workspace via Ghostty Relay")
        alert.informativeText = LanguageSettings.localized("Path to a Swift peer server socket. Picks one of the host's workspaces and mirrors its split layout in a single window.")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        input.stringValue = ProcessInfo.processInfo.environment["TERMMESH_DEBUG_PEER_SERVER_PATH"]
            ?? PeerHostCoordinator.shared.currentSocketPath
            ?? PeerFederationSettings.socketPath
        alert.accessoryView = input
        alert.addButton(withTitle: LanguageSettings.localized("Connect"))
        alert.addButton(withTitle: LanguageSettings.localized("Cancel"))

        Task { @MainActor in
            let resp = await Self.runModalAsSheet(alert)
            guard resp == .alertFirstButtonReturn else { return }
            let path = self.normalizedSocketPath(from: input.stringValue)
            guard !path.isEmpty else {
                self.showAlert(
                    title: LanguageSettings.localized("Peer Socket Required"),
                    body: LanguageSettings.localized("Enter a peer socket path.")
                )
                return
            }
            guard self.validateLocalSocketPathForConnect(path) else { return }
            await self.runWorkspaceFlow(path: path)
        }
    }

    /// Body of the workspace-relay flow, extracted from
    /// promptAndRunRelayWorkspace so the sheet-based completion can
    /// call it cleanly.
    private func runWorkspaceFlow(path: String) async {
        let flow = ConnectionFlow.workspace(path)
        guard beginConnectionFlow(flow) else { return }
        defer { finishConnectionFlow(flow) }

        // Open a probe connection to enumerate workspaces, then
        // discard it — each pane in the chosen workspace will
        // open its own connection.
        let probe: PeerRelayConnection
        do {
            probe = try await PeerRelaySession.connect(hostSockPath: path)
        } catch {
            self.showAlert(title: "Peer Workspace Failed",
                           body: String(describing: error))
            return
        }
        let workspaces: [Termmesh_Peer_V1_Workspace]
        await probe.transport.setReadTimeoutSeconds(Self.setupReadTimeoutSeconds)
        do {
            workspaces = try await probe.session.listWorkspaces()
        } catch {
            await probe.transport.setReadTimeoutSeconds(nil)
            await probe.cancel()
            self.showAlert(title: "Peer Workspace Failed",
                           body: "listWorkspaces failed: \(error)")
            return
        }
        await probe.transport.setReadTimeoutSeconds(nil)
        await probe.cancel()

        guard !workspaces.isEmpty else {
            self.showAlert(title: "Peer Workspace Failed",
                           body: "Host did not return any workspaces.")
            return
        }

        let chosen: Termmesh_Peer_V1_Workspace?
        if workspaces.count == 1 {
            chosen = workspaces[0]
        } else {
            chosen = await self.promptForWorkspaceSelection(from: workspaces)
        }
        guard let chosen else { return }

        let controller = PeerRelayWorkspaceWindowController(
            hostSockPath: path,
            workspace: chosen,
            hostDisplayName: probe.hostDisplayName
        )
        self.openWorkspaceRelays.append(controller)
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.openWorkspaceRelays.removeAll { $0 === controller }
            self.postRelaysChanged()
        }
        controller.show()
        self.postRelaysChanged()
    }

    private func promptForWorkspaceSelection(
        from workspaces: [Termmesh_Peer_V1_Workspace]
    ) async -> Termmesh_Peer_V1_Workspace? {
        let alert = NSAlert()
        alert.messageText = LanguageSettings.localized("Choose a workspace")
        alert.informativeText = String(
            format: LanguageSettings.localized("Host has %lld workspaces. The chosen one will open in a single window with its host split layout."),
            locale: LanguageSettings.currentLocale(),
            workspaces.count
        )

        let popup = NSPopUpButton(
            frame: NSRect(x: 0, y: 0, width: 360, height: 26),
            pullsDown: false
        )
        // Group the roster by owning host window. When the host reports more
        // than one window, insert a disabled section-header item per window
        // and indent its workspaces; a single-window host keeps the flat list.
        let windowGroups = groupWorkspacesByWindow(
            workspaces,
            windowID: { $0.windowID },
            windowTitle: { $0.windowTitle }
        )
        let multiWindow = windowGroups.count > 1
        for group in windowGroups {
            if multiWindow {
                let header = NSMenuItem(
                    title: Self.menuSafeTitle(
                        peerWindowLabel(title: group.windowTitle, id: group.windowID),
                        maxLength: 80
                    ),
                    action: nil,
                    keyEquivalent: ""
                )
                header.isEnabled = false
                popup.menu?.addItem(header)
            }
            for w in group.items {
                let title = Self.menuSafeTitle(
                    w.title.isEmpty ? "<untitled>" : w.title,
                    maxLength: 64
                )
                let count = countLeaves(w.layout)
                let idHex = w.workspaceID.prefix(4).map { String(format: "%02x", $0) }.joined()
                let item = NSMenuItem(
                    title: String(
                        format: LanguageSettings.localized("%@  ·  %@ panes  [%@]"),
                        title, String(count), idHex
                    ),
                    action: nil, keyEquivalent: ""
                )
                // Stash the workspace itself so the index→workspace mapping
                // survives the interleaved (non-selectable) header rows.
                item.representedObject = w
                if multiWindow { item.indentationLevel = 1 }
                popup.menu?.addItem(item)
            }
        }
        // Default the popup to the first real workspace, not a header row.
        if let firstReal = popup.menu?.items.first(where: { $0.representedObject != nil }) {
            popup.select(firstReal)
        }
        alert.accessoryView = popup
        alert.addButton(withTitle: LanguageSettings.localized("Open"))
        alert.addButton(withTitle: LanguageSettings.localized("Cancel"))

        let resp = await Self.runModalAsSheet(alert)
        guard resp == .alertFirstButtonReturn else { return nil }
        return popup.selectedItem?.representedObject as? Termmesh_Peer_V1_Workspace
    }

    private func countLeaves(_ layout: Termmesh_Peer_V1_WorkspaceLayout) -> Int {
        switch layout.node {
        case .pane: return 1
        case .split(let s): return countLeaves(s.first) + countLeaves(s.second)
        case .none: return 0
        }
    }

    /// Show an NSAlert with an NSPopUpButton listing the available
    /// surfaces. Returns the user's pick, or nil if Cancel was clicked.
    private func promptForSurfaceSelection(
        from surfaces: [Termmesh_Peer_V1_SurfaceInfo]
    ) async -> Termmesh_Peer_V1_SurfaceInfo? {
        let alert = NSAlert()
        alert.messageText = LanguageSettings.localized("Choose a remote surface")
        alert.informativeText = String(
            format: LanguageSettings.localized("Host exposes %lld surfaces. Pick which one this relay window should mirror."),
            locale: LanguageSettings.currentLocale(),
            surfaces.count
        )

        let popup = NSPopUpButton(
            frame: NSRect(x: 0, y: 0, width: 360, height: 26),
            pullsDown: false
        )
        // NSPopUpButton dedupes items by visible title — when the host
        // has multiple panes with the same title/cwd (e.g. four splits
        // in the same workspace), they collapse into one entry. Stamp a
        // short surfaceID prefix on every label and add NSMenuItem
        // directly (rather than addItem(withTitle:)) so each row stays
        // distinct.
        for s in surfaces {
            let title = Self.menuSafeTitle(
                s.title.isEmpty ? "<untitled>" : s.title,
                maxLength: 48
            )
            let detail = s.cwd.isEmpty ? "" : "  ·  \(Self.abbreviatedMenuPath(s.cwd))"
            let dims = "  (\(s.cols)×\(s.rows))"
            // Which remote workspace this surface lives in — only known
            // when the host populated it (flat host-level ListSurfaces
            // today never does) or the caller pre-stamped it (the
            // workspace-scoped pane-open picker always does). Omitted
            // rather than shown blank when unmapped.
            let workspaceLabel = s.workspaceName.isEmpty
                ? ""
                : "  ·  \(Self.menuSafeTitle(s.workspaceName, maxLength: 32))"
            let idHex = s.surfaceID.prefix(4).map { String(format: "%02x", $0) }.joined()
            let display = "\(title)\(detail)\(dims)\(workspaceLabel)  [\(idHex)]"
            let item = NSMenuItem(title: display, action: nil, keyEquivalent: "")
            popup.menu?.addItem(item)
        }
        alert.accessoryView = popup
        alert.addButton(withTitle: LanguageSettings.localized("Open"))
        alert.addButton(withTitle: LanguageSettings.localized("Cancel"))

        let resp = await Self.runModalAsSheet(alert)
        guard resp == .alertFirstButtonReturn else { return nil }
        let idx = popup.indexOfSelectedItem
        guard idx >= 0, idx < surfaces.count else { return nil }
        return surfaces[idx]
    }

    @objc func promptAndRun(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = LanguageSettings.localized("Connect to peer socket")
        alert.informativeText = LanguageSettings.localized("Path to a term-meshd peer socket (see TERMMESH_PEER_SOCKET).")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        input.stringValue = defaultSocketPath()
        input.placeholderString = "/tmp/termmesh-peer.sock"
        alert.accessoryView = input
        alert.addButton(withTitle: LanguageSettings.localized("Connect"))
        alert.addButton(withTitle: LanguageSettings.localized("Cancel"))

        Task { @MainActor in
            let resp = await Self.runModalAsSheet(alert)
            guard resp == .alertFirstButtonReturn else { return }
            let path = self.normalizedSocketPath(from: input.stringValue)
            guard !path.isEmpty else {
                self.showAlert(
                    title: LanguageSettings.localized("Peer Socket Required"),
                    body: LanguageSettings.localized("Enter a peer socket path.")
                )
                return
            }
            guard self.validateLocalSocketPathForConnect(path) else { return }
            await self.run(socketPath: path)
        }
    }

    private func run(socketPath: String) async {
        let flow = ConnectionFlow.console(socketPath)
        guard beginConnectionFlow(flow) else { return }
        defer { finishConnectionFlow(flow) }

        let transport: UnixSocketTransport
        do {
            transport = try await UnixSocketTransport.connect(socketPath: socketPath)
        } catch {
            showAlert(title: LanguageSettings.localized("Peer connection failed"), body: String(describing: error))
            return
        }

        do {
            let session = PeerSession(
                read: { try await transport.read() },
                write: { try await transport.write($0) }
            )
            await transport.setReadTimeoutSeconds(Self.setupReadTimeoutSeconds)
            let info = try await session.handshake()
            let surfaces = try await session.listSurfaces()
            guard let chosen = surfaces.first(where: { $0.attachable }) ?? surfaces.first else {
                await transport.close()
                showAlert(
                    title: LanguageSettings.localized("No surfaces on host"),
                    body: String(
                        format: LanguageSettings.localized("%@ reports no exposable surfaces."),
                        info.hostDisplayName
                    )
                )
                return
            }

            let outcome = try await session.attachSurface(
                id: chosen.surfaceID,
                mode: .coWrite,
                cols: 80,
                rows: 24,
                preferSmallestGrid: PeerFederationSettings.prefersSmallestGrid
            )
            await transport.setReadTimeoutSeconds(nil)

            let controller = PeerConsoleWindowController(
                hostSockPath: socketPath,
                hostName: info.hostDisplayName,
                surfaceTitle: chosen.title,
                surfaceID: outcome.surfaceID,
                session: session,
                transport: transport
            )
            openConsoles.append(controller)
            controller.onClose = { [weak self, weak controller] in
                guard let self, let controller else { return }
                self.openConsoles.removeAll { $0 === controller }
                self.postRelaysChanged()
            }
            controller.show()
            self.postRelaysChanged()
        } catch {
            await transport.close()
            showAlert(title: LanguageSettings.localized("Peer connection failed"), body: String(describing: error))
        }
    }

    private func showAlert(title: String, body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.alertStyle = .warning
        alert.addButton(withTitle: LanguageSettings.localized("OK"))
        Self.presentAsSheetIfPossible(alert) { _ in }
    }

    private func normalizedSocketPath(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return ((trimmed as NSString).expandingTildeInPath as NSString).standardizingPath
    }

    private func validateLocalSocketPathForConnect(_ path: String) -> Bool {
        if let message = localSocketPathValidationMessage(path) {
            showAlert(title: LanguageSettings.localized("Peer Socket Unavailable"), body: message)
            return false
        }
        return true
    }

    private func localSocketPathValidationMessage(_ path: String) -> String? {
        guard !path.isEmpty else {
            return "Enter a peer socket path."
        }
        if path.utf8.count >= 104 {
            return "Unix socket path is too long (\(path.utf8.count) bytes). Use a path under 104 bytes."
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return "Socket path does not exist:\n\(path)"
        }
        if isDirectory.boolValue {
            return "Socket path points to a directory:\n\(path)"
        }
        var st = stat()
        guard stat(path, &st) == 0 else {
            return "Socket path is not accessible:\n\(path)"
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else {
            return "Socket path is not a Unix socket:\n\(path)"
        }
        return nil
    }

    static func menuSafeTitle(_ value: String, maxLength: Int) -> String {
        let singleLine = value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        guard singleLine.count > maxLength else { return singleLine }
        guard maxLength > 3 else { return String(singleLine.prefix(maxLength)) }
        return "..." + String(singleLine.suffix(maxLength - 3))
    }

    private static func abbreviatedMenuPath(_ path: String, maxLength: Int = 72) -> String {
        let singleLine = path
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        guard singleLine.count > maxLength else { return singleLine }

        let last = (singleLine as NSString).lastPathComponent
        guard !last.isEmpty else {
            return menuSafeTitle(singleLine, maxLength: maxLength)
        }

        let candidate = ".../\(last)"
        if candidate.count <= maxLength {
            return candidate
        }
        return menuSafeTitle(last, maxLength: maxLength)
    }

    /// Present `alert` as a window-attached sheet when possible so the
    /// main run loop isn't blocked on `mach_msg2_trap` for the
    /// duration the dialog is up — this is what `App Hanging` tickets
    /// trace back to. Falls back to the original modal flow only when
    /// no host window is reachable (status-bar-only invocation with
    /// no visible app window).
    @MainActor
    static func presentAsSheetIfPossible(
        _ alert: NSAlert,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        NSApp.activate(ignoringOtherApps: true)
        let host: NSWindow? = NSApp.mainWindow
            ?? NSApp.keyWindow
            ?? NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) })
        guard let host else {
            alert.presentAsSheet(completion: completion)
            return
        }
        alert.beginSheetModal(for: host) { response in
            // beginSheetModal's completion runs on the main thread but
            // isn't @MainActor-annotated by the SDK; hop explicitly.
            Task { @MainActor in completion(response) }
        }
    }

    /// Async wrapper for `presentAsSheetIfPossible` — lets dialog
    /// flows keep their straight-line shape (`let resp = await
    /// runModalAsSheet(alert)`) instead of pyramiding completion
    /// blocks.
    @MainActor
    static func runModalAsSheet(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { cont in
            presentAsSheetIfPossible(alert) { resp in
                cont.resume(returning: resp)
            }
        }
    }

    private func defaultSocketPath() -> String {
        if let env = ProcessInfo.processInfo.environment["TERMMESH_PEER_SOCKET"],
           !env.isEmpty
        {
            return env
        }
        return "/tmp/termmesh-peer.sock"
    }
}

@MainActor
final class PeerConsoleWindowController: NSWindowController, NSWindowDelegate {
    private let hostSockPath: String
    private let hostName: String
    private let surfaceTitle: String
    private let surfaceID: Data
    private let session: PeerSession
    private let transport: UnixSocketTransport
    private let outputView: NSTextView
    private let inputField: NSTextField
    private let connectedAt = Date()
    private var readerTask: Task<Void, Never>?
    private var isClosing = false

    var onClose: (@MainActor () -> Void)?

    var connectionInfo: PeerRelayConnectionInfo {
        PeerRelayConnectionInfo(
            id: ObjectIdentifier(self),
            kind: .console,
            hostSockPath: hostSockPath,
            hostDisplayName: hostName,
            sshTarget: nil,
            sshPort: nil,
            identityFile: nil,
            remoteSockPath: nil,
            targetTitle: surfaceTitle.isEmpty ? "<surface>" : surfaceTitle,
            connectedAt: connectedAt
        )
    }

    init(
        hostSockPath: String,
        hostName: String,
        surfaceTitle: String,
        surfaceID: Data,
        session: PeerSession,
        transport: UnixSocketTransport
    ) {
        self.hostSockPath = hostSockPath
        self.hostName = hostName
        self.surfaceTitle = surfaceTitle
        self.surfaceID = surfaceID
        self.session = session
        self.transport = transport

        let outputView = Self.makeOutputView()
        let inputField = Self.makeInputField()
        self.outputView = outputView
        self.inputField = inputField

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.documentView = outputView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)
        root.addSubview(inputField)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: inputField.topAnchor, constant: -8),
            inputField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            inputField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            inputField.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
        ])

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "\(hostName) · \(surfaceTitle)  [peer-debug]"
        window.contentView = root
        window.installPeerTitlebarGradientAccent()
        window.center()

        super.init(window: window)
        window.delegate = self

        inputField.target = self
        inputField.action = #selector(sendInputLine(_:))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    func show() {
        window?.installPeerTitlebarGradientAccent()
        window?.makeKeyAndOrderFront(nil)
        inputField.window?.makeFirstResponder(inputField)
        startReader()
        appendText("[connected]\n")
    }

    private func startReader() {
        readerTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let msg: PeerIncomingMessage
                do {
                    msg = try await self.session.receiveNextMessage()
                } catch {
                    self.handleStreamError(error)
                    return
                }
                self.handle(msg)
                if case .goodbye = msg { return }
            }
        }
    }

    private func handle(_ msg: PeerIncomingMessage) {
        switch msg {
        case .ptyData(_, _, let payload, _, _):
            append(payload)
        case .workspaceMeta(let cwd, let branch, _, _):
            appendText("[workspace: cwd=\(cwd)\(branch.isEmpty ? "" : " @\(branch)")]\n")
        case .error(let code, let message):
            appendText("\n[peer error \(code)] \(message)\n")
        case .goodbye(let reason):
            appendText("\n[host goodbye: \(reason)]\n")
            closeWindow()
        default:
            break
        }
    }

    private func handleStreamError(_ error: Error) {
        appendText("\n[stream error] \(error)\n")
        closeWindow()
    }

    private func append(_ data: Data) {
        let text = String(data: data, encoding: .utf8) ?? "<binary \(data.count)B>\n"
        appendText(text)
    }

    private func appendText(_ text: String) {
        guard let ts = outputView.textStorage else { return }
        let attr = NSAttributedString(
            string: text,
            attributes: [.foregroundColor: NSColor.textColor, .font: Self.monospaceFont]
        )
        ts.append(attr)
        outputView.scrollRangeToVisible(NSRange(location: ts.length, length: 0))
    }

    @objc private func sendInputLine(_ sender: NSTextField) {
        let line = sender.stringValue + "\n"
        sender.stringValue = ""
        let payload = Data(line.utf8)
        let surfaceID = self.surfaceID
        let session = self.session
        Task {
            try? await session.sendInput(surfaceID: surfaceID, keys: payload)
        }
    }

    private func closeWindow() {
        guard !isClosing else { return }
        isClosing = true
        window?.performClose(nil)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        readerTask?.cancel()
        readerTask = nil
        let session = self.session
        let transport = self.transport
        let surfaceID = self.surfaceID
        _ = surfaceID  // silence
        Task {
            try? await session.sendGoodbye(reason: "debug console closed")
            await transport.close()
        }
        onClose?()
    }

    // MARK: - Helpers

    private static func makeOutputView() -> NSTextView {
        let tv = NSTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.allowsUndo = false
        tv.backgroundColor = NSColor.textBackgroundColor
        tv.font = monospaceFont
        tv.textContainer?.widthTracksTextView = true
        tv.autoresizingMask = [.width]
        return tv
    }

    private static func makeInputField() -> NSTextField {
        let f = NSTextField()
        f.translatesAutoresizingMaskIntoConstraints = false
        f.placeholderString = "type here, Enter to send"
        f.font = monospaceFont
        f.focusRingType = .default
        return f
    }

    private static var monospaceFont: NSFont {
        NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    }
}

// MARK: - ssh typed into a local pane → offer a relay pane

/// The latest report each pane's offer answers to. A slow alias resolution
/// for one ssh must not show an offer after that ssh already ended.
@MainActor private var sshSuggestionGenerations: [UUID: Int] = [:]
/// Each pane's alias resolution in flight, cancelled when a newer report
/// for that pane arrives.
@MainActor private var sshSuggestionResolutions: [UUID: Task<Void, Never>] = [:]

extension PeerClientCoordinator {
    /// Show or clear the relay-pane offer on a local pane after its shell
    /// reported an ssh login (`login`) or the end of one (nil).
    ///
    /// Only a local terminal pane gets the offer: a relay pane's shell is
    /// already on a host, and its ssh would be a second hop this Mac cannot
    /// reach. Dismissing hides the banner until the next ssh in that pane.
    ///
    /// The typed name is matched first. When it matches nothing and the shell
    /// sent what ssh-config resolved it to, the saved profiles are resolved
    /// the same way (`ssh -G`, off main, all at once) and compared, so an
    /// alias finds the profile saved under another name for the same
    /// account. A newer report cancels that resolution.
    func updateSSHRelaySuggestion(_ login: SSHRelaySuggestion.Login?, workspaceId: UUID, panelId: UUID) {
        let generation = (sshSuggestionGenerations[panelId] ?? 0) + 1
        sshSuggestionGenerations[panelId] = generation
        sshSuggestionResolutions.removeValue(forKey: panelId)?.cancel()
        guard let workspace = AppDelegate.shared?.tabManagerFor(tabId: workspaceId)?
                .tabs.first(where: { $0.id == workspaceId }),
              let panel = workspace.panels[panelId] as? TerminalPanel
        else { return }
        let hostedView = panel.hostedView
        guard let login, panel.remoteHostKey == nil, workspace.peerMirror == nil else {
            hideSSHRelaySuggestion(on: hostedView, panelId: panelId)
            return
        }
        let profiles = PeerHostProfileStore.shared.profiles
        if let profile = SSHRelaySuggestion.matchingProfile(for: login, in: profiles) {
            showSSHRelaySuggestion(profile, on: hostedView, panelId: panelId)
            return
        }
        hideSSHRelaySuggestion(on: hostedView, panelId: panelId)
        guard let resolved = login.resolved, !profiles.isEmpty else { return }
        let targets = profiles.map { (id: $0.id, target: $0.sshTarget, port: $0.sshPort) }
        sshSuggestionResolutions[panelId] = Task.detached(priority: .utility) {
            // Each `ssh -G` can take up to its two-second limit, so they run
            // side by side rather than one after another.
            let resolvedTargets = await withTaskGroup(
                of: (id: UUID, resolved: SSHRelaySuggestion.Resolved?).self
            ) { group in
                for target in targets {
                    group.addTask {
                        guard !Task.isCancelled else { return (target.id, nil) }
                        return (target.id, await SSHRelaySuggestion.resolve(sshTarget: target.target, port: target.port))
                    }
                }
                var results: [(id: UUID, resolved: SSHRelaySuggestion.Resolved?)] = []
                for await result in group { results.append(result) }
                return results
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard sshSuggestionGenerations[panelId] == generation else { return }
                sshSuggestionResolutions.removeValue(forKey: panelId)
                let current = PeerHostProfileStore.shared.profiles
                let pairs = resolvedTargets.compactMap { entry in
                    current.first(where: { $0.id == entry.id }).map { (profile: $0, resolved: entry.resolved) }
                }
                guard let profile = SSHRelaySuggestion.matchingProfile(resolved: resolved, in: pairs) else {
                    return
                }
                PeerClientCoordinator.shared.showSSHRelaySuggestion(profile, on: hostedView, panelId: panelId)
            }
        }
    }

    private func showSSHRelaySuggestion(_ profile: PeerHostProfile, on hostedView: GhosttySurfaceScrollView, panelId: UUID) {
        let profileID = profile.id
        hostedView.showSSHRelaySuggestion(
            hostName: profile.effectiveDisplayName,
            onOpen: { [weak hostedView] in
                hostedView?.hideSSHRelaySuggestion()
                Task { @MainActor in
                    await PeerClientCoordinator.shared.openRelayPane(profileID: profileID, besidePanel: panelId)
                }
            },
            onDismiss: { [weak hostedView] in hostedView?.hideSSHRelaySuggestion() }
        )
        #if DEBUG
        dlog("peer.sshSuggestion show panel=\(panelId.uuidString.prefix(8)) host=\(profile.sshTarget)")
        #endif
    }

    private func hideSSHRelaySuggestion(on hostedView: GhosttySurfaceScrollView, panelId: UUID) {
        #if DEBUG
        if hostedView.isShowingSSHRelaySuggestion {
            dlog("peer.sshSuggestion hide panel=\(panelId.uuidString.prefix(8))")
        }
        #endif
        hostedView.hideSSHRelaySuggestion()
    }

    /// Open a NEW shell on a saved host as a relay pane beside `panelId`.
    ///
    /// The offer stands in for the ssh login the user typed, so it asks the
    /// host for a fresh shell instead of attaching to one already running
    /// there (that one may be busy, and its input would be shared). The host
    /// makes it by splitting one of its terminal panes, the way a person adds
    /// a pane from a mirrored window, so a Mac host shows the new pane in its
    /// own window too. The socket comes from the profile, its last
    /// detection, or a fresh probe.
    func openRelayPane(profileID: UUID, besidePanel panelId: UUID) async {
        guard let profile = PeerHostProfileStore.shared.profile(id: profileID) else { return }
        var socket = profile.remoteSocket.isEmpty ? (profile.lastResolvedSocket ?? "") : profile.remoteSocket
        if socket.isEmpty {
            do {
                socket = try await PeerSocketProber.probe(
                    sshTarget: profile.sshTarget,
                    port: profile.sshPort,
                    identityFile: profile.identityFile
                )
            } catch {
                showAlert(
                    title: LanguageSettings.localized("Socket Auto-Detect Failed"),
                    body: Self.probeFailureBody(error, target: profile.sshTarget)
                )
                return
            }
        }
        let spec = PeerPaneHostSpec.ssh(
            target: profile.sshTarget,
            remoteSockPath: socket,
            port: profile.sshPort,
            identityFile: profile.identityFile
        )
        guard !spec.targetsLocalPeerServer else {
            showAlert(
                title: LanguageSettings.localized("Cannot Attach Local Peer"),
                body: LanguageSettings.localized("Choose a different peer host; a terminal cannot be attached to itself.")
            )
            return
        }
        let registry = PeerPaneHostRegistry.shared
        let fresh: Termmesh_Peer_V1_SurfaceInfo?
        do {
            let lease = try await registry.acquire(spec)
            defer { registry.release(lease) }
            let surfaces = try await PeerPaneSession.listSurfaces(on: lease)
            guard let source = surfaces.first(where: {
                $0.attachable && !SessionHostPanes.isAgentSurfaceType($0.surfaceType)
            }) else {
                showAlert(
                    title: LanguageSettings.localized("No Attachable Surfaces"),
                    body: LanguageSettings.localized("The host reports no surfaces that allow per-surface attach.")
                )
                return
            }
            fresh = try await PeerPaneSession.spawnSurface(on: lease, splitting: source.surfaceID)
        } catch {
            showAlert(title: LanguageSettings.localized("Peer Connection Failed"), body: String(describing: error))
            return
        }
        guard let fresh else {
            showAlert(
                title: LanguageSettings.localized("Pane Open Failed"),
                body: String(
                    format: LanguageSettings.localized("%@ did not open a new shell."),
                    profile.effectiveDisplayName
                )
            )
            return
        }
        let opened = await openRemotePaneFlow(spec: spec, surfaceID: fresh.surfaceID, besidePanel: panelId)
        if opened {
            PeerHostProfileStore.shared.recordConnection(sshTarget: profile.sshTarget, resolvedSocket: socket)
            return
        }
        // The host made this shell for a pane that did not open here. End it,
        // so it does not keep running on the host where nobody sees it.
        guard let lease = try? await registry.acquire(spec) else {
            RemoteWorkLog.info("Relay pane did not open; could not reach \(profile.sshTarget) to end its new shell")
            return
        }
        await PeerPaneSession.terminateSurface(hostSockPath: lease.hostSockPath, surfaceID: fresh.surfaceID)
        registry.release(lease)
    }
}

// MARK: - Detach or end a remote pane brought into a workspace

/// A relay pane brought into an ordinary workspace has two ways to go away.
/// Closing it (⌘W, Detach) only removes it from this screen: the shell keeps
/// running on its host, and Cmd+P or the sidebar can bring it back. Ending
/// it stops the shell on the host as well.
enum RemotePaneEndOnHost {
    /// Panes that offer "End Shell on Host…". A mirror pane is left out
    /// because closing it already ends it on the host. A keep-alive pane is
    /// left out because a team, a Project, or a local daemon pane owns its
    /// life, and ending it from a menu would pull it out from under them.
    static func isEligible(
        hasRemoteSession: Bool,
        inMirror: Bool,
        lifetime: RemotePaneLifetime
    ) -> Bool {
        hasRemoteSession && !inMirror && lifetime == .temporary
    }

    enum Outcome: Equatable {
        /// The host ended the shell.
        case ended
        /// The host no longer had it, which is what ending asked for.
        case alreadyGone
        /// The host's term-mesh cannot end a surface for a peer.
        case unsupported
        case failed(String)

        /// Whether the local pane should close: the shell is gone either way.
        var closesPane: Bool { self == .ended || self == .alreadyGone }
    }

    static func outcome(for result: Termmesh_Peer_V1_TerminateSurfaceResult) -> Outcome {
        switch result {
        case .terminated: return .ended
        case .notFound: return .alreadyGone
        default: return .failed("the host refused (\(result))")
        }
    }
}

extension PeerClientCoordinator {
    /// The pane for `panelId` when it offers "End Shell on Host…".
    func remotePaneEndOnHostTarget(
        panelId: UUID
    ) -> (workspace: Workspace, panel: TerminalPanel, session: PeerPaneSession)? {
        guard let app = AppDelegate.shared else { return nil }
        for context in app.mainWindowContexts.values {
            for workspace in context.tabManager.tabs {
                guard let panel = workspace.panels[panelId] as? TerminalPanel else { continue }
                guard let session = panel.peerPaneSession, !session.isTorndown,
                      RemotePaneEndOnHost.isEligible(
                          hasRemoteSession: true,
                          inMirror: workspace.peerMirror != nil,
                          lifetime: panel.remotePaneLifetime
                      )
                else { return nil }
                return (workspace, panel, session)
            }
        }
        return nil
    }

    /// Close the pane on this screen only. The ordinary close path already
    /// detaches a brought-in relay pane without touching the host.
    func detachRemotePane(panelId: UUID) {
        guard let target = remotePaneEndOnHostTarget(panelId: panelId) else { return }
        _ = target.workspace.closePanel(panelId)
    }

    /// Ask the pane's host to end its shell, then close the pane here. The
    /// pane stays open when the host could not end it, so the shell is not
    /// lost from view while it is still running.
    @discardableResult
    func endRemotePaneOnHost(panelId: UUID) async -> RemotePaneEndOnHost.Outcome {
        guard let target = remotePaneEndOnHostTarget(panelId: panelId) else {
            return .failed("the pane is no longer a remote pane in this window")
        }
        let session = target.session
        let hostLabel = PeerHostProfileStore.shared.displayLabel(for: session.lease.key)
        let outcome: RemotePaneEndOnHost.Outcome
        do {
            let connection = try await PeerRelaySession.connect(hostSockPath: session.lease.hostSockPath)
            do {
                let result = try await connection.session.terminateSurface(
                    surfaceID: session.originSurface.surfaceID
                )
                outcome = RemotePaneEndOnHost.outcome(for: result)
            } catch PeerSessionError.capabilityNotNegotiated {
                outcome = .unsupported
            } catch {
                outcome = .failed(String(describing: error))
            }
            await connection.cancel()
        } catch {
            outcome = .failed(String(describing: error))
        }
        RemoteWorkLog.info("End shell on \(hostLabel): \(outcome)")
        if outcome.closesPane,
           let workspace = remotePaneEndOnHostTarget(panelId: panelId)?.workspace {
            _ = workspace.closePanel(panelId, force: true)
        }
        return outcome
    }
}
