import Foundation
import PeerProto

/// Views an existing GUI-owned team without adopting its control plane.
@MainActor
final class RemoteLiveProject {
    struct BoardContext {
        let workspaceID: UUID
        let teamName: String
        let teamUUID: String
        let projectID: String
        let liveWorkspaceID: Data
        let leaderSurfaceID: Data
        let presentationRevision: UInt64
        let delegationState: ProjectDelegationState
        let workerCount: Int
        let hostSpec: PeerPaneHostSpec
        fileprivate let viewerGeneration: UUID
    }

    enum DelegationError: LocalizedError {
        case unavailable, refused(String), invalidResponse, staleViewer
        var errorDescription: String? {
            switch self {
            case .unavailable: return "The Project owner is unavailable."
            case .refused(let message): return message
            case .invalidResponse: return "The Project owner returned an invalid delegation state."
            case .staleViewer: return "This Project viewer is no longer current."
            }
        }
    }

    private static var viewers: [String: RemoteLiveProject] = [:]
    private static var boardContexts: [UUID: BoardContext] = [:]
    private static var opening: Set<String> = []
    private static var delegationRequests: [UUID: UInt64] = [:]
    private weak var workspace: Workspace?
    private weak var tabManager: TabManager?
    private let hostID: String
    private let projectID: String
    private let endpoint: PeerPaneHostKey
    private let workspaceID: UUID
    private let viewerGeneration = UUID()
    private var updating = false
    private var lastSurfaceIDs: Set<Data> = []

    #if DEBUG
    static func workspaceForTesting(projectID: String) -> Workspace? {
        viewers.values.first { $0.projectID == projectID }?.workspace
    }

    static func boardContextForTesting(projectID: String) -> BoardContext? {
        guard let workspace = workspaceForTesting(projectID: projectID) else { return nil }
        return boardContexts[workspace.id]
    }

    static func adoptForTesting(
        host: HostEntry, project: RemoteTeamSummary, workspace: Workspace, tabManager: TabManager
    ) {
        viewers["\(host.paneHostSpec.hostKey)|\(project.projectID)"] = RemoteLiveProject(
            host: host, project: project, workspace: workspace, tabManager: tabManager
        )
    }
    #endif

    static func ownsWorkspace(_ workspaceID: UUID) -> Bool {
        viewers.values.contains { $0.workspaceID == workspaceID }
    }

    static func boardContext(for workspaceID: UUID?) -> BoardContext? {
        workspaceID.flatMap { boardContexts[$0] }
    }

    static func detach(workspaceID: UUID) {
        boardContexts[workspaceID] = nil
        delegationRequests[workspaceID] = nil
        viewers = viewers.filter { $0.value.workspaceID != workspaceID }
    }

    /// Window closure bypasses TabManager.closeWorkspace. Retained SwiftUI
    /// managers must not keep remote viewers selectable without a window.
    static func closeViewers(in manager: TabManager) {
        for workspace in manager.tabs where ownsWorkspace(workspace.id) || boardContexts[workspace.id] != nil {
            manager.closeWorkspace(workspace)
        }
    }

