import Foundation
import AppKit
import Bonsplit
import Combine
import PeerProto

struct WorkspaceSummary: Identifiable, Equatable {
    let id: Data
    let title: String
    let hostSockPath: String
    /// Id of the host window that owns this workspace. Empty when talking to
    /// a host that predates multi-window enumeration (legacy single-window).
    let windowID: Data
    /// Human-readable window label (window title bar text) for grouping.
    let windowTitle: String
    /// The daemon's protected default workspace — delete is refused on
    /// the host (IsDefault), so the sidebar disables the affordance.
    let isDefault: Bool
    /// Leaf panes in this workspace's layout tree.
    let paneCount: Int
    /// Surfaces (Σ tabs across leaf panes; a leaf always has ≥1).
    let surfaceCount: Int
    /// Leaf panes whose active surface is busy (a foreground command is
    /// running). 0 on hosts that predate the `busy` field.
    let busyCount: Int
    /// Left-to-right pane inventory for the sidebar's expandable detail.
    /// Retains the full remote cwd for project grouping while the visible
    /// pane detail label stays shortened to the final path component.
    let panes: [RemotePaneSummary]
}

/// An agent team running on a peer host. A team is invisible in the layout
/// tree — which pane leads which work is not a fact about how panes are
/// arranged — so this arrives over its own RPC and is the only way to know
/// where a project's leader sits on a machine that is not this one.
struct RemoteTeamSummary: Identifiable, Equatable {
    // The serving GUI and its daemon are independent authorities.
    var isGUILive = false
    var liveWorkspaceID = Data()
    var rosterVerified = true
    var sourceEndpoint: PeerPaneHostKey? = nil
    struct Member: Identifiable, Equatable {
        let name: String
        let agentInstanceID: String
        let cli: String
        let model: String
        let agentType: String
        let color: String
        let workingDirectory: String
        let surfaceID: Data
        let surfaceType: String
        /// Set when the member's pane runs on a third host; see
        /// `TeamMember.host_fingerprint` in peer.proto.
        var hostFingerprint = ""
        var hostDisplayName = ""
        var hostSurfaceID = Data()

        var id: String { agentInstanceID }
    }

    let name: String
    let teamUUID: String
    let workingDirectory: String
    /// Repository root the host resolved for `workingDirectory`, empty when
    /// the team was not created inside one.
    let projectRootPath: String?
    let agentNames: [String]
    let projectID: String
    let leaderSurfaceID: Data
    /// CLI/model recorded by the Project owner for deterministic leader
    /// replacement. Empty on legacy hosts; callers must use an explicit safe
    /// fallback instead of treating the local `adopted` presentation marker as
    /// an executable CLI.
    let leaderCLI: String
    let leaderModel: String
    let members: [Member]
    let presentationRevision: UInt64
    let presentationOwnedByRequester: Bool
    let leaderProcessActive: Bool
    let leaderProcessActiveKnown: Bool
    let delegationState: ProjectDelegationState

    var id: String { (isGUILive ? "gui:" : "") + (teamUUID.isEmpty ? name : teamUUID) }

    var presentationSurfaceIDs: Set<Data> {
        var ids = Set(members.map(\.surfaceID).filter { !$0.isEmpty })
        if !leaderSurfaceID.isEmpty { ids.insert(leaderSurfaceID) }
        return ids
    }

    init(
        name: String,
        teamUUID: String,
        workingDirectory: String,
        projectRootPath: String?,
        agentNames: [String],
        projectID: String = "",
        leaderSurfaceID: Data = Data(),
        leaderCLI: String = "",
        leaderModel: String = "",
        members: [Member] = [],
        presentationRevision: UInt64 = 0,
        presentationOwnedByRequester: Bool = false,
        leaderProcessActive: Bool = false,
        leaderProcessActiveKnown: Bool = false,
        delegationState: ProjectDelegationState = .default
    ) {
        self.name = name
        self.teamUUID = teamUUID
        self.workingDirectory = workingDirectory
        self.projectRootPath = projectRootPath
        self.agentNames = agentNames
        self.projectID = projectID
        self.leaderSurfaceID = leaderSurfaceID
        self.leaderCLI = leaderCLI
        self.leaderModel = leaderModel
        self.members = members
        self.presentationRevision = presentationRevision
        self.presentationOwnedByRequester = presentationOwnedByRequester
        self.leaderProcessActive = leaderProcessActive
        self.leaderProcessActiveKnown = leaderProcessActiveKnown
        self.delegationState = delegationState
    }
}

struct PaletteRemoteShell: Identifiable, Equatable {
    let hostID: String
    let socketPath: String
    let hostInstanceID: Data
    let workspaceID: Data
    let surfaceID: Data
    let title: String
    let hostTitle: String
    let workspaceTitle: String

    var id: String {
        "\(hostID):\(hostInstanceID.base64EncodedString()):\(workspaceID.base64EncodedString()):\(surfaceID.base64EncodedString())"
    }

    static func accepts(_ surface: Termmesh_Peer_V1_SurfaceInfo) -> Bool {
        surface.attachable && surface.surfaceType == "terminal"
    }

    static func rows(for host: HostEntry, isThisMac: Bool) -> [Self] {
        guard host.isConnected, !isThisMac, !host.activeSockPath.isEmpty,
              !host.servingHostInstanceID.isEmpty else { return [] }
        let agentIDs = Set(host.teams.flatMap { team in
            [team.leaderSurfaceID] + team.members.map(\.surfaceID)
        })
        return host.workspaces.flatMap { workspace in
            workspace.panes.compactMap { pane in
                guard !workspace.id.isEmpty, !pane.id.isEmpty, pane.columns > 0, pane.rows > 0,
                      !agentIDs.contains(pane.id) else { return nil }
                return Self(
                    hostID: host.id, socketPath: host.activeSockPath,
                    hostInstanceID: host.servingHostInstanceID, workspaceID: workspace.id,
                    surfaceID: pane.id, title: pane.title, hostTitle: host.displayName,
                    workspaceTitle: workspace.title
                )
            }
        }
    }
}

struct RemotePaneSummary: Identifiable, Equatable {
    let id: Data
    /// Every tab surface in this pane, including the active surface.
    let surfaceIDs: Set<Data>
    let title: String
    let workingDirectoryPath: String?
    let workingDirectoryName: String?
    /// Repository root the host resolved for this pane, when it reported one.
    /// nil on hosts predating the field — project grouping then falls back to
    /// guessing from the cwd.
    let projectRootPath: String?
    let tabCount: Int
    let columns: Int
    let rows: Int
    let isBusy: Bool
}

/// Flatten a peer layout into the compact pane details shown by the sidebar.
/// Pre-order traversal matches the visual left-to-right/top-to-bottom layout.
/// Whether `next` has the same workspaces, panes and tabs as `previous`.
/// Titles, folders, sizes and busy state may differ: a shell's prompt rewrites
/// its title together with its folder on every `cd`.
func workspaceRosterKeepsStructure(
    previous: [WorkspaceSummary]?,
    next: [WorkspaceSummary]
) -> Bool {
    guard let previous, previous.count == next.count else { return false }
    return zip(previous, next).allSatisfy { old, new in
        old.id == new.id
            && old.windowID == new.windowID
            && old.isDefault == new.isDefault
            && old.paneCount == new.paneCount
            && old.surfaceCount == new.surfaceCount
            && old.panes.map(\.surfaceIDs) == new.panes.map(\.surfaceIDs)
    }
}

func peerPaneSummaries(
    _ layout: Termmesh_Peer_V1_WorkspaceLayout?
) -> [RemotePaneSummary] {
    func shortDirectoryName(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        if path == "/" { return "/" }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }

    func walk(_ node: Termmesh_Peer_V1_WorkspaceLayout) -> [RemotePaneSummary] {
        switch node.node {
        case .pane(let pane):
            var surfaceIDs = Set(pane.tabs.map(\.surfaceID).filter { !$0.isEmpty })
            if !pane.surfaceID.isEmpty { surfaceIDs.insert(pane.surfaceID) }
            return [RemotePaneSummary(
                id: pane.surfaceID,
                surfaceIDs: surfaceIDs,
                title: pane.title.isEmpty ? "Shell" : pane.title,
                workingDirectoryPath: pane.cwd.isEmpty ? nil : pane.cwd,
                workingDirectoryName: shortDirectoryName(pane.cwd),
                projectRootPath: pane.projectRoot.isEmpty ? nil : pane.projectRoot,
                tabCount: max(pane.tabs.count, 1),
                columns: Int(pane.cols),
                rows: Int(pane.rows),
                isBusy: pane.busy
            )]
        case .split(let split):
            return walk(split.first) + walk(split.second)
        case .none:
            return []
        }
    }

    guard let layout else { return [] }
    return walk(layout)
}

/// Every terminal surface owned by a peer workspace, including inactive tabs.
/// `WorkspacePane.surfaceID` names only the active tab; deletion and durable
/// ownership cleanup must also account for every entry in `tabs[]`.
func peerSurfaceIDs(
    _ layout: Termmesh_Peer_V1_WorkspaceLayout
) -> Set<Data> {
    func walk(_ node: Termmesh_Peer_V1_WorkspaceLayout) -> Set<Data> {
        switch node.node {
        case .pane(let pane):
            var ids = Set(pane.tabs.map(\.surfaceID).filter { !$0.isEmpty })
            if !pane.surfaceID.isEmpty {
                ids.insert(pane.surfaceID)
            }
            return ids
        case .split(let split):
            return walk(split.first).union(walk(split.second))
        case .none:
            return []
        }
    }
    return walk(layout)
}

/// Fold a peer workspace layout tree into (panes, surfaces, busy panes).
/// The tree comes free with every `ListWorkspaces` roster fetch, so these
/// counts cost nothing beyond a walk — no extra RPC, no host change.
func peerLayoutCounts(
    _ layout: Termmesh_Peer_V1_WorkspaceLayout?
) -> (panes: Int, surfaces: Int, busy: Int) {
    func walk(_ node: Termmesh_Peer_V1_WorkspaceLayout) -> (Int, Int, Int) {
        switch node.node {
        case .pane(let p):
            // tabs includes the active surface, so its count is the pane's
            // surface count; a well-formed leaf never has zero.
            return (1, max(p.tabs.count, 1), p.busy ? 1 : 0)
        case .split(let s):
            let a = walk(s.first)
            let b = walk(s.second)
            return (a.0 + b.0, a.1 + b.1, a.2 + b.2)
        case .none:
            return (0, 0, 0)
        }
    }
    guard let layout else { return (0, 0, 0) }
    let r = walk(layout)
    return (r.0, r.1, r.2)
}

/// Human label for a host window in the peer workspace UI. Uses the window's
/// title when the host supplied one, else a short hex of the window id.
/// Empty id (legacy host) collapses to a bare "Window".
func peerWindowLabel(title: String, id: Data) -> String {
    if !title.isEmpty { return title }
    let hex = id.prefix(3).map { String(format: "%02x", $0) }.joined()
    return hex.isEmpty ? "Window" : "Window \(hex)"
}

/// Group an ordered workspace roster by owning window, preserving the input
/// order of both windows and workspaces. Returns one entry per distinct
/// windowID. Used by the picker/sidebars to render window sections only when
/// the host actually reports more than one window.
func groupWorkspacesByWindow<T>(
    _ items: [T],
    windowID: (T) -> Data,
    windowTitle: (T) -> String
) -> [(windowID: Data, windowTitle: String, items: [T])] {
    var indexByID: [Data: Int] = [:]
    var groups: [(windowID: Data, windowTitle: String, items: [T])] = []
    for item in items {
        let wid = windowID(item)
        if let idx = indexByID[wid] {
            groups[idx].items.append(item)
        } else {
            indexByID[wid] = groups.count
            groups.append((wid, windowTitle(item), [item]))
        }
    }
    return groups
}

struct PeerProjectIdentity: Identifiable, Equatable, Hashable {
    let key: String
    let label: String
    let isUnknown: Bool

    var id: String { key }

    static let unknown = PeerProjectIdentity(
        key: "unknown",
        label: "Unknown Project",
        isUnknown: true
    )
}

/// What the whole sidebar is organised by. This began as a grouping control
/// inside the Peer Hosts section, which is why the stored key still says so —
/// but a control that only regrouped peers while the local sections stayed put
/// read as a global switch and behaved as a local one. The two are now
/// alternative views of everything: Host answers "which machine is this on",
/// Project answers "what is this work part of".
enum SidebarAxis: String, CaseIterable, Identifiable {
    case host
    case project

    var id: String { rawValue }

    var title: String {
        switch self {
        case .host: return "Host"
        case .project: return "Project"
        }
    }

    /// Says what each axis leads with rather than that it "groups", which read
    /// as "the same rows, rearranged" and cost a user the search for a Project
    /// that was one toggle away.
    var accessibilityDescription: String {
        switch self {
        case .host:
            return "List machines, with the projects and workspaces on each"
        case .project:
            return "List projects, with the workspaces that make them up"
        }
    }
}

enum SidebarAxisSettings {
    /// Off pins the sidebar to Host and hides the switch entirely — the
    /// escape hatch from when the Project view was new.
    static let featureFlagKey = "sidebar.peerHosts.groupingControl.enabled"
    /// Deliberately still the old key: the stored values (`host` / `project`)
    /// did not change, and renaming it would silently reset every existing
    /// install to the default for no gain.
    static let selectedAxisKey = "sidebar.peerHosts.groupingMode"
    static let defaultAxis = SidebarAxis.host

    static func axis(from raw: String) -> SidebarAxis {
        SidebarAxis(rawValue: raw) ?? defaultAxis
    }
}

func peerProjectIdentity(for panes: [RemotePaneSummary]) -> PeerProjectIdentity {
    // A reported repo root is an answer, not a guess, so it wins outright.
    // With real roots in hand a majority vote is meaningful: panes in two
    // repos genuinely put the workspace in the one it mostly works on,
    // whereas voting on cwds would be voting on subdirectory names.
    let roots = panes.compactMap(\.projectRootPath)
    if let winner = mostCommonProjectRoot(roots) {
        return projectIdentity(forWorkingDirectories: [winner])
    }
    return projectIdentity(forWorkingDirectories: panes.compactMap(\.workingDirectoryPath))
}

/// The repo root most panes report, ties going to the leftmost pane.
/// nil when no pane reported one (a host predating `project_root`).
private func mostCommonProjectRoot(_ roots: [String]) -> String? {
    var counts: [String: Int] = [:]
    var order: [String] = []
    for root in roots.compactMap(peerNormalizeRemotePath) {
        if counts[root] == nil { order.append(root) }
        counts[root, default: 0] += 1
    }
    guard var best = order.first else { return nil }
    for root in order.dropFirst() where counts[root, default: 0] > counts[best, default: 0] {
        best = root
    }
    return best
}

/// Project identity for a set of working directories, whatever produced them
/// — peer pane cwds off the wire, or a local workspace's panel directories.
/// Both axes must agree on what counts as a project, or the same checkout
/// would group differently depending on which side reported it.
func projectIdentity(forWorkingDirectories rawPaths: [String]) -> PeerProjectIdentity {
    let paths = rawPaths.compactMap(peerNormalizeRemotePath)
    guard !paths.isEmpty else { return .unknown }

    // Panes working in unrelated trees collapse the common ancestor up to a
    // home or a system root, which is NOT a project — a peer shelling in
    // `/root` would otherwise surface a bogus "root" project grouping every
    // one of its workspaces. Refusing to name it leaves the workspace
    // unassigned, which is the honest answer: cwd alone cannot tell us where
    // the project root is (that needs the host's git root — see `docs/`).
    let root = peerCommonProjectPath(paths)
    guard peerPathNamesProject(root),
          let name = root.split(separator: "/").last.map(String.init),
          !name.isEmpty else {
        return .unknown
    }
    // Keyed by folder name, not by absolute path: the same project checked
    // out at `~/work/project/term-mesh` locally and `/root/term-mesh` on a
    // peer is ONE project, and a path key would split it in two.
    return PeerProjectIdentity(
        key: "name:\(name.lowercased())",
        label: name,
        isUnknown: false
    )
}

/// Path prefixes that only ever contain homes or system state, so their
/// direct children name a user or a mount rather than a project.
/// `/root/term-mesh` still qualifies — `root` here IS the home, not a prefix.
private let peerNonProjectPrefixes: Set<String> = [
    "Users", "home", "private", "var", "tmp", "mnt", "media", "Volumes",
]

/// Whether a normalized absolute path's last component can stand for a
/// project. Rejects `/`, any bare top-level directory (`/root`, `/tmp`), and
/// a home directory itself (`/Users/jinwoo`, `/home/ubuntu`).
private func peerPathNamesProject(_ path: String) -> Bool {
    let parts = path.split(separator: "/").map(String.init)
    guard parts.count >= 2 else { return false }
    if parts.count == 2, peerNonProjectPrefixes.contains(parts[0]) { return false }
    return true
}

private func peerNormalizeRemotePath(_ path: String) -> String? {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let unified = trimmed.replacingOccurrences(of: "\\", with: "/")
    let parts = unified
        .split(separator: "/", omittingEmptySubsequences: true)
        .map(String.init)
        .filter { $0 != "." }
    guard !parts.isEmpty else { return "/" }
    return "/" + parts.joined(separator: "/")
}

private func peerCommonProjectPath(_ paths: [String]) -> String {
    guard var common = paths.first?.split(separator: "/").map(String.init) else { return "/" }
    for path in paths.dropFirst() {
        let parts = path.split(separator: "/").map(String.init)
        common = Array(zip(common, parts).prefix { $0 == $1 }.map { $0.0 })
        if common.isEmpty { return "/" }
    }
    return "/" + common.joined(separator: "/")
}

/// Sidebar-visible lifecycle of a host entry. `saved` covers both a
/// never-connected profile and a disconnected one; `failed` carries the
/// short reason shown inline (row icon + tooltip — never an NSAlert,
/// which would activate the app and violate the socket focus policy).
enum HostConnectionState: Equatable {
    case saved
    case connecting
    case connected
    case failed(String)
}

/// Immutable identity of the SSH endpoint whose handshake authenticated
/// launch metadata. `remoteSocket` is the profile's configured value (empty
/// means auto-detect), not the mutable resolved-socket cache.
struct PeerHostEndpointProvenance: Equatable, Sendable {
    let sshTarget: String
    let port: Int?
    let identityFile: String?
    let remoteSocket: String
}

/// Capabilities proven by the exact authenticated endpoint that owns team
/// processes. Never substitute the serving peer's Hello for this snapshot:
/// a GUI peer can redirect team work to a separate daemon.
struct TeamHostCapabilitySnapshot: Equatable, Sendable {
    let endpoint: PeerPaneHostKey
    let appVersion: String?
    private let peerOwnedAgentHosting: Bool
    private let remoteTeamRoute: Bool
    /// True only when this exact authenticated endpoint advertised
    /// `surface.foreground.v1`. Project lifecycle E2E uses this instead of
    /// discovering much later that a stale daemon cannot distinguish a live
    /// leader process from an idle shell.
    let supportsAuthoritativeLeaderLiveness: Bool
    let looksLikeGUIPeerHost: Bool
    let redirectedFromServingEndpoint: Bool

    var supportsDurableRemoteCreation: Bool {
        peerOwnedAgentHosting && remoteTeamRoute
    }
    var lacksRemoteTeamRoute: Bool { !remoteTeamRoute }

    init(
        endpoint: PeerPaneHostKey,
        appVersion: String?,
        supportsPeerOwnedAgentHosting: Bool,
        supportsRemoteTeamRoute: Bool,
        supportsAuthoritativeLeaderLiveness: Bool = false,
        looksLikeGUIPeerHost: Bool,
        redirectedFromServingEndpoint: Bool
    ) {
        self.endpoint = endpoint
        self.appVersion = appVersion
        self.peerOwnedAgentHosting = supportsPeerOwnedAgentHosting
        self.remoteTeamRoute = supportsRemoteTeamRoute
        self.supportsAuthoritativeLeaderLiveness = supportsAuthoritativeLeaderLiveness
        self.looksLikeGUIPeerHost = looksLikeGUIPeerHost
        self.redirectedFromServingEndpoint = redirectedFromServingEndpoint
    }

    var peerOwnedAgentIssue: TeamHostCapabilityIssue? {
        guard !supportsDurableRemoteCreation else { return nil }
        return looksLikeGUIPeerHost && !redirectedFromServingEndpoint
            ? .guiHostNoSessionOwner : .daemonTooOld
    }
}

