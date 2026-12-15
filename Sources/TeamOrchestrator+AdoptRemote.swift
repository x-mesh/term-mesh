import Combine
import Foundation
import os
import PeerProto

// MARK: - Adopting relay panes (team.adopt_panels, remote members)
//
// A relay pane shows a terminal that runs on another Mac. Its session was
// started there before it joined the team, so it has no TERMMESH_TEAM,
// TERMMESH_AGENT_NAME, or route variables, and nothing can add them now.
// `tm-agent` on that Mac finds its route by the pane's own
// `TERMMESH_SURFACE_ID` instead (`surface_remote_leader_route_file`), so the
// member gets a grant and lease here and a route file there, named after the
// surface.
//
// The member is deliberately not a remote *worker*: `hostKey` stays nil, so
// detach and quit never send its CLI Ctrl-C or a quit command. The session
// belongs to the person who started it.

extension TeamOrchestrator {
    /// What a relay pane member needs once it is in the team.
    struct AdoptedRemoteTarget: Equatable {
        let teamName: String
        let agentName: String
        let agentInstanceID: String
        let workspaceID: UUID
        let panelID: UUID
        let surfaceID: Data
        let host: HostEntry
        let routeFileNames: [String]
    }

    /// The route file `tm-agent` opens for a pane whose `TERMMESH_SURFACE_ID`
    /// is `surfaceID`, or nil when it opens none.
    ///
    /// Byte for byte the rule of `surface_remote_leader_route_file` in
    /// `remote_leader.rs`, checked against the same vectors
    /// (`tm_agent/testdata/surface_route_file_names.json`). ASCII-only
    /// lowercasing on purpose: Rust's `to_ascii_lowercase` leaves U+212A
    /// KELVIN SIGN alone (so the id is refused), where `lowercased()` would
    /// turn it into an ASCII `k` and name a file the client never opens.
    nonisolated static func remoteSurfaceRouteFileName(surfaceID: String) -> String? {
        let lowered = surfaceID.utf8.map { byte in
            (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
        }
        let name = Array("surface-".utf8) + lowered
        guard name.count <= 48, name.allSatisfy({ byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "-")
        }) else { return nil }
        return String(decoding: name, as: UTF8.self) + ".json"
    }

    /// Both names a 16-byte peer surface id can have in its pane.
    ///
    /// A Mac app gives a pane `UUID.uuidString` (`GhosttyTerminalView`); a
    /// daemon gives it the bare hex of the same bytes (`hex_id`, daemon
    /// `peer/surface.rs`). Which one a relay pane sees depends on who owns its
    /// session, which the handshake does not always say, so the route goes
    /// under both and is removed from both. The pane reads exactly one.
    nonisolated static func remoteSurfaceRouteFileNames(surfaceID: Data) -> [String]? {
        guard surfaceID.count == 16 else { return nil }
        let bytes = Array(surfaceID)
        let uuid = UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let names = [uuid.uuidString, hex].compactMap(remoteSurfaceRouteFileName(surfaceID:))
        return names.count == 2 ? names : nil
    }

    /// Why a relay pane cannot become a member, or nil when it can.
    nonisolated static func adoptedRemoteRefusal(
        surfaceID: Data,
        hostFound: Bool,
        sshTarget: String?
    ) -> String? {
        guard remoteSurfaceRouteFileNames(surfaceID: surfaceID) != nil else {
            return "its remote surface id is not 16 bytes, so its pane cannot find a route file"
        }
        guard hostFound else {
            return "its host is not in the host list, so no route can be placed there"
        }
        guard let sshTarget, !sshTarget.isEmpty else {
            return "its host has no SSH target, and the route file that lets it reply is placed over SSH"
        }
        return nil
    }

