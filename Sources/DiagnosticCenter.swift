import Combine
import Foundation

enum DiagnosticsTopologyKind: String, Equatable {
    case app
    case daemon
    case peer
    case workspace
    case surface
}

enum DiagnosticsTopologyState: String, Equatable {
    case observed
    case problem
    case unknown
}

struct DiagnosticsTopologyRow: Identifiable, Equatable {
    let id: String
    let kind: DiagnosticsTopologyKind
    let title: String
    let state: DiagnosticsTopologyState
    let detail: String
    let parentID: String?
    let edgeDetail: String?
    let hostID: String?
    /// The process's version as the node shows it, e.g. `daemon v0.301.0`.
    let version: String?
    /// The version parses and is not the local app's version.
    let versionDiffers: Bool
    /// Relay surfaces only: `PeerPaneSession.PaneHealth` raw value.
    let relayHealth: String?
    /// Relay surfaces only: the mirrored peer surface ID, base64.
    let peerSurfaceID: String?

    init(
        id: String, kind: DiagnosticsTopologyKind, title: String,
        state: DiagnosticsTopologyState, detail: String, parentID: String?,
        edgeDetail: String? = nil, hostID: String? = nil,
        version: String? = nil, versionDiffers: Bool = false,
        relayHealth: String? = nil, peerSurfaceID: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.state = state
        self.detail = detail
        self.parentID = parentID
        self.edgeDetail = edgeDetail
        self.hostID = hostID
        self.version = version
        self.versionDiffers = versionDiffers
        self.relayHealth = relayHealth
        self.peerSurfaceID = peerSurfaceID
    }
}

struct DiagnosticsLiveSummary: Equatable {
    let capturedAt: Date
    let source: String
    let activityEventCount: Int
    let daemonEventCount: Int
    let latestActivityEvent: String?
    let latestDaemonEvent: String?
    let relayPaneCount: Int
    let liveRelayCount: Int
    let reconnectingRelayCount: Int
    let relayBytesReceived: UInt64
    let relayBytesDelivered: UInt64
    let relayBytesDropped: UInt64
    let outputP95Ms: Double?
    let inputP95Ms: Double?
}

struct DiagnosticsLiveSample: Identifiable, Equatable {
    let id: UInt64
    let capturedAt: Date
    let activityEventCount: Int
    let daemonEventCount: Int
    let problemCount: Int
    let relayBytesDelivered: UInt64
    let relayBytesDropped: UInt64
    let liveRelayCount: Int
}

@MainActor
final class DiagnosticCenter: ObservableObject {
    typealias DaemonStatusProvider = () -> TermMeshDaemon.DaemonStatus
    typealias SnapshotProvider = @MainActor (TermMeshDaemon.DaemonStatus?) -> DiagnosticsSnapshot
    typealias Clock = () -> Date

    @Published private(set) var liveSnapshot: DiagnosticsSnapshot
    @Published private(set) var daemonStatus: TermMeshDaemon.DaemonStatus?
    @Published private(set) var captures: [DiagnosticsCapture]
    @Published private(set) var signatures: [DiagnosticsSignature]
    @Published private(set) var evidence: [DiagnosticsEvidence]
    @Published private(set) var topologyRows: [DiagnosticsTopologyRow]
    @Published private(set) var liveSummary: DiagnosticsLiveSummary
    @Published private(set) var liveSamples: [DiagnosticsLiveSample]
    @Published private(set) var lastUpdatedAt: Date
    @Published private(set) var daemonAwaitingStatus: Bool
    @Published private(set) var isRefreshingDaemon = false
    @Published private(set) var isVisible = false
    @Published private(set) var isPeriodicRefreshing = false

    private let daemonStatusProvider: DaemonStatusProvider
    private let snapshotProvider: SnapshotProvider
    private let appVersion: String?
    private let clock: Clock
    private let captureStore: DiagnosticsCaptureStore
    private let peerSocketProbe: (String) -> Bool
    private let peerSocketProbeInterval: TimeInterval
    // Each probe is an empty peer session, which the daemon logs; reuse the
    // last answer for the same path until the interval passes.
    private var lastPeerSocketProbe: (path: String, at: Date, listening: Bool)?
    private var daemonRefreshInFlight = false
    private var periodicTask: Task<Void, Never>?
    private var nextLiveSampleID: UInt64 = 0
    private static let liveSampleLimit = 120