enum TeamHostCapabilityIssue: Equatable, Sendable {
    case daemonTooOld
    case guiHostNoSessionOwner
}

enum TeamHostReadiness: Equatable, Sendable {
    case unresolved
    case probing(PeerPaneHostKey)
    case ready(TeamHostCapabilitySnapshot)
    case unreachable(PeerPaneHostKey)

    var snapshot: TeamHostCapabilitySnapshot? {
        guard case .ready(let snapshot) = self else { return nil }
        return snapshot
    }

    var endpoint: PeerPaneHostKey? {
        switch self {
        case .unresolved: return nil
        case .probing(let endpoint), .unreachable(let endpoint): return endpoint
        case .ready(let snapshot): return snapshot.endpoint
        }
    }
}

enum InitialSessionOwnerRoute: Equatable, Sendable {
    case resolved(String)
    case discoverInBackground
}

/// Interpret the serving handshake without waiting. Workspace listing uses
/// the same connection immediately; only a GUI host whose sibling daemon has
/// not advertised yet enters the independent retry task.
nonisolated func initialSessionOwnerRoute(
    ownsItsOwnSessions: Bool,
    advertisedSocket: String
) -> InitialSessionOwnerRoute {
    if ownsItsOwnSessions { return .resolved("") }
    return advertisedSocket.isEmpty
        ? .discoverInBackground
        : .resolved(advertisedSocket)
}

nonisolated func acceptingTeamHostSnapshot(
    current: TeamHostReadiness,
    expectedEndpoint: PeerPaneHostKey?,
    servingPathMatches: Bool,
    snapshot: TeamHostCapabilitySnapshot
) -> TeamHostReadiness {
    guard servingPathMatches, expectedEndpoint == snapshot.endpoint else { return current }
    return .ready(snapshot)
}

enum HostConnectionPhase: Equatable {
    case discoveringSocket
    case openingTunnel
    case authenticating
    case loadingWorkspaces

    var label: String {
        switch self {
        case .discoveringSocket: return "Finding peer socket"
        case .openingTunnel: return "Opening SSH tunnel"
        case .authenticating: return "Authenticating peer"
        case .loadingWorkspaces: return "Reading workspaces"
        }
    }
}

struct HostEntry: Identifiable, Equatable {
    var guiRosterVerified = false
    var daemonRosterVerified = false
    let id: String         // stable dedup key (stableKey)
    var displayName: String
    var connectionState: HostConnectionState
    var connectionPhase: HostConnectionPhase? = nil
    var connectionStartedAt: Date? = nil
    var workspaces: [WorkspaceSummary]
    /// Agent teams the host reported, empty on hosts predating
    /// `team.roster.v1` or running none.
    var teams: [RemoteTeamSummary] = []
    /// The most-recently-used ephemeral sock path. Updated on each reconnect so
    /// that fetchWorkspaces always connects over the current live tunnel.
    var activeSockPath: String
    /// SSH reach info when this host was opened over an `ssh -L` tunnel.
    /// Present → sidebar pane/mirror opens derive an `.ssh` spec that leases
    /// its own tunnel (surviving the origin relay closing + reconnects);
    /// nil → direct-socket host that rides the shared live socket.
    var sshTarget: String?
    var remoteSockPath: String?
    /// Optional auth parameters from the backing profile.
    var sshPort: Int?
    var identityFile: String?
    /// Backing saved profile, when this entry derives from one.
    var profileID: UUID?
    var colorHex: String?
    var symbolName: String?
    /// Cached from the one-shot session's handshake capabilities each time
    /// `fetchWorkspaces` reconnects. nil = not yet known (or host never
    /// connected); false = host build predates workspace CRUD. Sidebar
    /// CRUD menu items gate on `== true` rather than treating nil as
    /// permissive, so a stale/unknown host defaults to disabled.
    var supportsWorkspaceLifecycle: Bool?
    /// Version advertised by the process that completed the current peer
    /// handshake. This is the serving version, not whichever binary an SSH
    /// login shell happens to resolve, so creation UI can explain capability
    /// fallback before launching work on the host.
    var servingAppVersion: String? = nil
    var servingHostInstanceID = Data()
    /// Remote path this host names as the owner of sessions that outlive it
    /// (`Hello.session_host_socket`).
    ///
    /// A Mac serving peers from the app publishes its term-meshd here: its
    /// own peer server strips `surface.agent.v1` and
    /// `project.presentation.v1` because a GUI process implements neither, so
    /// team work addressed to it can only fall back.
    ///
    /// Three states, and the third is why this is optional. `nil` = no
    /// authenticated handshake has answered yet; `""` = answered, the host owns
    /// its own sessions; a path = answered, team work belongs there. Collapsing
    /// the first two loses a reconnect: `connectionState` and `activeSockPath`
    /// are set synchronously when the lease is acquired, while this only lands
    /// after `fetchWorkspaces` completes — so for that window a redirecting
    /// host reads as a non-redirecting one, and team work aimed at surfaces
    /// living on its daemon would be addressed to the GUI socket instead. Same
    /// hazard `hostCLIBinDirsResolved` exists for, same shape of answer.
    ///
    /// Live-session state, like the capability flags above — cleared with the
    /// socket, never persisted.
    var sessionHostRemoteSockPath: String?
    /// Route and capabilities from one endpoint generation. UI preflight and
    /// runtime factory selection both consume this instead of the serving
    /// endpoint's raw capability flags.
    var teamHostReadiness: TeamHostReadiness = .unresolved
    /// Authenticated host CLI directories. Live-session cache only: never
    /// written to PeerHostProfile/UserDefaults and cleared with the socket.
    var hostCLIBinDirs: [String] = []
    /// True once `hostCLIBinDirs` reflects the current connection's own
    /// handshake (set alongside it in `fetchWorkspaces`), false while a
    /// fresh connection is still in flight. `connectionState` flips to
    /// `.connected` synchronously (lease acquired), but the authenticated
    /// bin dirs only land after a second async round trip — a launch that
    /// gates on `isConnected` alone can race that gap and start a remote
    /// CLI with an empty PATH addition. `isLaunchable` closes it.
    var hostCLIBinDirsResolved: Bool = false
    /// Profile route currently configured for this row. Kept separate from
    /// mutable display/connection fields so profile sync cannot relabel an
    /// earlier handshake as belonging to a newly edited endpoint.
    var configuredEndpoint: PeerHostEndpointProvenance?
    /// Exact endpoint tuple captured before the handshake that supplied
    /// `hostCLIBinDirs`. Nil means the metadata is pending or invalid.
    var hostCLIBinDirsProvenance: PeerHostEndpointProvenance?
    /// Whether a full re-read of this host is running right now.
    ///
    /// It lives on the entry rather than beside the task that owns it because
    /// the sidebar row is `Equatable` over exactly this value: a flag kept
    /// anywhere else changes without the row ever being asked to redraw, and
    /// the control reads as dead while the work it started is under way.
    var isRefreshing: Bool = false
    /// When a roster read last confirmed `teams`, and why the most recent
    /// attempt did not.
    ///
    /// A failed read deliberately keeps the previous roster, so that one
    /// transient error does not blank the Projects a user is looking at. The
    /// cost is that a frozen roster is indistinguishable from a current one —
    /// which is how a Project deleted on its host went on blocking its own
    /// name, from a host still reading `connected`, for the rest of a session.
    /// These two make the difference visible instead.
    var teamsConfirmedAt: Date?
    var lastRosterFailure: String?

    var isConnected: Bool { connectionState == .connected }

    /// Whether `teams` describes the host now, rather than whenever it was
    /// last reachable. Callers that would *block* the user on a roster entry
    /// must consult this: refusing on unverifiable state is worse than
    /// letting the host refuse for itself.
    var teamRosterIsVerified: Bool {
        isConnected && teamsConfirmedAt != nil && lastRosterFailure == nil
    }
    var servingVersionDisplay: String? {
        guard let raw = servingAppVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        guard PeerDaemonVersion.parseComponents(raw) != nil else { return raw }
        return raw.hasPrefix("v") || raw.hasPrefix("V") ? raw : "v\(raw)"
    }

    /// Compact label shared by project/team placement pickers. It names the
    /// process actually serving the peer connection, which can differ from an
    /// updated app bundle that has not been restarted yet.
    var versionedDisplayName: String {
        guard let version = servingVersionDisplay else { return displayName }
        return "\(displayName) · \(version)"
    }

    /// Use this instead of `isConnected` before starting any remote CLI
    /// process (leader/agent attach, CLI availability probes) — those
    /// consume `hostCLIBinDirs` and must not race its resolution.
    var isLaunchable: Bool {
        isConnected
            && hostCLIBinDirsResolved
            && hostCLIBinDirsProvenance != nil
            && hostCLIBinDirsProvenance == configuredEndpoint
    }

    mutating func applyConfiguredEndpoint(_ endpoint: PeerHostEndpointProvenance) {
        let changed = configuredEndpoint != endpoint
        if changed {
            clearAuthenticatedHostCLIBinDirs()
            clearServingMetadata()
        }
        configuredEndpoint = endpoint
        sshTarget = endpoint.sshTarget
        sshPort = endpoint.port
        identityFile = endpoint.identityFile
        // A route edit invalidates the previous resolved-socket cache too.
        // For an unchanged auto-detect route, preserve the live resolution.
        if changed || !endpoint.remoteSocket.isEmpty || remoteSockPath == nil {
            remoteSockPath = endpoint.remoteSocket.isEmpty ? nil : endpoint.remoteSocket
        }
    }

    mutating func acceptAuthenticatedHostCLIBinDirs(
        _ dirs: [String],
        provenance: PeerHostEndpointProvenance
    ) -> Bool {
        guard configuredEndpoint == provenance else {
            clearAuthenticatedHostCLIBinDirs()
            return false
        }
        hostCLIBinDirs = dirs
        hostCLIBinDirsResolved = true
        hostCLIBinDirsProvenance = provenance
        return true
    }

    mutating func clearAuthenticatedHostCLIBinDirs() {
        hostCLIBinDirs = []
        hostCLIBinDirsResolved = false
        hostCLIBinDirsProvenance = nil
    }

    mutating func clearServingMetadata() {
        connectionPhase = nil
        connectionStartedAt = nil
        supportsWorkspaceLifecycle = nil
        servingAppVersion = nil
        servingHostInstanceID = Data()
        sessionHostRemoteSockPath = nil
        teamHostReadiness = .unresolved
    }

    /// Detach profile-owned configuration without letting a still-live
    /// connection retain launch authority from the profile's old route. This
    /// is required when an sshTarget edit moves the profile to a new stable
    /// dictionary key: the old row can remain visible until its connection
    /// closes, but it is metadata-pending and cannot launch remote tools.
    mutating func detachProfileConfiguration() {
        profileID = nil
        colorHex = nil
        symbolName = nil
        configuredEndpoint = nil
        clearAuthenticatedHostCLIBinDirs()
        clearServingMetadata()
    }

    /// Host spec for opening a pane/mirror from this entry. Prefers an owned
    /// `.ssh` tunnel when both SSH fields are known; otherwise falls back to
    /// `.direct` on the live local socket (legacy Phase-1 behavior).
    var paneHostSpec: PeerPaneHostSpec {
        if let sshTarget, !sshTarget.isEmpty,
           let remoteSockPath, !remoteSockPath.isEmpty {
            return .ssh(
                target: sshTarget,
                remoteSockPath: remoteSockPath,
                port: sshPort,
                identityFile: identityFile
            )
        }
        return .direct(sockPath: activeSockPath)
    }

    /// Host spec for team work: leader panes, agent surfaces, the project
    /// manifest, and their cleanup.
    ///
    /// Identical to `paneHostSpec` except on a host that named a separate
    /// session owner, where it points at that owner instead. Ordinary
    /// terminal panes and workspace mirroring keep using `paneHostSpec`,
    /// because what the two endpoints publish is not the same thing: a GUI
    /// host publishes its own windows, its daemon publishes the sessions it
    /// holds. Moving only team work keeps the visible workspace list exactly
    /// as it was while giving agents a host that can actually own them.
    ///
    /// One spec for all of team work, not one per member, is the point:
    /// `hostKey` embeds the remote socket path, and
    /// `remoteManifestCoversEveryAgent` refuses a manifest whose members do
    /// not share the leader's key. Splitting leader and agents across the two
    /// sockets would trade the old failure for a subtler one.
    ///
    /// Falls back whenever the redirect cannot be expressed — a direct
    /// (non-SSH) host has no second path to tunnel to.
    ///
    /// **nil while the route is unresolved, and that is the whole reason this
    /// is optional.** A non-optional version returned `paneHostSpec` in that
    /// window, which reads as "no redirect" and is the GUI socket — the one
    /// endpoint that owns none of this team's surfaces. Every caller then
    /// leased and ensured there, reintroducing the defect this type was added
    /// to fix, for the round trip between a reconnect and its handshake.
    /// Optional makes the compiler ask each of them what to do instead.
    var teamHostSpec: PeerPaneHostSpec? {
        guard teamRouteResolved else { return nil }
        guard let sessionHostRemoteSockPath, !sessionHostRemoteSockPath.isEmpty,
              let sshTarget, !sshTarget.isEmpty
        else { return paneHostSpec }
        return .ssh(
            target: sshTarget,
            remoteSockPath: sessionHostRemoteSockPath,
            port: sshPort,
            identityFile: identityFile
        )
    }

    /// Whether an authenticated handshake has said where team work belongs.
    ///
    /// Team callers must gate on this and not on `isConnected`: the connection
    /// is live a round trip before the answer is, and during that window
    /// "no redirect recorded" is indistinguishable from "no redirect exists".
    var teamRouteResolved: Bool { sessionHostRemoteSockPath != nil }

    /// Whether team work is being redirected away from the serving socket.
    /// Callers that cannot reuse `activeSockPath` for team RPCs check this
    /// rather than re-deriving the comparison.
    ///
    /// False while unresolved — ask `teamRouteResolved` to tell that apart from
    /// a host that genuinely owns its own sessions.
    var redirectsTeamWorkToSessionHost: Bool {
        guard let teamHostSpec else { return false }
        return teamHostSpec.hostKey != paneHostSpec.hostKey
    }
}

/// Registered host key → host key fingerprint seen on the last connection.
struct MeshHostFingerprints: Equatable {
    static let defaultsKey = "meshHostKeyFingerprints"
    private(set) var byHost: [String: String]
    /// The latest handshake order whose key is being fingerprinted for each
    /// host, so a slower lookup for an older key cannot land after a newer one.
    private var newestSeen: [String: UInt64] = [:]

    init(_ byHost: [String: String]) {
        self.byHost = byHost.filter { PeerMeshHostPrincipal(fingerprint: $0.value) != nil }
    }

    /// Starts recording a key seen at `sequence`; false when a key seen at
    /// the same time or later already started.
    mutating func begin(forHost key: String, sequence: UInt64) -> Bool {
        guard sequence > newestSeen[key, default: 0] else { return false }
        newestSeen[key] = sequence
        return true
    }

    /// Records a fingerprint for the key `begin` accepted at `sequence`; true
    /// when that changed what is stored.
    mutating func record(_ fingerprint: String, forHost key: String, sequence: UInt64) -> Bool {
        guard newestSeen[key] == sequence, PeerMeshHostPrincipal(fingerprint: fingerprint) != nil,
              byHost[key] != fingerprint
        else { return false }
        byHost[key] = fingerprint
        return true
    }

    /// The first host, in key order, with `fingerprint` that `routable` accepts.
    func host(for fingerprint: String, routable: (String) -> Bool) -> String? {
        byHost.filter { $0.value == fingerprint }.keys.sorted().first(where: routable)
    }
}

@MainActor
final class RemoteHostStore: ObservableObject {
    static let shared = RemoteHostStore()

    /// Returns readiness metadata only when the exact endpoint tuple being
    /// probed already backs a live, authenticated connection for this
    /// profile. Matching on `profileID` alone is not enough: sshTarget,
    /// port, identityFile, and the pinned remote socket are all
    /// independently editable in the host editor sheet, so a profile can
    /// keep its id while pointing at a different machine entirely — and
    /// target-only matching (the previous behavior) can then leak a stale
    /// connection's authenticated CLI directories onto an endpoint that
    /// connection never actually reached. An empty `remoteSocket` means
    /// "auto-detect" and is compatible with whatever socket the live
    /// connection resolved, since that field genuinely hasn't changed.
    nonisolated static func hostCLIBinDirs(
        forProfileID profileID: UUID,
        sshTarget: String,
        port: Int?,
        identityFile: String?,
        remoteSocket: String,
        in hosts: [HostEntry]
    ) -> [String] {
        let requested = PeerHostEndpointProvenance(
            sshTarget: sshTarget, port: port, identityFile: identityFile,
            remoteSocket: remoteSocket
        )
        return hosts.first {
            $0.profileID == profileID
                && $0.isLaunchable
                && $0.hostCLIBinDirsProvenance == requested
        }?.hostCLIBinDirs ?? []
    }

    nonisolated static func selectableLaunchHosts(in hosts: [HostEntry]) -> [HostEntry] {
        hosts.filter { $0.isLaunchable && !(($0.sshTarget ?? "").isEmpty) }
    }

    /// Whether the viewer may take the agent-surface path against this host
    /// connection at all. Check it BEFORE opening or ensuring an agent
    /// surface (`SurfaceInfo.surface_type == "agent"` /
    /// `EnsureSurfaceRequest.kind = "agent"`), passing the connection's
    /// negotiated `hostCapabilities` (`conn.hostCapabilities`, the same
    /// value the workspace-lifecycle and roster gates below read). A host
    /// that did not advertise `surface.agent.v1` in its Hello is an older
    /// daemon that cannot own a `tm-agent-bridge` child: the agent path is
    /// not issued against it, and the existing terminal path is left
    /// exactly as it was.
    ///
    /// For listing-driven paths this is deliberate defensive duplication:
    /// an old daemon never reports `surface_type == "agent"` in the first
    /// place, and a Phase 1 daemon enforces its own half of the gate by
    /// demoting agent surfaces to `attachable = false` (and rejecting
    /// attach) for clients that did not advertise the capability. The
    /// primary consumer is the request the viewer originates on its own —
    /// `EnsureSurfaceRequest.kind = "agent"` (Phase 3, the team
    /// orchestrator's remote agent factory) — where no host-side listing
    /// has filtered anything before the request leaves this machine.
    nonisolated static func hostSupportsAgentSurfaces(
        _ hostCapabilities: PeerCapabilities
    ) -> Bool {
        hostCapabilities.has(PeerCapability.surfaceAgentV1)
    }

    /// Creating a new peer-owned agent has a stronger contract than merely
    /// viewing an existing agent surface: its environment must arrive intact
    /// and its authoritative exit must close the AgentSession. Missing any
    /// one capability selects the established terminal fallback.
    nonisolated static func hostSupportsPeerOwnedAgentFactory(
        _ hostCapabilities: PeerCapabilities
    ) -> Bool {
        hostCapabilities.has(PeerCapability.surfaceAgentV1)
            && hostCapabilities.has(PeerCapability.surfaceExitV1)
            && hostCapabilities.has(PeerCapability.surfaceEnsureEnvV1)
            && hostCapabilities.has(PeerCapability.teamRouteFileV1)
    }

    nonisolated static func looksLikeGUIPeerHost(
        _ capabilities: PeerCapabilities
    ) -> Bool {
        !capabilities.has(PeerCapability.surfaceAgentV1)
            && !capabilities.has(PeerCapability.projectPresentationV1)
            && capabilities.has(PeerCapability.surfaceEnsureEnvV1)
            && capabilities.has(PeerCapability.surfaceExitV1)
    }

    nonisolated static func teamHostCapabilitySnapshot(
        endpoint: PeerPaneHostKey,
        capabilities: PeerCapabilities,
        appVersion: String?,
        redirectedFromServingEndpoint: Bool
    ) -> TeamHostCapabilitySnapshot {
        TeamHostCapabilitySnapshot(
            endpoint: endpoint,
            appVersion: appVersion,
            supportsPeerOwnedAgentHosting: hostSupportsPeerOwnedAgentFactory(capabilities),
            supportsRemoteTeamRoute: capabilities.has(PeerCapability.teamLeaderV1),
            supportsAuthoritativeLeaderLiveness: capabilities.has(
                PeerCapability.surfaceForegroundV1
            ),
            looksLikeGUIPeerHost: looksLikeGUIPeerHost(capabilities),
            redirectedFromServingEndpoint: redirectedFromServingEndpoint
        )
    }

