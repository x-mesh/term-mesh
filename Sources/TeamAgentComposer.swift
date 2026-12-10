import SwiftUI

/// A creation-time explanation for a remote Native agent whose renderer can
/// stay Native but whose process cannot be owned by the selected host.
struct TeamAgentHostCompatibilityNotice: Identifiable, Equatable {
    enum Reason: Equatable {
        case teamRouteUnavailable
        case daemonTooOld
        case guiHostNoSessionOwner
        case checkingTeamHost
        case teamHostUnreachable
    }

    let hostKey: String
    let hostName: String
    let teamHostVersion: String?
    let clis: [String]
    let blocksTeamMessaging: Bool
    let reason: Reason

    var id: String { hostKey }

    var message: String {
        let version = teamHostVersion.map { "term-mesh \($0)" }
            ?? "an unknown term-mesh version"
        let cliList = clis.map(\.capitalized).joined(separator: "/")
        switch reason {
        case .teamRouteUnavailable:
            return "\(hostName) is serving \(version), which cannot route remote team "
                + "messages. Update and restart term-mesh on \(hostName) before creating "
                + "this team; otherwise \(cliList) opens but tm-agent returns no_app."
        case .guiHostNoSessionOwner:
            return "\(hostName) is serving peers from the term-mesh app but named no "
                + "session-owner daemon. Updating the app cannot add durable ownership; "
                + "start term-meshd on that host before creating this team."
        case .checkingTeamHost:
            return "Checking the session-owner daemon on \(hostName) before enabling durable "
                + "team creation."
        case .teamHostUnreachable:
            return "The session-owner daemon on \(hostName) could not be reached. Reconnect "
                + "the host before creating this team."
        case .daemonTooOld:
            return "\(hostName)'s team-owning daemon is \(version) and lacks a required "
                + "durable-agent or team-route capability. Update and restart that daemon "
                + "before creating this team."
        }
    }
}

/// Composing the members of a team: who they are, what they run on, and which
/// machine each one lives on.
///
/// Lifted out of the New Agent Team sheet so a project can be created with its
/// team in the same breath without a second implementation of this. There was
/// one, briefly, and it drifted immediately — it could only offer whole saved
/// templates and it opened a workspace the team creation then opened again.
/// One definition, two hosts for it.
///
/// The state it owns is the state that is only about composing: the rows, and
/// the bulk controls that write across them. Everything else — the working
/// directory it predicts remote paths from, and what to do when a change
/// should invalidate the caller's preset selection — is passed in, because
/// those belong to whoever is presenting this.
struct TeamAgentComposer: View {
    @Binding var agents: [TeamAgentRow]
    /// The project's directory here. Used to predict where the same project
    /// would sit on another machine.
    let workingDirectory: String
    /// Called when a row changes in a way that means the caller's chosen
    /// preset no longer describes what is on screen.
    var onComposionChanged: () -> Void = {}
    /// The model a newly added row starts on.
    var defaultModel: String = AgentRolePreset.defaultModel(for: "claude")
    /// The three cost modes, when the presenter has a preset to resolve them
    /// against. Re-applying a smart preset is the caller's knowledge, not
    /// this view's — nil hides the toggle rather than showing one that
    /// cannot answer.
    var onMaxCost: (() -> Void)?
    var onBalanced: (() -> Void)?
    var onMinCost: (() -> Void)?
    /// New Project uses dense, table-like rows so a team remains scannable
    /// when it has several members. The original card presentation stays the
    /// default for the dedicated team editor.
    var usesCompactRows = false
    /// New Project promises that every remote member survives every viewer.
    /// Dedicated team creation retains its compatibility fallback.
    var requiresDurableRemoteMembers = false
    /// New Project has a transient default machine that members can inherit.
    /// Other callers leave this off and retain the original explicit host UI.
    var supportsDefaultPlacement = false
    var defaultHostKey: String?
    var defaultHostDirectory = ""
    var inheritedAgentIDs: Set<UUID> = []
    var showsPlacementControls = true
    var showsBulkPlacementControls = true
    var onAgentPlacementChanged: (_ agentID: UUID, _ inheritsDefault: Bool) -> Void = { _, _ in }

    @ObservedObject private var presetManager = AgentRolePresetManager.shared
    @ObservedObject private var hostStore = RemoteHostStore.shared

    @State private var runbookStatus = AgentRunbookService.shared.status()
    @State private var hoveredAgentId: UUID?
    @State private var bulkCli: String = "claude"
    @State private var bulkModel: String = AgentRolePreset.defaultModel(for: "claude")
    @State private var bulkEffort: String = ""
    @State private var bulkHostKey: String?
    @State private var bulkHostDirectory: String = ""
    @State private var bulkUsesDefaultPlacement = true
    @State private var expandedAgentIDs: Set<UUID> = []
    /// Which row's directory field should take the keyboard. Set when a peer
    /// choice leaves the directory empty, so the field the user now has to
    /// fill is the one already focused.
    @FocusState private var focusedDirectoryAgentID: UUID?

    private static let defaultPlacementTag = "__term_mesh_default__"
    private static let localPlacementTag = "__term_mesh_local__"

    private var defaultMachineLabel: String {
        guard let defaultHostKey,
              let host = selectablePeers.first(where: { $0.id == defaultHostKey }) else {
            return "This Mac"
        }
        return host.displayName
    }

