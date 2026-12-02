import Foundation

enum RelayConnectionDiagnostics {
    static let id = "relay-connection"

    @MainActor
    static func makeProvider(center: DiagnosticCenter) -> SampledDiagnosticProvider {
        SampledDiagnosticProvider(
            id: id,
            title: "Relay Connection",
            symptom: "Remote pane stops updating",
            isImplemented: true,
            recorder: DiagnosticSessionRecorder(id: id),
            sampler: RelayConnectionSampler()
        )
    }

    /// Whether the relay ends at a daemon or at a Mac app, from the session
    /// owner the host's handshake advertised (`Hello.session_host_socket`).
    /// Mirrors `PeerHostEditorView.relayEndpointRole`: a daemon owns its own
    /// sessions ("" or its own socket), while an app names a separate daemon.
    /// `nil` means no handshake has answered yet.
    static func hostKind(sessionOwnerSocket: String?, servingSocket: String?) -> String {
        guard let owner = sessionOwnerSocket else { return "unknown" }
        if owner.isEmpty || owner == servingSocket { return "daemon" }
        return "app"
    }

    /// A host's advertised version as it may appear in a recording: version
    /// characters only, at most 32 of them, else `unknown`. The handshake
    /// field is free text from the remote side.
    static func recordedVersion(_ raw: String?) -> String {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              (1...32).contains(value.count),
              value.unicodeScalars.allSatisfy({ allowedVersionScalars.contains($0) })
        else { return "unknown" }
        return value
    }

    private static let allowedVersionScalars = CharacterSet(
        charactersIn: "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.+-"
    )
}

/// Records per-pane relay counters once per tick. Panes and hosts are written
/// as anonymous ordinals; raw surface IDs and host keys only key the maps.
final class RelayConnectionSampler: DiagnosticSampler {
    typealias SnapshotProvider = @MainActor () -> [RelayPaneSnapshot]
    typealias UptimeClock = () -> UInt64

    private struct PaneState {
        var received: UInt64
        var delivered: UInt64
        var dropped: UInt64
        var chunks: UInt64
        var liveness: String
        var startup: String
        var health: String
        var hostVersion: String
    }

    private static let allowedHostKinds: Set<String> = ["daemon", "app", "unknown"]

    private let snapshotProvider: SnapshotProvider
    private let uptimeNs: UptimeClock
    private var paneOrdinals: [String: Int] = [:]
    private var hostOrdinals: [String: Int] = [:]
    private var previous: [String: PaneState] = [:]

    init(
        snapshotProvider: @escaping SnapshotProvider = { PeerClientCoordinator.shared.diagnosticsPaneSnapshots() },
        uptimeNs: @escaping UptimeClock = { DispatchTime.now().uptimeNanoseconds }
    ) {
        self.snapshotProvider = snapshotProvider
        self.uptimeNs = uptimeNs
    }

    @MainActor
    func reset() {
        paneOrdinals = [:]
        hostOrdinals = [:]
        previous = [:]
    }

    @MainActor
    func sample(now: Date) -> [DiagnosticSampleRecord] {
        let panes = snapshotProvider()
        let nowNs = uptimeNs()
        var records: [DiagnosticSampleRecord] = []
        var seen = Set<String>()
        for pane in panes {
            let key = pane.surfaceID
            guard seen.insert(key).inserted else { continue }
            let name = "p\(ordinal(for: key, in: &paneOrdinals))"
            let host = "h\(ordinal(for: pane.hostKey, in: &hostOrdinals))"
            let current = PaneState(
                received: pane.bytesReceived,
                delivered: pane.bytesDelivered,
                dropped: pane.bytesDropped,
                chunks: pane.chunksReceived,
                liveness: pane.liveness,
                startup: pane.startupState,
                health: pane.health,
                hostVersion: RelayConnectionDiagnostics.recordedVersion(pane.hostVersion)
            )
            var fields: [(key: String, value: String)] = [
                ("pane", name), ("host", host),
                ("liveness", current.liveness),
                ("startup", current.startup),
                ("health", current.health),
            ]
            if let old = previous[key] {
                let counterReset = current.received < old.received
                    || current.delivered < old.delivered
                    || current.dropped < old.dropped
                    || current.chunks < old.chunks
                if counterReset {
                    fields += [("rx_delta", "0"), ("tx_delta", "0"), ("drop_delta", "0"), ("chunk_delta", "0"), ("reset", "1")]
                } else {
                    fields += [
                        ("rx_delta", String(current.received - old.received)),
                        ("tx_delta", String(current.delivered - old.delivered)),
                        ("drop_delta", String(current.dropped - old.dropped)),
                        ("chunk_delta", String(current.chunks - old.chunks)),
                    ]
                }
                for (field, from, to) in [
                    ("liveness", old.liveness, current.liveness),
                    ("startup", old.startup, current.startup),
                    ("health", old.health, current.health),
                    ("host_version", old.hostVersion, current.hostVersion),
                ] where from != to {
                    records.append(DiagnosticSampleRecord("relay.transition", [
                        ("pane", name), ("field", field), ("from", from), ("to", to),
                    ]))
                }
            } else {
                records.append(DiagnosticSampleRecord("relay.appear", [
                    ("pane", name), ("host", host), ("host_version", current.hostVersion),
                ]))
                fields += [("rx_delta", "0"), ("tx_delta", "0"), ("drop_delta", "0"), ("chunk_delta", "0")]
            }
            fields.append(("last_host_byte_age_ms", ageMs(pane.lastHostByteUptimeNs, nowNs: nowNs)))
            fields.append(("host_kind", Self.allowedHostKinds.contains(pane.hostKind) ? pane.hostKind : "unknown"))
            records.append(DiagnosticSampleRecord("relay.sample", fields))
            previous[key] = current
        }
        for key in previous.keys.sorted(by: { (paneOrdinals[$0] ?? 0) < (paneOrdinals[$1] ?? 0) }) where !seen.contains(key) {
            records.append(DiagnosticSampleRecord("relay.gone", [("pane", "p\(paneOrdinals[key] ?? 0)")]))
            previous[key] = nil
        }
        return records
    }

    private func ordinal(for key: String, in map: inout [String: Int]) -> Int {
        if let existing = map[key] { return existing }
        let next = map.count + 1
        map[key] = next
        return next
    }

    private func ageMs(_ lastNs: UInt64?, nowNs: UInt64) -> String {
        guard let lastNs, lastNs != 0 else { return "none" }
        return nowNs >= lastNs ? String((nowNs - lastNs) / 1_000_000) : "0"
    }
}
