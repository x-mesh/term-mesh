import Foundation

// Workspace remote retrieval keeps remote execution identity separate from
// the local workspace that happens to display it.

struct RetrievalID<Kind: Sendable>: Hashable, Codable, Sendable, RawRepresentable {
    let rawValue: UUID

    init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

enum RemoteSessionIDKind: Sendable {}
enum RemotePaneIDKind: Sendable {}
enum PaneBindingIDKind: Sendable {}

typealias RemoteSessionID = RetrievalID<RemoteSessionIDKind>
typealias RemotePaneID = RetrievalID<RemotePaneIDKind>
typealias PaneBindingID = RetrievalID<PaneBindingIDKind>

enum RemotePaneLifetime: String, Codable, Sendable {
    case temporary
    case keepAlive
}

enum PaneBindingRole: String, Codable, Sendable {
    case owned
    case linked
}

enum WorkspaceRetrievalPresentation: String, Codable, CaseIterable, Sendable {
    case sidebar
}

struct RemotePaneActivity: Identifiable, Hashable, Sendable {
    let id: UUID
    /// The pane this happened to, when it happened to one.
    ///
    /// Optional because the most useful events do not belong to a pane: a
    /// tunnel coming up, a reconnect giving up, a file copied to a peer. They
    /// also tend to happen BEFORE any pane exists, and requiring one here is
    /// what made them vanish from the drawer entirely.
    let paneID: RemotePaneID?
    let message: String
    let severity: RemoteWorkLogSeverity
    let occurredAt: Date

    init(
        id: UUID = UUID(),
        paneID: RemotePaneID?,
        message: String,
        severity: RemoteWorkLogSeverity = .info,
        occurredAt: Date = Date()
    ) {
        self.id = id
        self.paneID = paneID
        self.message = message
        self.severity = severity
        self.occurredAt = occurredAt
    }
}

struct WorkspaceRemotePaneRecord: Identifiable, Hashable, Sendable {
    let id: RemotePaneID
    let panelID: UUID
    let sessionID: RemoteSessionID
    let hostLabel: String
    let sshTarget: String?
    let title: String
    let remoteRoot: String
    var lifetime: RemotePaneLifetime
    let bindingRole: PaneBindingRole
    var state: RemotePaneLifecycleState
    /// Served by this Mac's own daemon, such as a shell kept running after
    /// quit: a local terminal that travels the relay path, not remote work.
    var isOnThisMac = false
}

enum RemotePaneLifecycleState: String, Codable, Sendable {
    case creating
    case running
    case closed
}

struct RemoteSessionIdentity: Hashable, Codable, Sendable {
    let id: RemoteSessionID
    let peerID: String
    let startedAt: Date

    init(id: RemoteSessionID = RemoteSessionID(), peerID: String, startedAt: Date = Date()) {
        self.id = id
        self.peerID = peerID
        self.startedAt = startedAt
    }
}

struct RemotePaneIdentity: Hashable, Codable, Sendable {
    let id: RemotePaneID
    let sessionID: RemoteSessionID
    let remoteSurfaceID: String
    var lifetime: RemotePaneLifetime
    var state: RemotePaneLifecycleState

    init(
        id: RemotePaneID = RemotePaneID(),
        sessionID: RemoteSessionID,
        remoteSurfaceID: String,
        lifetime: RemotePaneLifetime = .temporary,
        state: RemotePaneLifecycleState = .creating
    ) {
        self.id = id
        self.sessionID = sessionID
        self.remoteSurfaceID = remoteSurfaceID
        self.lifetime = lifetime
        self.state = state
    }
}

struct PaneBinding: Hashable, Codable, Sendable {
    let id: PaneBindingID
    let workspaceID: UUID
    let paneID: RemotePaneID
    let role: PaneBindingRole

    init(
        id: PaneBindingID = PaneBindingID(),
        workspaceID: UUID,
        paneID: RemotePaneID,
        role: PaneBindingRole
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.paneID = paneID
        self.role = role
    }
}

enum RemotePaneLinkDecision: Equatable, Sendable {
    case link
    case promoteToKeepAlive
}

enum RemotePaneSafetyPolicy {
    static func linkDecision(
        lifetime: RemotePaneLifetime,
        sourceWorkspaceID: UUID,
        destinationWorkspaceID: UUID
    ) -> RemotePaneLinkDecision {
        guard sourceWorkspaceID != destinationWorkspaceID else {
            return .link
        }
        return lifetime == .temporary ? .promoteToKeepAlive : .link
    }
}
