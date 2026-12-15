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

/// One Send Task dispatch across tries, as a pure state machine the sheet
/// drives. Each recipient gets its `request_id` on its first try and keeps it,
/// so a retry replays the same `team.delegate` request instead of creating a
/// second task: `TeamOrchestrator.delegate` looks the request id up before it
/// picks a target, answers an already delivered task without pasting again,
/// and pastes an undelivered one only into the instance that owns it. A sent
/// recipient also leaves the selection, so a retry never reaches it at all.
struct SendTaskDispatch: Equatable {
    enum State: Equatable {
        case pending
        case sending
        case sent(taskId: String)
        case failed(String)
        case cancelled
    }

    enum SubmitStep: Equatable {
        /// The first press over an owned-file overlap only arms the warning.
        case acknowledgeOverlap
        case send
        case none
    }

    enum CloseStep: Equatable {
        case close
        /// Some recipients already have the task, or a request is on the wire
        /// and may already have delivered it; closing takes neither back.
        case confirm(sentCount: Int, inFlightCount: Int)
    }

    private(set) var order: [UUID] = []
    private(set) var requestIds: [UUID: String] = [:]
    private(set) var states: [UUID: State] = [:]
    private(set) var waveId: String?
    private(set) var isRunning = false

    var hasStarted: Bool { !states.isEmpty }
    var sentIds: [UUID] { order.filter { if case .sent = states[$0] { return true }; return false } }
    /// Requests sent whose answer has not come back. A cancel does not end
    /// them: the recipient may already have the task.
    var inFlightCount: Int { order.filter { states[$0] == .sending }.count }
    /// A try is running, or a cancelled try still waits for an answer.
    var isBusy: Bool { isRunning || inFlightCount > 0 }
    var failures: [(id: UUID, reason: String)] {
        order.compactMap { id in
            if case .failed(let reason) = states[id] { return (id, reason) }
            return nil
        }
    }
    /// Every recipient tried so far has its task.
    var isComplete: Bool { hasStarted && !isRunning && sentIds.count == order.count }

    func submitStep(canSend: Bool, hasOverlap: Bool, overlapAcknowledged: Bool) -> SubmitStep {
        guard canSend, !isBusy else { return .none }
        return hasOverlap && !overlapAcknowledged ? .acknowledgeOverlap : .send
    }

    /// Starts a try for the selected recipients that do not have the task yet.
    /// Returns them; empty when nothing is left to send or a request is out.
    mutating func start(_ selected: [UUID], newId: () -> String) -> [UUID] {
        guard !isBusy else { return [] }
        let targets = selected.filter { if case .sent = states[$0] { return false }; return true }
        guard !targets.isEmpty else { return [] }
        if waveId == nil, Set(order + targets).count > 1 {
            waveId = "send-\(newId().prefix(8).lowercased())"
        }
        for id in targets {
            if !order.contains(id) { order.append(id) }
            if requestIds[id] == nil { requestIds[id] = "send-task-\(newId())" }
            states[id] = .pending
        }
        isRunning = true
        return targets
    }

    /// The next recipient to send to, marked in flight.
    mutating func next() -> UUID? {
        guard isRunning, let id = order.first(where: { states[$0] == .pending }) else {
            isRunning = false
            return nil
        }
        states[id] = .sending
        return id
    }

    /// Records what `team.delegate` answered. Applied even after a cancel:
    /// a request already on the wire happened.
    mutating func record(_ id: UUID, _ outcome: SendTaskSender.Outcome) {
        if let taskId = outcome.taskId, outcome.error == nil {
            states[id] = .sent(taskId: taskId)
        } else {
            states[id] = .failed(outcome.error ?? String(localized: "No task was created."))
        }
    }

    /// Stops the try: recipients not yet sent to are not sent to.
    mutating func cancel() {
        for id in order where states[id] == .pending { states[id] = .cancelled }
        isRunning = false
    }

    func closeStep() -> CloseStep {
        let sent = sentIds.count
        let inFlight = inFlightCount
        return inFlight > 0 || (sent > 0 && !isComplete)
            ? .confirm(sentCount: sent, inFlightCount: inFlight)
            : .close
    }