    /// Fired after a successful sidebar connect so the mounted host
    /// group force-expands (its fold state is view-local @State).
    struct ExpandSignal: Equatable {
        var key: String = ""
        var generation: Int = 0
    }

    @Published private(set) var hosts: [String: HostEntry] = [:]

    /// The host key fingerprint each registered host showed when this app
    /// last connected to it, kept across launches. A mesh recipient uses it
    /// to find its own route back to a verified sender
    /// (`docs/mesh-reply-grant.md` 9.5).
    private(set) var meshHostFingerprints = MeshHostFingerprints(
        UserDefaults.standard.dictionary(forKey: MeshHostFingerprints.defaultsKey) as? [String: String] ?? [:]
    )

    /// Records the fingerprint of a host key a handshake saw at `sequence`
    /// (`PeerRelayConnection.meshHostKeySequence`). Of two overlapping
    /// connections, the one that saw its key later wins.
    @discardableResult
    func recordMeshHostKey(
        _ publicKey: Data, sequence: UInt64, forHost key: String,
        fingerprint: @escaping (Data) async -> String? = { await MeshHostProofDaemon.fingerprint(publicKey: $0) },
        defaults: UserDefaults = .standard
    ) -> Task<Void, Never>? {
        guard meshHostFingerprints.begin(forHost: key, sequence: sequence) else { return nil }
        return Task { @MainActor in
            guard let fingerprint = await fingerprint(publicKey),
                  self.meshHostFingerprints.record(fingerprint, forHost: key, sequence: sequence)
            else { return }
            defaults.set(self.meshHostFingerprints.byHost, forKey: MeshHostFingerprints.defaultsKey)
        }
    }

    private(set) var machineKeys = PeerHostMachineKeys(
        stored: UserDefaults.standard.dictionary(forKey: PeerHostMachineKeys.defaultsKey) as? [String: String] ?? [:]
    )

    func recordMachineKey(_ key: Data, forHost host: String, defaults: UserDefaults = .standard) {
        guard machineKeys.record(key, forHost: host) else { return }
        objectWillChange.send()
        defaults.set(machineKeys.stored, forKey: PeerHostMachineKeys.defaultsKey)
    }

    /// The hosts a relay pane's origin may resolve to: only those this Mac
    /// reaches over SSH with its own route.
    var paneOriginCandidates: [PaneOriginCandidate] {
        hosts.compactMap { key, host in
            guard let target = host.sshTarget, !target.isEmpty else { return nil }
            var sockets: [String] = []
            for socket in [host.remoteSockPath, host.sessionHostRemoteSockPath] {
                guard let socket, socket.hasPrefix("/"), !sockets.contains(socket) else { continue }
                sockets.append(socket)
            }
            return PaneOriginCandidate(
                hostID: key,
                label: host.displayName,
                machineKey: machineKeys.byHost[key],
                sshTarget: target,
                sshPort: host.sshPort,
                identityFile: host.identityFile,
                ownSockets: sockets
            )
        }
    }

    /// The registered host this app can open a team route to whose key has
    /// `fingerprint`, or nil.
    func meshRouteHostKey(forFingerprint fingerprint: String) -> String? {
        meshHostFingerprints.host(for: fingerprint) { self.hosts[$0]?.teamHostSpec != nil }
    }
    @Published private(set) var expandSignal = ExpandSignal()
    private var workspaceRosterGenerations: [String: UInt64] = [:]

    struct WorkspaceRosterCheckpoint: Equatable {
        let hostID: String
        let activeSockPath: String
        let generation: UInt64
    }

    /// Sidebar order of each host's workspaces, by host id.
    @Published private(set) var workspaceOrders = SidebarLayoutSettings.hostWorkspaceOrders()

    func moveWorkspace(_ id: Data, to edge: SidebarDropEdge, of target: Data, hostID: String) {
        guard let host = hosts[hostID] else { return }
        let groups = PeerWorkspaceOrder.groups(host.workspaces, saved: workspaceOrders[hostID] ?? [])
            .map { $0.items.map(\.id) }
        let moved = groups.map { PeerWorkspaceOrder.moving(id, to: edge, of: target, in: $0) }
        guard moved.contains(where: { $0 != nil }) else { return }
        workspaceOrders[hostID] = zip(moved, groups).flatMap { $0 ?? $1 }
        SidebarLayoutSettings.setHostWorkspaceOrders(workspaceOrders)
    }

    private func replaceWorkspaceRoster(_ workspaces: [WorkspaceSummary], for key: String) {
        guard hosts[key] != nil else { return }
        hosts[key]?.workspaces = workspaces
        workspaceRosterGenerations[key, default: 0] &+= 1
    }

    func peerShellCleanupCheckpoint(
        hostID: String, expectedSockPath: String
    ) -> WorkspaceRosterCheckpoint? {
        guard let host = hosts[hostID],
              host.activeSockPath == expectedSockPath,
              host.isConnected
        else { return nil }
        return WorkspaceRosterCheckpoint(
            hostID: hostID, activeSockPath: expectedSockPath,
            generation: workspaceRosterGenerations[hostID, default: 0]
        )
    }

    /// Drop only stale presentation rows whose exact surfaces the serving
    /// endpoint authoritatively reported absent. A roster push or reconnect
    /// after the checkpoint wins; its newer snapshot must never be edited.
    @discardableResult
    func removeAuthoritativelyAbsentPeerShells(
        _ surfaceIDs: Set<Data>, checkpoint: WorkspaceRosterCheckpoint
    ) -> Bool {
        guard !surfaceIDs.isEmpty,
              let host = hosts[checkpoint.hostID],
              host.activeSockPath == checkpoint.activeSockPath,
              workspaceRosterGenerations[checkpoint.hostID, default: 0] == checkpoint.generation
        else { return false }
        let updated = Self.removingPeerShells(surfaceIDs, from: host.workspaces)
        guard updated != host.workspaces else { return false }
        replaceWorkspaceRoster(updated, for: checkpoint.hostID)
        return true
    }

    nonisolated static func removingPeerShells(
        _ surfaceIDs: Set<Data>, from workspaces: [WorkspaceSummary]
    ) -> [WorkspaceSummary] {
        workspaces.map { workspace in
            // A row identifies only the active surface of a bonsplit leaf.
            // Sibling tabs have their own surface IDs but are flattened into
            // this row's tabCount, so never erase the whole row unless it is a
            // single-tab pane. A later authoritative roster rebuilds a
            // multi-tab row around whichever sibling became active.
            let panes = workspace.panes.filter {
                !surfaceIDs.contains($0.id) || $0.tabCount > 1
            }
            guard panes.count != workspace.panes.count else { return workspace }
            return WorkspaceSummary(
                id: workspace.id, title: workspace.title,
                hostSockPath: workspace.hostSockPath, windowID: workspace.windowID,
                windowTitle: workspace.windowTitle, isDefault: workspace.isDefault,
                paneCount: panes.count,
                surfaceCount: panes.reduce(0) { $0 + $1.tabCount },
                busyCount: panes.count(where: \.isBusy), panes: panes
            )
        }
    }

    #if DEBUG
    /// A connected direct-socket host whose team route is resolved, so
    /// `teamHostSpec` sends team calls to `sockPath`. Remove it with
    /// `removeTeamRosterPollFixture(hostID:)`.
    func installMeshRouteFixture(hostID: String, sockPath: String) {
        hosts[hostID] = HostEntry(
            id: hostID, displayName: hostID, connectionState: .connected,
            workspaces: [], activeSockPath: sockPath,
            sshTarget: nil, remoteSockPath: nil, sessionHostRemoteSockPath: ""
        )
    }

    func installTeamRosterPollFixture(hostID: String, sockPath: String) {
        hosts[hostID] = HostEntry(
            id: hostID, displayName: hostID, connectionState: .connected,
            workspaces: [], activeSockPath: sockPath,
            sshTarget: nil, remoteSockPath: nil
        )
    }

    func configureTeamRosterPollingForTesting(
        sleeper: @escaping (Duration) async throws -> Void,
        refresh: @escaping (String, String) async -> [RemoteTeamSummary]?
    ) {
        teamRosterSleeperForTesting = sleeper
        teamRosterRefreshForTesting = refresh
    }

    func startTeamRosterUpdatesForTesting(hostID: String) -> Bool {
        guard let host = hosts[hostID], host.isConnected, !host.activeSockPath.isEmpty else { return false }
        startTeamRosterUpdates(for: host.activeSockPath, key: hostID)
        return true
    }

    func removeTeamRosterPollFixture(hostID: String) {
        stopWorkspaceSubscription(for: hostID)
        hosts[hostID] = nil
        teamRosterSleeperForTesting = nil
        teamRosterRefreshForTesting = nil
    }

    func installConnectingHostForTesting(
        _ host: HostEntry, attemptID: UUID, task: Task<Void, Never>,
        leaseKey: PeerPaneHostKey? = nil
    ) {
        hosts[host.id] = host
        connectAttemptIDs[host.id] = attemptID
        connectTasks[host.id] = task
        connectingAcquireIDs[host.id] = attemptID
        connectingLeaseKeys[host.id] = leaseKey
    }

    func installPeerShellCleanupCacheForTesting(
        hostID: String, sockPath: String, workspaces: [WorkspaceSummary]
    ) {
        let profileID = UUID()
        let endpoint = PeerHostEndpointProvenance(
            sshTarget: "",
            port: nil,
            identityFile: nil,
            remoteSocket: sockPath
        )
        hosts[hostID] = HostEntry(
            id: hostID, displayName: hostID, connectionState: .connected,
            workspaces: workspaces, activeSockPath: sockPath,
            sshTarget: nil, remoteSockPath: sockPath,
            profileID: profileID,
            hostCLIBinDirs: [],
            hostCLIBinDirsResolved: true,
            configuredEndpoint: endpoint,
            hostCLIBinDirsProvenance: endpoint
        )
        hosts[hostID]?.sessionHostRemoteSockPath = sockPath
        hosts[hostID]?.teamHostReadiness = .ready(
            TeamHostCapabilitySnapshot(
                endpoint: hosts[hostID]?.paneHostSpec.hostKey
                    ?? .direct(sockPath: sockPath),
                appVersion: "test",
                supportsPeerOwnedAgentHosting: true,
                supportsRemoteTeamRoute: true,
                supportsAuthoritativeLeaderLiveness: true,
                looksLikeGUIPeerHost: false,
                redirectedFromServingEndpoint: false
            )
        )
        workspaceRosterGenerations[hostID, default: 0] &+= 1
    }

    func removePeerShellCleanupCacheForTesting(hostID: String) {
        hosts[hostID] = nil
        workspaceRosterGenerations[hostID] = nil
    }

