import SwiftUI

#if DEBUG
extension Notification.Name {
    /// Opens the switch's confirmation sheet, as turning the switch on does.
    /// The object is the workspace id.
    static let debugWorkspaceTeamSwitchPresentSheet = Notification.Name("term-mesh.debug.workspaceTeamSwitch.presentSheet")
}
#endif

/// One pane as the switch's confirmation sheet sees it.
struct WorkspaceTeamPaneSnapshot: Equatable {
    let panelId: UUID
    let title: String
    let isRemote: Bool
    /// `TerminalPanel.agentCLI`: the foreground app the daemon last reported
    /// in the pane, the same value that puts an agent's logo on its tab.
    let agentCLI: String?
}

/// The confirmation sheet's contents, kept apart from the view so the rules
/// it enforces can be tested without drawing anything.
struct WorkspaceTeamAdoptDraft: Equatable {
    struct Row: Equatable, Identifiable {
        let panelId: UUID
        let title: String
        let cli: String
        var isChecked: Bool
        var name: String
        var id: UUID { panelId }
    }

    /// The `TerminalAgentCLI` cases that are coding agents. The other cases
    /// (editors, multiplexers, runtimes) also report a foreground app, but a
    /// pane running one is not a session that can take a task.
    static let agentCLIs: Set<String> = ["claude", "codex", "cursor", "agy", "kiro", "gemini", "opencode"]

    let workspaceId: UUID
    let leaderOptions: [WorkspaceTeamPaneSnapshot]
    var leaderPanelId: UUID?
    var rows: [Row]
    /// Panes whose shell runs on another Mac. 1a adopts local panes only.
    let remotePanes: [WorkspaceTeamPaneSnapshot]

    /// - Parameter recentlyFocusedPanelIds: the workspace's panes, most
    ///   recently focused first.
    init(
        workspaceId: UUID,
        panes: [WorkspaceTeamPaneSnapshot],
        focusedPanelId: UUID?,
        recentlyFocusedPanelIds: [UUID] = []
    ) {
        self.workspaceId = workspaceId
        let ordered = panes.sorted { ($0.title, $0.panelId.uuidString) < ($1.title, $1.panelId.uuidString) }
        let local = ordered.filter { !$0.isRemote }
        leaderOptions = local
        remotePanes = ordered.filter(\.isRemote)
        let agents = local.filter { $0.agentCLI.map(Self.agentCLIs.contains) ?? false }
        leaderPanelId = Self.defaultLeader(
            local: local,
            agents: agents,
            focusedPanelId: focusedPanelId,
            recentlyFocusedPanelIds: recentlyFocusedPanelIds
        )
        // Members are numbered first, so they read local-1, local-2, … The
        // leader's row is numbered last; it only needs a name if the leader
        // is changed and that pane becomes a member.
        let leaderPanelId = leaderPanelId
        let numbered = agents.filter { $0.panelId != leaderPanelId } + agents.filter { $0.panelId == leaderPanelId }
        let names = Dictionary(uniqueKeysWithValues: numbered.enumerated().map { ($1.panelId, "local-\($0 + 1)") })
        rows = agents.map { pane in
            Row(panelId: pane.panelId, title: pane.title, cli: pane.agentCLI ?? "",
                isChecked: true, name: names[pane.panelId] ?? "")
        }
    }

    /// The sheet usually opens from the review board while a shell has focus,
    /// so the focused pane alone would offer a shell to lead agents. An agent
    /// pane leads by default: the focused one, else the one focused last, else
    /// the first. A workspace without an agent pane offers the focused pane.
    private static func defaultLeader(
        local: [WorkspaceTeamPaneSnapshot],
        agents: [WorkspaceTeamPaneSnapshot],
        focusedPanelId: UUID?,
        recentlyFocusedPanelIds: [UUID]
    ) -> UUID? {
        let agentIds = Set(agents.map(\.panelId))
        let preference = (focusedPanelId.map { [$0] } ?? []) + recentlyFocusedPanelIds
        if let agent = preference.first(where: agentIds.contains) ?? agents.first?.panelId {
            return agent
        }
        return local.first(where: { $0.panelId == focusedPanelId })?.panelId ?? local.first?.panelId
    }

    /// Member rows exclude whichever pane is the leader.
    var memberRows: [Row] {
        rows.filter { $0.panelId != leaderPanelId }
    }

