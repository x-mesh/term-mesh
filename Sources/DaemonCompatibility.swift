import Foundation
import PeerProto

/// The features this app takes from a term-meshd only once the daemon has
/// them, the first release that has each, and what happens without it.
///
/// A feature is decided by the signal the daemon sends: a `Hello`
/// capability, a `Hello` field, or a `daemon.status` field. Never by
/// comparing versions: a dev build's version is missing or does not parse,
/// and a feature must keep working wherever its signal is present. `since`
/// is the explanation, not the test.
///
/// The list starts at 0.267.0. Capabilities older than that are still checked
/// where they are used and are not listed here. Capabilities that only a Mac
/// host advertises (ports, live presentation, size records) are not daemon
/// features and are not listed either.
enum DaemonCompatibility {
    enum Signal: Equatable {
        /// The host advertised this in `Hello.capabilities`.
        case capability(String)
        /// The host sent a non-empty `Hello.host_instance_id`.
        case hostInstanceID
        /// The local daemon's `daemon.status` carries `image_started_at_ms`.
        case imageStartedAt
        /// The local daemon's `daemon.status` carries `replace_blocker`,
        /// even as `null`.
        case replaceBlocker
    }

    struct Feature: Equatable, Identifiable {
        let id: String
        let signal: Signal
        /// The first daemon release that has it; nil when no release has it yet.
        let since: String?
        /// What the app does with a daemon that lacks it, for the log and
        /// diagnostics.
        let withoutIt: String
    }

    static let inPlaceUpdate = Feature(
        id: "in-place update",
        signal: .imageStartedAt,
        since: nil,
        withoutIt: "an update waits until the daemon's shells end, or a restart ends them"
    )

    static let refusalCause = Feature(
        id: "update refusal cause",
        signal: .replaceBlocker,
        since: nil,
        withoutIt: "a refused in-place update ends at once instead of waiting for its cause to clear"
    )

    /// What the local daemon's `daemon.status` decides.
    static let localFeatures: [Feature] = [inPlaceUpdate, refusalCause]

    /// What a peer host's `Hello` decides, oldest first.
    static let peerFeatures: [Feature] = [
        Feature(
            id: "agent transcript",
            signal: .capability(PeerCapability.surfaceTranscriptV1),
            since: "0.267.0",
            withoutIt: "a remote agent pane cannot show its transcript"
        ),
        Feature(
            id: "durable workspaces",
            signal: .capability(PeerCapability.workspaceDurableV1),
            since: "0.296.1",
            withoutIt: "a mirrored workspace keeps its last pane instead of becoming empty"
        ),
        Feature(
            id: "shell background jobs",
            signal: .capability(PeerCapability.surfaceBackgroundV1),
            since: "0.307.0",
            withoutIt: "a remote pane cannot show its shell's or Claude's background jobs"
        ),
        Feature(
            id: "agent background jobs",
            signal: .capability(PeerCapability.surfaceAgentBackgroundV1),
            since: "0.309.0",
            withoutIt: "a remote codex, cursor or agy pane cannot show its background jobs"
        ),
        Feature(
            id: "host restart detection",
            signal: .hostInstanceID,
            since: "0.311.0",
            withoutIt: "a restored pane trusts its surface id alone and cannot tell a restarted host"
        ),
        Feature(
            id: "terminal env for your shells",
            signal: .capability(PeerCapability.surfaceTerminalEnvV1),
            since: nil,
            withoutIt: "a shell you bring to the host starts without the app's socket, so tm-agent in it cannot reach the app"
        ),
    ]

    static func isAvailable(
        _ feature: Feature,
        capabilities: PeerCapabilities = PeerCapabilities(),
        hostInstanceID: Data = Data(),
        status: TermMeshDaemon.DaemonStatusSnapshot? = nil
    ) -> Bool {
        switch feature.signal {
        case .capability(let capability): return capabilities.has(capability)
        case .hostInstanceID: return !hostInstanceID.isEmpty
        case .imageStartedAt: return status?.imageStartedAtMs != nil
        case .replaceBlocker: return status?.reportsReplaceBlocker == true
        }
    }

    /// The peer features a host's `Hello` leaves out.
    static func unavailable(capabilities: PeerCapabilities, hostInstanceID: Data) -> [Feature] {
        peerFeatures.filter {
            !isAvailable($0, capabilities: capabilities, hostInstanceID: hostInstanceID)
        }
    }

    /// The local features a `daemon.status` answer leaves out. Nothing for a
    /// daemon that did not answer: an unanswered status says nothing.
    static func unavailable(status: TermMeshDaemon.DaemonStatusSnapshot?) -> [Feature] {
        guard let status, status.version != nil || status.pid != nil else { return [] }
        return localFeatures.filter { !isAvailable($0, status: status) }
    }

    /// One line per feature: what it is, from which release, and what the
    /// app does without it.
    static func describe(_ features: [Feature]) -> [String] {
        features.map { feature in
            let since = feature.since.map { "needs daemon \($0) or later" } ?? "needs a daemon newer than any release yet"
            return "\(feature.id) (\(since)): \(feature.withoutIt)"
        }
    }
}