    init(
        daemonStatusProvider: @escaping DaemonStatusProvider = { TermMeshDaemon.shared.daemonStatus() },
        snapshotProvider: @escaping SnapshotProvider = { DiagnosticsReport.current(daemonStatus: $0) },
        captureStore: DiagnosticsCaptureStore? = nil,
        appVersion: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        clock: @escaping Clock = Date.init,
        peerSocketProbe: @escaping (String) -> Bool = TermMeshDaemon.isListening(atUnixSocketPath:),
        peerSocketProbeInterval: TimeInterval = 60
    ) {
        self.daemonStatusProvider = daemonStatusProvider
        self.peerSocketProbe = peerSocketProbe
        self.peerSocketProbeInterval = peerSocketProbeInterval
        self.snapshotProvider = snapshotProvider
        self.appVersion = appVersion
        self.captureStore = captureStore ?? DiagnosticsCaptureStore.shared
        self.clock = clock

        let initial = snapshotProvider(nil)
        liveSnapshot = initial
        daemonStatus = nil
        captures = self.captureStore.captures
        signatures = DiagnosticsTriage.liveSignatures(for: initial)
        evidence = DiagnosticsTriage.liveEvidence(for: initial)
        topologyRows = Self.makeTopologyRows(snapshot: initial, daemonStatus: nil, appVersion: appVersion)
        liveSummary = Self.makeLiveSummary(snapshot: initial)
        liveSamples = []
        lastUpdatedAt = initial.capturedAt
        daemonAwaitingStatus = true
        appendLiveSample(snapshot: initial, signatures: signatures)
    }

    func refreshLocalSnapshot() {
        apply(snapshotProvider(daemonStatus))
    }