    var validationError: String? {
        guard leaderPanelId != nil else { return String(localized: "Choose a leader pane.") }
        let checked = memberRows.filter(\.isChecked)
        guard !checked.isEmpty else { return String(localized: "Choose at least one member.") }
        var seen: Set<String> = []
        for row in checked {
            let name = row.name.trimmingCharacters(in: .whitespaces)
            guard TeamOrchestrator.isValidAgentName(name) else {
                return String(localized: "“\(name)” is not a valid name. Use 1 to 32 letters, digits, hyphens or underscores.")
            }
            guard seen.insert(name).inserted else {
                return String(localized: "Two members are named “\(name)”.")
            }
        }
        return nil
    }

    var request: TeamOrchestrator.AdoptPanelsRequest? {
        guard validationError == nil, let leaderPanelId else { return nil }
        return .init(
            workspaceId: workspaceId,
            leaderPanelId: leaderPanelId,
            members: memberRows.filter(\.isChecked).map {
                .init(panelId: $0.panelId, name: $0.name.trimmingCharacters(in: .whitespaces))
            }
        )
    }
}

extension WorkspaceTeamAdoptDraft {
    @MainActor
    init(workspace: Workspace) {
        let panes = workspace.panels.compactMap { panelId, panel -> WorkspaceTeamPaneSnapshot? in
            guard let terminal = panel as? TerminalPanel else { return nil }
            return WorkspaceTeamPaneSnapshot(
                panelId: panelId,
                title: workspace.panelTitle(panelId: panelId) ?? terminal.displayTitle,
                isRemote: terminal.shellRunsOnAnotherMachine,
                agentCLI: terminal.agentCLI?.rawValue
            )
        }
        self.init(
            workspaceId: workspace.id,
            panes: panes,
            focusedPanelId: workspace.focusedPanelId,
            recentlyFocusedPanelIds: workspace.recentlyFocusedPanelIds
        )
    }
}

/// The review board row that turns the selected workspace into a team.
@MainActor
struct WorkspaceTeamSwitchRow: View {
    @Environment(TabManager.self) private var tabManager
    @ObservedObject private var orchestrator = TeamOrchestrator.shared

    @State private var draft: WorkspaceTeamAdoptDraft?
    @State private var adoptError: String?
    @State private var pendingRelease: PendingRelease?

    private struct PendingRelease: Identifiable {
        let workspaceId: UUID
        let unfinished: Int
        var id: UUID { workspaceId }
    }

    var body: some View {
        // A workspace that already holds a team, such as a Project team, has
        // nothing for the switch to do, so the row and its divider leave.
        if let workspace = tabManager.selectedWorkspace,
           !isOtherTeam(orchestrator.workspaceTeamSwitchState(workspaceId: workspace.id)) {
            content(workspace: workspace)
            Divider()
        }
    }