    /// Only peers with authenticated launch metadata are valid placements.
    /// The shared composer is used by both project and team creation, so it
    /// must enforce the same readiness gate as their final launch paths.
    private var selectablePeers: [HostEntry] {
        RemoteHostStore.selectableLaunchHosts(in: hostStore.sortedHosts)
    }

    /// One warning per affected host, not one per member. Route and capability
    /// come from the same authenticated team-owning endpoint snapshot.
    static func peerOwnedFallbackNotices(
        agents: [TeamAgentRow],
        hosts: [HostEntry]
    ) -> [TeamAgentHostCompatibilityNotice] {
        guard AgentPipeTransport.usesNativePanel else { return [] }
        let hostByKey = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        let remoteRows = Dictionary(grouping: agents.compactMap { agent -> (String, String)? in
            guard let hostKey = agent.hostKey else { return nil }
            let cli = agent.preset.cli.isEmpty ? "claude" : agent.preset.cli
            return (hostKey, cli)
        }, by: { $0.0 })

        return remoteRows.compactMap { entry in
            let (hostKey, rows) = entry
            guard let host = hostByKey[hostKey] else { return nil }
            let hasSSHNativeRoute = host.sshTarget?.isEmpty == false
                && rows.allSatisfy {
                    AgentPipeTransport.canHoldNatively(cli: $0.1)
                }
            let snapshot = host.teamHostReadiness.snapshot
            let blocksTeamMessaging = snapshot?.lacksRemoteTeamRoute == true
                && !hasSSHNativeRoute
            let reason: TeamAgentHostCompatibilityNotice.Reason?
            if snapshot?.peerOwnedAgentIssue == .guiHostNoSessionOwner {
                reason = .guiHostNoSessionOwner
            } else if blocksTeamMessaging {
                reason = .teamRouteUnavailable
            } else {
                switch host.teamHostReadiness {
                case .unresolved, .probing: reason = .checkingTeamHost
                case .unreachable: reason = .teamHostUnreachable
                case .ready(let snapshot):
                    switch snapshot.peerOwnedAgentIssue {
                    case .daemonTooOld: reason = .daemonTooOld
                    case .guiHostNoSessionOwner: reason = .guiHostNoSessionOwner
                    case nil: reason = nil
                    }
                }
            }
            guard let reason else {
                return nil
            }
            let affectedCLIs = Set(rows.map { $0.1 }.filter { cli in
                blocksTeamMessaging || (
                    AgentPipeTransport.canHoldNatively(cli: cli)
                )
            }).sorted()
            guard !affectedCLIs.isEmpty else { return nil }
            return TeamAgentHostCompatibilityNotice(
                hostKey: hostKey,
                hostName: host.displayName,
                teamHostVersion: snapshot?.appVersion.map { $0.hasPrefix("v") ? $0 : "v\($0)" },
                clis: affectedCLIs,
                blocksTeamMessaging: blocksTeamMessaging,
                reason: reason
            )
        }.sorted { $0.hostName.localizedCaseInsensitiveCompare($1.hostName) == .orderedAscending }
    }

    static func blocksRemoteTeamCreation(
        agents: [TeamAgentRow],
        hosts: [HostEntry],
        requiresDurableProject: Bool = false
    ) -> Bool {
        if requiresDurableProject {
            let hostByKey = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
            return agents.contains { agent in
                guard let hostKey = agent.hostKey,
                      let host = hostByKey[hostKey],
                      AgentPipeTransport.usesNativePanel,
                      AgentPipeTransport.canHoldNatively(
                        cli: agent.preset.cli.isEmpty ? "claude" : agent.preset.cli
                      )
                else { return false }
                return host.teamHostReadiness.snapshot?.supportsDurableRemoteCreation != true
            }
        }
        return peerOwnedFallbackNotices(agents: agents, hosts: hosts)
            .contains(where: \.blocksTeamMessaging)
    }

    private var peerOwnedFallbackNotices: [TeamAgentHostCompatibilityNotice] {
        Self.peerOwnedFallbackNotices(agents: agents, hosts: hostStore.sortedHosts)
    }

    private func compatibilityMessage(_ notice: TeamAgentHostCompatibilityNotice) -> String {
        guard requiresDurableRemoteMembers else { return notice.message }
        return notice.message
    }

    var body: some View {
        agentList
            .onAppear {
                syncBulkFromAgents()
                refreshRunbookStatus()
            }
            // The rows are what these summarise, so they follow the rows
            // rather than whatever the caller remembered to call.
            .onChange(of: agents) { _, _ in syncBulkFromAgents() }
            .onChange(of: workingDirectory) { _, _ in refreshRunbookStatus() }
    }

    private var agentList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Agents")
                    .font(.subheadline.bold())
                Spacer()

                // 3-mode cost toggle
                if !agents.isEmpty,
                   let onMaxCost, let onBalanced, let onMinCost {
                    HStack(spacing: 4) {
                        Button(action: onMaxCost) {
                            Label("Max Performance", systemImage: "diamond.fill")
                                .font(.caption)
                        }
                        .help("All agents → opus tier (highest cost, best quality)")
                        Button(action: onBalanced) {
                            Label("Balanced Cost", systemImage: "scale.3d")
                                .font(.caption)
                        }
                        .help("Restore per-role tiers from current Smart Preset (or sonnet for all if none active)")
                        Button(action: onMinCost) {
                            Label("Min Cost", systemImage: "leaf.fill")
                                .font(.caption)
                        }
                        .help("All agents → haiku tier (lowest cost)")
                    }
                    .disabled(agents.isEmpty)
                }

