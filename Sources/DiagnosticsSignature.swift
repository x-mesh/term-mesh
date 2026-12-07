import Foundation

/// An issue this build already knows about, with the answer attached.
struct KnownIssue: Equatable {
    let number: Int
    let title: String
    /// What the user can do right now, before any fix ships. Written for
    /// someone who has not read the issue.
    let workaround: String

    var url: URL? {
        URL(string: "https://github.com/\(AboutPanelView.repositorySlug)/issues/\(number)")
    }
}

/// A failure shape recognised in a diagnostics bundle.
///
/// The point is not classification for its own sake. Recognising a shape is
/// what lets the app answer instead of collecting: this project's own history
/// has a case where a maintainer needed SSH access, `nsenter`, and a mount
/// namespace comparison to reach a conclusion that the evidence already
/// contained. Every rule here is one such conclusion, written down once.
struct DiagnosticsSignature: Equatable {
    let id: String
    let summary: String
    let knownIssue: KnownIssue?
}

enum DiagnosticsEvidenceState: String, Equatable {
    case observed
    case problem
    case unknown
}

struct DiagnosticsEvidence: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let state: DiagnosticsEvidenceState
}

/// Matches bundles against known failure shapes.
///
/// Rules are data rather than branches so that adding one is an entry, not a
/// refactor — and so an unrecognised bundle still carries its own evidence
/// forward rather than being dropped on the floor.
enum DiagnosticsTriage {
    struct Rule {
        let id: String
        let summary: String
        let knownIssue: KnownIssue?
        let matches: (DiagnosticsSnapshot) -> Bool
    }

    static func signatures(for snapshot: DiagnosticsSnapshot) -> [DiagnosticsSignature] {
        rules.filter { $0.matches(snapshot) }
            .map { DiagnosticsSignature(id: $0.id, summary: $0.summary, knownIssue: $0.knownIssue) }
    }

    /// The first known issue among the matches, if any. Drives the "you do not
    /// need to file this" panel.
    static func firstKnownIssue(for snapshot: DiagnosticsSnapshot) -> (DiagnosticsSignature, KnownIssue)? {
        for signature in signatures(for: snapshot) {
            if let known = signature.knownIssue { return (signature, known) }
        }
        return nil
    }

    static let rules: [Rule] = [
        privateTmpControlSocket,
        leaderRPCInflightCollision,
    ]

    /// Live evidence only uses facts that are already present in the app
    /// snapshot. Captured health baselines belong to frozen evidence and are
    /// intentionally excluded from this path.
    static func liveEvidence(for snapshot: DiagnosticsSnapshot) -> [DiagnosticsEvidence] {
        var evidence: [DiagnosticsEvidence] = []
        if let daemon = snapshot.daemonStatus {
            evidence.append(DiagnosticsEvidence(
                id: daemon.connected && daemon.socketExists ? "daemon.connected" : "daemon.unavailable",
                title: "Local daemon",
                detail: daemon.connected && daemon.socketExists
                    ? "The daemon answered and its socket exists."
                    : (daemon.connected
                        ? "The daemon answered, but its socket is missing."
                        : "The daemon did not answer the status request."),
                state: daemon.connected && daemon.socketExists ? .observed : .problem
            ))
            if let listening = daemon.peerSocketListening {
                evidence.append(DiagnosticsEvidence(
                    id: listening ? "daemon.peer-socket.listening" : "daemon.peer-socket.unreachable",
                    title: "Daemon peer socket",
                    detail: listening
                        ? "A connection to the daemon's peer socket succeeded."
                        : "A connection to the daemon's peer socket was refused or failed.",
                    state: listening ? .observed : .problem
                ))
            }
        } else {
            evidence.append(DiagnosticsEvidence(
                id: "daemon.unknown",
                title: "Local daemon",
                detail: "No live daemon status is available yet.",
                state: .unknown
            ))
        }

        if snapshot.peerHosts.isEmpty {
            evidence.append(DiagnosticsEvidence(
                id: "peers.empty",
                title: "Peer hosts",
                detail: "No configured peer host is available to inspect.",
                state: .unknown
            ))
        }

        for host in snapshot.peerHosts {
            let isConnected = host.state == "connected"
            let isFailed = host.state == "failed"
            evidence.append(DiagnosticsEvidence(
                id: isConnected ? "peer.\(host.id).connected" : (isFailed ? "peer.\(host.id).failed" : "peer.\(host.id).unknown"),
                title: host.displayName,
                detail: isConnected
                    ? "The peer connection is active."
                    : (isFailed
                        ? (host.failureReason ?? "The peer connection failed.")
                        : "The peer has no current connected or failed result."),
                state: isConnected ? .observed : (isFailed ? .problem : .unknown)
            ))

            for record in host.projectRecords {
                let projectID = record.projectID.isEmpty ? record.name : record.projectID
                evidence.append(DiagnosticsEvidence(
                    id: "project.\(projectID).surface",
                    title: record.name,
                    detail: record.leaderSurfacePresent
                        ? "A leader surface is recorded."
                        : "The project record has no leader surface.",
                    state: record.leaderSurfacePresent ? .observed : .problem
                ))
                evidence.append(DiagnosticsEvidence(
                    id: "project.\(projectID).leader",
                    title: record.name,
                    detail: record.leaderProcessActiveKnown
                        ? (record.leaderProcessActive
                            ? "The recorded leader process is active."
                            : "The recorded leader process is inactive.")
                        : "Leader process liveness was not measured.",
                    state: record.leaderProcessActiveKnown
                        ? (record.leaderProcessActive ? .observed : .problem)
                        : .unknown
                ))
            }
        }
        return evidence
    }