    private func content(workspace: Workspace) -> some View {
        let state = orchestrator.workspaceTeamSwitchState(workspaceId: workspace.id)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "person.3")
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                Text("Team this workspace")
                    .font(.system(size: 12, weight: .medium))
                Text(workspace.title)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("reviewBoard.workspaceTeamSwitch.workspace")
                Spacer(minLength: 4)
                Toggle("Team this workspace", isOn: binding(workspace: workspace, state: state))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .accessibilityIdentifier("reviewBoard.workspaceTeamSwitch")
            }
            caption(state)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .sheet(isPresented: Binding(
            get: { draft != nil },
            set: { if !$0 { draft = nil; adoptError = nil } }
        )) {
            WorkspaceTeamAdoptSheet(
                draft: Binding(get: { draft ?? Self.emptyDraft(workspace) }, set: { draft = $0 }),
                error: adoptError,
                onCancel: { draft = nil; adoptError = nil },
                onConfirm: { confirm() }
            )
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .debugWorkspaceTeamSwitchPresentSheet)) { note in
            guard (note.object as? UUID) == workspace.id else { return }
            adoptError = nil
            draft = WorkspaceTeamAdoptDraft(workspace: workspace)
        }
        #endif
        .alert(item: $pendingRelease) { pending in
            Alert(
                title: Text("Turn off the workspace team?"),
                message: Text("\(pending.unfinished) task(s) are not finished. The panes and their sessions keep running; only the team membership ends."),
                primaryButton: .destructive(Text("Turn Off")) {
                    orchestrator.releaseWorkspaceTeam(workspaceId: pending.workspaceId)
                },
                secondaryButton: .cancel()
            )
        }
    }

    private static func emptyDraft(_ workspace: Workspace) -> WorkspaceTeamAdoptDraft {
        WorkspaceTeamAdoptDraft(workspaceId: workspace.id, panes: [], focusedPanelId: nil)
    }

    @ViewBuilder
    private func caption(_ state: TeamOrchestrator.WorkspaceTeamSwitchState) -> some View {
        switch state {
        case .off, .otherTeam:
            EmptyView()
        case .on(let teamName, let memberCount):
            Text("Team \(teamName) · \(memberCount) member(s)")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }

    private func isOtherTeam(_ state: TeamOrchestrator.WorkspaceTeamSwitchState) -> Bool {
        if case .otherTeam = state { return true }
        return false
    }

    private func binding(
        workspace: Workspace,
        state: TeamOrchestrator.WorkspaceTeamSwitchState
    ) -> Binding<Bool> {
        Binding(
            get: {
                if case .on = state { return true }
                return draft != nil
            },
            set: { isOn in
                if isOn {
                    adoptError = nil
                    draft = WorkspaceTeamAdoptDraft(workspace: workspace)
                } else if case .on(let teamName, _) = state {
                    let unfinished = orchestrator.unfinishedTaskCount(teamName: teamName)
                    if unfinished > 0 {
                        pendingRelease = PendingRelease(workspaceId: workspace.id, unfinished: unfinished)
                    } else {
                        orchestrator.releaseWorkspaceTeam(workspaceId: workspace.id)
                    }
                }
            }
        )
    }

    private func confirm() {
        guard let request = draft?.request else { return }
        switch orchestrator.enableWorkspaceTeam(request, tabManager: tabManager) {
        case .success:
            draft = nil
            adoptError = nil
        case .failure(let error):
            adoptError = error.description
        }
    }
}

/// The sheet that confirms who joins before anything is adopted.
@MainActor
struct WorkspaceTeamAdoptSheet: View {
    @Binding var draft: WorkspaceTeamAdoptDraft
    let error: String?
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Team This Workspace")
                .font(.headline)
            Text("Panes stay as they are: nothing is started in them and nothing is typed into them.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Picker("Leader", selection: $draft.leaderPanelId) {
                ForEach(draft.leaderOptions, id: \.panelId) { pane in
                    Text(pane.title).tag(Optional(pane.panelId))
                }
            }
            .accessibilityIdentifier("workspaceTeamSheet.leader")

            Text("Members")
                .font(.system(size: 12, weight: .semibold))
            if draft.memberRows.isEmpty {
                Text("No other pane in this workspace is running an agent CLI.")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            } else {
                ForEach(draft.memberRows) { row in
                    memberRow(row)
                }
            }

            if !draft.remotePanes.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(draft.remotePanes, id: \.panelId) { pane in
                        Text(pane.title)
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    Text("Panes on other Macs are not supported yet.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }

            if let message = error ?? draft.validationError {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(error == nil ? .secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("workspaceTeamSheet.message")
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Create Team", action: onConfirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.request == nil)
                    .accessibilityIdentifier("workspaceTeamSheet.confirm")
            }
        }
        .padding(16)
        .frame(width: 380)
        // Names the sheet's window so a window capture can address it.
        .background(WindowAccessor { $0.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier) })
    }

    static let windowIdentifier = "term-mesh.workspaceTeamSheet"

    private func memberRow(_ row: WorkspaceTeamAdoptDraft.Row) -> some View {
        let index = draft.rows.firstIndex(where: { $0.panelId == row.panelId })
        return HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { index.map { draft.rows[$0].isChecked } ?? false },
                set: { if let index { draft.rows[index].isChecked = $0 } }
            )) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(row.title).font(.system(size: 12)).lineLimit(1)
                    Text(row.cli).font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            Spacer(minLength: 4)
            TextField("Name", text: Binding(
                get: { index.map { draft.rows[$0].name } ?? "" },
                set: { if let index { draft.rows[index].name = $0 } }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(width: 120)
        }
    }
}