    /// Install a sidebar roster whose stale rows never existed on the serving
    /// peer. Socket E2E uses the real loopback peer response while keeping
    /// production hosts and their durable state out of the test.
    func installPeerShellCleanupFixture(
        hostID: String, sockPath: String, staleCount: Int
    ) async throws -> (stale: [Data], survivor: Data) {
        let connection = try await PeerRelaySession.connect(hostSockPath: sockPath)
        let remote = try await connection.session.listWorkspaces(timeoutSeconds: 10)
        await connection.cancel()
        let summaries = remote.map { workspace -> WorkspaceSummary in
            let layout = workspace.hasLayout ? workspace.layout : nil
            let counts = peerLayoutCounts(layout)
            return WorkspaceSummary(
                id: workspace.workspaceID,
                title: workspace.title.isEmpty ? "<workspace>" : workspace.title,
                hostSockPath: sockPath, windowID: workspace.windowID,
                windowTitle: workspace.windowTitle, isDefault: workspace.isDefault,
                paneCount: counts.panes, surfaceCount: counts.surfaces,
                busyCount: counts.busy, panes: peerPaneSummaries(layout)
            )
        }
        guard let survivor = summaries.flatMap(\.panes).first else {
            throw NSError(
                domain: "PeerShellCleanupFixture", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "loopback peer has no pane"]
            )
        }
        let stale = (0..<staleCount).map { index in
            var bytes = UUID().uuid
            return withUnsafeBytes(of: &bytes) { Data($0) }
        }
        let stalePanes = stale.enumerated().map { index, id in
            RemotePaneSummary(
                id: id, surfaceIDs: [id], title: "stale-\(index)", workingDirectoryPath: "/tmp",
                workingDirectoryName: "tmp", projectRootPath: nil, tabCount: 1,
                columns: 80, rows: 24, isBusy: false
            )
        }
        var fixture = summaries
        if let index = fixture.firstIndex(where: { $0.panes.contains(survivor) }) {
            let workspace = fixture[index]
            let panes = workspace.panes + stalePanes
            fixture[index] = WorkspaceSummary(
                id: workspace.id, title: workspace.title,
                hostSockPath: workspace.hostSockPath, windowID: workspace.windowID,
                windowTitle: workspace.windowTitle, isDefault: workspace.isDefault,
                paneCount: panes.count,
                surfaceCount: panes.reduce(0) { $0 + $1.tabCount },
                busyCount: panes.count(where: \.isBusy), panes: panes
            )
        }
        installPeerShellCleanupCacheForTesting(
            hostID: hostID, sockPath: sockPath, workspaces: fixture
        )
        return (stale, survivor.id)
    }
    #endif

    /// Connected (or connecting) first, then saved/failed; name-sorted
    /// within each band so entries don't shuffle on reconnect.
    var sortedHosts: [HostEntry] {
        func rank(_ e: HostEntry) -> Int {
            switch e.connectionState {
            case .connected, .connecting: return 0
            case .saved, .failed: return 1
            }
        }
        return hosts.values.sorted {
            if rank($0) != rank($1) { return rank($0) < rank($1) }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    /// The rows of the sidebar's peer host list. Everything else keeps
    /// `sortedHosts`: team routing and shell cleanup must still see this
    /// Mac's daemon.
    var peerListHosts: [HostEntry] {
        Self.peerListHosts(sortedHosts) { $0.paneHostSpec.targetsThisMac }
    }

    /// The hosts the sidebar's project view groups by project.
    var peerProjectHosts: [HostEntry] {
        Self.peerProjectHosts(sortedHosts) { $0.paneHostSpec.targetsThisMac }
    }

    /// This Mac's daemon joins the store once the app attaches to it: for a
    /// kept shell, or for a session it holds. Each of those already has its
    /// own pane under Local Workspaces, and the rest of the daemon's workspace
    /// is its built-in shell, which no one here opened. A row for it reads as
    /// another machine running a second copy.
    nonisolated static func peerListHosts(
        _ hosts: [HostEntry],
        isThisMac: (HostEntry) -> Bool
    ) -> [HostEntry] {
        hosts.filter { !isThisMac($0) }
    }

    /// The project view lists a host's workspaces under their projects, so
    /// this Mac's daemon would add the same second copy there; its projects
    /// are listed from `teams` and stay.
    nonisolated static func peerProjectHosts(
        _ hosts: [HostEntry],
        isThisMac: (HostEntry) -> Bool
    ) -> [HostEntry] {
        hosts.map { host in
            guard isThisMac(host) else { return host }
            var projectsOnly = host
            projectsOnly.workspaces = []
            return projectsOnly
        }
    }

    /// Resolve a view-captured host value against the store's latest roster.
    /// HostEntry is a value snapshot; async cleanup must not keep reading the
    /// workspace list that was current when its sheet first opened.
    nonisolated static func currentHostSnapshot(
        for captured: HostEntry,
        in hosts: [String: HostEntry]
    ) -> HostEntry {
        hosts[captured.id] ?? captured
    }

    private var observer: NSObjectProtocol?
    private var tunnelStateObserver: NSObjectProtocol?
    /// What a failed roster read cleared, kept so a reread over the same
    /// tunnel can restore launchability instead of leaving the row connected
    /// but unable to start a Project.
    private var rosterLossProvenance: [String: (path: String, provenance: PeerHostEndpointProvenance)] = [:]
    private var fetchTasks: [String: Task<Void, Never>] = [:]
    /// A Mac GUI may answer before its sibling daemon has bound the advertised
    /// session-owner socket. Discover that route independently from the serving
    /// GUI's workspace roster: the sidebar must show reachable workspaces now,
    /// while durable Project actions stay gated until this task resolves.
    private var sessionOwnerDiscoveryTasks: [String: Task<Void, Never>] = [:]
    private var sessionOwnerDiscoveryGenerations: [String: UUID] = [:]
    /// One long-lived, receive-only roster stream per sidebar host. It never
    /// shares a session with a response-waiting RPC: `WorkspaceListChanged`
    /// frames are pushed asynchronously and PeerSession has one reader.
    private var rosterSubscriptionTasks: [String: Task<Void, Never>] = [:]
    /// Debounced one-shot ListTeams refreshes triggered by roster pushes.
    /// Layout updates can be frequent, so never query once per frame.
    private var teamRosterRefreshTasks: [String: Task<Void, Never>] = [:]
    /// The serving GUI cannot forward the session daemon's roster-change
    /// broadcast. Re-read ListTeams periodically so a manifest whose leader or
    /// worker exited disappears from the sidebar instead of remaining a button
    /// that can only fail.
    private var teamRosterPollTasks: [String: Task<Void, Never>] = [:]
    static let teamRosterPollInterval: Duration = .seconds(60)
    #if DEBUG
    private var teamRosterSleeperForTesting: ((Duration) async throws -> Void)?
    private var teamRosterRefreshForTesting: ((String, String) async -> [RemoteTeamSummary]?)?
    #endif
    /// Identifies the task currently installed for each host. A cancelled
    /// task can finish after a reconnect has already installed its successor;
    /// its `defer` must not clear the successor's state.
    private var teamRosterRefreshGenerations: [String: UUID] = [:]
    /// A push that arrives while the host already has a roster RPC in flight
    /// requests one more read after that RPC finishes. Replacing the task on
    /// every workspace snapshot used to strand cancelled transports and SSH
    /// leases under a busy or unresponsive session owner.
    private var teamRosterRefreshDirtyKeys = Set<String>()
    private struct DurableRosterLease {
        let servingSockPath: String
        let endpoint: PeerPaneHostKey
        let lease: PeerPaneHostLease
    }
    /// One session-owner tunnel ref per connected sidebar route. The roster
    /// RPC itself remains deliberately short-lived.
    private var durableRosterLeases: [String: DurableRosterLease] = [:]
    /// Sidebar-held lease per host key: one ref that keeps the tunnel
    /// alive while the user browses workspaces. Panes/mirrors opened
    /// from here hold their own refs, so a sidebar disconnect never
    /// kills them (registry refcount semantics).
    private var sidebarLeases: [String: PeerPaneHostLease] = [:]
    /// Preserved panes remain in the coordinator roster after an intentional
    /// host disconnect. Ignore their retired tunnel path during rebuild so a
    /// dead view cannot immediately promote the host back to `.connected`.
    /// A fresh SSH lease receives a fresh local socket path.
    private var disconnectedSockPaths: [String: Set<String>] = [:]
    private var connectTasks: [String: Task<Void, Never>] = [:]
    /// Available only after an auto socket probe. It lets Cancel stop exactly
    /// the matching pending SSH acquire, never another host's live lease.
    private var connectingLeaseKeys: [String: PeerPaneHostKey] = [:]
    private var connectingAcquireIDs: [String: UUID] = [:]
    private var connectingAnnouncements: [String: (hostKey: PeerPaneHostKey, token: UUID?)] = [:]
    /// A late completion from a cancelled attempt must not turn the row back
    /// into connected after the user has already pressed Retry.
    private var connectAttemptIDs: [String: UUID] = [:]
    /// The replacement Reconnect Host announced for the connect it is about
    /// to start. That connect withdraws it if it fails before reaching the
    /// registry (a socket probe) or lands under another key, so restart
    /// waiters stop waiting instead of running out their deadline.
    private var announcedReplacements: [String: (hostKey: PeerPaneHostKey, token: UUID?)] = [:]
    private var profileCancellable: AnyCancellable?

    private init() {
        observer = NotificationCenter.default.addObserver(
            forName: PeerClientCoordinator.relaysDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuild() }
        }
        // objectWillChange fires before the profile list mutates; the
        // main-queue hop reads the post-change state.
        profileCancellable = PeerHostProfileStore.shared.objectWillChange
            .sink { [weak self] _ in
                guard self?.profileRebuildSuppressionCount == 0 else { return }
                DispatchQueue.main.async { self?.rebuild() }
            }
        tunnelStateObserver = NotificationCenter.default.addObserver(
            forName: PeerSSHTunnel.stateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let tunnel = note.object as? PeerSSHTunnel,
                  note.userInfo?[PeerSSHTunnel.stateUserInfoKey] as? PeerSSHTunnelState == .up
            else { return }
            Task { @MainActor in self?.tunnelCameBack(tunnel) }
        }
        // Catch connections that opened before the sidebar first rendered.
        rebuild()
    }

    deinit {
        if let token = observer {
            NotificationCenter.default.removeObserver(token)
        }
        if let token = tunnelStateObserver {
            NotificationCenter.default.removeObserver(token)
        }
    }

    /// A roster read that failed while the tunnel was down marked the row
    /// unreachable, and nothing read it again: a tunnel that restarts on its
    /// own keeps the same lease, so no replacement hook fires. Its coming
    /// back is the cue. A failed read marks the row failed again, so this
    /// never reports a host reachable on credit.
    private func tunnelCameBack(_ tunnel: PeerSSHTunnel) {
        for (key, lease) in sidebarLeases where lease.tunnel === tunnel {
            guard case .failed = hosts[key]?.connectionState,
                  hosts[key]?.activeSockPath == lease.hostSockPath
            else { continue }
            hosts[key]?.connectionState = .connected
            rereadLostRoster(key: key, path: lease.hostSockPath)
        }
    }

    private func rereadLostRoster(key: String, path: String) {
        fetchWorkspaces(
            for: path, key: key,
            provenance: Self.rosterRecoveryProvenance(saved: rosterLossProvenance[key], path: path)
        )
    }

    /// The endpoint a lost roster had been authenticated through, reused only
    /// for the same tunnel socket. Launch metadata read over any other
    /// connection must not inherit it.
    nonisolated static func rosterRecoveryProvenance(
        saved: (path: String, provenance: PeerHostEndpointProvenance)?,
        path: String
    ) -> PeerHostEndpointProvenance? {
        guard let saved, saved.path == path else { return nil }
        return saved.provenance
    }

    private func rebuild() {
        syncFromProfiles()
        syncFromCoordinator()
    }

    /// Saved profiles are always visible: ensure an entry per profile
    /// and refresh profile-derived metadata on existing ones. Entries
    /// whose backing profile was deleted stay only while connected.
    private func syncFromProfiles() {
        let profiles = PeerHostProfileStore.shared.profiles
        var profileKeys = Set<String>()
        for p in profiles {
            let key = p.stableKey
            profileKeys.insert(key)
            if hosts[key] == nil {
                let endpoint = PeerHostEndpointProvenance(
                    sshTarget: p.sshTarget, port: p.sshPort,
                    identityFile: p.identityFile, remoteSocket: p.remoteSocket
                )
                hosts[key] = HostEntry(
                    id: key,
                    displayName: p.effectiveDisplayName,
                    connectionState: .saved,
                    workspaces: [],
                    activeSockPath: "",
                    sshTarget: p.sshTarget,
                    remoteSockPath: p.connectionSocket,
                    sshPort: p.sshPort,
                    identityFile: p.identityFile,
                    profileID: p.id,
                    colorHex: p.colorHex,
                    symbolName: p.symbolName,
                    configuredEndpoint: endpoint
                )
            } else {
                hosts[key]?.profileID = p.id
                hosts[key]?.displayName = p.effectiveDisplayName
                hosts[key]?.colorHex = p.colorHex
                hosts[key]?.symbolName = p.symbolName
                // A coordinator-discovered row may predate its saved profile
                // and therefore have no SSH route. Keep the route in sync too:
                // placement pickers intentionally hide entries that cannot be
                // reached over SSH to prepare their project checkout.
                // Always replace the row's route from the profile. This is
                // what makes clearing an explicit socket observable: upsert
                // invalidates `lastResolvedSocket`, so this assignment turns
                // the old row cache into nil and the next connect probes.
                let endpoint = PeerHostEndpointProvenance(
                    sshTarget: p.sshTarget, port: p.sshPort,
                    identityFile: p.identityFile, remoteSocket: p.remoteSocket
                )
                hosts[key]?.applyConfiguredEndpoint(endpoint)
                if p.remoteSocket.isEmpty, hosts[key]?.remoteSockPath == nil {
                    hosts[key]?.remoteSockPath = p.connectionSocket
                }
            }
        }
        for (key, entry) in hosts where entry.profileID != nil && !profileKeys.contains(key) {
            if entry.isConnected || sidebarLeases[key] != nil {
                hosts[key]?.detachProfileConfiguration()
            } else {
                hosts[key] = nil
            }
        }
    }

    /// Derive a stable dedup key per connection.
    /// SSH tunnels use a unique local socket path per session, so keying by
    /// hostSockPath would insert a new HostEntry on every reconnect. Instead:
    ///   SSH connection  → "ssh:<sshTarget>" (stable across reconnects)
    ///   Direct socket   → hostSockPath (already stable)
    /// Connections that share the target still collapse into one sidebar row;
    /// `syncFromCoordinator` uses authenticated/configured socket identity to
    /// keep a session-owner connection from replacing that row's serving data.
    private func stableKey(for conn: PeerRelayConnectionInfo) -> String {
        if let ssh = conn.sshTarget, !ssh.isEmpty { return "ssh:\(ssh)" }
        // Borrowed-socket connections carry no SSH identity — e.g. a
        // relay window opened from the sidebar rides an existing
        // tunnel's local socket (openWorkspaceRelayForSidebar attaches
        // no tunnel, so connectionInfo.sshTarget is nil). Fold such a
        // connection into the entry that owns that socket instead of
        // materializing a doppelgänger keyed by the ephemeral path.
        if let owner = hosts.values.first(where: {
            !$0.activeSockPath.isEmpty && $0.activeSockPath == conn.hostSockPath
        }) {
            return owner.id
        }
        return conn.hostSockPath
    }

    private func syncFromCoordinator() {
        let connections = PeerClientCoordinator.shared.activeConnections()

        // Key derivation lives in `stableKey(for:)` so Force Disconnect can
        // resolve the same host identity from a connection row.

        var activeKeys = Set<String>()
        for conn in connections {
            let key = stableKey(for: conn)
            if disconnectedSockPaths[key]?.contains(conn.hostSockPath) == true {
                // A reconnect installs a new current lease. SSH gets a fresh
                // path; direct sockets reuse theirs, so identity-by-path alone
                // would suppress a successful direct reconnect forever.
                let leaseKey: PeerPaneHostKey
                if let existingHost = hosts[key], existingHost.sshTarget != nil {
                    leaseKey = existingHost.paneHostSpec.hostKey
                } else {
                    leaseKey = .direct(sockPath: conn.hostSockPath)
                }
                guard PeerPaneHostRegistry.shared.activeLease(forKey: leaseKey)?
                    .hostSockPath == conn.hostSockPath
                else { continue }
                disconnectedSockPaths[key]?.remove(conn.hostSockPath)
            }
            // A Mac GUI serving socket and its daemon session-owner socket
            // deliberately share one SSH target. The latter appears in the
            // coordinator when a team pane is attached, but it is not a new
            // discovery source for the sidebar host. Let it keep the host row
            // connected while refusing to replace the serving socket,
            // capabilities, workspaces, or authenticated launch metadata.
            //
            // Profiles establish the serving endpoint before coordinator sync.
            // Ad-hoc hosts require the authenticated session-owner path to
            // distinguish this row; otherwise a legitimate serving reconnect
            // to a new socket must be allowed to replace the old endpoint.
            if let host = hosts[key],
               Self.isAuxiliarySessionOwnerConnection(
                   servingRemoteSocket: host.remoteSockPath,
                   sessionOwnerRemoteSocket: host.sessionHostRemoteSockPath,
                   configuredRemoteSocket: host.configuredEndpoint?.remoteSocket,
                   incomingRemoteSocket: conn.remoteSockPath
               ) {
                // Never revive a failed row this way: its serving tunnel is
                // what failed. Calling it connected because a Project pane's
                // session-owner tunnel came back hid that from the automatic
                // Retry and left the roster empty, which kept the Project's
                // agents from being reopened.
                if case .failed = host.connectionState { continue }
                hosts[key]?.connectionState = .connected
                continue
            }
            // Only the serving endpoint keeps the sidebar host active. A
            // session-owner pane may outlive a dead GUI tunnel, but must not
            // leave the row pointing at that dead serving socket as connected.
            activeKeys.insert(key)
            if hosts[key] == nil {
                hosts[key] = HostEntry(
                    id: key,
                    displayName: conn.hostDisplay,
                    connectionState: .connected,
                    workspaces: [],
                    activeSockPath: conn.hostSockPath,
                    sshTarget: conn.sshTarget,
                    remoteSockPath: conn.remoteSockPath
                )
                // Pass the actual (possibly ephemeral) sock path for the relay
                // connection, but store results under the stable key.
                fetchWorkspaces(for: conn.hostSockPath, key: key, provenance: nil)
            } else {
                let rosterWasLost: Bool
                if case .failed = hosts[key]?.connectionState { rosterWasLost = true } else { rosterWasLost = false }
                hosts[key]?.connectionState = .connected
                // A profile-named entry keeps its user-chosen name; ad-hoc
                // entries keep tracking the connection's display string.
                if !conn.hostDisplay.isEmpty, hosts[key]?.profileID == nil {
                    hosts[key]?.displayName = conn.hostDisplay
                }
                // Backfill SSH reach info once a connection carrying it arrives
                // (e.g. a direct-first entry later joined by its SSH tunnel).
                if let ssh = conn.sshTarget, !ssh.isEmpty {
                    hosts[key]?.sshTarget = ssh
                }
                // Track the connection's resolved socket only when the
                // profile doesn't pin one explicitly — an explicit profile
                // socket must keep winning even while an older connection
                // (opened before the profile edit) is still alive on the
                // previous path, or the next connect silently reuses the
                // stale socket the user just edited away.
                let pinnedSocket = hosts[key].flatMap {
                    PeerHostProfileStore.shared.profile(id: $0.profileID)?.remoteSocket
                } ?? ""
                if pinnedSocket.isEmpty, let remote = conn.remoteSockPath, !remote.isEmpty {
                    hosts[key]?.remoteSockPath = remote
                }
                // P1 fix: SSH reconnects produce a new ephemeral hostSockPath.
                // If it changed, refresh activeSockPath and re-fetch workspaces so
                // WorkspaceSummary.hostSockPath never points to the dead tunnel.
                if hosts[key]?.activeSockPath != conn.hostSockPath {
                    hosts[key]?.clearAuthenticatedHostCLIBinDirs()
                    // The team route belongs to the connection that advertised
                    // it, so a new tunnel invalidates it exactly as it
                    // invalidates the CLI bin dirs. Keeping it left
                    // `teamRouteResolved` true across the reconnect, which is
                    // the one state that must not be claimed on credit: team
                    // work would be addressed to the previous connection's
                    // session owner until the new handshake answered, instead
                    // of reading as unresolved and retrying. `fetchWorkspaces`
                    // below re-answers it.
                    hosts[key]?.clearServingMetadata()
                    hosts[key]?.activeSockPath = conn.hostSockPath
                    replaceWorkspaceRoster([], for: key)
                    fetchWorkspaces(for: conn.hostSockPath, key: key, provenance: nil)
                } else if rosterWasLost {
                    // Same tunnel, back after a roster read failed on it: the
                    // promotion above would otherwise show a connected row
                    // with no workspaces and no way to launch a Project.
                    rereadLostRoster(key: key, path: conn.hostSockPath)
                }
            }
        }

        // Keys with a live sidebar lease stay connected — that lease is
        // not a pane/mirror, so it never appears in activeConnections().
        // Only a `.connected` state downgrades; an in-flight `.connecting`
        // or surfaced `.failed` is owned by connectSavedHost.
        for key in hosts.keys
        where !activeKeys.contains(key) && sidebarLeases[key] == nil {
            if hosts[key]?.connectionState == .connected {
                hosts[key]?.connectionState = .saved
                hosts[key]?.clearAuthenticatedHostCLIBinDirs()
            }
        }
    }

    /// Compare endpoint identity without letting path spelling create a false
    /// mismatch. Kept nonisolated so the collision rule can be unit tested
    /// without constructing the singleton store or live tunnels.
    nonisolated static func normalizedRemoteSocket(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    /// Whether a coordinator row is the separate session owner rather than
    /// the endpoint that serves the sidebar's workspaces and launch metadata.
    ///
    /// Prefer the authenticated `Hello.session_host_socket` answer. An
    /// explicitly configured profile socket is also authoritative while an
    /// older connection to a different path is still winding down. For an
    /// ad-hoc/auto-detected host without either signal, a changed socket is a
    /// legitimate new serving endpoint and must be allowed to replace the old
    /// one instead of making "first connection wins" permanent.
    nonisolated static func isAuxiliarySessionOwnerConnection(
        servingRemoteSocket: String?,
        sessionOwnerRemoteSocket: String?,
        configuredRemoteSocket: String?,
        incomingRemoteSocket: String?
    ) -> Bool {
        guard let serving = servingRemoteSocket, !serving.isEmpty,
              let incoming = incomingRemoteSocket, !incoming.isEmpty
        else { return false }
        let normalizedServing = normalizedRemoteSocket(serving)
        let normalizedIncoming = normalizedRemoteSocket(incoming)
        guard normalizedServing != normalizedIncoming else { return false }

        if let sessionOwnerRemoteSocket, !sessionOwnerRemoteSocket.isEmpty,
           normalizedRemoteSocket(sessionOwnerRemoteSocket) == normalizedIncoming {
            return true
        }
        if let configuredRemoteSocket, !configuredRemoteSocket.isEmpty,
           normalizedRemoteSocket(configuredRemoteSocket) == normalizedServing {
            return true
        }
        return false
    }

    // MARK: - Sidebar connect / disconnect (saved hosts)

    /// Wall-clock budget for a sidebar connect attempt. Nothing below
    /// `PeerPaneHostRegistry.acquire` carries a deadline of its own — an ssh
    /// spawn that never reports leaves the row in `.connecting` with no way
    /// back — so the row gives up here and offers Retry instead.
    private static let connectTimeoutSeconds: Double = 45
    /// A Mac GUI can accept its first peer Hello before the sibling daemon has
    /// bound the session-owner socket. Hello is immutable for that connection,
    /// so an empty first answer must be re-read rather than cached forever. The
    /// total stays within the sidebar's ordinary connect budget.
    static let sessionHostStartupRetryDelays: [Duration] = [
        .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2),
        .seconds(4), .seconds(8), .seconds(15), .seconds(15),
    ]

    var hasAnySidebarLease: Bool { !sidebarLeases.isEmpty }

    func hasSidebarLease(for key: String) -> Bool {
        sidebarLeases[key] != nil
    }

    func sidebarLeaseKey(for hostID: String) -> PeerPaneHostKey? {
        sidebarLeases[hostID]?.key
    }

    func timeoutConnectingHost(_ host: HostEntry, attemptID: UUID) {
        let key = host.id
        guard connectAttemptIDs[key] == attemptID,
              hosts[key]?.connectionState == .connecting else { return }
        let phase = hosts[key]?.connectionPhase?.label ?? "Connecting"
        cancelConnectingHost(host)
        hosts[key]?.connectionState = .failed("Timed out after \(Int(Self.connectTimeoutSeconds))s: \(phase)")
        RemoteWorkLog.info("\(host.displayName) did not answer in \(Int(Self.connectTimeoutSeconds))s — use Retry Connection")
    }

    /// Click-to-connect for a saved host: resolve the remote socket
    /// (auto-detect when the profile left it empty), lease the host —
    /// the sidebar holds one ref so the tunnel stays up while the user
    /// browses — then fetch the workspace roster and force-expand the
    /// group. Failures surface inline on the row (icon + tooltip); no
    /// NSAlert here, which would activate the app and violate the
    /// socket focus policy.
    func connectSavedHost(_ host: HostEntry) {
        let key = host.id
        let announced = announcedReplacements.removeValue(forKey: key)
        let withdrawAnnounced = { (landedKey: PeerPaneHostKey?) in
            guard let announced, announced.hostKey != landedKey else { return }
            PeerPaneHostRegistry.shared.abandonPendingReplacement(
                for: announced.hostKey, token: announced.token, moved: landedKey != nil
            )
        }
        guard let target = host.sshTarget, !target.isEmpty,
              sidebarLeases[key] == nil, connectTasks[key] == nil
        else {
            withdrawAnnounced(nil)
            return
        }
        let attemptID = UUID()
        connectAttemptIDs[key] = attemptID
        connectingAcquireIDs[key] = attemptID
        connectingAnnouncements[key] = announced
        hosts[key]?.connectionState = .connecting
        hosts[key]?.connectionStartedAt = Date()
        hosts[key]?.connectionPhase = (host.remoteSockPath ?? "").isEmpty ? .discoveringSocket : .openingTunnel
        #if DEBUG
        dlog("peer.sidebar.connect start key=\(key)")
        #endif
        connectTasks[key] = Task { [weak self] in
            guard let self else { return }
            let watchdog = Task { [weak self] in
                try? await Task.sleep(
                    nanoseconds: UInt64(Self.connectTimeoutSeconds * 1_000_000_000)
                )
                guard !Task.isCancelled, let self else { return }
                self.timeoutConnectingHost(host, attemptID: attemptID)
            }
            defer { watchdog.cancel() }
            defer {
                if self.connectAttemptIDs[key] == attemptID {
                    self.connectTasks[key] = nil
                    self.connectingLeaseKeys[key] = nil
                    self.connectingAcquireIDs[key] = nil
                    self.connectingAnnouncements[key] = nil
                    self.connectAttemptIDs[key] = nil
                }
            }
            do {
                let profile = PeerHostProfileStore.shared.profile(id: host.profileID)
                let provenance = PeerHostEndpointProvenance(
                    sshTarget: target, port: profile?.sshPort,
                    identityFile: profile?.identityFile,
                    remoteSocket: profile?.remoteSocket ?? (host.remoteSockPath ?? "")
                )
                var socket = host.remoteSockPath ?? ""
                if socket.isEmpty {
                    socket = try await PeerSocketProber.probe(
                        sshTarget: target,
                        port: profile?.sshPort,
                        identityFile: profile?.identityFile
                    )
                }
                let spec = PeerPaneHostSpec.ssh(
                    target: target,
                    remoteSockPath: socket,
                    port: profile?.sshPort,
                    identityFile: profile?.identityFile
                )
                self.hosts[key]?.connectionPhase = .openingTunnel
                self.connectingLeaseKeys[key] = spec.hostKey
                // A re-probed socket moves the host to another key; waiters on
                // the announced one would otherwise wait out their deadline.
                withdrawAnnounced(spec.hostKey)
                try Task.checkCancellation()
                let token = announced?.hostKey == spec.hostKey ? announced?.token : nil
                let lease = try await PeerPaneHostRegistry.shared.acquire(
                    spec, waiter: attemptID, token: token
                )
                // Cancellation is cooperative. If the acquire completed while
                // ssh was being reaped, balance it instead of reviving this row.
                guard !Task.isCancelled,
                      self.connectAttemptIDs[key] == attemptID,
                      self.hosts[key] != nil
                else {
                    PeerPaneHostRegistry.shared.release(lease)
                    return
                }
                self.sidebarLeases[key] = lease
                self.hosts[key]?.connectionState = .connected
                self.hosts[key]?.activeSockPath = lease.hostSockPath
                self.hosts[key]?.remoteSockPath = socket
                // Panes that Disconnect Host kept on screen have been showing a
                // transcript with nothing behind it. The transport exists again
                // as of this line, so this is where they become live.
                PeerClientCoordinator.shared.resumePanesAfterHostReconnect(spec.hostKey)
                PeerHostProfileStore.shared.recordConnection(
                    sshTarget: target, resolvedSocket: socket
                )
                self.fetchWorkspaces(
                    for: lease.hostSockPath, key: key, provenance: provenance
                )
                SidebarLayoutSettings.setHostCollapsed(key, false)
                self.expandSignal = ExpandSignal(
                    key: key, generation: self.expandSignal.generation + 1
                )
                #if DEBUG
                dlog("peer.sidebar.connect ok key=\(key) sock=\(lease.hostSockPath)")
                #endif
            } catch is CancellationError {
                // cancelConnectingHost already restored the row to `.saved`.
                withdrawAnnounced(nil)
            } catch {
                withdrawAnnounced(nil)
                guard self.connectAttemptIDs[key] == attemptID else { return }
                self.hosts[key]?.clearAuthenticatedHostCLIBinDirs()
                self.hosts[key]?.connectionState = .failed(String(describing: error))
                self.hosts[key]?.connectionPhase = nil
                self.hosts[key]?.connectionStartedAt = nil
                #if DEBUG
                dlog("peer.sidebar.connect fail key=\(key) error=\(error)")
                #endif
            }
        }
    }

    @discardableResult
    private func cancelConnectingAcquire(for key: String) -> Bool {
        let registry = PeerPaneHostRegistry.shared
        let waiter = connectingAcquireIDs.removeValue(forKey: key)
        let announced = connectingAnnouncements.removeValue(forKey: key)
        if let hostKey = connectingLeaseKeys[key], let waiter {
            return registry.cancelPendingAcquire(for: hostKey, waiter: waiter)
        }
        if let announced {
            registry.abandonPendingReplacement(for: announced.hostKey, token: announced.token)
        }
        return true
    }

    /// Cancel an in-progress sidebar connection and return immediately to a
    /// retryable state. Existing panes/mirrors retain their independent
    /// leases; only this host-row attempt is stopped.
    func cancelConnectingHost(_ host: HostEntry) {
        let key = host.id
        guard case .connecting = hosts[key]?.connectionState else { return }
        connectAttemptIDs[key] = nil
        connectTasks[key]?.cancel()
        connectTasks[key] = nil
        let stoppedStart = cancelConnectingAcquire(for: key)
        connectingLeaseKeys[key] = nil
        fetchTasks[key]?.cancel()
        fetchTasks[key] = nil
        stopWorkspaceSubscription(for: key)
        replaceWorkspaceRoster([], for: key)
        hosts[key]?.activeSockPath = ""
        hosts[key]?.clearServingMetadata()
        hosts[key]?.clearAuthenticatedHostCLIBinDirs()
        hosts[key]?.connectionState = .saved
        #if DEBUG
        dlog("peer.sidebar.connect cancelled key=\(key) stoppedStart=\(stoppedStart)")
        #endif
        RemoteWorkLog.info(
            stoppedStart
                ? "Cancelled connection to \(host.displayName)"
                : "Stopped waiting for \(host.displayName); other panes still share that connection attempt, so it may still come up"
        )
    }

    /// Abandon whatever this row is doing and start a fresh attempt.
    /// Reachable from `.connecting` and `.failed` alike, because both can
    /// leave `connectTasks[key]` populated — a hung acquire never returns to
    /// clear it, and that leftover entry makes `connectSavedHost` return
    /// immediately, which is what leaves a stuck row with no way forward.
    /// Returns false when the attempt could not actually be restarted.
    @discardableResult
    func retryConnectingHost(_ host: HostEntry) -> Bool {
        reconnectHost(host).started
    }

    /// What `reconnectHost` did, for callers that must not overstate it.
    struct HostReconnectOutcome: Equatable {
        /// A fresh connect was scheduled. False when the host has no SSH route.
        let started: Bool
        /// A pooled tunnel existed and was retired; the next acquire builds
        /// a new one.
        let transportReplaced: Bool
        let previousSockPath: String?
        /// Panes flagged to reattach once the replacement lease is up.
        let panesPreserved: Int
    }

    /// Replace whatever transport this host has and start over. Reachable
    /// from every state; open panes and mirrors keep their objects and come
    /// back through `resumePanesAfterHostReconnect` once the replacement is
    /// up, the same way they do after Disconnect Host → Connect.
    ///
    /// Retiring the transport is the point. Releasing only the sidebar's ref
    /// left a lease a pane still held in the pool, and the connect that
    /// followed reused it — so "Retry" on a dead tunnel reconnected nothing.
    ///
    /// `automatic` is the row pass pressing Retry on the user's behalf. It
    /// keeps the mark that a failed tunnel parked a pane, so a replacement
    /// that fails again does not end the pane the park is holding.
    @discardableResult
    func reconnectHost(_ host: HostEntry, automatic: Bool = false) -> HostReconnectOutcome {
        let key = host.id
        let registry = PeerPaneHostRegistry.shared
        // Resolve the pooled key before `invalidateAutoDetectedSocket` below
        // clears `remoteSockPath` — it is part of the key.
        let hostKey = sidebarLeases[key]?.key ?? connectingLeaseKeys[key] ?? (hosts[key] ?? host).paneHostSpec.hostKey
        let panesPreserved = PeerClientCoordinator.shared.preparePanesForHostDisconnect(
            hostKey, keepingTunnelRecovery: automatic
        )
        let retiredPath = registry.disconnectTransport(for: hostKey, replacementFollows: true)
        let replacementToken = registry.pendingReplacementToken(for: hostKey)
        if let lease = sidebarLeases.removeValue(forKey: key) {
            registry.release(lease)
        }
        // A pane preserved on the retired tunnel still reports its path;
        // `syncFromCoordinator` must not promote the row through it.
        if let retiredPath, !retiredPath.isEmpty {
            disconnectedSockPaths[key, default: []].insert(retiredPath)
        }
        connectAttemptIDs[key] = nil
        connectTasks[key]?.cancel()
        connectTasks[key] = nil
        cancelConnectingAcquire(for: key)
        connectingLeaseKeys[key] = nil
        fetchTasks[key]?.cancel()
        fetchTasks[key] = nil
        stopWorkspaceSubscription(for: key)
        replaceWorkspaceRoster([], for: key)
        hosts[key]?.activeSockPath = ""
        hosts[key]?.clearServingMetadata()
        hosts[key]?.clearAuthenticatedHostCLIBinDirs()
        // The roster came over the retired transport; the reconnect re-reads
        // it, and a stale entry must not block a Create in the meantime.
        hosts[key]?.teams = []
        hosts[key]?.lastRosterFailure = nil
        hosts[key]?.connectionState = .saved

        // Retry means the cached auto-detection result already failed. Clear
        // it before connectSavedHost reads the row, otherwise Retry opens the
        // same dead tunnel forever and the only working repair lives outside
        // the screen reporting the failure. An explicit Remote Socket is a
        // user instruction and remains pinned.
        if PeerHostProfileStore.shared.invalidateAutoDetectedSocket(
            profileID: host.profileID
        ), let profile = PeerHostProfileStore.shared.profile(id: host.profileID) {
            let endpoint = PeerHostEndpointProvenance(
                sshTarget: profile.sshTarget,
                port: profile.sshPort,
                identityFile: profile.identityFile,
                remoteSocket: profile.remoteSocket
            )
            hosts[key]?.applyConfiguredEndpoint(endpoint)
            hosts[key]?.remoteSockPath = nil
        }
        #if DEBUG
        dlog("peer.sidebar.connect retry key=\(key)")
        #endif
        let outcome = { (started: Bool) in
            HostReconnectOutcome(
                started: started,
                transportReplaced: retiredPath != nil,
                previousSockPath: retiredPath,
                panesPreserved: panesPreserved
            )
        }
        // connectSavedHost declines a row with no SSH target; do not report a
        // start that never happened.
        guard (hosts[key] ?? host).sshTarget?.isEmpty == false else {
            registry.abandonPendingReplacement(for: hostKey, token: replacementToken)
            return outcome(false)
        }
        announcedReplacements[key] = (hostKey, replacementToken)
        RemoteWorkLog.info(
            retiredPath == nil
                ? "Retrying connection to \(host.displayName)"
                : "Reconnecting \(host.displayName) — replacing the SSH tunnel; open panes reattach when it is back"
        )
        connectSavedHost(hosts[key] ?? host)
        return outcome(true)
    }

    struct AutomaticReconnect: Equatable {
        var attempts = 0
        var notBefore = Date.distantPast
        var probeTarget: PeerHostProbeTarget?
        var probeTargetResolved = false
    }

    enum AutomaticReconnectDisposition: Equatable {
        case track, keep, drop
    }

    /// Which rows Retry is pressed for on the user's behalf.
    ///
    /// A row starts being tracked only when it failed while still holding the
    /// sidebar lease it was connected on and that lease's tunnel is dead: the
    /// host was connected this run, nobody chose to leave it, and nothing else
    /// will bring it back. Disconnect, Stop Browsing, Cancel and Delete all
    /// release the lease or move the row to `.saved`, and a tunnel that came
    /// back on its own keeps its lease alive, so none of those is retried.
    /// Once tracked, the row stays tracked through the `.connecting`/`.failed`
    /// churn of the retries themselves (Retry gives up the old lease).
    nonisolated static func automaticReconnectDisposition(
        state: HostConnectionState,
        holdsSidebarLease: Bool,
        sidebarLeaseIsDead: Bool,
        isTracked: Bool
    ) -> AutomaticReconnectDisposition {
        switch state {
        case .failed:
            if isTracked { return .keep }
            return holdsSidebarLease && sidebarLeaseIsDead ? .track : .drop
        case .connecting:
            return isTracked ? .keep : .drop
        case .saved, .connected:
            return .drop
        }
    }

    /// A host that answers on its ssh port but still fails to connect (sshd
    /// starting, auth broken) is retried less and less often, so a reachable
    /// but broken host does not get a new ssh every pass.
    nonisolated static func automaticReconnectBackoffSeconds(afterAttempts attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        return min(600, 30 * pow(2, Double(min(attempts - 1, 5))))
    }

    private var automaticReconnects: [String: AutomaticReconnect] = [:]
    private var isRunningAutomaticReconnectPass = false

    struct StaleRosterReread: Equatable {
        var attempts = 0
        var notBefore = Date.distantPast
    }
    private var staleRosterRereads: [String: StaleRosterReread] = [:]

    /// A roster read that fails while the row's tunnel is up marks the row
    /// unreachable, and neither recovery path above sees it: the tunnel never
    /// went down (or came back before the read failed), so no tunnel-up event
    /// follows, and Retry is reserved for dead leases. Such a row only needs
    /// its roster read again on the tunnel it already holds.
    nonisolated static func shouldRereadStaleRoster(
        state: HostConnectionState,
        holdsSidebarLease: Bool,
        sidebarLeaseIsDead: Bool,
        leaseServesActivePath: Bool
    ) -> Bool {
        guard case .failed(let reason) = state, reason == unreachableReason else { return false }
        return holdsSidebarLease && !sidebarLeaseIsDead && leaseServesActivePath
    }

    /// One automatic pass over a row's stale-roster progress. A re-read marks
    /// the row connected while it runs, so a row that is no longer a candidate
    /// may still be waiting on that read. Its progress stays until the read
    /// ends; otherwise a read that fails after the next pass starts the
    /// backoff over from the first attempt.
    nonisolated static func staleRosterRereadStep(
        _ progress: StaleRosterReread?,
        isCandidate: Bool,
        fetchInFlight: Bool,
        now: Date
    ) -> (progress: StaleRosterReread?, rereads: Bool) {
        guard isCandidate else { return (fetchInFlight ? progress : nil, false) }
        var next = progress ?? StaleRosterReread()
        guard now >= next.notBefore else { return (next, false) }
        next.attempts += 1
        next.notBefore = now.addingTimeInterval(
            automaticReconnectBackoffSeconds(afterAttempts: next.attempts)
        )
        return (next, true)
    }

    private func rereadStaleRosters(registry: PeerPaneHostRegistry) {
        for key in staleRosterRereads.keys where hosts[key] == nil {
            staleRosterRereads[key] = nil
        }
        for (key, host) in hosts {
            let lease = sidebarLeases[key]
            let isCandidate = lease.map {
                Self.shouldRereadStaleRoster(
                    state: host.connectionState,
                    holdsSidebarLease: true,
                    sidebarLeaseIsDead: registry.isDead($0),
                    leaseServesActivePath: $0.hostSockPath == host.activeSockPath
                )
            } ?? false
            let step = Self.staleRosterRereadStep(
                staleRosterRereads[key],
                isCandidate: isCandidate,
                fetchInFlight: fetchInFlight.contains(key),
                now: Date()
            )
            staleRosterRereads[key] = step.progress
            guard step.rereads, let lease, let progress = step.progress else { continue }
            RemoteWorkLog.info(
                "\(host.displayName) roster is stale while its tunnel is up — re-reading (attempt \(progress.attempts))"
            )
            hosts[key]?.connectionState = .connected
            rereadLostRoster(key: key, path: lease.hostSockPath)
        }
    }

    /// Press Retry for every tracked row whose host answers on its ssh port.
    /// The probe is a TCP connect, so a host that stays away costs no ssh
    /// process however long it is gone. Returns how many Retries started.
    @discardableResult
    func runAutomaticReconnectPass() async -> Int {
        guard !isRunningAutomaticReconnectPass else { return 0 }
        isRunningAutomaticReconnectPass = true
        defer { isRunningAutomaticReconnectPass = false }

        let registry = PeerPaneHostRegistry.shared
        for (key, host) in hosts {
            let lease = sidebarLeases[key]
            switch Self.automaticReconnectDisposition(
                state: host.connectionState,
                holdsSidebarLease: lease != nil,
                sidebarLeaseIsDead: lease.map { registry.isDead($0) } ?? false,
                isTracked: automaticReconnects[key] != nil
            ) {
            case .track: automaticReconnects[key] = AutomaticReconnect()
            case .keep: break
            case .drop: automaticReconnects[key] = nil
            }
        }
        for key in automaticReconnects.keys where hosts[key] == nil {
            automaticReconnects[key] = nil
        }
        rereadStaleRosters(registry: registry)

        var started = 0
        for key in automaticReconnects.keys.sorted() {
            guard var progress = automaticReconnects[key],
                  let host = hosts[key], case .failed = host.connectionState,
                  Date() >= progress.notBefore,
                  let target = host.sshTarget, !target.isEmpty
            else { continue }
            if !progress.probeTargetResolved {
                let resolution = await PeerHostReachabilityProbe.resolve(
                    sshTarget: target, port: host.sshPort
                )
                progress.probeTarget = resolution.target
                progress.probeTargetResolved = PeerClientCoordinator.remembersProbeResolution(resolution)
                automaticReconnects[key] = progress
            }
            // ProxyCommand hosts have no hop to probe; wake and network-change
            // recovery still cover them.
            guard let probeTarget = progress.probeTarget,
                  await PeerHostReachabilityProbe.isReachable(probeTarget)
            else { continue }
            // A wake or network change cancels the pass to run its own lease
            // judgment; a Retry now would retire the lease it is replacing.
            guard !Task.isCancelled else { return started }
            // The probe awaited; the user may have acted on the row meanwhile.
            guard automaticReconnects[key] != nil,
                  let current = hosts[key], case .failed = current.connectionState
            else { continue }
            progress.attempts += 1
            progress.notBefore = Date().addingTimeInterval(
                Self.automaticReconnectBackoffSeconds(afterAttempts: progress.attempts)
            )
            automaticReconnects[key] = progress
            RemoteWorkLog.info("\(current.displayName) answers again — reconnecting")
            if reconnectHost(current, automatic: true).started { started += 1 }
        }
        return started
    }

    /// Shared recovery entry point for Edit Peer Host and New Project.
    /// Saving and reconnecting must be one action: saving a corrected profile
    /// while leaving the failed HostEntry alive made both screens look fixed
    /// while Project creation continued addressing the stale route.
    enum RepairConnectionResult: Equatable {
        case started
        case blocked(String)
    }

    /// A repair draft must not become the active route before its handshake
    /// succeeds. Otherwise a failed repair makes a previously usable row adopt
    /// the same unverified endpoint that just failed.
    private var profileRebuildSuppressionCount = 0
    private var connectionRepairInFlight = false

    @discardableResult
    func repairConnection(using profile: PeerHostProfile) async -> RepairConnectionResult {
        guard !connectionRepairInFlight else {
            return .blocked(
                "Another connection repair is already running. Wait for it to finish, then retry."
            )
        }
        connectionRepairInFlight = true
        defer { connectionRepairInFlight = false }
        let remoteResult = await PeerHostDoctor.repairConnection(profile: profile)
        guard !Task.isCancelled else {
            return .blocked("Connection repair was cancelled.")
        }
        switch remoteResult {
        case .ready:
            break
        case .blocked(let message):
            return .blocked(message)
        }
        profileRebuildSuppressionCount += 1
        PeerHostProfileStore.shared.upsert(profile)
        profileRebuildSuppressionCount -= 1
        rebuild()
        let key = profile.stableKey
        guard let host = hosts[key] else {
            return .blocked("The saved host is not available in the connection roster yet.")
        }
        guard retryConnectingHost(host) else {
            return .blocked(
                "Another pane is still waiting on the previous connection. Close that pane, then retry."
            )
        }
        return .started
    }

    /// Close every pane, mirror and relay window opened from this host, then
    /// release the sidebar lease.
    ///
    /// `disconnectSavedHost` deliberately leaves panes running, so a row whose
    /// only remaining refs are panes has no lease — and with no lease the
    /// Disconnect button is hidden while `syncFromCoordinator` keeps
    /// re-promoting the row to `.connected` on every rebuild. That combination
    /// offers the user no action at all; this is the escape hatch out of it.
    /// Close order for a force disconnect: mirrors and relay windows first,
    /// panes last.
    ///
    /// While a live mirror owns the workspace,
    /// `Workspace.mirrorForwardsLocalActions` turns every local close into a
    /// forwardClose to the host and returns false — the pane stays put until
    /// the host pushes a layout that drops it, which it never does for the
    /// last surface in a workspace, so exactly one pane survives. Tearing the
    /// mirror down first flips that predicate off and restores plain local
    /// close semantics for the panes that follow.
    ///
    /// Kept order-stable within each group so the close sequence stays
    /// predictable (activeConnections is already sorted by connectedAt).
    ///
    /// `nonisolated` so tests can call it synchronously without the MainActor
    /// hop, matching the pure-helper pattern in PeerHostProfileStore.
    nonisolated static func forceDisconnectOrder(
        _ rows: [PeerRelayConnectionInfo]
    ) -> [PeerRelayConnectionInfo] {
        rows.filter { $0.kind != .pane } + rows.filter { $0.kind == .pane }
    }

    /// Returns which connections were asked to close. Counting rows here is
    /// the only accurate measure: window closes land asynchronously, so
    /// comparing `activeConnections().count` before and after reports 0, and it
    /// would also fold in unrelated hosts' connections.
    @discardableResult
    func forceDisconnectSavedHost(_ host: HostEntry) -> PeerForceDisconnectCounts {
        let key = host.id
        let coordinator = PeerClientCoordinator.shared
        // Resolve rows before clearing activeSockPath: stableKey folds
        // borrowed-socket connections in by matching that very field.
        let rows = coordinator.activeConnections()
            .filter { stableKey(for: $0) == key }
        let ordered = Self.forceDisconnectOrder(rows)
        let counts = coordinator.forceDisconnectCounts(for: Set(ordered.map(\.id)))
        // Before anything below releases a reference: the registry has to
        // learn this host was ended while the lease is still pooled, not
        // after the last release has already let it go.
        let hostKey = sidebarLeases[key]?.key ?? connectingLeaseKeys[key] ?? host.paneHostSpec.hostKey
        PeerPaneHostRegistry.shared.endTransportForForceDisconnect(for: hostKey)
        for row in ordered {
            coordinator.disconnect(id: row.id)
        }
        let ids = ordered.map(\.id)
        if let lease = sidebarLeases[key] {
            sidebarLeases[key] = nil
            PeerPaneHostRegistry.shared.release(lease)
        }
        connectAttemptIDs[key] = nil
        connectTasks[key]?.cancel()
        connectTasks[key] = nil
        // The registry starts the tunnel in a detached Task that does not
        // inherit the cancel above, so an in-flight — or hung — ssh spawn
        // would outlive the force disconnect and leak its helper process.
        // Cancel it before dropping the key that identifies it.
        cancelConnectingAcquire(for: key)
        connectingLeaseKeys[key] = nil
        fetchTasks[key]?.cancel()
        fetchTasks[key] = nil
        stopWorkspaceSubscription(for: key)
        replaceWorkspaceRoster([], for: key)
        hosts[key]?.activeSockPath = ""
        hosts[key]?.clearServingMetadata()
        hosts[key]?.clearAuthenticatedHostCLIBinDirs()
        hosts[key]?.connectionState = .saved
        #if DEBUG
        dlog("peer.sidebar.forceDisconnect key=\(key) closed=\(ids.count)")
        #endif
        rebuild()
        RemoteWorkLog.info(
            "Force-disconnected \(host.displayName) — closed \(ids.count) connection(s)"
        )
        return counts
    }

    /// Delete the backing profile. Releases the sidebar lease first so
    /// the tunnel ref is balanced; panes/mirrors keep their own refs
    /// and the entry survives as ad-hoc while they live (rebuild rule).
    /// Removes every saved profile for this host's sshTarget, not just
    /// the one id this row happens to be bound to — a leftover
    /// duplicate profile would otherwise resurrect the row on the next
    /// profile sync. Falls back to the id-based delete when the host
    /// has no sshTarget (shouldn't happen for a profile-backed entry,
    /// but keeps the old behavior as a safety net).
    func deleteProfile(for host: HostEntry) {
        guard let profileID = host.profileID else { return }
        if hasSidebarLease(for: host.id) {
            stopBrowsingSavedHost(host)
        }
        if let target = host.sshTarget, !target.isEmpty {
            PeerHostProfileStore.shared.deleteAll(forSSHTarget: target)
        } else {
            PeerHostProfileStore.shared.delete(id: profileID)
        }
    }

    /// Promote an ad-hoc connected SSH entry to a saved profile draft
    /// (shown in the editor before persisting). nil for direct-socket
    /// entries — V1 profiles are SSH-only.
    func profileDraft(for host: HostEntry) -> PeerHostProfile? {
        guard host.profileID == nil,
              let target = host.sshTarget, !target.isEmpty else { return nil }
        return PeerHostProfile(
            displayName: host.displayName,
            sshTarget: target,
            remoteSocket: host.remoteSockPath ?? ""
        )
    }

    /// Stop browsing this host in the sidebar without ending its transport.
    /// Used while deleting a saved profile: panes and mirrors retain their
    /// refs and stay connected as ad-hoc entries.
    func stopBrowsingSavedHost(_ host: HostEntry) {
        let key = host.id
        // Stop Browsing leaves a failed row `.failed`; it must still end the
        // automatic Retries the row was getting.
        automaticReconnects[key] = nil
        guard let lease = sidebarLeases[key] else { return }
        sidebarLeases[key] = nil
        PeerPaneHostRegistry.shared.release(lease)
        fetchTasks[key]?.cancel()
        stopWorkspaceSubscription(for: key)
        replaceWorkspaceRoster([], for: key)
        hosts[key]?.activeSockPath = ""
        hosts[key]?.clearServingMetadata()
        hosts[key]?.clearAuthenticatedHostCLIBinDirs()
        if hosts[key]?.connectionState == .connected {
            hosts[key]?.connectionState = .saved
        }
        #if DEBUG
        dlog("peer.sidebar.disconnect key=\(key)")
        #endif
        rebuild()
        // Reported AFTER rebuild, because rebuild decides whether a pane or
        // mirror keeps the host connected. This action is deliberately named
        // Stop Browsing in the UI: it releases the sidebar lease without
        // claiming that every connection ended.
        if hosts[key]?.connectionState == .connected {
            RemoteWorkLog.info(
                "Stopped browsing \(host.displayName) — open panes stay connected"
            )
        } else {
            RemoteWorkLog.info("Stopped browsing \(host.displayName)")
        }
    }

    /// The registry replaced this host's lease on its own: `acquire` found
    /// the tunnel dead and built another. Take it the way `connectSavedHost`
    /// takes a first lease. Left alone, the row keeps the retired socket
    /// path, and the next roster read on it reports the host unreachable.
    func adoptReplacementTransport(hostKey: PeerPaneHostKey, lease: PeerPaneHostLease) {
        guard let (key, old) = sidebarLeases.first(where: { $0.value.key == hostKey }),
              old !== lease
        else { return }
        let registry = PeerPaneHostRegistry.shared
        registry.retain(lease)
        registry.release(old)
        sidebarLeases[key] = lease
        // The retired path must not promote the row through a preserved
        // pane that still reports it (see `syncFromCoordinator`).
        if !old.hostSockPath.isEmpty {
            disconnectedSockPaths[key, default: []].insert(old.hostSockPath)
        }
        hosts[key]?.activeSockPath = lease.hostSockPath
        hosts[key]?.connectionState = .connected
        fetchWorkspaces(
            for: lease.hostSockPath, key: key,
            provenance: hosts[key]?.hostCLIBinDirsProvenance
        )
        #if DEBUG
        dlog("peer.sidebar.adoptReplacement key=\(key) sock=\(lease.hostSockPath)")
        #endif
        RemoteWorkLog.info(
            "Replaced the SSH tunnel to \(hosts[key]?.displayName ?? key) — it had stopped; open panes reattach"
        )
    }

    /// End only this host's pooled transport. Pane/mirror objects and remote
    /// processes remain alive; their existing disconnected UI keeps the local
    /// context visible and reconnects through a fresh lease when requested.
    @discardableResult
    func disconnectSavedHost(_ host: HostEntry) -> Bool {
        let key = host.id
        let registry = PeerPaneHostRegistry.shared
        let hostKey = sidebarLeases[key]?.key ?? host.paneHostSpec.hostKey
        PeerClientCoordinator.shared.preparePanesForHostDisconnect(hostKey)
        // Cancel the row's own start before the disconnect detaches it from
        // the registry; afterwards there is nothing left to cancel and its ssh
        // would run to completion before being torn down.
        cancelConnectingAcquire(for: key)
        let retiredPath = registry.disconnectTransport(for: hostKey)

        if let lease = sidebarLeases.removeValue(forKey: key) {
            registry.release(lease)
        }
        if let retiredPath, !retiredPath.isEmpty {
            disconnectedSockPaths[key, default: []].insert(retiredPath)
        }
        connectAttemptIDs[key] = nil
        connectTasks[key]?.cancel()
        connectTasks[key] = nil
        connectingLeaseKeys[key] = nil
        fetchTasks[key]?.cancel()
        fetchTasks[key] = nil
        stopWorkspaceSubscription(for: key)
        replaceWorkspaceRoster([], for: key)
        hosts[key]?.activeSockPath = ""
        hosts[key]?.clearServingMetadata()
        hosts[key]?.clearAuthenticatedHostCLIBinDirs()
        hosts[key]?.connectionState = .saved
        rebuild()
        #if DEBUG
        dlog("peer.sidebar.hostDisconnect key=\(key) transportStopped=\(retiredPath != nil)")
        #endif
        RemoteWorkLog.info(
            retiredPath == nil
                ? "No active transport to disconnect for \(host.displayName)"
                : "Disconnected \(host.displayName) — panes and remote processes remain open"
        )
        return retiredPath != nil
    }

    private func fetchWorkspaces(
        for hostSockPath: String,
        key: String,
        provenance: PeerHostEndpointProvenance?
    ) {
        fetchTasks[key]?.cancel()
        stopWorkspaceSubscription(for: key)
        let path = hostSockPath
        fetchInFlight.insert(key)
        // Mirrored onto the entry so the sidebar can show the work: the row
        // compares `HostEntry` to decide whether to redraw, so a flag held
        // only in the set above never reaches it.
        hosts[key]?.isRefreshing = true
        hosts[key]?.connectionPhase = .authenticating
        if hosts[key]?.connectionStartedAt == nil { hosts[key]?.connectionStartedAt = Date() }
        // Task inherits @MainActor; await suspensions yield main without blocking it.
        fetchTasks[key] = Task {
            defer {
                self.fetchInFlight.remove(key)
                self.hosts[key]?.isRefreshing = false
                if !Task.isCancelled, self.hosts[key]?.activeSockPath == path {
                    self.hosts[key]?.connectionPhase = nil
                    self.hosts[key]?.connectionStartedAt = nil
                }
            }
            do {
                let conn = try await PeerRelaySession.connect(hostSockPath: path)
                // Record capability regardless of what listWorkspaces below does —
                // it's already known from this connection's handshake, and the
                // sidebar CRUD menu gates on it independently of the roster fetch.
                if !Task.isCancelled, self.hosts[key]?.activeSockPath == path {
                    self.hosts[key]?.supportsWorkspaceLifecycle =
                        conn.hostCapabilities.has(PeerCapability.workspaceLifecycleV1)
                    self.hosts[key]?.servingAppVersion = conn.hostAppVersion
                    self.hosts[key]?.servingHostInstanceID = conn.hostInstanceID
                    self.recordMachineKey(conn.hostMachineKey, forHost: key)
                    if let peerKey = conn.meshHostPeerKey {
                        self.recordMeshHostKey(peerKey, sequence: conn.meshHostKeySequence, forHost: key)
                    }
                    self.logUnavailableFeatures(
                        key: key,
                        version: conn.hostAppVersion,
                        unavailable: DaemonCompatibility.unavailable(
                            capabilities: conn.hostCapabilities, hostInstanceID: conn.hostInstanceID
                        )
                    )
                    // Always non-nil from here: this handshake is the answer,
                    // and "" means "this host owns its own sessions" rather
                    // than "nobody has asked yet".
                    //
                    // Only meaningful when this host cannot own agents itself.
                    // A host that can is already the right place for team work,
                    // and recording a redirect there would tunnel a second time
                    // to reach the socket we are already talking to.
                    let ownsItsOwnSessions =
                        Self.hostSupportsPeerOwnedAgentFactory(conn.hostCapabilities)
                    // "" from a host that owns its own sessions is a real
                    // answer; "" from one that does not is an unanswered
                    // question, and the two must not be stored the same way.
                    switch initialSessionOwnerRoute(
                        ownsItsOwnSessions: ownsItsOwnSessions,
                        advertisedSocket: conn.sessionHostSockPath
                    ) {
                    case .discoverInBackground:
                        self.hosts[key]?.sessionHostRemoteSockPath = nil
                        self.hosts[key]?.teamHostReadiness = .unresolved
                        self.startSessionOwnerDiscovery(for: path, key: key)
                    case .resolved(let sessionHostSocket):
                        self.sessionOwnerDiscoveryTasks[key]?.cancel()
                        self.sessionOwnerDiscoveryTasks[key] = nil
                        self.sessionOwnerDiscoveryGenerations[key] = nil
                        self.hosts[key]?.sessionHostRemoteSockPath = sessionHostSocket
                    }
                    RemoteWorkLog.info(
                        "Session owner advertised by \(self.hosts[key]?.displayName ?? key): "
                            + "\(self.hosts[key]?.sessionHostRemoteSockPath ?? "<unresolved>")"
                    )
                    if let host = self.hosts[key], let teamSpec = host.teamHostSpec {
                        if host.redirectsTeamWorkToSessionHost {
                            self.hosts[key]?.teamHostReadiness = .probing(teamSpec.hostKey)
                        } else {
                            self.hosts[key]?.teamHostReadiness = .ready(
                                Self.teamHostCapabilitySnapshot(
                                    endpoint: teamSpec.hostKey,
                                    capabilities: conn.hostCapabilities,
                                    appVersion: conn.hostAppVersion,
                                    redirectedFromServingEndpoint: false
                                )
                            )
                        }
                    } else {
                        self.hosts[key]?.teamHostReadiness = .unresolved
                    }
                    if let provenance {
                        _ = self.hosts[key]?.acceptAuthenticatedHostCLIBinDirs(
                            conn.hostCLIBinDirs, provenance: provenance
                        )
                    } else {
                        self.hosts[key]?.clearAuthenticatedHostCLIBinDirs()
                    }
                }
                let workspaces: [Termmesh_Peer_V1_Workspace]
                if !Task.isCancelled, self.hosts[key]?.activeSockPath == path {
                    self.hosts[key]?.connectionPhase = .loadingWorkspaces
                }
                do {
                    workspaces = try await conn.session.listWorkspaces(timeoutSeconds: 10)
                } catch {
                    RemoteWorkLog.info(
                        "Workspace roster failed for \(self.hosts[key]?.displayName ?? key): \(error)"
                    )
                    await conn.cancel()
                    if self.hosts[key]?.activeSockPath == path {
                        self.hosts[key]?.clearAuthenticatedHostCLIBinDirs()
                    }
                    return
                }
                await conn.cancel()
                // Workspaces belong to the serving GUI socket, while `teams`
                // above came from the separate session owner on redirected Macs.
                // Stale-path guard: a reconnect may have superseded this fetch with a
                // newer ephemeral path. Drop the result if this task was cancelled or the
                // host's active path no longer matches the path we fetched against.
                if Task.isCancelled || self.hosts[key]?.activeSockPath != path {
                    return
                }
                let summaries = workspaces.map { ws -> WorkspaceSummary in
                    let layout = ws.hasLayout ? ws.layout : nil
                    let counts = peerLayoutCounts(layout)
                    return WorkspaceSummary(
                        id: ws.workspaceID,
                        title: ws.title.isEmpty ? "<workspace>" : ws.title,
                        hostSockPath: path,
                        windowID: ws.windowID,
                        windowTitle: ws.windowTitle,
                        isDefault: ws.isDefault,
                        paneCount: counts.panes,
                        surfaceCount: counts.surfaces,
                        busyCount: counts.busy,
                        panes: peerPaneSummaries(layout)
                    )
                }
                self.replaceWorkspaceRoster(summaries, for: key)
                // Project discovery follows independently. An unresolved or
                // slow session owner must not hold the serving GUI's roster
                // hostage for the whole startup retry budget.
                self.startTeamRosterUpdates(for: path, key: key)
                // A connection may have recovered after the owner's initial
                // publication attempt. Re-run publication from this concrete
                // success event even when the team itself did not mutate.
                TeamOrchestrator.shared.scheduleRemoteProjectManifestPublication(
                    forHostKey: key
                )
                if conn.hostCapabilities.has(PeerCapability.workspaceListSubscribeV1) {
                    self.startWorkspaceSubscription(for: path, key: key)
                }
            } catch {
                // A refresh that cannot open a connection has learned
                // something, and dropping it on the floor was how a host could
                // sit there reading `connected` with nothing at the other end.
                // Everything downstream believes that word: the sidebar shows
                // the machine as fine, its agents as idle rather than
                // unreachable, and their tasks stay assigned with no reason
                // given. Say it instead.
                //
                // Only for a host this app currently believes is up, and only
                // when it is still the same connection — a fetch racing a
                // deliberate disconnect must not resurrect a state the user
                // just changed.
                if !Task.isCancelled,
                   self.hosts[key]?.activeSockPath == path,
                   self.hosts[key]?.isConnected == true {
                    if let provenance = self.hosts[key]?.hostCLIBinDirsProvenance {
                        self.rosterLossProvenance[key] = (path, provenance)
                    }
                    RemoteWorkLog.info(
                        "Workspace roster read failed for \(self.hosts[key]?.displayName ?? key): \(error.localizedDescription) — marked unreachable"
                    )
                    self.hosts[key]?.connectionState = .failed(Self.unreachableReason)
                    self.replaceWorkspaceRoster([], for: key)
                    self.hosts[key]?.teams = []
                    self.hosts[key]?.clearAuthenticatedHostCLIBinDirs()
                    TeamOrchestrator.shared.markRemoteAgentsUnreachable(
                        hostKey: key,
                        reason: Self.unreachableReason
                    )
                }
            }
        }
    }

    private func startSessionOwnerDiscovery(for path: String, key: String) {
        sessionOwnerDiscoveryTasks[key]?.cancel()
        let generation = UUID()
        sessionOwnerDiscoveryGenerations[key] = generation
        sessionOwnerDiscoveryTasks[key] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.sessionOwnerDiscoveryGenerations[key] == generation {
                    self.sessionOwnerDiscoveryTasks[key] = nil
                    self.sessionOwnerDiscoveryGenerations[key] = nil
                }
            }
            for delay in Self.sessionHostStartupRetryDelays {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled,
                      self.hosts[key]?.activeSockPath == path,
                      self.hosts[key]?.isConnected == true
                else { return }
                guard let probe = try? await PeerRelaySession.connect(
                    hostSockPath: path
                ) else { continue }
                let sessionHostSocket = probe.sessionHostSockPath
                await probe.cancel()
                guard !sessionHostSocket.isEmpty else { continue }
                guard !Task.isCancelled,
                      self.hosts[key]?.activeSockPath == path,
                      self.hosts[key]?.isConnected == true
                else { return }
                self.hosts[key]?.sessionHostRemoteSockPath = sessionHostSocket
                if let endpoint = self.hosts[key]?.teamHostSpec?.hostKey {
                    self.hosts[key]?.teamHostReadiness = .probing(endpoint)
                }
                RemoteWorkLog.info(
                    "Session owner advertised by \(self.hosts[key]?.displayName ?? key): "
                        + sessionHostSocket
                )
                self.scheduleTeamRosterRefresh(for: path, key: key)
                return
            }
            // Exhausted retries leave the route unresolved. Storing "" here
            // would redirect Project work to the incapable serving GUI.
            guard !Task.isCancelled,
                  self.sessionOwnerDiscoveryGenerations[key] == generation,
                  self.hosts[key]?.activeSockPath == path,
                  self.hosts[key]?.isConnected == true
            else { return }
            self.hosts[key]?.sessionHostRemoteSockPath = nil
            self.hosts[key]?.teamHostReadiness = .unresolved
        }
    }

    /// What a host is told to say when a refresh cannot reach it. Its own
    /// wording would be a socket error, which describes the plumbing rather
    /// than the situation.
    nonisolated static let unreachableReason = "stopped responding"

    /// Hosts whose roster is being read right now. A refresh cancels the fetch
    /// before it, which is right when the user just did something and wrong on
    /// a timer: over a slow link the next tick would keep restarting a fetch
    /// that never gets to finish.
    private var fetchInFlight: Set<String> = []
    /// The unavailable-feature line last logged per host, so a refresh of
    /// the same host on the same build does not repeat it.
    private var loggedUnavailableFeatures: [String: String] = [:]

    /// Open one receive-only roster stream. The initial complete snapshot is
    /// sent by the host immediately after subscription; later snapshots are
    /// replacement values, which makes tunnel reconnects converge without
    /// local delta/replay bookkeeping.
    private func startWorkspaceSubscription(for path: String, key: String) {
        rosterSubscriptionTasks[key]?.cancel()
        rosterSubscriptionTasks[key] = Task { [weak self] in
            guard let self else { return }
            // Direct hosts have no sidebar lease. Keep their subscription
            // working; only SSH-backed rows can replace an owned transport.
            let lease = self.sidebarLeases[key]
            guard lease == nil || lease?.hostSockPath == path else { return }
            do {
                let connection = try await PeerRelaySession.connect(hostSockPath: path)
                guard connection.hostCapabilities.has(PeerCapability.workspaceListSubscribeV1) else {
                    await connection.cancel()
                    return
                }
                try await connection.session.subscribeWorkspaceList()
                let weakTransport = connection.transport
                await connection.session.startHeartbeat(
                    intervalSeconds: 10,
                    deadAfterSeconds: 30,
                    onFirstMiss: {
                        #if DEBUG
                        dlog("peer.sidebar.roster.heartbeat.firstMiss key=\(key)")
                        #endif
                    },
                    onMissRecovered: {
                        #if DEBUG
                        dlog("peer.sidebar.roster.heartbeat.recovered key=\(key)")
                        #endif
                    }
                ) {
                    #if DEBUG
                    dlog("peer.sidebar.roster.heartbeat.dead key=\(key)")
                    #endif
                    Task { await weakTransport.close() }
                }
                while !Task.isCancelled {
                    let message = try await connection.session.receiveNextMessage()
                    guard case .workspaceListChanged(let workspaces) = message else { continue }
                    guard self.hosts[key]?.activeSockPath == path,
                          self.hosts[key]?.isConnected == true
                    else { continue }
                    self.applyWorkspaceRoster(workspaces, hostSockPath: path, key: key)
                }
                await connection.cancel()
            } catch is CancellationError {
                // Replacement/disconnect owns cleanup; never mark its newer
                // socket path stale.
            } catch {
                await self.workspaceSubscriptionLost(
                    key: key, path: path, error: error
                )
            }
        }
    }

    /// Names, once per host and serving build, what this app leaves off
    /// for that host because its peer service predates it.
    private func logUnavailableFeatures(
        key: String, version: String?, unavailable: [DaemonCompatibility.Feature]
    ) {
        let lines = DaemonCompatibility.describe(unavailable)
        let logged = "\(version ?? "")|\(lines.joined(separator: "; "))"
        guard loggedUnavailableFeatures[key] != logged else { return }
        loggedUnavailableFeatures[key] = logged
        guard !lines.isEmpty else { return }
        RemoteWorkLog.info(
            "\(hosts[key]?.displayName ?? key) serves \(version ?? "an unknown version"); these are off for it: \(lines.joined(separator: "; "))"
        )
    }

    private func stopWorkspaceSubscription(for key: String) {
        sessionOwnerDiscoveryTasks[key]?.cancel()
        sessionOwnerDiscoveryTasks[key] = nil
        sessionOwnerDiscoveryGenerations[key] = nil
        rosterSubscriptionTasks[key]?.cancel()
        rosterSubscriptionTasks[key] = nil
        teamRosterRefreshTasks[key]?.cancel()
        teamRosterRefreshTasks[key] = nil
        teamRosterRefreshGenerations[key] = nil
        teamRosterRefreshDirtyKeys.remove(key)
        teamRosterPollTasks[key]?.cancel()
        teamRosterPollTasks[key] = nil
        releaseDurableRosterLease(for: key)
    }

    private func releaseDurableRosterLease(
        for key: String, matching lease: PeerPaneHostLease? = nil
    ) {
        guard let held = durableRosterLeases[key], lease == nil || held.lease === lease else { return }
        durableRosterLeases[key] = nil
        PeerPaneHostRegistry.shared.release(held.lease)
    }

    private func durableRosterLease(
        for key: String, servingSockPath: String, spec: PeerPaneHostSpec
    ) async -> PeerPaneHostLease? {
        if let held = durableRosterLeases[key] {
            if held.servingSockPath == servingSockPath, held.endpoint == spec.hostKey {
                return held.lease
            }
            releaseDurableRosterLease(for: key)
        }

        let acquired: PeerPaneHostLease
        do {
            acquired = try await PeerPaneHostRegistry.shared.acquire(spec)
        } catch {
            return nil
        }
        guard !Task.isCancelled,
              let host = hosts[key],
              host.isConnected,
              host.activeSockPath == servingSockPath,
              host.teamHostSpec?.hostKey == spec.hostKey
        else {
            PeerPaneHostRegistry.shared.release(acquired)
            return nil
        }
        if let held = durableRosterLeases[key] {
            if held.servingSockPath == servingSockPath, held.endpoint == spec.hostKey {
                PeerPaneHostRegistry.shared.release(acquired)
                return held.lease
            }
            releaseDurableRosterLease(for: key)
        }
        durableRosterLeases[key] = DurableRosterLease(
            servingSockPath: servingSockPath, endpoint: spec.hostKey, lease: acquired
        )
        return acquired
    }

    #if DEBUG
    func installDurableRosterLeaseFixture(
        hostID: String, servingSockPath: String
    ) {
        hosts[hostID] = HostEntry(
            id: hostID, displayName: hostID, connectionState: .connected,
            workspaces: [], activeSockPath: servingSockPath,
            sshTarget: nil, remoteSockPath: nil
        )
    }

    func acquireDurableRosterLeaseForTesting(
        hostID: String, servingSockPath: String, spec: PeerPaneHostSpec, redirected: Bool = true
    ) async -> Bool {
        guard redirected else { return false }
        if let held = durableRosterLeases[hostID] {
            if held.servingSockPath == servingSockPath, held.endpoint == spec.hostKey {
                return true
            }
            releaseDurableRosterLease(for: hostID)
        }
        guard let acquired = try? await PeerPaneHostRegistry.shared.acquire(spec) else { return false }
        guard !Task.isCancelled,
              hosts[hostID]?.activeSockPath == servingSockPath
        else {
            PeerPaneHostRegistry.shared.release(acquired)
            return false
        }
        durableRosterLeases[hostID] = DurableRosterLease(
            servingSockPath: servingSockPath, endpoint: spec.hostKey, lease: acquired
        )
        return true
    }

    func invalidateDurableRosterLeaseForTesting(hostID: String) {
        releaseDurableRosterLease(for: hostID)
    }

    func hasDurableRosterLeaseForTesting(hostID: String) -> Bool {
        durableRosterLeases[hostID] != nil
    }
    #endif

    private func startTeamRosterPolling(for path: String, key: String) {
        teamRosterPollTasks[key]?.cancel()
        teamRosterPollTasks[key] = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await self.sleepForTeamRoster(Self.teamRosterPollInterval)
                guard !Task.isCancelled,
                      self.hosts[key]?.activeSockPath == path,
                      self.hosts[key]?.isConnected == true
                else { return }
                self.scheduleTeamRosterRefresh(for: path, key: key)
            }
        }
    }

    private func applyWorkspaceRoster(
        _ workspaces: [Termmesh_Peer_V1_Workspace],
        hostSockPath: String,
        key: String
    ) {
        let summaries = workspaces.map { ws in
            let layout = ws.hasLayout ? ws.layout : nil
            let counts = peerLayoutCounts(layout)
            return WorkspaceSummary(
                id: ws.workspaceID,
                title: ws.title.isEmpty ? "<workspace>" : ws.title,
                hostSockPath: hostSockPath,
                windowID: ws.windowID,
                windowTitle: ws.windowTitle,
                isDefault: ws.isDefault,
                paneCount: counts.panes,
                surfaceCount: counts.surfaces,
                busyCount: counts.busy,
                panes: peerPaneSummaries(layout)
            )
        }
        let previous = hosts[key]?.workspaces
        replaceWorkspaceRoster(summaries, for: key)
        // A host rebroadcasts its list each time a pane's folder changes, and
        // a team refresh opens a fresh connection; a `cd` loop on the host
        // would reconnect every viewer once per iteration. Teams come and go
        // with panes, so only a structural change needs a refresh.
        guard !workspaceRosterKeepsStructure(previous: previous, next: summaries) else { return }
        scheduleTeamRosterRefresh(for: hostSockPath, key: key)
    }

    private func scheduleTeamRosterRefresh(for path: String, key: String) {
        teamRosterRefreshDirtyKeys.insert(key)
        guard teamRosterRefreshTasks[key] == nil else { return }
        let generation = UUID()
        teamRosterRefreshGenerations[key] = generation
        teamRosterRefreshTasks[key] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.teamRosterRefreshGenerations[key] == generation {
                    self.teamRosterRefreshTasks[key] = nil
                    self.teamRosterRefreshGenerations[key] = nil
                    self.teamRosterRefreshDirtyKeys.remove(key)
                }
            }
            while !Task.isCancelled {
                // Coalesce a burst before opening the remote team endpoint.
                try? await self.sleepForTeamRoster(.milliseconds(200))
                guard !Task.isCancelled,
                      self.hosts[key]?.activeSockPath == path,
                      self.hosts[key]?.isConnected == true
                else { return }
                self.teamRosterRefreshDirtyKeys.remove(key)
                let teams = await self.fetchTeamRosterForRefresh(
                    hostKey: key, servingSockPath: path
                )
                guard !Task.isCancelled,
                      self.hosts[key]?.activeSockPath == path,
                      self.hosts[key]?.isConnected == true
                else { return }
                if let teams {
                    self.hosts[key]?.teams = teams
                    self.hosts[key]?.teamsConfirmedAt = Date()
                    self.hosts[key]?.lastRosterFailure = nil
                    if let host = self.hosts[key] { RemoteLiveProject.refresh(host: host) }
                }
                // A push that arrived during even a failed RPC still owns a
                // retry. Dropping it here would make one transient session-
                // owner failure leave the project roster stale indefinitely.
                guard self.teamRosterRefreshDirtyKeys.contains(key) else { return }
            }
        }
    }

    private func startTeamRosterUpdates(for path: String, key: String) {
        scheduleTeamRosterRefresh(for: path, key: key)
        startTeamRosterPolling(for: path, key: key)
    }

    private func sleepForTeamRoster(_ duration: Duration) async throws {
        #if DEBUG
        if let sleeper = teamRosterSleeperForTesting {
            try await sleeper(duration)
            return
        }
        #endif
        try await Task.sleep(for: duration)
    }

    private func fetchTeamRosterForRefresh(
        hostKey: String, servingSockPath: String
    ) async -> [RemoteTeamSummary]? {
        #if DEBUG
        if let refresh = teamRosterRefreshForTesting {
            return await refresh(hostKey, servingSockPath)
        }
        #endif
        return await fetchTeamRoster(hostKey: hostKey, servingSockPath: servingSockPath)
    }

    /// Delete a durable Project manifest this installation owns, without
    /// adopting it as a team. Used by New Project's remote-name collision
    /// when the colliding record is ours: the host answers over the normal
    /// owner-authorized `project.presentation.v1` delete, so a record another
    /// installation published is refused (`notOwner`) rather than bypassed.
    func deleteOwnedProjectRecord(hostKey: String, projectID: String) async throws {
        guard let host = hosts[hostKey], host.isConnected, let spec = host.teamHostSpec else {
            throw OwnedProjectRecordRemovalError.hostUnavailable
        }
        let lease: PeerPaneHostLease
        do {
            lease = try await PeerPaneHostRegistry.shared.acquire(spec)
        } catch {
            throw OwnedProjectRecordRemovalError.hostUnavailable
        }
        defer { PeerPaneHostRegistry.shared.release(lease) }
        let connection: PeerRelayConnection
        do {
            connection = try await PeerRelaySession.connect(hostSockPath: lease.hostSockPath)
        } catch {
            throw OwnedProjectRecordRemovalError.hostUnavailable
        }
        defer { Task { await connection.cancel() } }
        guard connection.hostCapabilities.has(PeerCapability.projectPresentationV1) else {
            throw OwnedProjectRecordRemovalError.unsupported
        }
        let response: Termmesh_Peer_V1_UpsertProjectPresentationResponse
        do {
            response = try await connection.session.deleteProjectPresentation(projectID: projectID)
        } catch {
            throw OwnedProjectRecordRemovalError.rejected(error.localizedDescription)
        }
        guard response.ok else {
            if response.errorCode == "not_owner" {
                throw OwnedProjectRecordRemovalError.notOwner
            }
            throw OwnedProjectRecordRemovalError.rejected(
                response.errorMessage.isEmpty ? response.errorCode : response.errorMessage
            )
        }
        RemoteWorkLog.info("Deleted owned Project record \(projectID) on \(hostKey)")
        // Drop the record locally right away so collision classification
        // stops naming it before the asynchronous roster refresh lands;
        // that refresh then reconciles against the host's answer.
        hosts[hostKey]?.teams.removeAll { $0.projectID == projectID }
        refreshTeamRoster(forHostKey: hostKey)
    }

    /// Longest recheck interval this app will sit through before it tells the
    /// user to do the removal on the host. The host names the interval; this
    /// only bounds how long a window the app will hold a connection open for.
    static let maximumRepairRecheckSeconds: UInt32 = 120

    /// Reclaim a name held by a Project record another installation published.
    ///
    /// The owner-authorized delete answers `notOwner` by design, so a record
    /// left by an installation that is gone — a rotated peer identity, a
    /// reinstalled app — holds its name for good, and the only escape New
    /// Project offered was a different name.
    ///
    /// Two calls, because one look at a missing surface is not evidence that a
    /// Project is dead: the first observes and the host remembers it, the
    /// second removes and is refused until the host's own observation has aged
    /// past the interval it names. The wait belongs to the host — evidence this
    /// app carried would not be evidence — so this sleeps for what it is told
    /// rather than for a constant of its own.
    func repairStaleProjectRecord(hostKey: String, projectID: String) async throws {
        guard let host = hosts[hostKey], host.isConnected, let spec = host.teamHostSpec else {
            throw StaleProjectRecordRepairError.hostUnavailable
        }
        let lease: PeerPaneHostLease
        do {
            lease = try await PeerPaneHostRegistry.shared.acquire(spec)
        } catch {
            throw StaleProjectRecordRepairError.hostUnavailable
        }
        defer { PeerPaneHostRegistry.shared.release(lease) }
        let connection: PeerRelayConnection
        do {
            connection = try await PeerRelaySession.connect(hostSockPath: lease.hostSockPath)
        } catch {
            throw StaleProjectRecordRepairError.hostUnavailable
        }
        defer { Task { await connection.cancel() } }
        guard connection.hostCapabilities.has(PeerCapability.projectPresentationRepairV1) else {
            throw StaleProjectRecordRepairError.unsupported
        }

        let observed = try await repairStep(connection, projectID: projectID, apply: false)
        // The recheck must span both looks, so wait on the same connection the
        // host recorded the first one against.
        //
        // The wait is cancellable and the step after it is destructive, so the
        // cancellation has to be honoured rather than swallowed: `try?` here
        // woke the moment the task was cancelled and then removed the record
        // anyway, which is the opposite of what cancelling asked for.
        // Waiting less than the host asked for only earns a refusal from it,
        // with nothing to say why, so a request beyond what this app serves is
        // reported instead of quietly shortened.
        guard observed.minRecheckSecs <= Self.maximumRepairRecheckSeconds else {
            throw StaleProjectRecordRepairError.tooLongToWait(observed.minRecheckSecs)
        }
        let recheck = max(1, Int(observed.minRecheckSecs))
        do {
            try await Task.sleep(for: .seconds(recheck))
        } catch {
            throw StaleProjectRecordRepairError.cancelled
        }
        guard !Task.isCancelled else { throw StaleProjectRecordRepairError.cancelled }
        let applied = try await repairStep(connection, projectID: projectID, apply: true)
        guard applied.removed else {
            throw StaleProjectRecordRepairError.rejected(
                applied.errorMessage.isEmpty ? applied.errorCode : applied.errorMessage
            )
        }

        RemoteWorkLog.info(
            "Reclaimed Project name from stale record \(projectID) on \(hostKey)"
                + (applied.backupPath.isEmpty ? "" : " (backup: \(applied.backupPath))")
        )
        // Drop the record locally right away so collision classification stops
        // naming it before the asynchronous roster refresh lands.
        hosts[hostKey]?.teams.removeAll { $0.projectID == projectID }
        refreshTeamRoster(forHostKey: hostKey)
    }

    /// Observe one manifest without changing it. Cleanup uses the host's
    /// exact live-surface count instead of inferring death from a stale row.
    func inspectProjectRecord(
        hostKey: String,
        projectID: String
    ) async throws -> Termmesh_Peer_V1_StaleProjectObservation {
        guard let host = hosts[hostKey], host.isConnected, let spec = host.teamHostSpec else {
            throw StaleProjectRecordRepairError.hostUnavailable
        }
        let lease: PeerPaneHostLease
        do {
            lease = try await PeerPaneHostRegistry.shared.acquire(spec)
        } catch {
            throw StaleProjectRecordRepairError.hostUnavailable
        }
        defer { PeerPaneHostRegistry.shared.release(lease) }
        let connection: PeerRelayConnection
        do {
            connection = try await PeerRelaySession.connect(hostSockPath: lease.hostSockPath)
        } catch {
            throw StaleProjectRecordRepairError.hostUnavailable
        }
        defer { Task { await connection.cancel() } }
        guard connection.hostCapabilities.has(PeerCapability.projectPresentationRepairV1) else {
            throw StaleProjectRecordRepairError.unsupported
        }
        let response: Termmesh_Peer_V1_RepairStaleProjectPresentationResponse
        do {
            response = try await connection.session.repairStaleProjectPresentation(
                projectID: projectID,
                apply: false
            )
        } catch {
            throw StaleProjectRecordRepairError.transport(error.localizedDescription)
        }
        if !response.ok, !response.hasObserved {
            switch response.errorCode {
            case "not_found": throw StaleProjectRecordRepairError.notFound
            case "capability_unavailable": throw StaleProjectRecordRepairError.unsupported
            default:
                throw StaleProjectRecordRepairError.rejected(
                    response.errorMessage.isEmpty ? response.errorCode : response.errorMessage
                )
            }
        }
        guard response.hasObserved else {
            throw StaleProjectRecordRepairError.rejected("the host returned no observation")
        }
        return response.observed
    }

    /// Remove state only after the host proves that no declared surface is
    /// alive. Ownership chooses the fast path; stale foreign records retain
    /// the repair protocol's second observation and exact-instance check.
    func resetDeadProjectRecord(hostKey: String, projectID: String) async throws {
        let observed = try await inspectProjectRecord(hostKey: hostKey, projectID: projectID)
        guard observed.liveSurfaces == 0 else {
            throw StaleProjectRecordRepairError.live
        }
        // Cleanup is not an explicit "stop this live Project" action. Use the
        // repair transaction even for our own record so the host rechecks
        // liveness and the exact manifest instance at the mutation boundary.
        try await repairStaleProjectRecord(hostKey: hostKey, projectID: projectID)
    }

    private func repairStep(
        _ connection: PeerRelayConnection,
        projectID: String,
        apply: Bool
    ) async throws -> Termmesh_Peer_V1_RepairStaleProjectPresentationResponse {
        let response: Termmesh_Peer_V1_RepairStaleProjectPresentationResponse
        do {
            response = try await connection.session.repairStaleProjectPresentation(
                projectID: projectID, apply: apply
            )
        } catch {
            // A refusal comes back as a response with `ok == false`. Reaching
            // here means the call never got an answer — the relay dropped
            // during the recheck wait, most often — and reporting that as
            // "the host refused" sends the user after the wrong thing.
            throw StaleProjectRecordRepairError.transport(error.localizedDescription)
        }
        guard response.ok else {
            switch response.errorCode {
            case "not_found": throw StaleProjectRecordRepairError.notFound
            case "live": throw StaleProjectRecordRepairError.live
            case "record_changed": throw StaleProjectRecordRepairError.changed
            case "capability_unavailable": throw StaleProjectRecordRepairError.unsupported
            default:
                throw StaleProjectRecordRepairError.rejected(
                    response.errorMessage.isEmpty ? response.errorCode : response.errorMessage
                )
            }
        }
        return response
    }

    /// Re-read the project roster after a manifest upsert/delete. The daemon
    /// has no team-roster push event, while the serving GUI's workspace stream
    /// cannot observe changes on the separate session owner.
    func refreshTeamRoster(forHostKey key: String) {
        guard let host = hosts[key], host.isConnected, !host.activeSockPath.isEmpty else {
            return
        }
        scheduleTeamRosterRefresh(for: host.activeSockPath, key: key)
    }

    /// Re-read everything this app believes about one connected host.
    ///
    /// Project state has no push channel at all: `ListTeams` is a plain
    /// request/response, and the roster the host does push carries workspaces
    /// and nothing else. So work done on the host itself — `tm-agent` over
    /// ssh, a manifest another installation rewrote — stays invisible here
    /// until this app asks again. The 15s poll asks for most people most of
    /// the time; when it has stopped there was no way to make it ask.
    ///
    /// It stops for a reason worth naming. Session-owner discovery retries on
    /// a fixed ladder and then gives up for good, and every later
    /// `fetchTeamRoster` returns early on the `unresolved` route it left
    /// behind — so `teams` freezes for the rest of the session with the host
    /// still reading `connected`. Going back through the connect-time fetch
    /// restarts that discovery, which is the part a bare roster re-read
    /// cannot do.
    ///
    /// This is not a reconnect. The ssh tunnel, the relays, and every open
    /// pane stay exactly as they are; `retryConnectingHost` is the heavier
    /// tool for a host that has actually stopped answering. What it does cost
    /// is the connect-time work: capabilities, serving version, CLI bin dirs,
    /// the workspace roster, and a re-armed subscription and poll.
    ///
    /// Returns false when the host is not in a state that can be re-read, so
    /// the caller can say why instead of showing a spinner over nothing.
    @discardableResult
    func resyncConnectedHost(_ host: HostEntry) -> Bool {
        guard let current = hosts[host.id], current.isConnected,
              !current.activeSockPath.isEmpty
        else {
            RemoteWorkLog.info(
                "Resync skipped for \(host.displayName): the host is not connected"
            )
            return false
        }
        // Re-entry would cancel the fetch already in flight and start the same
        // work over, which reads as a hang rather than as progress.
        guard !fetchInFlight.contains(host.id) else {
            RemoteWorkLog.info(
                "Resync already running for \(current.displayName)"
            )
            return true
        }
        RemoteWorkLog.info("Resyncing \(current.displayName) from the host")
        fetchWorkspaces(
            for: current.activeSockPath,
            key: host.id,
            provenance: current.hostCLIBinDirsProvenance
        )
        return true
    }

    /// Read team/project manifests from their owning endpoint. Ordinary hosts
    /// reuse the serving socket. A redirecting Mac gets a short registry lease
    /// to its advertised session owner for the whole ListTeams RPC.
    /// Record, once and in one shape, why a roster read did not confirm this
    /// host's Projects.
    ///
    /// Every early return below used to end differently — four logged their
    /// own sentence and one returned in complete silence — and none of them
    /// left anything the UI could read. So a roster that had stopped
    /// refreshing was indistinguishable, on screen, from one that agreed with
    /// the host. Routing them all through here also keeps the repeated
    /// failure a single identical line, which the file's repeat folding then
    /// collapses instead of interleaving two alternating messages.
    private func noteRosterFailure(_ key: String, _ reason: String) {
        hosts[key]?.lastRosterFailure = reason
        RemoteWorkLog.info(
            "Project roster not refreshed for \(hosts[key]?.displayName ?? key): \(reason)"
        )
    }

    /// Test hook: hold a host in the state a failed roster read leaves it in —
    /// previous entries kept, still connected — or clear it as a successful
    /// read does. The real cause is a transport or name-resolution failure on
    /// a live machine, which no test can arrange from outside.
    func setDebugRosterFailure(hostKey: String, reason: String?) {
        hosts[hostKey]?.lastRosterFailure = reason
    }

    private func fetchTeamRoster(
        hostKey key: String,
        servingSockPath: String
    ) async -> [RemoteTeamSummary]? {
        guard let host = hosts[key] else { return nil }
        let previous = host.teams
        var live: [RemoteTeamSummary]? = nil
        if let connection = try? await PeerRelaySession.connect(hostSockPath: servingSockPath) {
            if connection.hostCapabilities.has(PeerCapability.projectPresentationLiveV1) {
                if let teams = try? await connection.session.listTeams() {
                    live = teams.filter { !$0.liveWorkspaceID.isEmpty }.map {
                        var summary = Self.remoteTeamSummary($0)
                        summary.isGUILive = true
                        summary.liveWorkspaceID = $0.liveWorkspaceID
                        summary.sourceEndpoint = host.paneHostSpec.hostKey
                        return summary
                    }
                }
            } else { live = [] }
            await connection.cancel()
        }
        let durable = await fetchDurableTeamRoster(hostKey: key, servingSockPath: servingSockPath)
        guard hosts[key]?.activeSockPath == servingSockPath else { return nil }
        hosts[key]?.guiRosterVerified = live != nil
        hosts[key]?.daemonRosterVerified = durable != nil
        return Self.mergeProjectRosters(previous: previous, gui: live, durable: durable)
    }

    nonisolated static func mergeProjectRosters(
        previous: [RemoteTeamSummary], gui: [RemoteTeamSummary]?, durable: [RemoteTeamSummary]?
    ) -> [RemoteTeamSummary]? {
        guard gui != nil || durable != nil else { return nil }
        func stale(_ isGUI: Bool) -> [RemoteTeamSummary] {
            previous.filter { $0.isGUILive == isGUI }.map {
                var record = $0
                record.rosterVerified = false
                return record
            }
        }
        return (gui ?? stale(true)) + (durable ?? stale(false))
    }

    private func fetchDurableTeamRoster(
        hostKey key: String,
        servingSockPath: String
    ) async -> [RemoteTeamSummary]? {
        guard let host = hosts[key], host.teamRouteResolved else {
            noteRosterFailure(key, "the session-owner route is unresolved")
            return nil
        }

        let rosterSockPath: String
        let teamEndpoint: PeerPaneHostKey
        let rosterLease: PeerPaneHostLease?
        let redirected = host.redirectsTeamWorkToSessionHost
        if host.redirectsTeamWorkToSessionHost {
            guard let spec = host.teamHostSpec else {
                noteRosterFailure(key, "the session-owner redirect has no endpoint")
                return nil
            }
            RemoteWorkLog.info(
                "Probing session-owner daemon for \(host.displayName): \(spec.hostKey)"
            )
            guard let lease = await durableRosterLease(
                for: key, servingSockPath: servingSockPath, spec: spec
            ) else {
                noteRosterFailure(key, "the session-owner tunnel failed")
                if let endpoint = host.teamHostSpec?.hostKey,
                   hosts[key]?.activeSockPath == servingSockPath,
                   hosts[key]?.teamHostReadiness.endpoint == endpoint {
                    hosts[key]?.teamHostReadiness = .unreachable(endpoint)
                }
                return nil
            }
            rosterSockPath = lease.hostSockPath
            teamEndpoint = spec.hostKey
            rosterLease = lease
        } else {
            rosterSockPath = servingSockPath
            teamEndpoint = host.paneHostSpec.hostKey
            rosterLease = nil
        }
        guard !Task.isCancelled else { return nil }
        let connection: PeerRelayConnection
        do {
            connection = try await PeerRelaySession.connect(hostSockPath: rosterSockPath)
        } catch {
            noteRosterFailure(key, "the session-owner handshake failed: \(error)")
            if let rosterLease {
                releaseDurableRosterLease(for: key, matching: rosterLease)
            }
            if redirected,
               hosts[key]?.activeSockPath == servingSockPath,
               hosts[key]?.teamHostReadiness.endpoint == teamEndpoint {
                hosts[key]?.teamHostReadiness = .unreachable(teamEndpoint)
            }
            return nil
        }
        if !Task.isCancelled, let current = hosts[key]?.teamHostReadiness {
            let snapshot = Self.teamHostCapabilitySnapshot(
                endpoint: teamEndpoint,
                capabilities: connection.hostCapabilities,
                appVersion: connection.hostAppVersion,
                redirectedFromServingEndpoint: redirected
            )
            hosts[key]?.teamHostReadiness = acceptingTeamHostSnapshot(
                current: current,
                expectedEndpoint: hosts[key]?.teamHostSpec?.hostKey,
                servingPathMatches: hosts[key]?.activeSockPath == servingSockPath,
                snapshot: snapshot
            )
            RemoteWorkLog.info(
                "Session-owner daemon ready for \(host.displayName): \(teamEndpoint)"
            )
        }
        return await withTaskCancellationHandler {
            guard connection.hostCapabilities.has(PeerCapability.teamRosterV1) else {
                await connection.cancel()
                return []
            }
            guard let reported = try? await connection.session.listTeams() else {
                await connection.cancel()
                // The one failure on this path that said nothing at all. A
                // roster frozen here looked exactly like one the host had just
                // confirmed, which is what made a deleted Project impossible
                // to explain from inside the app.
                noteRosterFailure(key, "the host did not answer ListTeams")
                return nil
            }
            await connection.cancel()
            return reported.filter { $0.liveWorkspaceID.isEmpty }.map {
                var summary = Self.remoteTeamSummary($0)
                summary.sourceEndpoint = teamEndpoint
                return summary
            }
        } onCancel: {
            // Cooperative cancellation does not wake an NWConnection read by
            // itself. Closing the transport is what releases listTeams, its
            // timeout helper, and the session-owner SSH lease promptly.
            Task { await connection.cancel() }
        }
    }

    nonisolated static func remoteTeamSummary(
        _ team: Termmesh_Peer_V1_Team
    ) -> RemoteTeamSummary {
        RemoteTeamSummary(
            name: team.name,
            teamUUID: team.teamUuid,
            workingDirectory: team.workingDirectory,
            projectRootPath: team.projectRoot.isEmpty ? nil : team.projectRoot,
            agentNames: team.agentNames,
            projectID: team.projectID,
            leaderSurfaceID: team.leaderSurfaceID,
            leaderCLI: team.leaderCli,
            leaderModel: team.leaderModel,
            members: team.members.map { member in
                RemoteTeamSummary.Member(
                    name: member.name,
                    agentInstanceID: member.agentInstanceID,
                    cli: member.cli,
                    model: member.model,
                    agentType: member.agentType,
                    color: member.color,
                    workingDirectory: member.workingDirectory,
                    surfaceID: member.surfaceID,
                    surfaceType: member.surfaceType,
                    hostFingerprint: member.hostFingerprint,
                    hostDisplayName: member.hostDisplayName,
                    hostSurfaceID: member.hostSurfaceID
                )
            },
            presentationRevision: team.presentationRevision,
            presentationOwnedByRequester: team.presentationOwnedByRequester,
            leaderProcessActive: team.leaderProcessActive,
            leaderProcessActiveKnown: team.leaderProcessActiveKnown,
            delegationState: ProjectDelegationState(
                configuredRaw: team.delegationConfigured,
                effectiveRaw: team.delegationEffective,
                pendingRaw: team.delegationPending
            )
        )
    }

    /// A dead subscription is a stale sidebar, not an empty remote machine.
    /// Rebuild only the roster stream: the pane relays own the shared tunnel's
    /// refresh decision, so a sidebar read failure must not tear down every
    /// attached pane.
    private func workspaceSubscriptionLost(
        key: String,
        path: String,
        error: Error
    ) async {
        guard hosts[key]?.activeSockPath == path,
              hosts[key]?.isConnected == true
        else { return }
        #if DEBUG
        dlog("peer.sidebar.roster.lost key=\(key) error=\(error)")
        #endif
        RemoteWorkLog.info(
            "Workspace roster stream stopped for \(hosts[key]?.displayName ?? key): \(error.localizedDescription) — reconnecting"
        )
        if let lease = sidebarLeases[key] {
            guard sidebarLeases[key] === lease,
                  lease.hostSockPath == path,
                  hosts[key]?.activeSockPath == path,
                  hosts[key]?.isConnected == true
            else { return }
            // Re-run the normal authenticated fetch on the existing tunnel.
            fetchWorkspaces(
                for: lease.hostSockPath,
                key: key,
                provenance: hosts[key]?.hostCLIBinDirsProvenance
            )
            return
        }

        // A direct/borrowed socket has no process this store can replace. Keep
        // the old honest failure behavior instead of leaving a green stale row.
        hosts[key]?.connectionState = .failed(Self.unreachableReason)
        hosts[key]?.clearAuthenticatedHostCLIBinDirs()
        TeamOrchestrator.shared.markRemoteAgentsUnreachable(
            hostKey: key, reason: Self.unreachableReason
        )
    }

    /// Keep sidebar pane details and busy state in lockstep with an open live
    /// mirror. The mirror already receives each host layout push, so reuse it
    /// instead of adding a second poll or RPC on the main actor.
    func recordLiveMirrorLayout(
        _ layout: Termmesh_Peer_V1_WorkspaceLayout,
        hostKey: PeerPaneHostKey,
        workspaceIDs: Set<Data>
    ) {
        guard let hostID = hosts.values.first(where: {
            $0.paneHostSpec.hostKey == hostKey
        })?.id,
        let index = hosts[hostID]?.workspaces.firstIndex(where: {
            workspaceIDs.contains($0.id)
        }),
        let current = hosts[hostID]?.workspaces[index]
        else { return }

        let counts = peerLayoutCounts(layout)
        var workspaces = hosts[hostID]?.workspaces ?? []
        workspaces[index] = WorkspaceSummary(
            id: current.id,
            title: current.title,
            hostSockPath: current.hostSockPath,
            windowID: current.windowID,
            windowTitle: current.windowTitle,
            isDefault: current.isDefault,
            paneCount: counts.panes,
            surfaceCount: counts.surfaces,
            busyCount: counts.busy,
            panes: peerPaneSummaries(layout)
        )
        replaceWorkspaceRoster(workspaces, for: hostID)
    }

    /// `host` is the sidebar group the row was rendered under — used for
    /// the relay window's display name. (The old `hosts[path]` lookup was
    /// always nil for SSH hosts: `hosts` is keyed by stableKey, not by
    /// sock path.)
    func openWorkspace(_ workspace: WorkspaceSummary, host: HostEntry) {
        let path = workspace.hostSockPath
        let displayName = host.displayName
        Task {
            do {
                let conn = try await PeerRelaySession.connect(hostSockPath: path)
                let workspaces: [Termmesh_Peer_V1_Workspace]
                do {
                    workspaces = try await conn.session.listWorkspaces()
                } catch {
                    await conn.cancel()
                    return
                }
                await conn.cancel()
                guard let chosen = workspaces.first(where: { $0.workspaceID == workspace.id })
                    ?? workspaces.first
                else { return }
                PeerClientCoordinator.shared.openWorkspaceRelayForSidebar(
                    hostSockPath: path,
                    workspace: chosen,
                    hostDisplayName: displayName
                )
            } catch {
                NSLog("[remote-host-store] openWorkspace failed: %@", String(describing: error))
            }
        }
    }

    /// Phase 1 remote pane primitive: surface picker + attach into the
    /// current workspace. SSH hosts lease their own tunnel (`.ssh` spec) so
    /// the pane survives the origin relay closing and reconnects; direct
    /// hosts ride the shared live socket (`.direct`).
    func openSurfaceAsPane(_ host: HostEntry) {
        let spec = host.paneHostSpec
        Task {
            await PeerClientCoordinator.shared.openRemotePane(spec: spec)
        }
    }

    /// Sidebar workspace row entry — like `openSurfaceAsPane`, but scoped
    /// to a single remote workspace's surfaces instead of the whole host.
    /// A one-surface workspace attaches directly with no picker; a
    /// multi-surface one opens a picker restricted to that workspace.
    func openWorkspaceSurfaceAsPane(_ workspace: WorkspaceSummary, host: HostEntry) {
        let spec = host.paneHostSpec
        Task {
            await PeerClientCoordinator.shared.openWorkspaceSurfaceAsPane(
                spec: spec, workspaceID: workspace.id
            )
        }
    }

    /// Sidebar pane row entry — attach that one pane beside the focused pane
    /// of the current workspace, without a picker and without opening the
    /// remote workspace as a mirror first.
    func openPaneInCurrentWorkspace(_ pane: RemotePaneSummary, workspace: WorkspaceSummary, host: HostEntry) {
        let spec = host.paneHostSpec
        Task {
            await PeerClientCoordinator.shared.openWorkspaceSurfaceAsPane(
                spec: spec, workspaceID: workspace.id, surfaceID: pane.id
            )
        }
    }

    func paletteShellHost(_ shell: PaletteRemoteShell) -> HostEntry? {
        guard let host = hosts[shell.hostID],
              host.activeSockPath == shell.socketPath,
              host.servingHostInstanceID == shell.hostInstanceID,
              PaletteRemoteShell.rows(for: host, isThisMac: host.paneHostSpec.targetsThisMac)
                .contains(where: { $0.workspaceID == shell.workspaceID && $0.surfaceID == shell.surfaceID })
        else { return nil }
        return host
    }

    /// Open this host workspace as a main-window workspace mirror.
    /// live=true (Phase 2B): host-authoritative layout sync; false
    /// (Phase 2A): one-shot snapshot placement, local layout afterwards.
    /// `host` is the sidebar group the row was rendered under — its spec
    /// decides SSH vs direct. SSH hosts open over an owned `.ssh` tunnel so
    /// the mirror survives the origin relay closing and daemon/network
    /// reconnects (the tunnel's local socket is re-derived per reconnect);
    /// direct hosts fall back to `.direct` on the live socket.
    /// `select: false` from the socket path — `peer.workspace.open_mirror` is
    /// not a focus-intent method, so it must not pull the user onto the new
    /// workspace. The sidebar keeps the default, because clicking there is
    /// explicit focus intent.
    func openWorkspaceAsMirror(
        _ workspace: WorkspaceSummary,
        host: HostEntry,
        live: Bool = true,
        select: Bool = true,
        alertOnFailure: Bool = true
    ) {
        let spec = host.paneHostSpec
        Task {
            await PeerClientCoordinator.shared.openRemoteWorkspaceMirror(
                spec: spec,
                workspaceID: workspace.id,
                live: live,
                select: select,
                alertOnFailure: alertOnFailure
            )
        }
    }

    // MARK: - Workspace CRUD (workspace.lifecycle.v1)
    //
    // Each op opens its own one-shot connection (mirrors fetchWorkspaces'
    // connect → RPC → cancel pattern), never reusing a live subscription
    // session — createWorkspace in particular must run on a session whose
    // receive loop isn't already pumping (PeerSession's single-reader
    // invariant). Failures are logged inline, never surfaced via NSAlert
    // (socket focus policy: no app-activation side effects from sidebar
    // actions). Callers are expected to have already gated the triggering
    // UI on `host.supportsWorkspaceLifecycle == true`; these methods don't
    // re-check it themselves so a stale cache can't silently no-op an
    // explicit user action — the host-side RPC is the real gate.

    /// Creates a workspace on `host`, then re-fetches the roster so the new
    /// entry appears. The RPC's returned workspace id isn't consumed
    /// directly — the sidebar always reflects the host's own listing.
    func createWorkspace(host: HostEntry, title: String) {
        let path = host.activeSockPath
        let key = host.id
        guard !path.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let conn = try await PeerRelaySession.connect(hostSockPath: path)
                do {
                    // The daemon seeds the first pane at creation, so the
                    // workspace is born with a shell — no client-side
                    // NewTab needed here.
                    _ = try await conn.session.createWorkspace(title: title)
                } catch {
                    #if DEBUG
                    dlog("peer.sidebar.createWorkspace rpc-fail key=\(key) error=\(error)")
                    #endif
                }
                await conn.cancel()
            } catch {
                #if DEBUG
                dlog("peer.sidebar.createWorkspace connect-fail key=\(key) error=\(error)")
                #endif
                return
            }
            // Small settle for the daemon to apply NewTab before the
            // roster refetch, so the row lands already populated.
            try? await Task.sleep(nanoseconds: 400_000_000)
            self.fetchWorkspaces(
                for: path, key: key,
                provenance: self.hosts[key]?.hostCLIBinDirsProvenance
            )
        }
    }

    /// Renames `workspace` on `host`. The rename RPC is fire-and-forget
    /// (no reply frame) — the re-fetch below is what surfaces the result.
    func renameWorkspace(_ workspace: WorkspaceSummary, host: HostEntry, title: String) {
        let path = host.activeSockPath
        let key = host.id
        guard !path.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let conn = try await PeerRelaySession.connect(hostSockPath: path)
                do {
                    try await conn.session.renameWorkspace(workspaceID: workspace.id, title: title)
                } catch {
                    #if DEBUG
                    dlog("peer.sidebar.renameWorkspace rpc-fail key=\(key) error=\(error)")
                    #endif
                }
                await conn.cancel()
            } catch {
                #if DEBUG
                dlog("peer.sidebar.renameWorkspace connect-fail key=\(key) error=\(error)")
                #endif
                return
            }
            self.fetchWorkspaces(
                for: path, key: key,
                provenance: self.hosts[key]?.hostCLIBinDirsProvenance
            )
        }
    }

    /// Deletes `workspace` on `host`. Fire-and-forget RPC — the host pushes
    /// `WorkspaceUpdate.workspaceRemoved` to any attached mirror sessions
    /// (`PeerWorkspaceMirrorController.markHostWorkspaceGone()` auto-closes
    /// those via `TabManager.closeWorkspace`), and this sidebar's own
    /// re-fetch drops the row.
    func deleteWorkspace(_ workspace: WorkspaceSummary, host: HostEntry) {
        let path = host.activeSockPath
        let key = host.id
        guard !path.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let conn = try await PeerRelaySession.connect(hostSockPath: path)
                do {
                    try await conn.session.deleteWorkspace(workspaceID: workspace.id)
                } catch {
                    #if DEBUG
                    dlog("peer.sidebar.deleteWorkspace rpc-fail key=\(key) error=\(error)")
                    #endif
                }
                await conn.cancel()
            } catch {
                #if DEBUG
                dlog("peer.sidebar.deleteWorkspace connect-fail key=\(key) error=\(error)")
                #endif
                return
            }
            self.fetchWorkspaces(
                for: path, key: key,
                provenance: self.hosts[key]?.hostCLIBinDirsProvenance
            )
        }
    }
}