    static func liveSignatures(for snapshot: DiagnosticsSnapshot) -> [DiagnosticsSignature] {
        var signatures: [DiagnosticsSignature] = []
        if let daemon = snapshot.daemonStatus, (!daemon.connected || !daemon.socketExists) {
            signatures.append(DiagnosticsSignature(
                id: "daemon.unavailable",
                summary: "The local daemon is unavailable or its socket is missing.",
                knownIssue: nil
            ))
        } else if let daemon = snapshot.daemonStatus, daemon.peerSocketListening == false {
            signatures.append(DiagnosticsSignature(
                id: "daemon.peer-socket-unreachable",
                summary: "The local daemon answers on its control socket, but its peer socket accepts no connection.",
                knownIssue: nil
            ))
        }
        for host in snapshot.peerHosts where host.state == "failed" {
            signatures.append(DiagnosticsSignature(
                id: "peer.\(host.id).connection-failed",
                summary: host.failureReason.map { "Peer connection failed: \($0)" }
                    ?? "A peer connection failed.",
                knownIssue: nil
            ))
        }
        for host in snapshot.peerHosts {
            for record in host.projectRecords where !record.leaderSurfacePresent {
                signatures.append(DiagnosticsSignature(
                    id: "project.\(record.projectID).surface-missing",
                    summary: "Project \(record.name) has no recorded leader surface.",
                    knownIssue: nil
                ))
            }
        }
        return signatures
    }

    // MARK: - Seeds

    /// A system-scope install puts the control socket in `/tmp`, and the unit
    /// enables `PrivateTmp=true`, so the socket lands in a mount namespace
    /// nothing outside the daemon's own process tree can see. The daemon is
    /// healthy; every observer says it is not.
    ///
    /// All three conditions are required. `PrivateTmp` alone is fine when the
    /// socket lives under `/run`, and a socket under `/tmp` is fine when
    /// `/tmp` is shared — only the combination breaks, which is also why it
    /// took an investigation to see.
    static let privateTmpControlSocket = Rule(
        id: "peer.control-socket.privatetmp",
        summary: "A peer host's control socket is inside the daemon's private /tmp, so nothing outside the daemon can reach it.",
        knownIssue: KnownIssue(
            number: 315,
            title: "Control socket bound inside PrivateTmp on a system-scope Linux install",
            workaround: "Add TERMMESH_DAEMON_UNIX_PATH=/run/term-mesh/term-meshd.sock to the host's peer.env and restart term-meshd. The restart ends every session on that host, so pick the moment."
        ),
        matches: { snapshot in
            snapshot.peerHosts.contains { host in
                guard let health = host.healthBaseline else { return false }
                guard !health.controlPathPresent else { return false }
                guard health.controlPath.hasPrefix("/tmp/") else { return false }
                return isPrivateTmp(health.daemonTmpRoot)
            }
        }
    )

    /// systemd's private-tmp bind mount names the unit it was made for, which
    /// makes this an exact test rather than a guess about `/tmp` in general.
    static func isPrivateTmp(_ mountRoot: String) -> Bool {
        mountRoot.contains("systemd-private") && mountRoot.contains("term-meshd.service")
    }

    /// The CLI retries a failed leader call with the same `request_id` on
    /// purpose, so the viewer can return a cached outcome. Its own deadline is
    /// shorter than the daemon's, so the retry lands while the first attempt
    /// is still parked — and the daemon rejects it as a duplicate. Every
    /// command reports a collision it caused itself.
    static let leaderRPCInflightCollision = Rule(
        id: "peer.leader-rpc.inflight-collision",
        summary: "Leader commands are failing with a duplicate request id — the CLI's retry is colliding with its own first attempt.",
        knownIssue: KnownIssue(
            number: 314,
            title: "Every tm-agent command fails with \"request_id already in flight\"",
            workaround: "Run the command with TERMMESH_RPC_TIMEOUT=20 so the CLI waits longer than the daemon holds the request. Restarting term-meshd is not required and would kill every agent under it."
        ),
        matches: { snapshot in
            snapshot.allText.contains { $0.contains("request_id already in flight") }
        }
    )
}

extension DiagnosticsSnapshot {
    /// Every free-text line a rule might match on, in one place, so a rule
    /// cannot accidentally look at only one of the three sources.
    var allText: [String] {
        activityTail + daemonLogTail + peerHosts.compactMap(\.failureReason)
    }
}
