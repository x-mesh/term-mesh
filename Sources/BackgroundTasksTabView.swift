import AppKit
import SwiftUI

/// The Review Board's Background tab: one card per agent session with its
/// running jobs open and its ended ones folded, and the selected job's log
/// under its row.
struct BackgroundTasksTabView: View {
    let board: BackgroundTasksBoard
    let scopeTitle: String
    let panelVisible: Bool
    @Binding var state: BackgroundTabState
    let originTitle: String?
    let onBack: () -> Void

    private var shown: BackgroundTasksBoard { board.filtered(toAgentInstanceId: state.filterAgentInstanceId) }

    var body: some View {
        let shown = shown
        let groups = state.visibleGroups(in: shown)
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if state.originTaskID != nil {
                    Button(action: onBack) {
                        Label(originTitle.map { "Back to \($0)" } ?? "Back to task", systemImage: "chevron.left")
                            .font(.system(size: 11))
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("backgroundTasks.back")
                }
                filterChips
                summaryBar(shown)
                if shown.isEmpty {
                    emptyNote("No agents in this scope")
                } else if groups.isEmpty {
                    nothingRunning(shown)
                }
                ForEach(groups) { group in
                    sessionCard(group)
                }
            }
            .padding(12)
        }
        .onChange(of: shown, initial: true) { _, newBoard in
            state.keepSelectionValid(in: newBoard)
        }
        .onChange(of: state.filter) { _, _ in
            state.keepSelectionValid(in: shown)
        }
    }

    // MARK: Top

    private var filterChips: some View {
        HStack(spacing: 6) {
            chip(scopeTitle)
            if let id = state.filterAgentInstanceId,
               let group = board.groups.first(where: { $0.id == id }) {
                Button { state.clearFilter() } label: {
                    Text("Agent: \(group.agent.agentName) \u{2715}")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear agent filter, \(group.agent.agentName)")
                .accessibilityIdentifier("backgroundTasks.filter.agent")
            }
            Spacer(minLength: 4)
            UnderlineTabPicker(
                items: [
                    UnderlineTabItem(value: BackgroundTabState.Filter.running, title: "Running"),
                    UnderlineTabItem(value: BackgroundTabState.Filter.all, title: "All"),
                ],
                selection: state.filter,
                onSelect: { state.filter = $0 }
            )
            .accessibilityIdentifier("backgroundTasks.filter")
        }
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.14))
            .clipShape(Capsule())
    }

    private func summaryBar(_ board: BackgroundTasksBoard) -> some View {
        HStack(spacing: 10) {
            countLabel(board.totalRunning, "running", color: .green, symbol: "circle.fill")
            if board.totalFailed > 0 {
                countLabel(board.totalFailed, "failed", color: .red, symbol: "xmark.circle.fill")
            }
            countLabel(board.totalEnded, "ended", color: .secondary, symbol: "checkmark.circle")
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func countLabel(_ count: Int, _ noun: String, color: Color, symbol: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "circle.fill" ? 6 : 9))
                .foregroundColor(color)
            Text("\(count) \(noun)")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundColor(count > 0 && color != .secondary ? .primary : .secondary)
                .lineLimit(1)
        }
        .fixedSize()
    }

    private func nothingRunning(_ board: BackgroundTasksBoard) -> some View {
        HStack(spacing: 6) {
            Text("Nothing is running")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            if board.totalEnded > 0 {
                Button("Show \(board.totalEnded) ended") { state.filter = .all }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
            }
        }
    }

    private func emptyNote(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
    }

    // MARK: Session

    private func sessionCard(_ group: BackgroundTasksBoard.Group) -> some View {
        let expanded = state.isSessionExpanded(group)
        return VStack(alignment: .leading, spacing: 0) {
            sessionHeader(group, expanded: expanded)
            if expanded {
                sessionBody(group)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 4)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .accessibilityIdentifier("backgroundTasks.session.\(group.id)")
    }

    private func sessionHeader(_ group: BackgroundTasksBoard.Group, expanded: Bool) -> some View {
        let canExpand = !group.isSummarized && group.isReported && !group.tasks.isEmpty
        return Button {
            if canExpand { state.toggleSession(group) }
        } label: {
            HStack(spacing: 6) {
                AgentCLILogo(cli: group.agent.cli)
                VStack(alignment: .leading, spacing: 0) {
                    Text(group.agent.agentName)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(group.agent.teamName)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                sessionBadges(group)
                if canExpand {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 10)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(group.agent.cli.map { "\(group.agent.agentName) (\($0.rawValue))" } ?? group.agent.agentName)
        .accessibilityLabel("\(group.agent.agentName), \(group.summaryLine)")
        .accessibilityIdentifier("backgroundTasks.session.header.\(group.id)")
    }

    @ViewBuilder
    private func sessionBadges(_ group: BackgroundTasksBoard.Group) -> some View {
        let counts = group.counts
        if !group.isReported || group.tasks.isEmpty {
            Text(group.summaryLine)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
        } else {
            HStack(spacing: 4) {
                if counts.running > 0 { badge("\(counts.running)", symbol: "circle.fill", color: .green) }
                if counts.failed > 0 { badge("\(counts.failed)", symbol: "xmark", color: .red) }
                if counts.running == 0 {
                    Text("\(group.endedCount) ended")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private func badge(_ text: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: symbol == "circle.fill" ? 5 : 7, weight: .bold))
            Text(text).font(.system(size: 10, weight: .semibold)).monospacedDigit()
        }
        .foregroundColor(color)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
    }

    @ViewBuilder
    private func sessionBody(_ group: BackgroundTasksBoard.Group) -> some View {
        let showsKind = Set(group.tasks.map(Self.kindSymbol)).count > 1
        VStack(alignment: .leading, spacing: 1) {
            ForEach(group.runningTasks) { task in
                taskRow(task, group: group, showsKind: showsKind)
            }
            let ended = group.endedTasks
            if !ended.isEmpty {
                let open = state.isEndedExpanded(group)
                if !group.runningTasks.isEmpty {
                    endedFoldHeader(group, ended: ended, open: open)
                }
                if open {
                    ForEach(ended) { task in
                        taskRow(task, group: group, showsKind: showsKind)
                    }
                }
            }
        }
    }

    private func endedFoldHeader(_ group: BackgroundTasksBoard.Group,
                                 ended: [AgentBackgroundTask], open: Bool) -> some View {
        let failed = ended.filter { $0.status == .failed }.count
        return Button { state.toggleEnded(group) } label: {
            HStack(spacing: 5) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .frame(width: 10)
                Text("Ended \(ended.count)")
                    .font(.system(size: 10, weight: .medium))
                if failed > 0 {
                    Text("\u{00B7} \(failed) failed")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.red)
                }
                Spacer(minLength: 0)
            }
            .foregroundColor(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("backgroundTasks.ended.\(group.id)")
    }

    // MARK: Row

    @ViewBuilder
    private func taskRow(_ task: AgentBackgroundTask, group: BackgroundTasksBoard.Group,
                         showsKind: Bool) -> some View {
        let isSelected = task.id == state.selectedTaskID
        Button { state.toggleSelection(taskID: task.id) } label: {
            HStack(spacing: 6) {
                statusIcon(task)
                if showsKind {
                    Image(systemName: Self.kindSymbol(task))
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .help(task.displayTag)
                }
                Text(Self.title(task))
                    .font(.system(size: 11, weight: task.isRunning ? .medium : .regular))
                    .foregroundColor(task.isRunning ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                statusText(task)
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help([Self.title(task), task.summary].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityIdentifier("backgroundTasks.row.\(task.id)")
        if isSelected {
            BackgroundTaskLogView(
                task: task,
                source: BackgroundTaskLogTail.source(
                    for: task, isRemote: group.agent.isRemote, panelID: group.agent.panelID
                ),
                state: state,
                panelVisible: panelVisible
            )
            .padding(.horizontal, 4)
            .padding(.bottom, 4)
        }
    }

    @ViewBuilder
    private func statusIcon(_ task: AgentBackgroundTask) -> some View {
        switch task.status {
        case .running:
            Circle().fill(Color.green).frame(width: 6, height: 6).frame(width: 12)
        case .completed:
            Image(systemName: "checkmark").font(.system(size: 9, weight: .semibold))
                .foregroundColor(.secondary).frame(width: 12)
        case .failed:
            Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                .foregroundColor(.red).frame(width: 12)
        case .stopped:
            Image(systemName: "stop.fill").font(.system(size: 8))
                .foregroundColor(.secondary).frame(width: 12)
        case .lost:
            Image(systemName: "questionmark").font(.system(size: 9, weight: .semibold))
                .foregroundColor(.orange).frame(width: 12)
        }
    }

    @ViewBuilder
    private func statusText(_ task: AgentBackgroundTask) -> some View {
        switch task.status {
        case .running:
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(Self.duration(task, now: context.date))
                    .monospacedDigit()
                    .foregroundColor(.green)
            }
        case .completed, .stopped:
            Text(Self.duration(task)).foregroundColor(.secondary)
        case .failed:
            Text(Self.duration(task)).foregroundColor(.red)
        case .lost:
            Text("lost").foregroundColor(.orange)
        }
    }

    private static func title(_ task: AgentBackgroundTask) -> String {
        task.description.isEmpty ? task.id : task.description
    }

    private static func kindSymbol(_ task: AgentBackgroundTask) -> String {
        switch task.taskType {
        case "local_agent": return "person.crop.circle"
        case "local_bash", "codex_exec": return "terminal"
        default: return "gearshape"
        }
    }

    private static func duration(_ task: AgentBackgroundTask, now: Date? = nil) -> String {
        let end = task.endedAt ?? now ?? task.startedAt
        let seconds = Int(max(0, end.timeIntervalSince(task.startedAt)))
        if seconds >= 3600 { return "\(seconds / 3600)h \(seconds % 3600 / 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }
}

/// The logo of the CLI a session runs: the brand mark for claude and codex,
/// the tab strip's symbol for the others.
private struct AgentCLILogo: View {
    let cli: TerminalAgentCLI?

    var body: some View {
        Group {
            switch cli {
            case .claude:
                Image("ClaudeLogo").resizable().renderingMode(.original).scaledToFit()
            case .codex:
                Image("CodexLogo").resizable().renderingMode(.original).scaledToFit()
            default:
                Image(systemName: cli?.symbolName ?? "terminal")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

private struct BackgroundTaskLogView: View {
    let task: AgentBackgroundTask
    let source: BackgroundTaskLogTail.LogSource
    let state: BackgroundTabState
    let panelVisible: Bool

    @State private var result: BackgroundTaskLogTail.Result?
    @State private var follow = true

    private struct PollKey: Equatable {
        var taskID: String
        var source: BackgroundTaskLogTail.LogSource
        var shouldPoll: Bool
    }

    private var pollKey: PollKey {
        PollKey(taskID: task.id, source: source,
                shouldPoll: state.shouldPollLog(panelVisible: panelVisible, selected: task, source: source))
    }

    private var logText: String? {
        if case let .text(text, _) = result { return text }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(task.summary ?? "")
                    .font(.system(size: 10))
                    .foregroundColor(task.status == .failed ? .red : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if source.isReadable {
                    Toggle("Follow", isOn: $follow)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 10))
                        .accessibilityIdentifier("backgroundTasks.log.follow")
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(logText ?? "", forType: .string)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
                    .disabled(logText == nil)
                    .accessibilityIdentifier("backgroundTasks.log.copy")
                }
            }
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .accessibilityIdentifier("backgroundTasks.log")
        }
        .task(id: pollKey) { await poll() }
    }

    @ViewBuilder
    private var content: some View {
        switch source {
        case .summaryOnly:
            note(task.summary ?? "This job has no log of its own.")
        case let .unavailable(reason):
            note("Log unavailable: \(reason)")
        case .file, .remote:
            switch result {
            case nil:
                note("Reading log\u{2026}")
            case let .unavailable(reason):
                note("Log unavailable: \(reason)")
            case let .text(text, truncated):
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if truncated {
                                Text("Showing the end of the log")
                                    .font(.system(size: 9))
                                    .foregroundColor(.secondary)
                            }
                            Text(text.isEmpty ? "(no output yet)" : text)
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Color.clear.frame(height: 1).id("log.bottom")
                        }
                    }
                    .frame(maxHeight: 240)
                    .onChange(of: text) { _, _ in
                        if follow { proxy.scrollTo("log.bottom", anchor: .bottom) }
                    }
                    .onChange(of: follow) { _, on in
                        if on { proxy.scrollTo("log.bottom", anchor: .bottom) }
                    }
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Reads once, then keeps reading while the key says to; an ended task
    /// gets its final read when the key changes.
    private func poll() async {
        result = nil
        guard source.isReadable else { return }
        while !Task.isCancelled {
            let read: BackgroundTaskLogTail.Result?
            switch source {
            case let .file(path):
                read = await Task.detached {
                    BackgroundTaskLogTail.read(path: path, allowedRoot: BackgroundTaskLogTail.localRoot(forPath: path))
                }.value
            case let .remote(path, panelID):
                read = await BackgroundTaskLogTail.readRemote(path: path, panelID: panelID)
            case .summaryOnly, .unavailable:
                return
            }
            if Task.isCancelled { return }
            if let read { result = read }
            guard pollKey.shouldPoll else { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
