import AppKit
import SwiftUI

/// The Review Board's Background tab: every agent's background jobs and a log
/// view of the selected one.
struct BackgroundTasksTabView: View {
    let board: BackgroundTasksBoard
    let scopeTitle: String
    let panelVisible: Bool
    @Binding var state: BackgroundTabState
    let originTitle: String?
    let onBack: () -> Void

    private var shown: BackgroundTasksBoard { board.filtered(toAgentInstanceId: state.filterAgentInstanceId) }

    private var selection: (task: AgentBackgroundTask, group: BackgroundTasksBoard.Group)? {
        for group in shown.groups where !group.isSummarized {
            if let task = group.tasks.first(where: { $0.id == state.selectedTaskID }) {
                return (task, group)
            }
        }
        return nil
    }

    var body: some View {
        let shown = shown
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
                if shown.isEmpty {
                    Text("No agents in this scope")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                ForEach(shown.groups) { group in
                    groupView(group)
                }
                if let selection {
                    BackgroundTaskLogView(
                        task: selection.task,
                        source: BackgroundTaskLogTail.source(
                            for: selection.task, isRemote: selection.group.agent.isRemote,
                            panelID: selection.group.agent.panelID
                        ),
                        state: state,
                        panelVisible: panelVisible
                    )
                }
            }
            .padding(12)
        }
        .onChange(of: shown, initial: true) { _, newBoard in
            state.keepSelectionValid(in: newBoard)
        }
    }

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
            Spacer(minLength: 0)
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

    @ViewBuilder
    private func groupView(_ group: BackgroundTasksBoard.Group) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(group.agent.agentName)
                    .font(.system(size: 12, weight: .semibold))
                Text(group.agent.teamName)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Spacer(minLength: 4)
                if group.isSummarized || group.tasks.isEmpty {
                    Text(group.summaryLine)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
            if !group.isSummarized {
                ForEach(group.tasks) { task in
                    taskRow(task)
                }
            }
        }
    }

    private func taskRow(_ task: AgentBackgroundTask) -> some View {
        let isSelected = task.id == state.selectedTaskID
        return Button { state.select(taskID: task.id) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(task.displayTag)
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.16))
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .foregroundColor(.secondary)
                    Text(task.description.isEmpty ? task.id : task.description)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    statusText(task)
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                }
                if !task.isRunning, let summary = task.summary {
                    Text(summary)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(isSelected ? Color.accentColor.opacity(0.5) : Color(nsColor: .separatorColor), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("backgroundTasks.row.\(task.id)")
    }

    @ViewBuilder
    private func statusText(_ task: AgentBackgroundTask) -> some View {
        switch task.status {
        case .running:
            Text(task.startedAt, style: .timer).foregroundColor(.green)
        case .completed:
            Text("done \(Self.duration(task))").foregroundColor(.secondary)
        case .failed:
            Text("failed \(Self.duration(task))").foregroundColor(.red)
        case .stopped:
            Text("stopped \(Self.duration(task))").foregroundColor(.secondary)
        case .lost:
            Text("lost").foregroundColor(.orange)
        }
    }

    private static func duration(_ task: AgentBackgroundTask) -> String {
        let seconds = Int(max(0, (task.endedAt ?? task.startedAt).timeIntervalSince(task.startedAt)))
        if seconds >= 3600 { return "\(seconds / 3600)h \(seconds % 3600 / 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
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
                Text(task.description.isEmpty ? task.id : task.description)
                    .font(.system(size: 11, weight: .semibold))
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
                read = await Task.detached { BackgroundTaskLogTail.read(path: path) }.value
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