/// Why an operator repair of a record this installation does not own did not
/// happen. `live` and `changed` are refusals by the host, not failures: it
/// re-checks the record itself and will not remove one that came back.
enum StaleProjectRecordRepairError: LocalizedError {
    case hostUnavailable
    case unsupported
    case notFound
    case live
    case changed
    case cancelled
    case transport(String)
    case tooLongToWait(UInt32)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .hostUnavailable:
            "The host is not connected."
        case .unsupported:
            "This host cannot reclaim a name held by another installation. Update the remote "
                + "term-mesh daemon and restart it."
        case .notFound:
            "The host no longer holds that Project record."
        case .live:
            "That Project is running on the host. Open it instead of removing its record."
        case .changed:
            "The Project record changed while it was being checked. Try again."
        case .cancelled:
            "The name reclaim was cancelled before the host was asked to remove anything."
        case .transport(let detail):
            "Lost the connection to the host while reclaiming the name: \(detail)"
        case .tooLongToWait(let seconds):
            "The host wants \(seconds)s between its two checks, longer than this app waits. "
                + "Remove the record on the host instead."
        case .rejected(let detail):
            "The host refused to remove the Project record: \(detail)"
        }
    }
}

enum OwnedProjectRecordRemovalError: LocalizedError {
    case hostUnavailable
    case unsupported
    case notOwner
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .hostUnavailable:
            "The host is not connected."
        case .unsupported:
            "The remote daemon does not support Project record deletion. Update and restart it."
        case .notOwner:
            "Another installation owns this Project record, so it cannot be deleted from here. "
                + "Use Reclaim Name if nothing behind it is still running."
        case .rejected(let detail):
            "The host refused to delete the Project record: \(detail)"
        }
    }
}