    static func setDelegationLevel(
        workspaceID: UUID, level: ProjectDelegationLevel
    ) async throws -> ProjectDelegationState {
        guard let context = boardContexts[workspaceID] else { throw DelegationError.staleViewer }
        let request = (delegationRequests[workspaceID] ?? 0) &+ 1
        delegationRequests[workspaceID] = request
        let lease: PeerPaneHostLease
        do {
            lease = try await PeerPaneHostRegistry.shared.acquire(context.hostSpec)
        } catch { throw DelegationError.unavailable }
        defer { PeerPaneHostRegistry.shared.release(lease) }
        let params: [String: Any] = [
            "team_name": context.teamName, "team_uuid": context.teamUUID,
            "project_id": context.projectID,
            "live_workspace_id": context.liveWorkspaceID.base64EncodedString(),
            "leader_surface_id": context.leaderSurfaceID.base64EncodedString(),
            "presentation_revision": context.presentationRevision,
            "level": level.rawValue,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: params),
              let json = String(data: data, encoding: .utf8),
              let connection = try? await PeerRelaySession.connect(
                hostSockPath: lease.hostSockPath
              ) else { throw DelegationError.unavailable }
        defer { Task { await connection.cancel() } }
        let response: Termmesh_Peer_V1_TeamCallResponse
        do {
            response = try await connection.session.callTeam(
                method: "team.delegation.configure", paramsJSON: json
            )
        } catch { throw DelegationError.unavailable }
        guard response.ok else {
            throw DelegationError.refused(response.errorMessage)
        }
        guard let resultData = response.resultJson.data(using: .utf8),
              let result = try? JSONSerialization.jsonObject(with: resultData) as? [String: Any]
        else { throw DelegationError.invalidResponse }
        guard ProjectDelegationLevel(rawValue: result["configured"] as? String ?? "") != nil,
              ProjectDelegationLevel(rawValue: result["effective"] as? String ?? "") != nil
        else { throw DelegationError.invalidResponse }
        guard delegationRequests[workspaceID] == request,
              let current = boardContexts[workspaceID],
              current.viewerGeneration == context.viewerGeneration,
              current.teamUUID == context.teamUUID, current.projectID == context.projectID,
              current.liveWorkspaceID == context.liveWorkspaceID,
              current.leaderSurfaceID == context.leaderSurfaceID
        else { throw DelegationError.staleViewer }
        // The mutation reply proves only that the owner accepted the write.
        // Re-read the exact Project on the same authenticated session so the
        // visible state still comes from the owner roster, without polling.
        let teams: [Termmesh_Peer_V1_Team]
        do {
            teams = try await connection.session.listTeams()
        } catch { throw DelegationError.unavailable }
        guard let wire = teams.first(where: {
            $0.name == context.teamName && $0.teamUuid == context.teamUUID
                && $0.projectID == context.projectID
                && $0.liveWorkspaceID == context.liveWorkspaceID
                && $0.leaderSurfaceID == context.leaderSurfaceID
                && $0.presentationRevision >= context.presentationRevision
        }) else { throw DelegationError.staleViewer }
        let authoritative = RemoteHostStore.remoteTeamSummary(wire).delegationState
        guard delegationRequests[workspaceID] == request,
              let refreshed = boardContexts[workspaceID],
              refreshed.viewerGeneration == context.viewerGeneration,
              refreshed.teamUUID == context.teamUUID,
              refreshed.projectID == context.projectID,
              refreshed.liveWorkspaceID == context.liveWorkspaceID,
              refreshed.leaderSurfaceID == context.leaderSurfaceID,
              wire.presentationRevision >= refreshed.presentationRevision
        else { throw DelegationError.staleViewer }
        boardContexts[workspaceID] = BoardContext(
            workspaceID: workspaceID, teamName: context.teamName, teamUUID: context.teamUUID,
            projectID: context.projectID, liveWorkspaceID: context.liveWorkspaceID,
            leaderSurfaceID: context.leaderSurfaceID,
            presentationRevision: wire.presentationRevision,
            delegationState: authoritative, workerCount: wire.members.count,
            hostSpec: context.hostSpec, viewerGeneration: context.viewerGeneration
        )
        NotificationCenter.default.post(name: .reviewBoardSnapshotDidChange, object: nil)
        return authoritative
    }

    private func updateBoardContext(
        host: HostEntry, project: RemoteTeamSummary, allowIncarnationChange: Bool = false
    ) {
        if let current = Self.boardContexts[workspaceID],
           current.viewerGeneration == viewerGeneration {
            let sameIncarnation = current.liveWorkspaceID == project.liveWorkspaceID
                && current.leaderSurfaceID == project.leaderSurfaceID
            if !sameIncarnation && !allowIncarnationChange { return }
            if sameIncarnation && project.presentationRevision < current.presentationRevision {
                return
            }
        }
        Self.boardContexts[workspaceID] = BoardContext(
            workspaceID: workspaceID, teamName: project.name, teamUUID: project.teamUUID,
            projectID: project.projectID, liveWorkspaceID: project.liveWorkspaceID,
            leaderSurfaceID: project.leaderSurfaceID,
            presentationRevision: project.presentationRevision,
            delegationState: project.delegationState, workerCount: project.members.count,
            hostSpec: host.paneHostSpec, viewerGeneration: viewerGeneration
        )
    }

    private init(host: HostEntry, project: RemoteTeamSummary, workspace: Workspace, tabManager: TabManager) {
        hostID = host.id
        projectID = project.projectID
        endpoint = host.paneHostSpec.hostKey
        workspaceID = workspace.id
        self.workspace = workspace
        self.tabManager = tabManager
    }