                Text("\(agents.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(.quaternary))
            }

            // Keep the two bulk operations on their own line. Their previous
            // position beside the title pushed the machine controls beyond
            // the fixed-width New Project sheet, making them exist but
            // impossible to see or use.
            if agents.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("Model")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 56, alignment: .leading)
                        Picker("", selection: Binding(
                            get: { bulkCli },
                            set: { newCli in
                                bulkCli = newCli
                                bulkModel = AgentRolePreset.defaultModel(for: newCli)
                                bulkEffort = AgentRolePreset.normalizeEffort(bulkEffort, for: newCli)
                            }
                        )) {
                            ForEach(AgentRolePreset.supportedCLIs, id: \.self) { cli in
                                Text(cli).tag(cli)
                            }
                        }
                        .frame(width: 85)
                        // Self-healing binding mirrors the leader picker pattern so
                        // bulkModel can never be visually empty when bulkCli changes.
                        Picker("", selection: Binding(
                            get: {
                                let opts = bulkModels
                                if opts.contains(bulkModel) { return bulkModel }
                                let fallback = AgentRolePreset.defaultModel(for: bulkCli)
                                DispatchQueue.main.async { bulkModel = fallback }
                                return fallback
                            },
                            set: { bulkModel = $0 }
                        )) {
                            ForEach(bulkModels, id: \.self) { m in
                                Text(AgentRolePreset.modelDisplayLabel(m, for: bulkCli)).tag(m)
                            }
                        }
                        .frame(width: 130)
                        if AgentRolePreset.supportsEffort(cli: bulkCli) {
                            Picker("", selection: $bulkEffort) {
                                Text("Default").tag("")
                                ForEach(AgentRolePreset.efforts(for: bulkCli), id: \.self) { e in
                                    Text(e.capitalized).tag(e)
                                }
                            }
                            .frame(width: 100)
                        }
                        Button(action: applyModelToAll) {
                            Label("Apply to All", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .help("Change all \(bulkCli) agents' model to \(bulkModel)")
                        Spacer()
                    }

                    if showsBulkPlacementControls {
                        HStack(spacing: 8) {
                            Text("Runs on")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 56, alignment: .leading)
                            Picker("", selection: Binding(
                                get: {
                                    if supportsDefaultPlacement && bulkUsesDefaultPlacement {
                                        return Self.defaultPlacementTag
                                    }
                                    return bulkHostKey ?? Self.localPlacementTag
                                },
                                set: { selection in
                                    if selection == Self.defaultPlacementTag {
                                        bulkUsesDefaultPlacement = true
                                        bulkHostKey = defaultHostKey
                                        bulkHostDirectory = defaultHostDirectory
                                    } else {
                                        bulkUsesDefaultPlacement = false
                                        bulkHostKey = selection == Self.localPlacementTag ? nil : selection
                                        bulkHostDirectory = bulkHostKey
                                            .map { defaultDirectory(forHost: $0, excluding: -1) } ?? ""
                                        connectHostIfNeeded(bulkHostKey)
                                    }
                                }
                            )) {
                                if supportsDefaultPlacement {
                                    Text("Default · \(defaultMachineLabel)")
                                        .tag(Self.defaultPlacementTag)
                                }
                                Text("This Mac").tag(Self.localPlacementTag)
                                ForEach(selectablePeers, id: \.id) { host in
                                    Text(host.versionedDisplayName).tag(host.id)
                                }
                            }
                            .frame(width: 180)
                            if bulkHostKey != nil && !bulkUsesDefaultPlacement {
                                TextField("Project folder", text: $bulkHostDirectory)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(maxWidth: .infinity)
                            }
                            Button(action: applyHostToAll) {
                                Label("Apply to All", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .help("Put every agent on this machine, at this path")
                        }
                        .accessibilityIdentifier("teamAgentComposer.bulkPlacement")
                    }
                }
            }

            if usesCompactRows {
                compactColumnHeader
                VStack(spacing: 0) {
                    ForEach(Array(agents.enumerated()), id: \.element.id) { index, agent in
                        compactAgentRow(index: index, agent: agent)
                        if index < agents.count - 1 {
                            Divider()
                                .padding(.leading, 46)
                        }
                    }
                    .onMove { source, destination in
                        agents.move(fromOffsets: source, toOffset: destination)
                        onComposionChanged()
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.quaternary.opacity(0.45))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
                )
            } else {
                ForEach(Array(agents.enumerated()), id: \.element.id) { index, agent in
                    agentCard(index: index, agent: agent)
                }
                .onMove { source, destination in
                    agents.move(fromOffsets: source, toOffset: destination)
                    onComposionChanged()
                }
            }

            if !peerOwnedFallbackNotices.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(peerOwnedFallbackNotices) { notice in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(
                                    notice.blocksTeamMessaging || requiresDurableRemoteMembers
                                        ? .red : .orange
                                )
                                .accessibilityHidden(true)
                            Text(compatibilityMessage(notice))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.caption)
                .accessibilityIdentifier("teamAgentComposer.hostCompatibility")
            }

            Button(action: addAgent) {
                Label("Add Agent", systemImage: "plus.circle.fill")
                    .font(.subheadline)
            }
            .buttonStyle(.borderless)
        }
    }

    private var compactColumnHeader: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 14)
            Text("#").frame(width: 20, alignment: .leading)
            Text("Role").frame(width: 148, alignment: .leading)
            Text("CLI").frame(width: 90, alignment: .leading)
            Text("Model").frame(width: 142, alignment: .leading)
            Text("Effort").frame(width: 90, alignment: .leading)
            if showsPlacementControls {
                Text("Runs on").frame(width: 168, alignment: .leading)
                Text("Folder").frame(maxWidth: 200, alignment: .leading)
            }
            Text("Status")
            Spacer(minLength: 0)
            Color.clear.frame(width: 50)
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 10)
    }

    private func compactAgentRow(index: Int, agent: TeamAgentRow) -> some View {
        let isExpanded = expandedAgentIDs.contains(agent.id)
        let hasCustomInstructions = !agent.customInstructions.isEmpty
            && agent.customInstructions != agent.preset.instructions

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(width: 14)

                Text("\(index + 1)")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                    .frame(width: 20, alignment: .leading)

                HStack(spacing: 6) {
                    Circle()
                        .fill(Self.agentColor(agent.preset.color))
                        .frame(width: 8, height: 8)
                    Picker("", selection: Binding(
                        get: { agent.preset.id },
                        set: { newId in
                            if let preset = presetManager.presets.first(where: { $0.id == newId }) {
                                agents[index].preset = preset
                                agents[index].customInstructions = ""
                                onComposionChanged()
                            }
                        }
                    )) {
                        ForEach(presetManager.presets) { preset in
                            Text(preset.displayName).tag(preset.id)
                        }
                    }
                    .labelsHidden()
                }
                .frame(width: 148, alignment: .leading)

                Picker("", selection: Binding(
                    get: { agent.preset.cli },
                    set: { newCli in
                        let oldCli = agents[index].preset.cli
                        agents[index].preset.cli = newCli
                        agents[index].providerBadge = .none
                        if AgentRolePreset.models(for: oldCli, separateEffort: true) != AgentRolePreset.models(for: newCli, separateEffort: true) {
                            agents[index].preset.model = AgentRolePreset.defaultModel(for: newCli)
                        }
                        agents[index].preset.effort = AgentRolePreset.normalizeEffort(
                            agents[index].preset.effort, for: newCli
                        )
                        onComposionChanged()
                    }
                )) {
                    ForEach(AgentRolePreset.supportedCLIs, id: \.self) { cli in
                        Text(cli).tag(cli)
                    }
                }
                .labelsHidden()
                .frame(width: 90)

                Picker("", selection: Binding(
                    get: {
                        let options = AgentRolePreset.models(for: agent.preset.cli, separateEffort: true)
                        let normalized = AgentRolePreset.normalizeModel(
                            agent.preset.model,
                            for: agent.preset.cli,
                            separateEffort: true
                        )
                        guard options.contains(normalized) else {
                            let fallback = AgentRolePreset.defaultModel(for: agent.preset.cli)
                            DispatchQueue.main.async {
                                guard index < agents.count else { return }
                                agents[index].preset.model = fallback
                            }
                            return fallback
                        }
                        return normalized
                    },
                    set: {
                        agents[index].preset.model = $0
                        onComposionChanged()
                    }
                )) {
                    ForEach(AgentRolePreset.models(for: agent.preset.cli, separateEffort: true), id: \.self) { model in
                        Text(AgentRolePreset.modelDisplayLabel(model, for: agent.preset.cli))
                            .tag(model)
                    }
                }
                .labelsHidden()
                .frame(width: 142)

                if AgentRolePreset.supportsEffort(cli: agent.preset.cli) {
                    Picker("", selection: Binding(
                        get: { AgentRolePreset.normalizeEffort(agent.preset.effort, for: agent.preset.cli) },
                        set: {
                            agents[index].preset.effort = $0
                            onComposionChanged()
                        }
                    )) {
                        Text("Default").tag("")
                        ForEach(AgentRolePreset.efforts(for: agent.preset.cli), id: \.self) { e in
                            Text(e.capitalized).tag(e)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 90)
                } else {
                    Text("—")
                        .foregroundStyle(.tertiary)
                        .frame(width: 90, alignment: .leading)
                }

                if showsPlacementControls {
                    placementPicker(index: index, agent: agent, width: 168)
                    placementDirectorySummary(index: index, agent: agent)
                        .font(.caption2)
                        .frame(maxWidth: 200, alignment: .leading)
                }

                // The status must not be the control that yields when the row
                // runs out of width: without a fixed size SwiftUI squeezed it
                // to a one-character column and the row grew several times
                // taller. The folder summary truncates instead.
                compactStatus(for: agent, hasCustomInstructions: hasCustomInstructions)
                    .fixedSize()

                Spacer(minLength: 0)

                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        if isExpanded {
                            expandedAgentIDs.remove(agent.id)
                        } else {
                            expandedAgentIDs.insert(agent.id)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption2.bold())
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 18, height: 22)
                }
                .buttonStyle(.borderless)
                .help(isExpanded ? "Hide agent details" : "Show agent details")

                Button {
                    expandedAgentIDs.remove(agent.id)
                    agents.remove(at: index)
                    onComposionChanged()
                } label: {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.red.opacity(0.72))
                        .frame(width: 18, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(agents.count <= 1)
                .help("Remove agent")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)

            if isExpanded {
                Divider()
                    .padding(.leading, 46)

                VStack(alignment: .leading, spacing: 12) {
                    // The picker itself sits in the compact row above; only
                    // the directory it may require is left to expand into.
                    if showsPlacementControls {
                        agentPlacementDirectoryRow(index: index, agent: agent)
                            .padding(.leading, -48)
                    }

                    HStack(alignment: .top, spacing: 14) {
                        compactInstructionsEditor(
                            index: index,
                            agent: agent,
                            isCustomized: hasCustomInstructions
                        )
                        compactResolvedPrompt(agent: agent)
                    }
                }
                .padding(.leading, 46)
                .padding(.trailing, 12)
                .padding(.bottom, 12)
                .padding(.top, 10)
            }
        }
    }

    @ViewBuilder
    private func compactStatus(
        for agent: TeamAgentRow,
        hasCustomInstructions: Bool
    ) -> some View {
        switch agent.providerBadge {
        case .best(let reason):
            Label(reason, systemImage: "bolt.fill")
                .foregroundStyle(.green)
                .lineLimit(1)
        case .fallback(let wanted):
            Label("Install \(wanted)", systemImage: "arrow.uturn.backward")
                .foregroundStyle(.orange)
                .lineLimit(1)
        case .none:
            if hasCustomInstructions {
                Label("Custom", systemImage: "pencil")
                    .foregroundStyle(.orange)
            } else {
                Text("Role runbook")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func compactInstructionsEditor(
        index: Int,
        agent: TeamAgentRow,
        isCustomized: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(agent.preset.name == "watcher" ? "Watcher Spec" : "Instructions")
                    .font(.caption.bold())
                Spacer()
                if isCustomized {
                    Button("Reset") {
                        agents[index].customInstructions = ""
                        onComposionChanged()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }
            }

            ZStack(alignment: .topLeading) {
                if agent.customInstructions.isEmpty {
                    Text("Optional team-specific instructions")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 7)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                TextEditor(text: Binding(
                    get: { agent.customInstructions },
                    set: {
                        agents[index].customInstructions = $0
                        onComposionChanged()
                    }
                ))
                .font(.system(.caption, design: .monospaced))
                .frame(height: 92)
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
                )
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func compactResolvedPrompt(agent: TeamAgentRow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Resolved Prompt")
                    .font(.caption.bold())
                Text("Read-only")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.1)))
                Spacer()
                runbookBadge(for: agent)
            }

            ScrollView {
                Text(effectiveRunbookPrompt(for: agent))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(7)
            }
            .frame(height: 92)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(0.35))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color.secondary.opacity(0.14), lineWidth: 1)
            )
        }
        .frame(maxWidth: .infinity)
    }

    private func agentCard(index: Int, agent: TeamAgentRow) -> some View {
        let isCustomized = !agent.customInstructions.isEmpty &&
            agent.customInstructions != agent.preset.instructions
        let isHovered = hoveredAgentId == agent.id

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                // Drag handle
                Image(systemName: "line.3.horizontal")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(width: 14)

                // Agent number badge
                Text("#\(index + 1)")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
                    .frame(width: 20)

                // Color dot
                Circle()
                    .fill(Self.agentColor(agent.preset.color))
                    .frame(width: 8, height: 8)

                // Role picker
                Picker("", selection: Binding(
                    get: { agent.preset.id },
                    set: { newId in
                        if let preset = presetManager.presets.first(where: { $0.id == newId }) {
                            agents[index].preset = preset
                            agents[index].customInstructions = ""
                            onComposionChanged()
                        }
                    }
                )) {
                    ForEach(presetManager.presets) { preset in
                        Text(preset.displayName).tag(preset.id)
                    }
                }
                .frame(width: 120)

                // CLI picker
                Picker("", selection: Binding(
                    get: { agent.preset.cli },
                    set: { newCli in
                        let oldCli = agents[index].preset.cli
                        agents[index].preset.cli = newCli
                        agents[index].providerBadge = .none  // clear badge on manual change
                        // Reset model to CLI default when switching CLI families
                        if AgentRolePreset.models(for: oldCli, separateEffort: true) != AgentRolePreset.models(for: newCli, separateEffort: true) {
                            agents[index].preset.model = AgentRolePreset.defaultModel(for: newCli)
                        }
                        agents[index].preset.effort = AgentRolePreset.normalizeEffort(
                            agents[index].preset.effort, for: newCli
                        )
                        onComposionChanged()
                    }
                )) {
                    ForEach(AgentRolePreset.supportedCLIs, id: \.self) { cli in
                        Text(cli).tag(cli)
                    }
                }
                .frame(width: 90)

                // Model picker — shows CLI-appropriate models.
                // Self-healing: when the agent's CLI flips (e.g. claude→codex), the
                // previously-stored model tier may no longer be valid for the new CLI.
                // Returning a fallback in get + scheduling a state correction keeps
                // the picker from rendering empty before onChange handlers re-sync.
                Picker("", selection: Binding(
                    get: {
                        let opts = AgentRolePreset.models(for: agent.preset.cli, separateEffort: true)
                        let normalized = AgentRolePreset.normalizeModel(agent.preset.model, for: agent.preset.cli, separateEffort: true)
                        if opts.contains(normalized) {
                            return normalized
                        }
                        let fallback = AgentRolePreset.defaultModel(for: agent.preset.cli)
                        DispatchQueue.main.async {
                            guard index < agents.count else { return }
                            agents[index].preset.model = fallback
                        }
                        return fallback
                    },
                    set: {
                        agents[index].preset.model = $0
                        onComposionChanged()
                    }
                )) {
                    ForEach(AgentRolePreset.models(for: agent.preset.cli, separateEffort: true), id: \.self) { m in
                        Text(AgentRolePreset.modelDisplayLabel(m, for: agent.preset.cli)).tag(m)
                    }
                }
                .frame(width: 130)

                // Effort picker — only CLIs with an explicit reasoning-effort
                // flag (claude/kiro/codex) get one; others hide it entirely
                // rather than showing a picker with nothing to pick.
                if AgentRolePreset.supportsEffort(cli: agent.preset.cli) {
                    Picker("", selection: Binding(
                        get: { AgentRolePreset.normalizeEffort(agent.preset.effort, for: agent.preset.cli) },
                        set: {
                            agents[index].preset.effort = $0
                            onComposionChanged()
                        }
                    )) {
                        Text("Default").tag("")
                        ForEach(AgentRolePreset.efforts(for: agent.preset.cli), id: \.self) { e in
                            Text(e.capitalized).tag(e)
                        }
                    }
                    .frame(width: 100)
                }

                // Provider badge
                switch agent.providerBadge {
                case .best(let reason):
                    HStack(spacing: 2) {
                        Text("\u{26A1}")
                            .font(.system(size: 9))
                        Text(reason)
                            .font(.system(size: 9))
                            .foregroundStyle(.green)
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.green.opacity(0.1)))
                    .help("Optimal provider for this role")
                case .fallback(let wanted):
                    HStack(spacing: 2) {
                        Text("\u{21A9}")
                            .font(.system(size: 9))
                        Text("install \(wanted)")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.orange.opacity(0.1)))
                    .help("Install \(wanted) CLI for optimal performance")
                case .none:
                    EmptyView()
                }

                runbookBadge(for: agent)

                Spacer()

                // Remove button
                Button(action: {
                    agents.remove(at: index)
                    onComposionChanged()
                }) {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.red.opacity(0.7))
                }
                .buttonStyle(.borderless)
                .disabled(agents.count <= 1)
            }

            if showsPlacementControls {
                agentPlacementRow(index: index, agent: agent)
            }

            // Custom instructions (collapsible)
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    ZStack(alignment: .topLeading) {
                        if (agent.customInstructions.isEmpty ? agent.preset.instructions : agent.customInstructions).isEmpty {
                            Text("Enter custom instructions…")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 4)
                                .padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: Binding(
                            get: {
                                agent.customInstructions.isEmpty
                                    ? agent.preset.instructions
                                    : agent.customInstructions
                            },
                            set: {
                                agents[index].customInstructions = $0
                                onComposionChanged()
                            }
                        ))
                        .font(.system(.caption, design: .monospaced))
                        .frame(height: 80)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                    }
                    if isCustomized {
                        Button(action: {
                            agents[index].customInstructions = ""
                            onComposionChanged()
                        }) {
                            Label("Reset to default", systemImage: "arrow.counterclockwise")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    // Watcher's custom instructions are the oversight spec — label
                    // it accordingly so users know what to paste here.
                    Text(agent.preset.name == "watcher" ? "Watcher Spec" : "Instructions")
                    if isCustomized {
                        Text("(customized)")
                            .foregroundStyle(.orange.opacity(0.8))
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            resolvedPromptDisclosure(for: agent)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(.quaternary.opacity(isHovered ? 0.8 : 0.5))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isHovered ? Color.secondary.opacity(0.2) : Color.clear, lineWidth: 1)
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                hoveredAgentId = hovering ? agent.id : nil
            }
        }
    }

    /// True when this row runs on a peer and therefore owes a directory.
    /// A row inheriting the default owes nothing — the default carries its own.
    private func needsExplicitHostDirectory(index: Int, agent: TeamAgentRow) -> Bool {
        agents[index].hostKey != nil
            && !(supportsDefaultPlacement && inheritedAgentIDs.contains(agent.id))
    }

    /// The one place a placement choice is applied, so the compact picker and
    /// the expanded one cannot drift into different behavior.
    ///
    /// Picking a peer guesses its directory. The guess fails on a machine this
    /// project has never run on, and an empty directory is a creation-time
    /// error rather than a default — so a failed guess opens the row and puts
    /// the field on screen. A successful one leaves the row closed: that is
    /// the whole point of having the picker up here.
    private func applyPlacement(selection: String, index: Int, agent: TeamAgentRow) {
        if selection == Self.defaultPlacementTag {
            agents[index].hostKey = defaultHostKey
            agents[index].hostDirectory = defaultHostKey == nil ? "" : defaultHostDirectory
            onAgentPlacementChanged(agent.id, true)
            return
        }
        let newHost = selection == Self.localPlacementTag ? nil : selection
        agents[index].hostKey = newHost
        agents[index].hostDirectory = newHost
            .map { defaultDirectory(forHost: $0, excluding: index) } ?? ""
        connectHostIfNeeded(newHost)
        onAgentPlacementChanged(agent.id, false)
        if newHost != nil && agents[index].hostDirectory.isEmpty {
            _ = withAnimation(.easeOut(duration: 0.16)) {
                expandedAgentIDs.insert(agent.id)
            }
            focusedDirectoryAgentID = agent.id
        }
    }

    private func placementSelection(index: Int, agent: TeamAgentRow) -> String {
        if supportsDefaultPlacement && inheritedAgentIDs.contains(agent.id) {
            return Self.defaultPlacementTag
        }
        return agents[index].hostKey ?? Self.localPlacementTag
    }

    @ViewBuilder
    private func placementPicker(index: Int, agent: TeamAgentRow, width: CGFloat) -> some View {
        Picker("", selection: Binding(
            get: { placementSelection(index: index, agent: agent) },
            set: { applyPlacement(selection: $0, index: index, agent: agent) }
        )) {
            if supportsDefaultPlacement {
                Text("Default · \(defaultMachineLabel)")
                    .tag(Self.defaultPlacementTag)
            }
            Text("This Mac").tag(Self.localPlacementTag)
            ForEach(selectablePeers, id: \.id) { host in
                Text(host.isConnected ? host.versionedDisplayName : "\(host.displayName) — offline")
                    .tag(host.id)
            }
        }
        .labelsHidden()
        .frame(width: width)
    }

    private func hostDirectoryField(index: Int, agent: TeamAgentRow) -> some View {
        TextField("Project folder on that machine", text: Binding(
            get: { agents[index].hostDirectory },
            set: {
                agents[index].hostDirectory = $0
                onAgentPlacementChanged(agent.id, false)
            }
        ))
        .textFieldStyle(.roundedBorder)
        .focused($focusedDirectoryAgentID, equals: agent.id)
        .help("Primary project folder; an isolated agent worktree is created beside it")
        .accessibilityIdentifier("teamAgentComposer.agentDirectory.\(agent.id.uuidString)")
    }

    /// The compact row's directory readout. It exists so a closed row still
    /// answers "where on that machine" — without it, moving the picker up here
    /// would hide the answer behind a disclosure the user no longer has to open.
    @ViewBuilder
    private func placementDirectorySummary(index: Int, agent: TeamAgentRow) -> some View {
        if needsExplicitHostDirectory(index: index, agent: agent) {
            let directory = agents[index].hostDirectory
            if directory.isEmpty {
                Label("Needs a folder", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else {
                Text(directory)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help(directory)
            }
        }
    }

    private func agentPlacementRow(index: Int, agent: TeamAgentRow) -> some View {
        HStack(spacing: 8) {
            Text("Runs on")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)

            placementPicker(index: index, agent: agent, width: 180)

            if needsExplicitHostDirectory(index: index, agent: agent) {
                hostDirectoryField(index: index, agent: agent)
            } else {
                Text("Uses Default · \(defaultMachineLabel)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 0)
        }
        .padding(.leading, 48)
        .accessibilityIdentifier("teamAgentComposer.agentPlacement.\(agent.id.uuidString)")
    }

    /// The expanded half of placement once the picker lives in the compact
    /// row: the directory only. Shown for a peer row, absent otherwise —
    /// there is nothing to say about a machine that carries its own path.
    @ViewBuilder
    private func agentPlacementDirectoryRow(index: Int, agent: TeamAgentRow) -> some View {
        if needsExplicitHostDirectory(index: index, agent: agent) {
            HStack(spacing: 8) {
                Text("Folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .leading)

                hostDirectoryField(index: index, agent: agent)

                Spacer(minLength: 0)
            }
            .padding(.leading, 48)
            .accessibilityIdentifier("teamAgentComposer.agentPlacement.\(agent.id.uuidString)")
        }
    }

    // MARK: - Quick Presets (legacy, simple role-only)


    private func applyModelToAll() {
        // `bulkEffort` is normally kept in step with `bulkCli` by the bulk CLI
        // picker's own setter, but `syncBulkFromAgents()` can also set it from
        // a majority vote across rows that does not necessarily match
        // `bulkCli` — re-normalize here rather than trust it arrived scoped.
        let effectiveBulkEffort = AgentRolePreset.normalizeEffort(bulkEffort, for: bulkCli)
        for i in agents.indices {
            agents[i].preset.cli = bulkCli
            agents[i].preset.model = bulkModel
            agents[i].preset.effort = effectiveBulkEffort
            agents[i].providerBadge = .none
        }
        onComposionChanged()
    }




    private func applyHostToAll() {
        for i in agents.indices {
            if supportsDefaultPlacement && bulkUsesDefaultPlacement {
                agents[i].hostKey = defaultHostKey
                agents[i].hostDirectory = defaultHostKey == nil ? "" : defaultHostDirectory
                onAgentPlacementChanged(agents[i].id, true)
            } else {
                agents[i].hostKey = bulkHostKey
                agents[i].hostDirectory = bulkHostKey == nil
                    ? ""
                    : bulkHostDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
                connectHostIfNeeded(bulkHostKey)
                onAgentPlacementChanged(agents[i].id, false)
            }
        }
    }

    private func connectHostIfNeeded(_ hostKey: String?) {
        guard let hostKey,
              let host = selectablePeers.first(where: { $0.id == hostKey }),
              !host.isConnected
        else { return }
        hostStore.connectSavedHost(host)
    }

    private func defaultDirectory(forHost hostKey: String, excluding index: Int) -> String {
        if let sibling = agents.enumerated().first(where: { offset, row in
            offset != index && row.hostKey == hostKey && !row.hostDirectory.isEmpty
        })?.element.hostDirectory {
            return sibling
        }
        // What worked last time this project ran on that machine. Being told
        // once is reasonable; being asked again every time is the same answer
        // typed forever.
        if let remembered = RemoteProjectPaths.shared.path(
            host: hostKey, localRoot: workingDirectory
        ) {
            return remembered
        }
        guard let host = selectablePeers.first(where: { $0.id == hostKey }) else { return "" }
        var roots = host.workspaces.flatMap(\.panes).compactMap(\.projectRootPath).filter { !$0.isEmpty }
        roots.append(contentsOf: host.teams.compactMap(\.projectRootPath).filter { !$0.isEmpty })
        let leaf = URL(fileURLWithPath: workingDirectory).lastPathComponent
        if let named = roots.first(where: { URL(fileURLWithPath: $0).lastPathComponent == leaf }) {
            return named
        }
        // Where the machine's own convention says it would go. Ahead of the
        // unrelated directories below because a prediction about this project
        // beats a fact about a different one — and it answers on the first
        // run, when there is nothing yet to remember or report.
        if let predicted = PeerHostProfileStore.shared.profiles
            .first(where: { $0.stableKey == hostKey })?
            .predictedProjectPath(forProjectNamed: leaf) {
            return predicted
        }
        // Failing everything specific, somewhere on the right machine — enough
        // to correct rather than compose from nothing.
        return roots.first ?? RemoteProjectPaths.shared.anyPath(host: hostKey) ?? ""
    }

    private func resolvedPromptDisclosure(for agent: TeamAgentRow) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    runbookBadge(for: agent)
                    Text(runbookPreviewSummary(for: agent))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        refreshRunbookStatus()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh runbook status")
                }

                ScrollView {
                    Text(effectiveRunbookPrompt(for: agent))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(8)
                }
                .frame(height: 112)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.35))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.14), lineWidth: 1)
                )
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 6) {
                Label("Resolved Prompt", systemImage: "doc.text.magnifyingglass")
                Text("Read-only")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.1)))
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func runbookBadge(for agent: TeamAgentRow) -> some View {
        let hasCustom = !agent.customInstructions.isEmpty && agent.customInstructions != agent.preset.instructions
        let state = runbookStatus.role(agent.preset.name)?.sourceState ?? .missing
        let label = hasCustom ? "custom" : (state == .missing ? "preset" : "runbook")
        let color: Color = hasCustom ? .orange : (state == .missing ? .secondary : .green)
        return Text(label)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.1)))
            .help(hasCustom ? "Team-specific custom instructions" : (state == .missing ? "Using role preset instructions" : "Repo-local runbook will be included"))
    }

    /// Shared with the sheet that presents this: the same names have to draw
    /// the same colours on both sides, and two copies of a switch is how they
    /// stop doing that.
    static func agentColor(_ name: String) -> Color {
        switch name {
        case "green":   return .green
        case "blue":    return .blue
        case "yellow":  return .yellow
        case "red":     return .red
        case "cyan":    return .cyan
        case "magenta": return .purple
        default:        return .gray
        }
    }

    private var bulkModels: [String] {
        AgentRolePreset.models(for: bulkCli, separateEffort: true)
    }

    private func addAgent() {
        let available = presetManager.presets
        var preset = available[agents.count % available.count]
        preset.model = defaultModel
        let row = TeamAgentRow(preset: preset, customInstructions: "")
        agents.append(row)
        onComposionChanged()
    }

    private func syncBulkFromAgents() {
        guard !agents.isEmpty else { return }
        for index in agents.indices {
            let preset = agents[index].preset
            let selection = AgentRolePreset.separateModelAndEffort(
                model: preset.model,
                effort: preset.effort.isEmpty ? nil : preset.effort,
                for: preset.cli
            )
            if preset.model != selection.model || preset.effort != selection.effort {
                agents[index].preset.model = selection.model
                agents[index].preset.effort = selection.effort
            }
        }
        let cliCounts = Dictionary(grouping: agents, by: { $0.preset.cli }).mapValues(\.count)
        let modelCounts = Dictionary(grouping: agents, by: { $0.preset.model }).mapValues(\.count)
        let effortCounts = Dictionary(grouping: agents, by: { $0.preset.effort }).mapValues(\.count)
        bulkCli = cliCounts.max(by: { $0.value < $1.value })?.key ?? bulkCli
        bulkModel = modelCounts.max(by: { $0.value < $1.value })?.key ?? bulkModel
        bulkEffort = effortCounts.max(by: { $0.value < $1.value })?.key ?? bulkEffort
    }

    private func runbookPreviewSummary(for agent: TeamAgentRow) -> String {
        let hasCustom = !agent.customInstructions.isEmpty && agent.customInstructions != agent.preset.instructions
        let state = runbookStatus.role(agent.preset.name)?.sourceState ?? .missing
        if hasCustom && state != .missing {
            return "Role preset, repo runbook, and team custom instructions will be merged."
        }
        if hasCustom {
            return "Role preset and team custom instructions will be merged."
        }
        if state != .missing {
            return "Role preset and repo runbook will be merged."
        }
        return "Role preset only. No repo-local runbook exists for this role."
    }

    private func refreshRunbookStatus() {
        runbookStatus = AgentRunbookService.shared.status(workingDirectory: workingDirectory)
    }

    private func effectiveRunbookPrompt(for agent: TeamAgentRow) -> String {
        let customInstructions = agent.customInstructions == agent.preset.instructions
            ? ""
            : agent.customInstructions
        return AgentRunbookService.shared.composeInstructions(
            roleName: agent.preset.name,
            presetInstructions: agent.preset.instructions,
            customInstructions: customInstructions,
            workingDirectory: workingDirectory
        )
    }

}