    enum ClosePrompt: Equatable {
        case hidden
        case ask(sent: Int, inFlight: Int)
        /// Cancel was asked and nothing is left to lose: close.
        case close
    }

    /// What Cancel's confirmation shows now, from the current counts: an
    /// answer that lands while it is up changes it, and one that leaves
    /// nothing to lose turns it into a close.
    func closePrompt(asked: Bool) -> ClosePrompt {
        guard asked else { return .hidden }
        switch closeStep() {
        case .close: return .close
        case .confirm(let sent, let inFlight): return .ask(sent: sent, inFlight: inFlight)
        }
    }
}

/// Sends one task to one recipient through the socket's `team.delegate`,
/// in-process, so it gets a card, a reply and a wait like a CLI delegate.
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

    static func send(_ params: [String: Any], name: String) async -> Outcome {
        outcome(name: name, response: await TerminalController.shared.peerTeamCall(method: "team.delegate", params: params))
    }

    /// A reply without a task id is a failure: the card is what was asked for.
    static func outcome(name: String, response: String) -> Outcome {
        let object = (try? JSONSerialization.jsonObject(with: Data(response.utf8))) as? [String: Any]
        if let result = object?["result"] as? [String: Any], object?["ok"] as? Bool != false {
            let task = result["task"] as? [String: Any]
            if let taskId = task?["id"] as? String, !taskId.isEmpty {
                return Outcome(name: name, taskId: taskId, error: nil)
            }
            return Outcome(name: name, taskId: nil, error: String(localized: "No task was created."))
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
    static var closeConfirmation: SendTaskSheet.CloseConfirmation?
    /// The failure lines the sheet shows after a send.
    static var failuresShown: [String] = []
}
#endif

struct SendTaskSheet: View {
    @State var draft: SendTaskDraft
    let onClose: () -> Void
    @ObservedObject private var orchestrator = TeamOrchestrator.shared
    @State private var dispatch = SendTaskDispatch()
    @State private var sendTask: Task<Void, Never>?
    @State private var acknowledgedConflicts = false
    @State private var confirmingClose = false
    @State private var closing = false
    #if DEBUG
    @State private var debugSendDelay: TimeInterval?
    #endif

    struct CloseConfirmation: Equatable {
        let sent: Int
        let inFlight: Int
        var isShown = true
    }

    static let windowIdentifier = "term-mesh.sendTaskSheet"
    static let workspaceIDUserInfoKey = "workspace_id"

    /// Opens the sheet in one main window: the one given, else the one that
    /// holds the workspace. Main window sheets share one slot per window
    /// (`MainWindowSheetCoordinator`), and the router addresses exactly one.
    @MainActor
    static func request(workspaceId: UUID, windowID: UUID? = nil) {
        MainWindowPresentationRouter.post(
            name: .sendTaskSheetRequested,
            windowID: windowID ?? AppDelegate.shared?.contextContainingTabId(workspaceId)?.windowId,
            userInfo: [workspaceIDUserInfoKey: workspaceId]
        )
    }

    /// The palette command: opens the sheet when the workspace's switch is
    /// on. False, and nothing posted, when it is not.
    @MainActor
    @discardableResult
    static func paletteRequest(workspaceId: UUID, windowID: UUID?, store: WorkspaceTeamSwitchStore = .shared) -> Bool {
        guard TeamOrchestrator.shared.sendTaskDraft(workspaceId: workspaceId, store: store) != nil else { return false }
        request(workspaceId: workspaceId, windowID: windowID)
        return true
    }

    private var conflicts: [SendTaskOwnership.Conflict] {
        SendTaskOwnership.conflicts(
            owned: draft.template.ownedPaths,
            claims: orchestrator.sendTaskClaims(teamName: draft.teamName)
        )
    }

    private func name(_ id: UUID) -> String {
        draft.recipients.first { $0.panelId == id }?.name ?? id.uuidString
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

            Group {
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
            }
            // Once a recipient has been tried, the text is fixed: a retry
            // replays the same request and must carry the same task.
            .disabled(dispatch.hasStarted)

            if !conflicts.isEmpty {
                conflictWarning(conflicts)
            }

            dispatchStatus

            if let message = draft.validationError, !dispatch.hasStarted {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .accessibilityIdentifier("sendTaskSheet.message")
            }

            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button(sendButtonTitle, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.validationError != nil || dispatch.isBusy)
                    .accessibilityIdentifier("sendTaskSheet.send")
            }
        }
        .padding(16)
        .frame(width: 420)
        .background(WindowAccessor { $0.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier) })
        .onChange(of: draft.template.ownedFiles) { _, _ in acknowledgedConflicts = false }
        .alert(
            closeConfirmation.inFlight > 0 ? Text("Still sending") : Text("Already sent"),
            isPresented: Binding(get: { closeConfirmation.isShown }, set: { if !$0 { confirmingClose = false } })
        ) {
            if closeConfirmation.inFlight > 0 {
                Button("Close Anyway", role: .destructive, action: close)
                Button("Wait for Result", role: .cancel) {}
            } else {
                Button("Close", role: .destructive, action: close)
                Button("Keep Open", role: .cancel) {}
            }
        } message: {
            if closeConfirmation.inFlight > 0 {
                Text("Still sending to \(closeConfirmation.inFlight) member(s); the task may already have arrived. Closing does not take it back.")
            } else {
                Text("Already sent to \(closeConfirmation.sent) member(s). Closing does not take it back.")
            }
        }
        .onChange(of: dispatch) { _, _ in followClosePrompt() }
        .onChange(of: confirmingClose) { _, _ in followClosePrompt() }
        #if DEBUG
        .onAppear {
            SendTaskSheetDebugState.presentedWorkspaceId = draft.workspaceId
            SendTaskSheetDebugState.closeConfirmation = nil
            SendTaskSheetDebugState.failuresShown = []
        }
        .onDisappear { SendTaskSheetDebugState.presentedWorkspaceId = nil }
        .onReceive(NotificationCenter.default.publisher(for: .debugSendTaskSheet)) { note in
            handleDebug(note.userInfo ?? [:])
        }
        #endif
    }

    /// The counts Cancel's confirmation shows, read from the dispatch on
    /// every render rather than kept from the moment Cancel was pressed.
    private var closeConfirmation: CloseConfirmation {
        if case .ask(let sent, let inFlight) = dispatch.closePrompt(asked: confirmingClose) {
            return CloseConfirmation(sent: sent, inFlight: inFlight)
        }
        return CloseConfirmation(sent: 0, inFlight: 0, isShown: false)
    }

    private func followClosePrompt() {
        let prompt = dispatch.closePrompt(asked: confirmingClose)
        #if DEBUG
        if case .ask(let sent, let inFlight) = prompt {
            SendTaskSheetDebugState.closeConfirmation = CloseConfirmation(sent: sent, inFlight: inFlight)
        } else {
            SendTaskSheetDebugState.closeConfirmation = nil
        }
        #endif
        guard prompt == .close else { return }
        // The alert goes first; a sheet dismissed under an attached alert
        // stayed up in E2E.
        confirmingClose = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { close() }
    }

    private func close() {
        guard !closing else { return }
        closing = true
        onClose()
    }

    private var sendButtonTitle: LocalizedStringKey {
        if !dispatch.failures.isEmpty { return "Retry Failed" }
        return conflicts.isEmpty || acknowledgedConflicts ? "Send" : "Send Anyway"
    }

    @ViewBuilder
    private var dispatchStatus: some View {
        let sent = dispatch.sentIds.map(name)
        let failures = dispatch.failures
        if dispatch.isBusy || !sent.isEmpty || !failures.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                if dispatch.isBusy {
                    Text("Sending…").font(.system(size: 12)).foregroundColor(.secondary)
                }
                if !sent.isEmpty {
                    Text("Sent: \(sent.joined(separator: ", "))")
                        .font(.system(size: 12)).foregroundColor(.secondary)
                }
                ForEach(failures, id: \.id) { failure in
                    Text("\(name(failure.id)): \(failure.reason)")
                        .font(.system(size: 12)).foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityIdentifier("sendTaskSheet.status")
        }
    }

    private func recipientRow(_ recipient: SendTaskRecipient) -> some View {
        let isSent = dispatch.sentIds.contains(recipient.panelId)
        return HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { isSent || draft.selected.contains(recipient.panelId) },
                set: { isOn in
                    if isOn { draft.selected.insert(recipient.panelId) } else { draft.selected.remove(recipient.panelId) }
                }
            )) {
                Text(recipient.name).font(.system(size: 12))
            }
            .toggleStyle(.checkbox)
            .disabled(isSent || dispatch.isBusy)
            if let badge = recipient.badge {
                Text(badge.label)
                    .font(.system(size: 10))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
            }
            if isSent {
                Text("Sent").font(.system(size: 11)).foregroundColor(.secondary)
            } else if recipient.isBusy && draft.selected.contains(recipient.panelId) {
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
        switch dispatch.submitStep(
            canSend: draft.validationError == nil,
            hasOverlap: !conflicts.isEmpty,
            overlapAcknowledged: acknowledgedConflicts
        ) {
        case .none:
            return
        case .acknowledgeOverlap:
            acknowledgedConflicts = true
            return
        case .send:
            break
        }
        let selected = draft.recipients.map(\.panelId).filter { draft.selected.contains($0) }
        guard !dispatch.start(selected, newId: { UUID().uuidString }).isEmpty else { return }
        let teamName = draft.teamName
        let template = draft.template
        sendTask = Task { @MainActor in
            while !Task.isCancelled, let id = dispatch.next() {
                guard let recipient = draft.recipients.first(where: { $0.panelId == id }),
                      let requestId = dispatch.requestIds[id] else { continue }
                let params = SendTaskSender.delegateParams(
                    teamName: teamName, recipient: recipient, template: template,
                    waveId: dispatch.waveId, requestId: requestId
                )
                #if DEBUG
                // E2E only: holds the request in flight; not cancellable, as
                // a request already on the wire is not.
                if let delay = debugSendDelay {
                    await withCheckedContinuation { done in
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { done.resume() }
                    }
                }
                #endif
                let outcome = await SendTaskSender.send(params, name: recipient.name)
                dispatch.record(id, outcome)
                if outcome.error == nil { draft.selected.remove(id) }
            }
            sendTask = nil
            #if DEBUG
            SendTaskSheetDebugState.outcomes = dispatch.order.compactMap { id in
                switch dispatch.states[id] {
                case .sent(let taskId): return .init(name: name(id), taskId: taskId, error: nil)
                case .failed(let reason): return .init(name: name(id), taskId: nil, error: reason)
                default: return nil
                }
            }
            SendTaskSheetDebugState.failuresShown = dispatch.failures.map { "\(name($0.id)): \($0.reason)" }
            #endif
            // After "Wait for Result" this is where the answer lands: the
            // sheet closes if every recipient has the task, else shows it.
            if dispatch.isComplete { close() }
        }
    }

    private func cancel() {
        if dispatch.isRunning {
            dispatch.cancel()
            sendTask?.cancel()
        }
        switch dispatch.closeStep() {
        case .close:
            close()
        case .confirm:
            confirmingClose = true
            followClosePrompt()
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
            debugSendDelay = (info["send_delay_ms"] as? Double).map { $0 / 1000 }
            if let names = info["recipients"] as? [String] {
                draft.selected = Set(draft.recipients.filter { names.contains($0.name) }.map(\.panelId))
            }
            SendTaskSheetDebugState.conflicts = SendTaskOwnership.conflicts(
                owned: template.ownedPaths,
                claims: orchestrator.sendTaskClaims(teamName: draft.teamName)
            )
        case "submit":
            SendTaskSheetDebugState.outcomes = nil
            SendTaskSheetDebugState.failuresShown = []
            acknowledgedConflicts = true
            submit()
        case "cancel":
            SendTaskSheetDebugState.closeConfirmation = nil
            cancel()
        case "close":
            // The alert's Close button: the alert goes first, as a click
            // dismisses it before the action runs; a sheet dismissed under
            // an attached alert stayed up in E2E.
            confirmingClose = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { close() }
        default:
            break
        }
    }
    #endif
}