    static func open(host: HostEntry, project: RemoteTeamSummary, tabManager: TabManager,
                     select: Bool) async -> Bool {
        guard project.isGUILive, project.rosterVerified, host.isConnected,
              project.sourceEndpoint == host.paneHostSpec.hostKey else { return false }
        let key = "\(host.paneHostSpec.hostKey)|\(project.projectID)"
        if let viewer = viewers[key], let workspace = viewer.workspace,
           let owner = AppDelegate.shared?.tabManagerFor(tabId: workspace.id),
           owner.tabs.contains(where: { $0 === workspace }) {
            // A workspace may have moved to another live window.
            viewer.tabManager = owner
            let result = await viewer.update(host: host, project: project)
            if select {
                owner.selectWorkspace(workspace)
                ReviewBoardSettings.setVisible(true)
            }
            return result
        }
        if let stale = viewers[key] {
            RemoteWorkLog.info("Discarding windowless Project viewer: \(project.name)")
            detach(workspaceID: stale.workspaceID)
            if let workspace = stale.workspace, let owner = stale.tabManager {
                owner.closeWorkspace(workspace)
            }
        }
        guard AppDelegate.shared?.windowId(for: tabManager) != nil else { return false }
        guard opening.insert(key).inserted else { return false }
        defer { opening.remove(key) }
        let workspace = tabManager.addWorkspace(select: false)
        let anchor = workspace.focusedPanelId
        let viewer = RemoteLiveProject(host: host, project: project, workspace: workspace, tabManager: tabManager)
        viewers[key] = viewer
        viewer.updateBoardContext(host: host, project: project)
        workspace.setCustomTitle("[\(project.name)] · \(host.displayName)")
        let result = await viewer.update(host: host, project: project)
        if let leader = workspace.panelID(forPeerSurfaceID: project.leaderSurfaceID) {
            TeamOrchestrator.shared.finalizeRestoredProjectLayout(
                projectID: "gui:\(key)", workspace: workspace,
                anchorPanelID: anchor, leaderPanelID: leader,
                agentPanelIDs: attachTargets(for: project).dropFirst().compactMap {
                    workspace.panelID(forPeerSurfaceID: $0.surfaceID)
                },
                restoreFocus: false
            )
        }
        if select {
            tabManager.selectWorkspace(workspace)
            ReviewBoardSettings.setVisible(true)
        }
        return result
    }

    struct AttachTarget: Equatable {
        let surfaceID: Data
        let title: String
        /// nil for the leader, which is not an agent member.
        let agentName: String?
        let color: String
        /// nil for a surface on the publishing Mac; otherwise the mesh host
        /// key fingerprint of the third host that runs it.
        let hostFingerprint: String?
        let hostDisplayName: String
    }

    /// The surfaces this viewer must attach for the Project to count as open.
    ///
    /// The publishing Mac gives a member's surface ID only for a pane it runs
    /// itself. A member whose pane runs on a third host, such as an executor
    /// placed on mac-sub, comes with that host's fingerprint and its surface
    /// there instead, or with neither from an app that predates those fields;
    /// a member with neither has nothing to attach and must not make the open
    /// report failure. The leader always stays a target, because the Project
    /// cannot open without it.
    static func attachTargets(for project: RemoteTeamSummary) -> [AttachTarget] {
        var targets = [AttachTarget(surfaceID: project.leaderSurfaceID, title: "Leader", agentName: nil, color: "",
                                    hostFingerprint: nil, hostDisplayName: "")]
        for member in project.members {
            if !member.surfaceID.isEmpty {
                targets.append(AttachTarget(surfaceID: member.surfaceID, title: member.name, agentName: member.name, color: member.color,
                                            hostFingerprint: nil, hostDisplayName: ""))
            } else if !member.hostFingerprint.isEmpty, !member.hostSurfaceID.isEmpty {
                targets.append(AttachTarget(surfaceID: member.hostSurfaceID, title: member.name,
                                            agentName: member.name, color: member.color, hostFingerprint: member.hostFingerprint,
                                            hostDisplayName: member.hostDisplayName))
            }
        }
        return targets
    }