    func refreshDaemonStatus() async {
        guard !daemonRefreshInFlight else { return }
        daemonRefreshInFlight = true
        isRefreshingDaemon = true
        defer {
            daemonRefreshInFlight = false
            isRefreshingDaemon = false
        }

        let provider = daemonStatusProvider
        let probe = peerSocketProbe
        let now = clock()
        let reusable = lastPeerSocketProbe.flatMap {
            now.timeIntervalSince($0.at) < peerSocketProbeInterval ? $0 : nil
        }
        let (status, probed) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var status = provider()
                var probed: Bool?
                if status.connected, let path = status.peerSocketPath {
                    if let reusable, reusable.path == path {
                        status.peerSocketListening = reusable.listening
                    } else {
                        let listening = probe(path)
                        status.peerSocketListening = listening
                        probed = listening
                    }
                }
                continuation.resume(returning: (status, probed))
            }
        }
        if let probed, let path = status.peerSocketPath {
            lastPeerSocketProbe = (path, now, probed)
        }
        daemonStatus = status
        daemonAwaitingStatus = false
        apply(snapshotProvider(status))
    }

    func setVisible(_ visible: Bool, refreshInterval: TimeInterval = 5) {
        isVisible = visible
        if !visible {
            periodicTask?.cancel()
            periodicTask = nil
            isPeriodicRefreshing = false
            return
        }
        guard periodicTask == nil else { return }
        let interval = max(refreshInterval, 0.1)
        isPeriodicRefreshing = true
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    return
                }
                guard let self, self.isVisible else { return }
                await self.refreshDaemonStatus()
            }
        }
    }

    var elapsedSinceLastUpdate: TimeInterval {
        max(0, clock().timeIntervalSince(lastUpdatedAt))
    }

    var captureSignatures: [DiagnosticsSignature] {
        captures.flatMap { DiagnosticsTriage.signatures(for: $0.snapshot) }
    }

    func safeSnapshotForExport(_ snapshot: DiagnosticsSnapshot? = nil) -> DiagnosticsSnapshot {
        let source = snapshot ?? liveSnapshot
        let redactor = DiagnosticsRedactor(
            seedHosts: source.peerHosts.compactMap { $0.sshTarget }
        )
        return DiagnosticsReport.redactedSnapshot(source, redactor: redactor)
    }

    func redactForCopy(_ text: String) -> String {
        DiagnosticsRedactor(
            seedHosts: liveSnapshot.peerHosts.compactMap { $0.sshTarget }
        ).redact(text)
    }

    func exportText(_ snapshot: DiagnosticsSnapshot? = nil) -> String {
        let source = snapshot ?? liveSnapshot
        let redactor = DiagnosticsRedactor(
            seedHosts: source.peerHosts.compactMap { $0.sshTarget }
        )
        return DiagnosticsReport.build(source, redactor: redactor)
    }

    private func apply(_ snapshot: DiagnosticsSnapshot) {
        liveSnapshot = snapshot
        captures = captureStore.captures
        signatures = DiagnosticsTriage.liveSignatures(for: snapshot)
        evidence = DiagnosticsTriage.liveEvidence(for: snapshot)
        topologyRows = Self.makeTopologyRows(
            snapshot: snapshot, daemonStatus: daemonStatus, appVersion: appVersion
        )
        liveSummary = Self.makeLiveSummary(snapshot: snapshot)
        appendLiveSample(snapshot: snapshot, signatures: signatures)
        lastUpdatedAt = snapshot.capturedAt
    }

    private func appendLiveSample(
        snapshot: DiagnosticsSnapshot,
        signatures: [DiagnosticsSignature]
    ) {
        nextLiveSampleID &+= 1
        liveSamples.append(DiagnosticsLiveSample(
            id: nextLiveSampleID,
            capturedAt: snapshot.capturedAt,
            activityEventCount: snapshot.activityTail.count,
            daemonEventCount: snapshot.daemonLogTail.count,
            problemCount: signatures.count
            , relayBytesDelivered: snapshot.relayPanes.reduce(0) { $0 + $1.bytesDelivered }
            , relayBytesDropped: snapshot.relayPanes.reduce(0) { $0 + $1.bytesDropped }
            , liveRelayCount: snapshot.relayPanes.filter { $0.health == "live" }.count
        ))
        if liveSamples.count > Self.liveSampleLimit {
            liveSamples.removeFirst(liveSamples.count - Self.liveSampleLimit)
        }
    }

    private static func makeLiveSummary(snapshot: DiagnosticsSnapshot) -> DiagnosticsLiveSummary {
        let outputP95 = snapshot.relayPanes.compactMap(\.outputP95Ms).max()
        let inputP95 = snapshot.relayPanes.compactMap(\.inputP95Ms).max()
        return DiagnosticsLiveSummary(
            capturedAt: snapshot.capturedAt,
            source: "existing activity and daemon logs",
            activityEventCount: snapshot.activityTail.count,
            daemonEventCount: snapshot.daemonLogTail.count,
            latestActivityEvent: snapshot.activityTail.last,
            latestDaemonEvent: snapshot.daemonLogTail.last,
            relayPaneCount: snapshot.relayPanes.count,
            liveRelayCount: snapshot.relayPanes.filter { $0.health == "live" }.count,
            reconnectingRelayCount: snapshot.relayPanes.filter { $0.liveness == "reconnecting" }.count,
            relayBytesReceived: snapshot.relayPanes.reduce(0) { $0 + $1.bytesReceived },
            relayBytesDelivered: snapshot.relayPanes.reduce(0) { $0 + $1.bytesDelivered },
            relayBytesDropped: snapshot.relayPanes.reduce(0) { $0 + $1.bytesDropped },
            outputP95Ms: outputP95,
            inputP95Ms: inputP95
        )
    }

    private static func makeTopologyRows(
        snapshot: DiagnosticsSnapshot,
        daemonStatus: TermMeshDaemon.DaemonStatus?,
        appVersion: String?
    ) -> [DiagnosticsTopologyRow] {
        var rows = [DiagnosticsTopologyRow(
            id: "app",
            kind: .app,
            title: "term-mesh app",
            state: .observed,
            detail: "The local application owns the current view.",
            parentID: nil,
            version: versionLabel(appVersion)
        )]

        let daemonState: DiagnosticsTopologyState
        let daemonDetail: String
        if let daemonStatus {
            let controlAnswers = daemonStatus.connected && daemonStatus.socketExists
            if !controlAnswers {
                daemonState = .problem
                daemonDetail = "The daemon status or socket is unavailable."
            } else if daemonStatus.peerSocketListening == false {
                daemonState = .problem
                daemonDetail = "The control socket answers, but the peer socket "
                    + "\(daemonStatus.peerSocketPath ?? "") accepts no connection."
            } else {
                daemonState = .observed
                daemonDetail = "Connected through \(daemonStatus.socketPath)."
                    + (daemonStatus.peerSocketListening == true ? " Peer socket listening." : "")
            }
        } else {
            daemonState = .unknown
            daemonDetail = "Waiting for the first daemon status refresh."
        }
        rows.append(DiagnosticsTopologyRow(
            id: "daemon",
            kind: .daemon,
            title: "term-meshd",
            state: daemonState,
            detail: daemonDetail,
            parentID: "app",
            version: versionLabel(daemonStatus?.version),
            versionDiffers: versionsDiffer(daemonStatus?.version, appVersion)
        ))

        let relayGroups = Dictionary(grouping: snapshot.relayPanes, by: \.hostKey)
        var claimedRelayKeys = Set<String>()
        var savedOnlyCount = 0
        for host in snapshot.peerHosts {
            // Exact endpoint keys only: a host name alone cannot tell
            // `root@box` from `alice@box`, or one port or socket from another.
            // A key two hosts share goes to the first, and a key one host
            // lists from several sources counts once, so a surface row never
            // appears twice.
            let hostKeys = Set(host.endpointKeys.filter {
                !$0.isEmpty && relayGroups[$0] != nil && !claimedRelayKeys.contains($0)
            })
            claimedRelayKeys.formUnion(hostKeys)
            let attachedPanes = hostKeys.sorted().flatMap { relayGroups[$0] ?? [] }
            let hostResources = attachedPanes.compactMap(\.hostResources).first
            if attachedPanes.isEmpty, host.state == "saved", host.projectRecords.isEmpty {
                savedOnlyCount += 1
                continue
            }
            let state: DiagnosticsTopologyState
            if host.state == "failed" {
                // Panes can outlive the host connection that lists the
                // host's workspaces; a live pane must not hide that failure.
                state = .problem
            } else if attachedPanes.contains(where: { $0.health == "live" }) {
                state = .observed
            } else { switch host.state {
            case "connected": state = .observed
            default: state = .unknown
            }}
            let detail: String
            if attachedPanes.isEmpty {
                detail = host.failureReason ?? "Saved host · no live relay pane."
            } else if host.state == "failed" {
                let reason = host.failureReason.flatMap { $0.isEmpty ? nil : $0 }
                detail = relayHostDetail(attachedPanes, resources: hostResources)
                    + " · host connection failed" + (reason.map { ": \($0)" } ?? "")
            } else {
                detail = relayHostDetail(attachedPanes, resources: hostResources)
            }
            let peerID = "peer:\(host.id)"
            let hostVersion = host.servingAppVersion ?? attachedPanes.compactMap(\.hostVersion).first
            rows.append(DiagnosticsTopologyRow(
                id: peerID,
                kind: .peer,
                title: host.displayName,
                state: state,
                detail: detail,
                parentID: "app",
                edgeDetail: hostResources.flatMap(networkEdgeDetail),
                hostID: peerID,
                version: peerVersionLabel(hostVersion, panes: attachedPanes),
                versionDiffers: versionsDiffer(hostVersion, appVersion)
            ))
            appendRelayRows(attachedPanes, hostID: peerID, to: &rows)
            for record in host.projectRecords {
                let projectID = record.projectID.isEmpty ? record.name : record.projectID
                let workspaceID = "workspace:\(host.id):\(projectID)"
                rows.append(DiagnosticsTopologyRow(
                    id: workspaceID,
                    kind: .workspace,
                    title: record.name.isEmpty ? "Unnamed project" : record.name,
                    state: .observed,
                    detail: "Project record on \(host.displayName).",
                    parentID: peerID
                ))
                let leader = leaderTopologyStatus(record.leaderPresence)
                rows.append(DiagnosticsTopologyRow(
                    id: "surface:\(host.id):\(projectID)",
                    kind: .surface,
                    title: leader.title,
                    state: leader.state,
                    detail: leader.detail,
                    parentID: workspaceID
                ))
            }
        }
        for key in relayGroups.keys.sorted() where !claimedRelayKeys.contains(key) {
            guard let panes = relayGroups[key] else { continue }
            let peerID = "relay-peer:\(key)"
            let hostResources = panes.compactMap(\.hostResources).first
            let hostVersion = panes.compactMap(\.hostVersion).first
            rows.append(DiagnosticsTopologyRow(
                id: peerID, kind: .peer, title: panes.first?.hostLabel ?? key,
                state: panes.contains { $0.health == "live" } ? .observed : .problem,
                detail: "\(key) · " + relayHostDetail(panes, resources: hostResources),
                parentID: "app",
                edgeDetail: hostResources.flatMap(networkEdgeDetail),
                hostID: peerID,
                version: peerVersionLabel(hostVersion, panes: panes),
                versionDiffers: versionsDiffer(hostVersion, appVersion)
            ))
            appendRelayRows(panes, hostID: peerID, to: &rows)
        }
        if savedOnlyCount > 0 {
            rows.append(DiagnosticsTopologyRow(
                id: "saved-profiles", kind: .peer, title: "Saved host profiles",
                state: .unknown,
                detail: "\(savedOnlyCount) configured · no live relay in this app",
                parentID: "app"
            ))
        }
        return rows
    }

    private static func appendRelayRows(
        _ panes: [RelayPaneSnapshot], hostID: String,
        to rows: inout [DiagnosticsTopologyRow]
    ) {
        let grouped = Dictionary(grouping: panes) { pane in
            pane.workspaceID ?? "unscoped"
        }
        for key in grouped.keys.sorted() {
            guard let workspacePanes = grouped[key], !workspacePanes.isEmpty else { continue }
            let workspaceID = "relay-workspace:\(hostID):\(key)"
            let workspaceTitle = workspacePanes.compactMap(\.workspaceTitle).first
                ?? "Unscoped surfaces"
            let liveCount = workspacePanes.filter { $0.health == "live" }.count
            rows.append(DiagnosticsTopologyRow(
                id: workspaceID, kind: .workspace, title: workspaceTitle,
                state: liveCount > 0 ? .observed : .unknown,
                detail: "\(workspacePanes.count) surfaces · \(liveCount) live",
                parentID: hostID, hostID: hostID
            ))
            for pane in workspacePanes {
            rows.append(DiagnosticsTopologyRow(
                id: "relay-surface:\(pane.surfaceID)", kind: .surface,
                title: relaySurfaceTitle(pane),
                state: relaySurfaceState(pane),
                detail: relayPaneDetail(pane), parentID: workspaceID, hostID: hostID,
                relayHealth: pane.health, peerSurfaceID: pane.surfaceID
            ))
            }
        }
    }

    /// `v0.301.0` for a semver string, the trimmed text otherwise, nil when empty.
    private static func versionLabel(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        guard PeerDaemonVersion.parseComponents(value) != nil,
              !value.hasPrefix("v"), !value.hasPrefix("V") else { return value }
        return "v\(value)"
    }

    /// Prefixes the relay endpoint's kind when a pane's handshake named it.
    private static func peerVersionLabel(_ raw: String?, panes: [RelayPaneSnapshot]) -> String? {
        guard let version = versionLabel(raw) else { return nil }
        guard let kind = panes.map(\.hostKind).first(where: { $0 == "daemon" || $0 == "app" }) else {
            return version
        }
        return "\(kind) \(version)"
    }

    /// Only a claim when both sides parse; an unparsable version is shown, not judged.
    private static func versionsDiffer(_ version: String?, _ appVersion: String?) -> Bool {
        guard let version, let appVersion,
              let lhs = PeerDaemonVersion.parseComponents(version),
              let rhs = PeerDaemonVersion.parseComponents(appVersion) else { return false }
        return PeerDaemonVersion.compareComponents(lhs, rhs) != .orderedSame
    }

    /// A pane whose view was never mounted is `pending` by design: its relay
    /// helper starts only when the pane enters a window. That is not a fault.
    static func relaySurfaceState(_ pane: RelayPaneSnapshot) -> DiagnosticsTopologyState {
        switch pane.health {
        case "live": return .observed
        case "pending", "starting", "reconnecting": return .unknown
        default: return pane.liveness == "reconnecting" ? .unknown : .problem
        }
    }

    private static func relaySurfaceTitle(_ pane: RelayPaneSnapshot) -> String {
        var parts = [pane.title.isEmpty ? "Untitled surface" : pane.title]
        if let shortID = pane.surfaceShortID, !shortID.isEmpty { parts.append(shortID) }
        if let cwd = pane.workingDirectoryName, !cwd.isEmpty, cwd != pane.title { parts.append(cwd) }
        return parts.joined(separator: " · ")
    }

    static func leaderTopologyStatus(
        _ presence: ProjectRecordSnapshot.LeaderPresence
    ) -> (title: String, state: DiagnosticsTopologyState, detail: String) {
        switch presence {
        case .missing:
            return ("Leader surface", .problem, "The project record has no leader surface.")
        case .inactive:
            return ("Leader inactive", .problem,
                    "The host reports no leader process: it exited, or its surface is gone.")
        case .active:
            return ("Leader", .observed, "The recorded leader process is active.")
        case .unmeasured:
            return ("Leader surface", .unknown,
                    "A leader surface is recorded; leader process liveness was not measured.")
        }
    }

    private static func relayHostDetail(
        _ panes: [RelayPaneSnapshot], resources: PeerHostResourceSnapshot?
    ) -> String {
        let live = panes.filter { $0.health == "live" }.count
        let reconnecting = panes.filter { $0.liveness == "reconnecting" }.count
        let dropped = panes.reduce(0) { $0 + $1.bytesDropped }
        let relayDetail = "\(panes.count) attached · \(live) live · \(reconnecting) reconnecting · \(dropped) B dropped"
        if let resources {
            var resourceDetail = String(
                format: "load %.1f %.1f %.1f",
                resources.load1M, resources.load5M, resources.load15M
            )
            if resources.memoryPercent > 0 {
                resourceDetail += String(format: " · mem %.0f%%", resources.memoryPercent)
            }
            return resourceDetail + " · " + relayDetail
        }
        return relayDetail
    }

    private static func networkEdgeDetail(_ resources: PeerHostResourceSnapshot) -> String? {
        guard resources.netRxBytesPerSec > 0 || resources.netTxBytesPerSec > 0 else { return nil }
        return "host net ↓\(rate(resources.netRxBytesPerSec))/s ↑\(rate(resources.netTxBytesPerSec))/s"
    }

    private static func rate(_ bytesPerSecond: UInt64) -> String {
        let value = Double(bytesPerSecond)
        switch value {
        case 0..<1_000: return "\(bytesPerSecond) B"
        case 1_000..<1_000_000: return String(format: "%.0f KB", value / 1_000)
        case 1_000_000..<1_000_000_000: return String(format: "%.1f MB", value / 1_000_000)
        default: return String(format: "%.1f GB", value / 1_000_000_000)
        }
    }

    private static func relayPaneDetail(_ pane: RelayPaneSnapshot) -> String {
        let delivered = ByteCountFormatter.string(
            fromByteCount: Int64(pane.bytesDelivered), countStyle: .file
        )
        let outputLatency = pane.outputP95Ms.map {
            String(format: " · output p95 %.1f ms", $0)
        } ?? ""
        let inputLatency = pane.inputP95Ms.map {
            String(format: " · input p95 %.1f ms", $0)
        } ?? ""
        return "\(pane.health) · \(delivered) delivered · \(pane.bytesDropped) B dropped"
            + outputLatency + inputLatency
    }
}
