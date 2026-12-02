import Foundation

/// Which tab of the Review Board panel is showing, and what the Background tab
/// is looking at. Pure so the transitions can be tested without a view.
struct BackgroundTabState: Equatable {
    enum Tab: Equatable { case review, background }

    var tab: Tab = .review
    var filterAgentInstanceId: String?
    /// The task card the Background tab was opened from; kept after going back
    /// so the Review tab can select it again.
    var originTaskID: String?
    var selectedTaskID: String?

    mutating func openFromCard(taskID: String, agentInstanceId: String) {
        tab = .background
        filterAgentInstanceId = agentInstanceId
        originTaskID = taskID
        selectedTaskID = nil
    }

    mutating func goBack() {
        tab = .review
    }

    mutating func clearFilter() {
        filterAgentInstanceId = nil
    }

    mutating func select(taskID: String) {
        selectedTaskID = taskID
    }

    /// Falls back to the first running task of an agent that is not folded
    /// away, or to nothing when none is running.
    mutating func keepSelectionValid(in board: BackgroundTasksBoard) {
        let visible = board.groups.filter { !$0.isSummarized }.flatMap(\.tasks)
        if let selectedTaskID, visible.contains(where: { $0.id == selectedTaskID }) { return }
        selectedTaskID = visible.first(where: \.isRunning)?.id
    }

    func shouldPollLog(panelVisible: Bool, selected: AgentBackgroundTask?,
                       source: BackgroundTaskLogTail.LogSource) -> Bool {
        guard panelVisible, tab == .background, selected?.isRunning == true else { return false }
        if case .file = source { return true }
        return false
    }
}