    /// Attaches each target missing from `workspace` through `lease`. Returns
    /// false only when the workspace left its window, which ends the update.
    private func attach(
        _ targets: [AttachTarget], lease: PeerPaneHostLease, surfaces: [Termmesh_Peer_V1_SurfaceInfo],
        spec: PeerPaneHostSpec, workspace: Workspace, owner: TabManager, complete: inout Bool
    ) async -> Bool {
        for target in targets {
            let surfaceID = target.surfaceID
            guard !surfaceID.isEmpty,
                  let surface = surfaces.first(where: { $0.surfaceID == surfaceID && $0.attachable }) else {
                complete = false
                continue
            }
            guard AppDelegate.shared?.tabManagerFor(tabId: workspace.id) === owner,
                  owner.tabs.contains(where: { $0 === workspace }) else { return false }
            if let id = workspace.panelID(forPeerSurfaceID: surfaceID) {
                let session = workspace.remoteAgentPaneSessions[id]
                if session == nil || (session?.isTorndown == false && session?.relayStartupState != .failed
                                      && session?.isRelayEnded == false) { continue }
            }
            let previous = workspace.panelID(forPeerSurfaceID: surfaceID)
            guard let session = try? await PeerPaneSession.attach(
                lease: lease, surface: surface, title: target.title, spec: spec,
                manualIO: RelayManualIO.isEnabled
            ) else { complete = false; continue }
            guard AppDelegate.shared?.tabManagerFor(tabId: workspace.id) === owner,
                  owner.tabs.contains(where: { $0 === workspace }) else {
                session.teardown()
                return false
            }
            let panelID: UUID?
            if surface.surfaceType == "agent" {
                panelID = workspace.openRemoteAgentPane(session: session, focus: false,
                    agentName: target.agentName, color: target.color)?.id
            } else {
                panelID = workspace.openRemotePane(session: session, focus: false, lifetime: .keepAlive)?.id
            }
            guard panelID != nil else { session.teardown(); complete = false; continue }
            if let previous { _ = workspace.closePanel(previous, force: true) }
        }
        return true
    }

    /// Source freshness is independent: a failed daemon poll cannot remove GUI panes.
    static func applyRosterAvailability(
        projectPresent: Bool, rosterVerified: Bool, sessions: [AgentSession]
    ) {
        // A failed roster read says nothing about an existing live attachment.
        // Its own transport callbacks remain responsible for disconnects.
        guard rosterVerified, !projectPresent else { return }
        for session in sessions { session.livePresentationDisconnected() }
    }

    static func refresh(host: HostEntry) {
        for viewer in Array(viewers.values) {
            guard let workspace = viewer.workspace,
                  let owner = AppDelegate.shared?.tabManagerFor(tabId: workspace.id),
                  owner.tabs.contains(where: { $0 === workspace }) else {
                detach(workspaceID: viewer.workspaceID)
                if let workspace = viewer.workspace, let owner = viewer.tabManager {
                    owner.closeWorkspace(workspace)
                }
                continue
            }
            viewer.tabManager = owner
            guard viewer.hostID == host.id else { continue }
            let project = host.teams.first(where: {
                $0.isGUILive && $0.projectID == viewer.projectID
            })
            applyRosterAvailability(
                projectPresent: project != nil, rosterVerified: host.guiRosterVerified,
                sessions: workspace.panels.values.compactMap { ($0 as? AgentPanel)?.session }
            )
            if let project, project.rosterVerified {
                Task { await viewer.update(host: host, project: project) }
            }
        }
    }

