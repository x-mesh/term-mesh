import Foundation

@MainActor
final class WorkspaceRetrievalStore: ObservableObject {
    @Published private(set) var panes: [WorkspaceRemotePaneRecord] = []
    @Published private(set) var activity: [RemotePaneActivity] = []
    @Published var selectedPaneID: RemotePaneID?
    @Published var errorMessage: String?
    /// How much the remote-work path reports into the Activity log.
    @Published var logLevel: RemoteWorkLogLevel = .info {
        didSet {
            RemoteWorkLog.level = logLevel
            UserDefaults.standard.set(logLevel.rawValue, forKey: Self.logLevelKey)
        }
    }
    private static let logLevelKey = "termmesh.remotework.logLevel"

    /// Sets the level for the whole app. The level is one global setting, and
    /// the Diagnostics window changes it without a workspace in hand.
    static func setLogLevel(_ level: RemoteWorkLogLevel) {
        RemoteWorkLog.level = level
        UserDefaults.standard.set(level.rawValue, forKey: logLevelKey)
    }
    @Published var visiblePresentations: Set<WorkspaceRetrievalPresentation> {
        didSet { persistPresentations() }
    }

    let workspaceID: UUID
    private let defaults: UserDefaults
    private let presentationKey: String

    init(workspaceID: UUID, defaults: UserDefaults = .standard) {
        self.workspaceID = workspaceID
        self.defaults = defaults
        self.presentationKey = "workspace.retrieval.presentations.\(workspaceID.uuidString)"
        let stored = defaults.stringArray(forKey: presentationKey)
        let restored = Set((stored ?? []).compactMap(WorkspaceRetrievalPresentation.init(rawValue:)))
        // An empty set is a sidebar the user hid. Only a workspace with no
        // saved choice, or one that saved nothing but the retired drawer,
        // starts with the sidebar shown.
        let hasSavedChoice = stored.map { $0.isEmpty || $0.contains { $0 != "drawer" } } ?? false
        self.visiblePresentations = hasSavedChoice ? restored : [.sidebar]
        // Wired here rather than when a view appears. Waiting for one meant
        // nothing was collected until someone opened it, so the first thing
        // they saw after a tunnel dropped was an empty list — the events they
        // came to read had happened while nobody was listening.
        adoptLogSettings()
    }

    var selectedPane: WorkspaceRemotePaneRecord? {
        panes.first { $0.id == selectedPaneID } ?? panes.first
    }

    func registerPane(_ pane: WorkspaceRemotePaneRecord) {
        panes.removeAll { $0.panelID == pane.panelID }
        panes.append(pane)
        selectedPaneID = pane.id
        noteActivity(paneID: pane.id, message: "Attached as a read-only remote activity view")
    }

    func removeBinding(panelID: UUID) {
        guard let pane = panes.first(where: { $0.panelID == panelID }) else { return }
        panes.removeAll { $0.panelID == panelID }
        noteActivity(paneID: pane.id, message: "Removed from this Workspace")
        if selectedPaneID == pane.id { selectedPaneID = panes.first?.id }
    }

    var listedPanes: [WorkspaceRemotePaneRecord] { Self.listedPanes(panes) }

    /// The Remote Work rows and their bar. This Mac's panes stay in `panes`
    /// so their exits and activity are still recorded.
    nonisolated static func listedPanes(_ panes: [WorkspaceRemotePaneRecord]) -> [WorkspaceRemotePaneRecord] {
        panes.filter { !$0.isOnThisMac }
    }

    func pane(panelID: UUID) -> WorkspaceRemotePaneRecord? {
        panes.first { $0.panelID == panelID }
    }

    /// The pane's remote shell ended; the pane stays until someone closes it.
    func markEnded(panelID: UUID, message: String) {
        guard let pane = pane(panelID: panelID) else { return }
        updatePane(panelID: panelID) { $0.state = .closed }
        noteActivity(paneID: pane.id, message: message)
    }

    func promote(panelID: UUID) {
        updatePane(panelID: panelID) { pane in
            pane.lifetime = .keepAlive
        }
    }

    /// Restore the diagnostic settings and route the log into this
    /// workspace's activity for the currently selected pane.
    func adoptLogSettings() {
        if let raw = UserDefaults.standard.string(forKey: Self.logLevelKey),
           let restored = RemoteWorkLogLevel(rawValue: raw) {
            logLevel = restored
        }
        RemoteWorkLog.level = logLevel
        RemoteWorkLog.sink = { [weak self] message, severity in
            guard let self else { return }
            // No pane is not a reason to drop the line. Connection events
            // arrive before the first remote pane exists, and dropping them
            // was why the drawer looked empty exactly when it mattered.
            self.recordActivity(
                paneID: self.selectedPane?.id ?? self.panes.first?.id,
                message: message,
                severity: severity
            )
        }
    }

    /// How many events a workspace keeps in memory.
    ///
    /// The list shows 200 and the file keeps everything, so holding more than
    /// this buys nothing and grows without bound in a session that stays
    /// connected for days.
    private static let activityLimit = 500

    /// An event this store originates. The Diagnostics window reads the
    /// shared buffer, which otherwise only hears what `RemoteWorkLog` emits.
    private func noteActivity(paneID: RemotePaneID?, message: String) {
        recordActivity(paneID: paneID, message: message)
        RemoteWorkLogBuffer.shared.record(message, severity: .info)
    }

    func recordActivity(
        paneID: RemotePaneID?,
        message: String,
        severity: RemoteWorkLogSeverity = .info
    ) {
        activity.insert(
            RemotePaneActivity(paneID: paneID, message: message, severity: severity),
            at: 0
        )
        if activity.count > Self.activityLimit {
            activity.removeLast(activity.count - Self.activityLimit)
        }
    }

    /// Empty this workspace's activity so the next run reads on its own.
    ///
    /// The on-disk log is deliberately untouched: this clears a view, and a
    /// run someone wanted to keep is still behind Reveal Log.
    func clearActivity() {
        activity.removeAll()
    }

    func togglePresentation(_ presentation: WorkspaceRetrievalPresentation) {
        if visiblePresentations.contains(presentation) {
            visiblePresentations.remove(presentation)
        } else {
            visiblePresentations.insert(presentation)
        }
    }

    private func updatePane(panelID: UUID, mutation: (inout WorkspaceRemotePaneRecord) -> Void) {
        guard let index = panes.firstIndex(where: { $0.panelID == panelID }) else { return }
        mutation(&panes[index])
    }

    private func persistPresentations() {
        defaults.set(visiblePresentations.map(\.rawValue).sorted(), forKey: presentationKey)
    }
}
