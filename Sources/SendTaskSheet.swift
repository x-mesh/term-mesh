import AppKit
import SwiftUI

extension Notification.Name {
    /// Opens the Send Task sheet. `userInfo` carries the workspace id.
    static let sendTaskSheetRequested = Notification.Name("term-mesh.sendTaskSheetRequested")
    #if DEBUG
    /// Drives the open sheet from a debug socket command. `userInfo` carries
    /// `action` ("fill" or "submit") and, for fill, the field values.
    static let debugSendTaskSheet = Notification.Name("term-mesh.debug.sendTaskSheet")
    #endif
}

/// The Send Task form, reduced to its values. Assembling the task body is
/// kept here, pure, so the wording an agent receives is pinned by a test.
struct SendTaskTemplate: Equatable {
    var task: String = ""
    var branch: String = ""
    var ownedFiles: String = ""
    var forbiddenPaths: String = ""
    var verify: String = ""
    var reportFormat: String = ""
    var noMerge: Bool = true

    static let ownedFilesHeading = "Owned files:"
    static let forbiddenPathsHeading = "Forbidden paths:"

    var trimmedTask: String { task.trimmingCharacters(in: .whitespacesAndNewlines) }
    var ownedPaths: [String] { Self.paths(from: ownedFiles) }
    var forbiddenPathList: [String] { Self.paths(from: forbiddenPaths) }

    /// The card title: the task's first line.
    var title: String {
        let firstLine = trimmedTask.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return String(firstLine.prefix(80))
    }