    @discardableResult
    private func update(host: HostEntry, project: RemoteTeamSummary) async -> Bool {
        guard let workspace, let owner = tabManager,
              AppDelegate.shared?.tabManagerFor(tabId: workspace.id) === owner,
              owner.tabs.contains(where: { $0 === workspace }),
              host.paneHostSpec.hostKey == endpoint,
              host.isConnected, project.rosterVerified else { return false }
        updateBoardContext(host: host, project: project)
        guard !updating else { return true }
        updating = true
        defer { updating = false }
        let registry = PeerPaneHostRegistry.shared
        guard let lease = try? await registry.acquire(host.paneHostSpec) else { return false }
        defer { registry.release(lease) }
        guard let surfaces = try? await PeerPaneSession.listSurfaces(on: lease) else { return false }
        guard AppDelegate.shared?.tabManagerFor(tabId: workspace.id) === owner else { return false }
        // A different GUI-owner incarnation is authoritative only after the
        // current peer proves its exact leader surface exists. This separates
        // a real owner restart from a late roster belonging to the retired app.
        guard surfaces.contains(where: {
            $0.surfaceID == project.leaderSurfaceID && $0.attachable
        }) else { return false }
        updateBoardContext(host: host, project: project, allowIncarnationChange: true)
        let wanted = Self.attachTargets(for: project)
        let desiredIDs = Set(wanted.map(\.surfaceID).filter { !$0.isEmpty })
        for old in lastSurfaceIDs.subtracting(desiredIDs) {
            if let id = workspace.panelID(forPeerSurfaceID: old) {
                _ = workspace.closePanel(id, force: true)
            }
        }
        var complete = true
        let local = wanted.filter { $0.hostFingerprint == nil }
        guard await attach(local, lease: lease, surfaces: surfaces, spec: host.paneHostSpec,
                           workspace: workspace, owner: owner, complete: &complete) else { return false }
        let elsewhere = Dictionary(grouping: wanted.filter { $0.hostFingerprint != nil },
                                   by: { $0.hostFingerprint ?? "" })
        for (fingerprint, targets) in elsewhere.sorted(by: { $0.key < $1.key }) {
            let names = targets.map(\.title).joined(separator: ", ")
            // A host this Mac has not registered, or is not connected to, is
            // not a failure of this Project: the pane is reachable only from
            // a Mac that registered that host.
            guard let hostKey = RemoteHostStore.shared.meshRouteHostKey(forFingerprint: fingerprint),
                  let thirdHost = RemoteHostStore.shared.hosts[hostKey], thirdHost.isConnected,
                  let spec = thirdHost.teamHostSpec else {
                RemoteWorkLog.debug("Project \(project.name): \(names) run on "
                    + "\(targets.first?.hostDisplayName ?? "another host"), which this Mac is not connected to")
                continue
            }
            guard let thirdLease = try? await registry.acquire(spec) else { complete = false; continue }
            defer { registry.release(thirdLease) }
            guard let thirdSurfaces = try? await PeerPaneSession.listSurfaces(on: thirdLease) else {
                complete = false
                continue
            }
            guard await attach(targets, lease: thirdLease, surfaces: thirdSurfaces, spec: spec,
                               workspace: workspace, owner: owner, complete: &complete) else { return false }
        }
        lastSurfaceIDs = desiredIDs
        workspace.setCustomTitle("[\(project.name)] · \(host.displayName)"
            + (complete ? "" : " · some members unavailable"))
        if !complete {
            RemoteWorkLog.info("Project \(project.name) on \(host.displayName) has unavailable members; retrying on roster refresh")
        }
        return complete
    }
}

#if DEBUG
/// Deterministic socket E2E fixture. Real GUI provider, peer connections and
/// panes; in-memory echo agents avoid launching provider CLIs or spending tokens.
@MainActor
enum RemoteLiveProjectFixture {
    private static var source: Workspace?
    private static var server: PeerServer?
    private static var host: HostEntry?
    private static var project: RemoteTeamSummary?
    private static var teamName: String?
    private static var failure: String?
    private static var starting = false
    private static var cleaning = false
    private static var boardModel: ReviewBoardViewModel?
    private static var identityRefusal = false
    private static var staleRevisionRefusal = false
    private static var staleIncarnationRefusal = false
    private static var savedBoardVisibility: Bool?
    private static var snapshotBytes = 0
    private static var activeServerSessions = 0
    // Hold the closed window's manager, as SwiftUI does for the primary scene.
    private static var retainedViewerManager: TabManager?