    /// Fill in the relay pane members of an adopt plan, or refuse the whole
    /// request with the first pane that cannot reply. The routes to place are
    /// held until `startAdoptedRemoteRoutes(team:)`, after the team is saved.
    func prepareAdoptedRemoteMembers(
        _ planned: Result<(team: Team, adopted: [AgentMember]), AdoptPanelsError>,
        workspace: Workspace?
    ) -> Result<(team: Team, adopted: [AgentMember]), AdoptPanelsError> {
        guard case .success(var (team, adopted)) = planned else { return planned }
        var targets: [AdoptedRemoteTarget] = []
        for index in adopted.indices {
            let member = adopted[index]
            guard let panelID = member.panelId,
                  let session = workspace?.terminalPanel(for: panelID)?.peerPaneSession else { continue }
            let surfaceID = session.originSurface.surfaceID
            let host = RemoteHostStore.shared.sortedHosts.first {
                $0.paneHostSpec.hostKey == session.lease.key
            }
            if let reason = Self.adoptedRemoteRefusal(
                surfaceID: surfaceID, hostFound: host != nil, sshTarget: host?.sshTarget
            ) {
                return .failure(.remoteMemberUnavailable(panelId: panelID, reason: reason))
            }
            guard let host, let names = Self.remoteSurfaceRouteFileNames(surfaceID: surfaceID) else {
                continue
            }
            adopted[index].remoteSurfaceID = surfaceID
            if let teamIndex = team.agents.firstIndex(where: {
                $0.agentInstanceId == member.agentInstanceId
            }) {
                team.agents[teamIndex].remoteSurfaceID = surfaceID
            }
            targets.append(AdoptedRemoteTarget(
                teamName: team.id,
                agentName: member.name,
                agentInstanceID: member.agentInstanceId,
                workspaceID: member.workspaceId,
                panelID: panelID,
                surfaceID: surfaceID,
                host: host,
                routeFileNames: names
            ))
        }
        AdoptedRemoteRouteRegistry.shared.pending[team.id] = targets.isEmpty ? nil : targets
        return .success((team: team, adopted: adopted))
    }

    /// Give each relay pane member its grant, lease, and route file.
    ///
    /// Runs after `team.adopt_panels` has answered: minting and the SSH write
    /// are async and the RPC is not. A member whose route cannot be placed is
    /// taken back out of the team, so a member that cannot reply is never
    /// left looking like one that can.
    func startAdoptedRemoteRoutes(team: Team) {
        guard let targets = AdoptedRemoteRouteRegistry.shared.pending.removeValue(forKey: team.id)
        else { return }
        let teamUUID = team.teamUuid
        Task { @MainActor [weak self] in
            for target in targets {
                await self?.placeAdoptedRemoteRoute(target, teamUUID: teamUUID)
            }
        }
    }

    private func placeAdoptedRemoteRoute(_ target: AdoptedRemoteTarget, teamUUID: String?) async {
        let grant: Termmesh_Peer_V1_TeamLeaderGrant
        do {
            grant = try await bootstrapRemoteAgentRoute(teamName: target.teamName, teamUUID: teamUUID)
        } catch {
            withdrawAdoptedRemoteMember(target, reason: "no route grant could be issued")
            return
        }
        // The member can leave while the grant is minted.
        guard isAdoptedRemoteMemberCurrent(target) else {
            await Self.revokeGrants([grant.grantID])
            return
        }
        // Member, then lease, then file: `remoteAgentReportAuthor` needs the
        // first two, and the file is what makes the pane use them.
        startRemoteAgentRouteKeepalive(
            teamName: target.teamName,
            agentInstanceID: target.agentInstanceID,
            grantID: grant.grantID
        )
        AdoptedRemoteRouteRegistry.shared.track(target, grantID: grant.grantID)
        let placed = await Self.stageAdoptedRemoteRouteFiles(
            host: target.host,
            fileNames: target.routeFileNames,
            payload: Self.remoteAgentRouteFilePayload(
                grant, teamName: target.teamName, agentName: target.agentName
            )
        )
        guard placed else {
            withdrawAdoptedRemoteMember(target, reason: "the route file could not be written on its host")
            return
        }
        // The member can leave, or its pane close, while the file is written.
        // Its release may then have run before the file existed, so the file
        // that just landed holds a revoked grant: take it down again.
        let registry = AdoptedRemoteRouteRegistry.shared
        guard registry.tracked[target.agentInstanceID]?.grantID == grant.grantID,
              isAdoptedRemoteMemberCurrent(target) else {
            if registry.tracked[target.agentInstanceID]?.grantID == grant.grantID {
                registry.release(agentInstanceID: target.agentInstanceID)
            } else {
                _ = await Self.removeAdoptedRemoteRouteFiles(
                    host: target.host, fileNames: target.routeFileNames, grantID: grant.grantID
                )
            }
            return
        }
        RemoteWorkLog.info(
            "Relay pane member \(target.teamName)/\(target.agentName) can reply: route placed on \(target.host.displayName)"
        )
    }

    private func isAdoptedRemoteMemberCurrent(_ target: AdoptedRemoteTarget) -> Bool {
        teams[target.teamName]?.agents.contains(where: {
            $0.agentInstanceId == target.agentInstanceID && $0.panelId == target.panelID
        }) == true
    }