    /// One path per line or comma, trimmed, empty and repeated entries dropped.
    static func paths(from text: String) -> [String] {
        var seen = Set<String>()
        return text
            .split(whereSeparator: { $0.isNewline || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Nil when the task can be sent, else the reason it cannot.
    var validationError: String? {
        trimmedTask.isEmpty ? String(localized: "Describe the task.") : nil
    }

    /// The text the agent receives. Sections without a value are left out.
    func body() -> String {
        var sections = [trimmedTask]
        func line(_ heading: String, _ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { sections.append("\(heading) \(trimmed)") }
        }
        func list(_ heading: String, _ paths: [String]) {
            guard !paths.isEmpty else { return }
            sections.append(([heading] + paths.map { "- \($0)" }).joined(separator: "\n"))
        }
        line("Branch:", branch)
        list(Self.ownedFilesHeading, ownedPaths)
        list(Self.forbiddenPathsHeading, forbiddenPathList)
        line("Verify:", verify)
        line("Report format:", reportFormat)
        if noMerge { sections.append("Do not merge.") }
        return sections.joined(separator: "\n\n")
    }

    /// The owned files a body produced by `body()` lists, read back from a
    /// task's stored description.
    static func ownedPaths(inBody body: String) -> [String] {
        var paths: [String] = []
        var inList = false
        for rawLine in body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == ownedFilesHeading { inList = true; continue }
            guard inList else { continue }
            guard line.hasPrefix("- ") else { break }
            paths.append(String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        }
        return paths
    }
}

/// Whether two owned-file claims touch the same files.
enum SendTaskOwnership {
    struct Claim: Equatable {
        let taskId: String
        let title: String
        let assignee: String
        let paths: [String]
    }

    struct Conflict: Equatable {
        let taskId: String
        let title: String
        let assignee: String
        let paths: [String]
    }

    /// A path as a list of components: `./`, a trailing `/` and a trailing
    /// `/*` or `/**` are dropped, so `Sources/`, `./Sources` and `Sources/**`
    /// all claim the folder `Sources`.
    static func components(_ path: String) -> [String] {
        var parts = path.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." }
        while let last = parts.last, last == "*" || last == "**" { parts.removeLast() }
        return parts
    }

    /// Equal paths overlap, and so does a folder with anything inside it.
    /// `Sources/Team` does not overlap `Sources/TeamOrchestrator.swift`.
    static func overlaps(_ lhs: String, _ rhs: String) -> Bool {
        let a = components(lhs), b = components(rhs)
        guard !a.isEmpty, !b.isEmpty else { return false }
        let shorter = a.count <= b.count ? a : b
        let longer = a.count <= b.count ? b : a
        return Array(longer.prefix(shorter.count)) == shorter
    }

    /// The unfinished tasks whose owned files overlap `owned`, each with the
    /// paths of its own that overlap.
    static func conflicts(owned: [String], claims: [Claim]) -> [Conflict] {
        guard !owned.isEmpty else { return [] }
        return claims.compactMap { claim in
            let hits = claim.paths.filter { theirs in owned.contains { overlaps($0, theirs) } }
            guard !hits.isEmpty else { return nil }
            return Conflict(taskId: claim.taskId, title: claim.title, assignee: claim.assignee, paths: hits)
        }
    }
}

/// A member of the workspace team, as the recipient list shows it.
struct SendTaskRecipient: Identifiable, Equatable {
    let name: String
    let panelId: UUID
    let badge: WorkspaceTeamPaneBadge?
    var id: UUID { panelId }
    /// A member already working takes the task after the current one.
    var isBusy: Bool { badge == .working }
}

struct SendTaskDraft: Equatable, Identifiable {
    var id: UUID { workspaceId }
    let workspaceId: UUID
    let teamName: String
    var recipients: [SendTaskRecipient]
    var selected: Set<UUID>
    var template = SendTaskTemplate()

    init(workspaceId: UUID, teamName: String, recipients: [SendTaskRecipient]) {
        self.workspaceId = workspaceId
        self.teamName = teamName
        self.recipients = recipients.sorted { $0.name < $1.name }
        // One member is the obvious target; several are a choice.
        selected = recipients.count == 1 ? [recipients[0].panelId] : []
    }

    var selectedRecipients: [SendTaskRecipient] { recipients.filter { selected.contains($0.panelId) } }

    var validationError: String? {
        if selected.isEmpty { return String(localized: "Choose at least one member.") }
        return template.validationError
    }
}

extension TeamOrchestrator {
    /// The Send Task form for a workspace whose team switch is on, else nil.
    func sendTaskDraft(workspaceId: UUID, store: WorkspaceTeamSwitchStore = .shared) -> SendTaskDraft? {
        guard case .on(let teamName, _) = workspaceTeamSwitchState(workspaceId: workspaceId, store: store),
              let team = teams[teamName] else { return nil }
        let recipients = team.agents.compactMap { agent -> SendTaskRecipient? in
            guard let panelId = agent.panelId else { return nil }
            return SendTaskRecipient(name: agent.name, panelId: panelId, badge: workspaceTeamBadge(forPanelId: panelId))
        }
        return SendTaskDraft(workspaceId: workspaceId, teamName: teamName, recipients: recipients)
    }

    /// Owned files claimed by the team's unfinished tasks, read from the
    /// description `SendTaskTemplate.body()` stored with each. Read from the
    /// task store, which `team.task.list` also answers from: a task created a
    /// moment ago is there before the orchestrator's board catches up.
    func sendTaskClaims(teamName: String, store: TeamDataStore = .shared) -> [SendTaskOwnership.Claim] {
        store.listTasks(teamName: teamName).compactMap { task in
            guard Self.isUnfinishedTaskStatus(task.status), let details = task.details else { return nil }
            let paths = SendTaskTemplate.ownedPaths(inBody: details)
            guard !paths.isEmpty else { return nil }
            return SendTaskOwnership.Claim(
                taskId: task.id, title: task.title, assignee: task.assignee ?? "", paths: paths
            )
        }
    }
}

/// Sends one task to each recipient through the socket's `team.delegate`,
/// in-process, so each gets a card, a reply and a wait like a CLI delegate.
enum SendTaskSender {
    struct Outcome: Equatable {
        let name: String
        let taskId: String?
        let error: String?
    }

    /// The `team.delegate` parameters for one recipient. Several recipients
    /// share one `wave_id`, which is what groups their cards into one
    /// dispatch card on the review board (`ReviewBoardTaskGroup`'s key).
    static func delegateParams(
        teamName: String, recipient: SendTaskRecipient, template: SendTaskTemplate,
        waveId: String?, requestId: String
    ) -> [String: Any] {
        let body = template.body()
        var params: [String: Any] = [
            "team": teamName,
            "agent": recipient.name,
            "panel_id": recipient.panelId.uuidString,
            "text": body,
            "task_title": template.title,
            "description": body,
            "submit_return": true,
            "request_id": requestId,
        ]
        if let waveId { params["wave_id"] = waveId }
        return params
    }

    static func send(teamName: String, recipients: [SendTaskRecipient], template: SendTaskTemplate) async -> [Outcome] {
        let waveId = recipients.count > 1 ? "send-\(UUID().uuidString.prefix(8).lowercased())" : nil
        var outcomes: [Outcome] = []
        for recipient in recipients {
            let params = delegateParams(
                teamName: teamName, recipient: recipient, template: template,
                waveId: waveId, requestId: "send-task-\(UUID().uuidString)"
            )
            let response = await TerminalController.shared.peerTeamCall(method: "team.delegate", params: params)
            outcomes.append(outcome(name: recipient.name, response: response))
        }
        return outcomes
    }

    static func outcome(name: String, response: String) -> Outcome {
        let object = (try? JSONSerialization.jsonObject(with: Data(response.utf8))) as? [String: Any]
        if let result = object?["result"] as? [String: Any], object?["ok"] as? Bool != false {
            let task = result["task"] as? [String: Any]
            return Outcome(name: name, taskId: task?["id"] as? String, error: nil)
        }
        let error = object?["error"] as? [String: Any]
        return Outcome(name: name, taskId: nil, error: error?["message"] as? String ?? "send failed")
    }
}

#if DEBUG
/// What the last Send Task sheet did, for the debug socket command.
@MainActor
enum SendTaskSheetDebugState {
    static var presentedWorkspaceId: UUID?
    static var conflicts: [SendTaskOwnership.Conflict] = []
    static var outcomes: [SendTaskSender.Outcome]?
}
#endif

struct SendTaskSheet: View {
    @State var draft: SendTaskDraft
    let onClose: () -> Void
    @ObservedObject private var orchestrator = TeamOrchestrator.shared
    @State private var sending = false
    @State private var failures: [SendTaskSender.Outcome] = []
    @State private var acknowledgedConflicts = false

    static let windowIdentifier = "term-mesh.sendTaskSheet"
    static let workspaceIDUserInfoKey = "workspace_id"

    /// Opens the sheet in the main window that holds the workspace. Main
    /// window sheets share one slot (`MainWindowSheetCoordinator`), so the
    /// request goes there rather than to a sheet of its own.
    @MainActor
    static func request(workspaceId: UUID) {
        NotificationCenter.default.post(
            name: .sendTaskSheetRequested, object: nil,
            userInfo: [workspaceIDUserInfoKey: workspaceId]
        )
    }

    private var conflicts: [SendTaskOwnership.Conflict] {
        SendTaskOwnership.conflicts(
            owned: draft.template.ownedPaths,
            claims: orchestrator.sendTaskClaims(teamName: draft.teamName)
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Send Task").font(.headline)

            Text("Recipients").font(.system(size: 12, weight: .semibold))
            if draft.recipients.isEmpty {
                Text("This workspace's team has no members.")
                    .font(.system(size: 12)).foregroundColor(.secondary)
            }
            ForEach(draft.recipients) { recipient in
                recipientRow(recipient)
            }

            Text("Task").font(.system(size: 12, weight: .semibold))
            TextEditor(text: $draft.template.task)
                .font(.system(size: 12))
                .frame(height: 72)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                .accessibilityIdentifier("sendTaskSheet.task")
            field("Branch", text: $draft.template.branch)
            field("Owned files", text: $draft.template.ownedFiles)
            field("Forbidden paths", text: $draft.template.forbiddenPaths)
            field("Verify", text: $draft.template.verify)
            field("Report format", text: $draft.template.reportFormat)
            Toggle("Do not merge", isOn: $draft.template.noMerge)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))

            if !conflicts.isEmpty {
                conflictWarning(conflicts)
            }

            if let message = failures.isEmpty ? draft.validationError : failureText {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(failures.isEmpty ? .secondary : .red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("sendTaskSheet.message")
            }

            HStack {
                Spacer()
                Button("Cancel", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Button(conflicts.isEmpty || acknowledgedConflicts ? "Send" : "Send Anyway", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.validationError != nil || sending)
                    .accessibilityIdentifier("sendTaskSheet.send")
            }
        }
        .padding(16)
        .frame(width: 420)
        .background(WindowAccessor { $0.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier) })
        .onChange(of: draft.template.ownedFiles) { _, _ in acknowledgedConflicts = false }
        #if DEBUG
        .onAppear { SendTaskSheetDebugState.presentedWorkspaceId = draft.workspaceId }
        .onDisappear { SendTaskSheetDebugState.presentedWorkspaceId = nil }
        .onReceive(NotificationCenter.default.publisher(for: .debugSendTaskSheet)) { note in
            handleDebug(note.userInfo ?? [:])
        }
        #endif
    }

    private var failureText: String? {
        guard !failures.isEmpty else { return nil }
        return failures.map { "\($0.name): \($0.error ?? "")" }.joined(separator: "\n")
    }

    private func recipientRow(_ recipient: SendTaskRecipient) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { draft.selected.contains(recipient.panelId) },
                set: { isOn in
                    if isOn { draft.selected.insert(recipient.panelId) } else { draft.selected.remove(recipient.panelId) }
                }
            )) {
                Text(recipient.name).font(.system(size: 12))
            }
            .toggleStyle(.checkbox)
            if let badge = recipient.badge {
                Text(badge.label)
                    .font(.system(size: 10))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
            }
            if recipient.isBusy && draft.selected.contains(recipient.panelId) {
                Text("Queued")
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
                    .help(String(localized: "This member is working; the task waits until the current one ends."))
            }
            Spacer()
        }
    }

    private func field(_ label: LocalizedStringKey, text: Binding<String>) -> some View {
        HStack {
            Text(label).font(.system(size: 12)).frame(width: 110, alignment: .leading)
            TextField("", text: text).textFieldStyle(.roundedBorder).font(.system(size: 12))
        }
    }

    private func conflictWarning(_ conflicts: [SendTaskOwnership.Conflict]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Owned files overlap unfinished work:")
                .font(.system(size: 12, weight: .semibold))
            ForEach(conflicts, id: \.taskId) { conflict in
                Text("\(conflict.assignee) · \(conflict.title) · \(conflict.paths.joined(separator: ", "))")
                    .font(.system(size: 11))
                    .lineLimit(2)
            }
        }
        .foregroundColor(.orange)
        .accessibilityIdentifier("sendTaskSheet.conflicts")
    }

    private func submit() {
        guard draft.validationError == nil, !sending else { return }
        if !conflicts.isEmpty && !acknowledgedConflicts {
            acknowledgedConflicts = true
            return
        }
        sending = true
        failures = []
        let teamName = draft.teamName
        let recipients = draft.selectedRecipients
        let template = draft.template
        Task {
            let outcomes = await SendTaskSender.send(teamName: teamName, recipients: recipients, template: template)
            sending = false
            #if DEBUG
            SendTaskSheetDebugState.outcomes = outcomes
            #endif
            failures = outcomes.filter { $0.error != nil }
            if failures.isEmpty { onClose() }
        }
    }

    #if DEBUG
    private func handleDebug(_ info: [AnyHashable: Any]) {
        guard (info["workspace_id"] as? UUID) == draft.workspaceId else { return }
        switch info["action"] as? String {
        case "fill":
            var template = draft.template
            if let task = info["task"] as? String { template.task = task }
            if let owned = info["owned_files"] as? String { template.ownedFiles = owned }
            draft.template = template
            if let names = info["recipients"] as? [String] {
                draft.selected = Set(draft.recipients.filter { names.contains($0.name) }.map(\.panelId))
            }
            SendTaskSheetDebugState.conflicts = SendTaskOwnership.conflicts(
                owned: template.ownedPaths,
                claims: orchestrator.sendTaskClaims(teamName: draft.teamName)
            )
        case "submit":
            SendTaskSheetDebugState.outcomes = nil
            acknowledgedConflicts = true
            submit()
        default:
            break
        }
    }
    #endif
}