    static func command(_ params: [String: Any], tabManager: TabManager?) -> TerminalController.V2CallResult {
        let tabManager = (params["source_window_id"] as? String)
            .flatMap(UUID.init(uuidString:))
            .flatMap { AppDelegate.shared?.tabManagerFor(windowId: $0) } ?? tabManager
        guard let tabManager else { return .err(code: "not_found", message: "window missing", data: nil) }
        let action = params["action"] as? String ?? "status"
        if action == "start", !starting, source == nil {
            starting = true
            failure = nil
            identityRefusal = false
            staleRevisionRefusal = false
            staleIncarnationRefusal = false
            snapshotBytes = min(8 * 1024 * 1024, max(0, params["snapshot_bytes"] as? Int ?? 0))
            activeServerSessions = 0
            savedBoardVisibility = ReviewBoardSettings.isVisible
            retainedViewerManager = (params["viewer_window_id"] as? String)
                .flatMap(UUID.init(uuidString:))
                .flatMap { AppDelegate.shared?.tabManagerFor(windowId: $0) }
            ReviewBoardSettings.setVisible(false)
            Task { @MainActor in
                defer { starting = false }
                let name = "live-fixture-\(UUID().uuidString.prefix(8))"
                let workspace = tabManager.addWorkspace(select: false)
                tabManager.pinWorkspaceForSurfaceRealization(workspace.id)
                source = workspace
                teamName = name
                guard let leader = workspace.focusedPanelId else { failure = "no leader"; return }
                var members: [TeamOrchestrator.AgentMember] = []
                for index in 0..<5 {
                    guard let panel = workspace.newAgentSplit(from: leader, orientation: .horizontal,
                        agentName: "worker-\(index)", teamName: name, workingDirectory: "/tmp",
                        cli: "claude", color: "green", focus: false) else {
                        failure = "no native panel"; return
                    }
                    let session = panel.session
                    session.startRemote(interruptible: true, cli: "claude", sink: { [weak session] bytes in
                        session?.consume(bytes)
                    })
                    session.appendLocalNotice("before attach worker-\(index)")
                    if index == 0 {
                        for offset in stride(from: 0, to: snapshotBytes, by: 1024) {
                            session.appendLocalNotice(
                                "snapshot-\(offset):" + String(repeating: "s", count: min(1024, snapshotBytes - offset))
                            )
                        }
                    }
                    members.append(.init(id: "worker-\(index)@\(name)", name: "worker-\(index)",
                        teamName: name, cli: "claude", launchCommand: "", model: "fixture",
                        agentType: "executor", color: "green", instructions: "",
                        workspaceId: workspace.id, panelId: panel.id, createdAt: Date()))
                }
                TeamOrchestrator.shared.teams[name] = .init(id: name, leaderSessionId: UUID().uuidString,
                    leaderMode: "adopted", leaderModel: "fixture", leaderPanelId: leader,
                    workingDirectory: "/tmp", workspaceId: workspace.id, agents: members,
                    createdAt: Date(), worktreeMode: "off", teamUuid: UUID().uuidString)
                if let team = TeamOrchestrator.shared.teams[name] {
                    TeamDataStore.shared.registerTeam(
                        name, agents: team.agents.map {
                            .init(name: $0.name, instanceId: $0.agentInstanceId)
                        }, delegationState: team.delegationState
                    )
                }
                let path = "/tmp/tm-live-fixture-\(UUID().uuidString.prefix(8)).sock"
                let provider = GhosttyPaneSurfaceProvider()
                var config = PeerServerConfig()
                config.onActiveSessionCountChange = { count in
                    Task { @MainActor in activeServerSessions = count }
                }
                let listener = PeerServer(socketPath: path, provider: provider, config: config)
                server = listener
                do {
                    try await listener.start()
                    let connection = try await PeerRelaySession.connectAndList(hostSockPath: path)
                    let teams = try await connection.session.listTeams()
                    await connection.cancel()
                    guard let wire = teams.first(where: { $0.name == name }) else {
                        failure = "GUI project not listed"; return
                    }
                    var summary = RemoteHostStore.remoteTeamSummary(wire)
                    summary.isGUILive = true
                    summary.liveWorkspaceID = wire.liveWorkspaceID
                    summary.sourceEndpoint = .direct(sockPath: path)
                    project = summary
                    let entry = HostEntry(id: path, displayName: "Live fixture", connectionState: .connected,
                        workspaces: [], teams: [summary], activeSockPath: path)
                    host = entry
                    let viewerManager = retainedViewerManager ?? tabManager
                    if !(await RemoteLiveProject.open(host: entry, project: summary,
                                                     tabManager: viewerManager, select: true)) {
                        failure = "not all project surfaces attached"
                    }
                    let model = ReviewBoardViewModel()
                    model.setActiveTeamProvider { nil }
                    model.setRemoteContextProvider {
                        RemoteLiveProject.boardContext(for: viewerManager.selectedTabId)
                    }
                    model.workspaceSelectionDidChange()
                    boardModel = model
                } catch { failure = String(describing: error) }
            }
        } else if action == "feed", let source {
            for panel in source.panels.values.compactMap({ $0 as? AgentPanel }) {
                panel.session.appendLocalNotice("after attach")
            }
        } else if action == "send", let project,
                  let viewer = RemoteLiveProject.workspaceForTesting(projectID: project.projectID),
                  let panel = viewer.panels.values.compactMap({ $0 as? AgentPanel }).first {
            _ = try? panel.session.send("remote-live-input", from: .person)
        } else if action == "reconnect", let project, let host,
                  let viewer = RemoteLiveProject.workspaceForTesting(projectID: project.projectID) {
            for session in viewer.remoteAgentPaneSessions.values { session.teardown() }
            RemoteLiveProject.refresh(host: host)
        } else if action == "reopen", let project, let host {
            Task { _ = await RemoteLiveProject.open(host: host, project: project, tabManager: tabManager, select: false) }
        } else if action == "delegation",
                  let raw = params["level"] as? String,
                  let level = ProjectDelegationLevel(rawValue: raw) {
            boardModel?.setDelegationLevel(level)
        } else if action == "refresh_manifest", let host {
            Task { @MainActor in
                do {
                    let connection = try await PeerRelaySession.connectAndList(
                        hostSockPath: host.activeSockPath
                    )
                    let teams = try await connection.session.listTeams()
                    await connection.cancel()
                    guard let name = teamName, let wire = teams.first(where: { $0.name == name })
                    else { failure = "refreshed GUI project missing"; return }
                    var summary = RemoteHostStore.remoteTeamSummary(wire)
                    summary.isGUILive = true
                    summary.liveWorkspaceID = wire.liveWorkspaceID
                    summary.sourceEndpoint = host.paneHostSpec.hostKey
                    project = summary
                    let refreshed = HostEntry(
                        id: host.id, displayName: host.displayName,
                        connectionState: .connected, workspaces: [], teams: [summary],
                        activeSockPath: host.activeSockPath
                    )
                    self.host = refreshed
                    _ = await RemoteLiveProject.open(
                        host: refreshed, project: summary, tabManager: tabManager, select: false
                    )
                    boardModel?.workspaceSelectionDidChange()
                } catch { failure = String(describing: error) }
            }
        } else if ["invalid_identity", "stale_revision", "stale_incarnation"].contains(action),
                  let context = project.flatMap({
            RemoteLiveProject.boardContextForTesting(projectID: $0.projectID)
        }) {
            Task {
                let lease = try? await PeerPaneHostRegistry.shared.acquire(context.hostSpec)
                guard let lease else { failure = "identity test connection failed"; return }
                defer { PeerPaneHostRegistry.shared.release(lease) }
                let connection = try? await PeerRelaySession.connect(hostSockPath: lease.hostSockPath)
                guard let connection else { failure = "identity test handshake failed"; return }
                defer { Task { await connection.cancel() } }
                var params: [String: Any] = [
                    "team_name": context.teamName, "team_uuid": context.teamUUID,
                    "project_id": context.projectID,
                    "live_workspace_id": context.liveWorkspaceID.base64EncodedString(),
                    "leader_surface_id": context.leaderSurfaceID.base64EncodedString(),
                    "presentation_revision": context.presentationRevision,
                    "level": ProjectDelegationLevel.guarded.rawValue,
                ]
                if action == "invalid_identity" { params["team_uuid"] = "wrong" }
                if action == "stale_revision" {
                    params["presentation_revision"] = max(0, context.presentationRevision - 1)
                }
                if action == "stale_incarnation" {
                    params["leader_surface_id"] = Data(repeating: 0xA5, count: 16).base64EncodedString()
                }
                let data = try? JSONSerialization.data(withJSONObject: params)
                let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                let response = try? await connection.session.callTeam(
                    method: "team.delegation.configure", paramsJSON: json
                )
                let refused = response?.ok == false && response?.errorCode == "identity_mismatch"
                if action == "invalid_identity" { identityRefusal = refused }
                if action == "stale_revision" { staleRevisionRefusal = refused }
                if action == "stale_incarnation" { staleIncarnationRefusal = refused }
                if !refused { failure = "stale Project identity was accepted: \(action)" }
            }
        } else if action == "cleanup" {
            cleaning = true
            let listener = server
            let oldSource = source
            let oldProject = project
            let oldTeamName = teamName
            Task { @MainActor in
                if let oldTeamName {
                    TeamOrchestrator.shared.teams.removeValue(forKey: oldTeamName)
                    TeamDataStore.shared.unregisterTeam(oldTeamName)
                }
                if let oldProject, let viewer = RemoteLiveProject.workspaceForTesting(
                    projectID: oldProject.projectID
                ) { (AppDelegate.shared?.tabManagerFor(tabId: viewer.id) ?? tabManager).closeWorkspace(viewer) }
                if let oldSource {
                    tabManager.unpinWorkspaceForSurfaceRealization(oldSource.id)
                    tabManager.closeWorkspace(oldSource)
                }
                await listener?.stop()
                if let savedBoardVisibility {
                    ReviewBoardSettings.setVisible(savedBoardVisibility)
                }
                source = nil; server = nil; host = nil; project = nil; teamName = nil
                boardModel = nil; savedBoardVisibility = nil; cleaning = false
                retainedViewerManager = nil
            }
        }
        let viewer = project.flatMap { RemoteLiveProject.workspaceForTesting(projectID: $0.projectID) }
        let board = project.flatMap { RemoteLiveProject.boardContextForTesting(projectID: $0.projectID) }
        let ownerDelegation = teamName.flatMap {
            TeamOrchestrator.shared.teams[$0]?.delegationState.effective.rawValue
        } ?? ""
        var matching = 0
        var echoes = 0
        if let source, let viewer {
            for panel in source.panels.values.compactMap({ $0 as? AgentPanel }) {
                let id = withUnsafeBytes(of: panel.id.uuid) { Data($0) }
                if let targetID = viewer.panelID(forPeerSurfaceID: id),
                   let target = viewer.panels[targetID] as? AgentPanel,
                   !panel.session.entries.isEmpty, panel.session.entries == target.session.entries {
                    matching += 1
                }
                echoes += panel.session.entries.filter {
                    if case .said(_, _, "remote-live-input") = $0 { return true }
                    return false
                }.count
            }
        }
        // Xcode 27 timed out type-checking this literal while these optional
        // chains and closures were inline, so they are typed locals first.
        func windowID(of workspace: Workspace?) -> String {
            workspace.flatMap { AppDelegate.shared?.tabManagerFor(tabId: $0.id) }
                .flatMap { AppDelegate.shared?.windowId(for: $0) }?.uuidString ?? ""
        }
        let sourceAgentIDs: [String] = source?.panels.values
            .compactMap { ($0 as? AgentPanel)?.id.uuidString }.sorted() ?? []
        let viewerAgentIDs: [String] = viewer?.remoteAgentPaneSessions.keys
            .map(\.uuidString).sorted() ?? []
        let activeViewerAgents: Int = viewer?.remoteAgentPaneSessions.keys
            .filter { viewer?.peerAgentPanelIsLive($0) == true }.count ?? 0
        let status: [String: Any] = [
            "starting": starting, "cleaning": cleaning, "failure": failure ?? "",
            "source_panels": source?.panels.count ?? 0,
            "viewer_panels": viewer?.panels.count ?? 0,
            "matching_transcripts": matching, "input_echoes": echoes,
            "snapshot_bytes": snapshotBytes, "server_active_sessions": activeServerSessions,
            "server_socket": host?.activeSockPath ?? "",
            "viewer_id": viewer?.id.uuidString ?? "",
            "viewer_window_id": windowID(of: viewer),
            "source_id": source?.id.uuidString ?? "",
            "source_window_id": windowID(of: source),
            "source_agent_ids": sourceAgentIDs,
            "viewer_agent_ids": viewerAgentIDs,
            "active_viewer_agents": activeViewerAgents,
            "local_team_count": TeamOrchestrator.shared.teams.count,
            "review_board_visible": ReviewBoardSettings.isVisible,
            "board_team": board?.teamName ?? "",
            "source_team": teamName ?? "",
            "board_workspace": board?.workspaceID.uuidString ?? "",
            "board_workers": board?.workerCount ?? 0,
            "board_delegation": board?.delegationState.effective.rawValue ?? "",
            "owner_delegation": ownerDelegation,
            "panel_delegation": boardModel?.delegation?.level.rawValue ?? "",
            "panel_remote": boardModel?.delegation?.isRemoteViewer ?? false,
            "delegation_error": boardModel?.delegationError ?? "",
            "identity_refusal": identityRefusal,
            "stale_revision_refusal": staleRevisionRefusal,
            "stale_incarnation_refusal": staleIncarnationRefusal,
        ]
        return .ok(status)
    }
}
#endif