    /// Take a relay pane member back out after its route failed. The pane is
    /// left open: it is the person's session, and only the membership failed.
    private func withdrawAdoptedRemoteMember(_ target: AdoptedRemoteTarget, reason: String) {
        RemoteWorkLog.info(
            "Relay pane \(target.panelID.uuidString) left team \(target.teamName) as '\(target.agentName)': \(reason)"
        )
        Logger.team.error(
            "adopted relay pane left team '\(target.teamName, privacy: .public)': \(reason, privacy: .public)"
        )
        // Removing the member is what releases the route: the registry sees
        // it leave `teams` and revokes and deletes whatever was placed.
        guard var team = teams[target.teamName],
              let index = team.agents.firstIndex(where: { $0.agentInstanceId == target.agentInstanceID })
        else {
            AdoptedRemoteRouteRegistry.shared.release(agentInstanceID: target.agentInstanceID)
            return
        }
        team.agents.remove(at: index)
        teams[target.teamName] = team
        TeamDataStore.shared.registerTeam(
            team.id, agents: team.agents.map { .init(name: $0.name, instanceId: $0.agentInstanceId) }
        )
        syncTeamStateToDaemon()
    }

    // MARK: Remote scripts

    /// Write one payload, read from stdin, to every name in `fileNames` under
    /// `~/.term-mesh/agent-routes`, each by an atomic rename. Same account
    /// and same directory rules as `remoteAgentRouteStagingScript`.
    static func adoptedRemoteRouteStagingScript(fileNames: [String]) -> String {
        let copies = fileNames.map { name in
            "path=\"$dir\"/\(shellQuoted(name)); part=\"$path.$$.tmp\"; "
                + "cp \"$tmp\" \"$part\"; chmod 600 \"$part\"; mv -f \"$part\" \"$path\"; "
        }.joined()
        let body = "set -e; umask 077; "
            + "dir=\"$HOME/.term-mesh/agent-routes\"; "
            + "mkdir -p \"$dir\"; chmod 700 \"$dir\"; "
            + "tmp=\"$dir/.surface-route.$$.tmp\"; "
            + "trap 'rm -f \"$tmp\" \"$dir\"/*.$$.tmp' EXIT; "
            + "cat > \"$tmp\"; chmod 600 \"$tmp\"; "
            + copies
            + "printf 'placed\\n'"
        return RemotePasteTransfer.serviceAccountCommand(body)
    }

    /// Remove each named route that still holds `grantIDHex`, read from
    /// stdin. A later adopt of the same pane writes a new grant under the
    /// same names; this leaves that file alone. The bearer never reaches an
    /// argument list: it stays in a shell variable and `case` is a builtin.
    static func adoptedRemoteRouteRemovalScript(fileNames: [String]) -> String {
        let removals = fileNames.map { name in
            "path=\"$dir\"/\(shellQuoted(name)); "
                + "if [ -f \"$path\" ]; then content=$(cat \"$path\"); "
                + "case \"$content\" in *\"$expected\"*) rm -f \"$path\";; esac; fi; "
        }.joined()
        let body = "set -e; dir=\"$HOME/.term-mesh/agent-routes\"; "
            + "expected=$(cat); [ -n \"$expected\" ] || exit 64; "
            + removals
            + "printf 'removed\\n'"
        return RemotePasteTransfer.serviceAccountCommand(body)
    }

    static func stageAdoptedRemoteRouteFiles(
        host: HostEntry,
        fileNames: [String],
        payload: Data
    ) async -> Bool {
        guard let sshTarget = host.sshTarget, !sshTarget.isEmpty else { return false }
        do {
            let output = try await PeerHostReadinessChecker.runScript(
                sshTarget: sshTarget,
                port: host.sshPort,
                identityFile: host.identityFile,
                script: adoptedRemoteRouteStagingScript(fileNames: fileNames),
                standardInput: payload,
                timeoutSeconds: 20
            )
            return output.split(separator: "\n").contains("placed")
        } catch {
            return false
        }
    }

