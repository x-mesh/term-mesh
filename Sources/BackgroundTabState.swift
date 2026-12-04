import Foundation

/// Which tab of the Review Board panel is showing, and what the Background tab
/// is looking at. Pure so the transitions can be tested without a view.
struct BackgroundTabState: Equatable {
    enum Tab: Equatable { case review, background }
    /// `running` hides the sessions with nothing running; ended jobs stay
    /// folded inside each session either way.
    enum Filter: Hashable { case running, all }

    var tab: Tab = .review
    var filter: Filter = .running
    var filterAgentInstanceId: String?
    /// The task card the Background tab was opened from; kept after going back
    /// so the Review tab can select it again.
    var originTaskID: String?
    var selectedTaskID: String?
    /// Only what someone toggled; the rest follows the defaults below.
    private(set) var sessionExpansion: [String: Bool] = [:]
    private(set) var endedExpansion: [String: Bool] = [:]
    /// Set by opening from a card, so the agent's first running job is shown
    /// once without reopening a log someone closed.
    private var pendingAutoSelect = false

    mutating func openFromCard(taskID: String, agentInstanceId: String) {
        tab = .background
        filter = .all
        filterAgentInstanceId = agentInstanceId
        originTaskID = taskID
        selectedTaskID = nil
        pendingAutoSelect = true
    }

    mutating func goBack() {
        tab = .review
    }

    mutating func clearFilter() {
        filterAgentInstanceId = nil
    }

    mutating func select(taskID: String) {
        selectedTaskID = taskID
        pendingAutoSelect = false
    }

    /// Clicking the open row again closes its log.
    mutating func toggleSelection(taskID: String) {
        if selectedTaskID == taskID {
            selectedTaskID = nil
            pendingAutoSelect = false
        } else {
            select(taskID: taskID)
        }
    }

    func visibleGroups(in board: BackgroundTasksBoard) -> [BackgroundTasksBoard.Group] {
        guard filter == .running else { return board.groups }
        return board.groups.filter { $0.counts.running > 0 || $0.id == filterAgentInstanceId }
    }

    /// A session with something running opens by default; an idle one folds
    /// to its header.
    func isSessionExpanded(_ group: BackgroundTasksBoard.Group) -> Bool {
        guard !group.isSummarized else { return false }
        return sessionExpansion[group.id] ?? (group.counts.running > 0 || group.id == filterAgentInstanceId)
    }

    mutating func toggleSession(_ group: BackgroundTasksBoard.Group) {
        sessionExpansion[group.id] = !isSessionExpanded(group)
    }

    /// Ended jobs fold away behind the running ones; in an idle session they
    /// are all there is, so opening the session shows them.
    func isEndedExpanded(_ group: BackgroundTasksBoard.Group) -> Bool {
        endedExpansion[group.id] ?? (group.counts.running == 0)
    }

    mutating func toggleEnded(_ group: BackgroundTasksBoard.Group) {
        endedExpansion[group.id] = !isEndedExpanded(group)
    }

    /// Drops a selection that is gone or folded away, and forgets toggles of
    /// sessions that left the board.
    mutating func keepSelectionValid(in board: BackgroundTasksBoard) {
        let ids = Set(board.groups.map(\.id))
        sessionExpansion = sessionExpansion.filter { ids.contains($0.key) }
        endedExpansion = endedExpansion.filter { ids.contains($0.key) }

        let shown = visibleGroups(in: board).filter(isSessionExpanded)
        let visible = shown.flatMap { group in
            group.runningTasks + (isEndedExpanded(group) ? group.endedTasks : [])
        }
        if let selectedTaskID, visible.contains(where: { $0.id == selectedTaskID }) { return }
        selectedTaskID = nil
        guard pendingAutoSelect else { return }
        if let first = visible.first(where: \.isRunning) {
            selectedTaskID = first.id
            pendingAutoSelect = false
        }
    }

    func shouldPollLog(panelVisible: Bool, selected: AgentBackgroundTask?,
                       source: BackgroundTaskLogTail.LogSource) -> Bool {
        guard panelVisible, tab == .background, selected?.isRunning == true else { return false }
        return source.isReadable
    }
}