    static func removeAdoptedRemoteRouteFiles(
        host: HostEntry,
        fileNames: [String],
        grantID: Data
    ) async -> Bool {
        guard let sshTarget = host.sshTarget, !sshTarget.isEmpty else { return false }
        let grantIDHex = grantID.map { String(format: "%02x", $0) }.joined()
        do {
            let output = try await PeerHostReadinessChecker.runScript(
                sshTarget: sshTarget,
                port: host.sshPort,
                identityFile: host.identityFile,
                script: adoptedRemoteRouteRemovalScript(fileNames: fileNames),
                standardInput: Data(grantIDHex.utf8),
                timeoutSeconds: 20
            )
            return output.split(separator: "\n").contains("removed")
        } catch {
            return false
        }
    }
}

/// The relay pane routes this app placed, and the watch that takes each one
/// down when its member leaves the team, its team is deleted, or its pane
/// closes.
///
/// Membership changes and pane closes have no single path through the
/// orchestrator to hook (detach, team delete, a pane closed by hand), so this
/// watches the state they all change instead: `teams`, and each tracked
/// workspace's panel set.
@MainActor
final class AdoptedRemoteRouteRegistry {
    static let shared = AdoptedRemoteRouteRegistry()

    struct Tracked: Equatable {
        let target: TeamOrchestrator.AdoptedRemoteTarget
        let grantID: Data
    }

    private(set) var tracked: [String: Tracked] = [:]
    /// Routes planned by `prepareAdoptedRemoteMembers`, by team, until the
    /// team is saved and they can be placed.
    var pending: [String: [TeamOrchestrator.AdoptedRemoteTarget]] = [:]
    private var teamsWatch: AnyCancellable?
    private var panelWatches: [UUID: AnyCancellable] = [:]

    func track(_ target: TeamOrchestrator.AdoptedRemoteTarget, grantID: Data) {
        tracked[target.agentInstanceID] = Tracked(target: target, grantID: grantID)
        if teamsWatch == nil {
            teamsWatch = TeamOrchestrator.shared.$teams
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.reconcile() }
        }
        let workspaceID = target.workspaceID
        if panelWatches[workspaceID] == nil,
           let workspace = AppDelegate.shared?.tabManagerFor(tabId: workspaceID)?
               .tabs.first(where: { $0.id == workspaceID }) {
            panelWatches[workspaceID] = workspace.panelsCountSubject
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.reconcile() }
        }
    }

    /// Instance ids whose route must come down: the member left its team,
    /// its team is gone, or its pane no longer exists.
    nonisolated static func releasable(
        tracked: [String: Tracked],
        teams: [String: TeamOrchestrator.Team],
        livePanelIDs: (UUID) -> Set<UUID>?
    ) -> [String] {
        tracked.compactMap { instanceID, entry in
            let target = entry.target
            let isMember = teams[target.teamName]?.agents.contains(where: {
                $0.agentInstanceId == instanceID && $0.panelId == target.panelID
            }) == true
            let paneLives = livePanelIDs(target.workspaceID)?.contains(target.panelID) == true
            return isMember && paneLives ? nil : instanceID
        }.sorted()
    }

    func reconcile() {
        let teams = TeamOrchestrator.shared.teams
        let gone = Self.releasable(tracked: tracked, teams: teams) { workspaceID in
            AppDelegate.shared?.tabManagerFor(tabId: workspaceID)?
                .tabs.first(where: { $0.id == workspaceID })
                .map { Set($0.panels.keys) }
        }
        for instanceID in gone {
            release(agentInstanceID: instanceID)
        }
    }

    /// Revoke the grant and delete the route files. Idempotent: an entry is
    /// released once, and a second call finds nothing to do.
    func release(agentInstanceID: String) {
        guard let entry = tracked.removeValue(forKey: agentInstanceID) else { return }
        TeamOrchestrator.shared.stopRemoteAgentRouteKeepalive(
            agentInstanceID: agentInstanceID, revoke: true
        )
        let target = entry.target
        let workspaceID = target.workspaceID
        if !tracked.values.contains(where: { $0.target.workspaceID == workspaceID }) {
            panelWatches.removeValue(forKey: workspaceID)
        }
        Task { @MainActor in
            let removed = await TeamOrchestrator.removeAdoptedRemoteRouteFiles(
                host: target.host, fileNames: target.routeFileNames, grantID: entry.grantID
            )
            if !removed {
                // Not fatal: the grant is already revoked, so the stale file
                // can only make that pane's team commands fail, not reach the
                // team. Said here so the failure is not invisible.
                RemoteWorkLog.info(
                    "Could not remove the route file of relay pane member "
                        + "\(target.teamName)/\(target.agentName) on \(target.host.displayName); "
                        + "its team commands will fail until it is removed"
                )
            }
        }
    }
}
