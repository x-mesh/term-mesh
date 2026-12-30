import Foundation

/// Keeps every pane on the mobile page while "Show All Panes" is on.
///
/// One instance per app, because the daemon replaces the whole set at once
/// (`remote.sync`). The entries carry a short TTL and are renewed by the
/// heartbeat, so they lapse on their own when the app quits, and a restarted
/// daemon has them back at the next heartbeat.
@MainActor
final class MobilePaneSync {
    /// One pane as the page lists it.
    struct Pane {
        /// Survives an app restart when the shell belongs to a daemon; the
        /// panel id does not. The hidden list is keyed by this.
        let stableKey: String
        let spec: [String: Any]

        var surfaceID: String { spec["surface_id"] as? String ?? "" }
    }

    struct Environment {
        var isEnabled: () -> Bool
        var appSocket: () -> String
        var panes: () -> [Pane]
    }

    static let shared = MobilePaneSync(
        daemon: TermMeshDaemon.shared,
        store: .shared,
        environment: Environment(
            isEnabled: {
                MobileRemoteControlSettings.showsAllPanes()
                    && TermMeshDaemon.shared.expectedMobileListenerEnvironment() != nil
            },
            appSocket: { TerminalController.shared.socketPath },
            panes: { AppDelegate.shared?.mobilePanes() ?? [] }
        )
    )

    static let ttlSeconds = 90
    static let heartbeatSeconds: TimeInterval = 30
    /// A notification can quote a whole answer, and the page shows two lines.
    nonisolated static let maxAttentionCharacters = 200

    private let daemon: any DaemonService
    private let store: RemoteExposureStore
    private let environment: Environment
    private let defaults: UserDefaults
    private let now: () -> Date
    private var pollingTask: Task<Void, Never>?
    private var isSyncing = false
    private var lastPayload: Data?
    private var lastSentAt: Date?
    private var wasEnabled = false
    private var pendingShow: Set<String> = []
    private var reportedFailure: String?
    private var napActivity: NSObjectProtocol?

    init(
        daemon: any DaemonService,
        store: RemoteExposureStore,
        environment: Environment,
        defaults: UserDefaults = .standard,
        now: @escaping () -> Date = Date.init
    ) {
        self.daemon = daemon
        self.store = store
        self.environment = environment
        self.defaults = defaults
        self.now = now
    }

    var isEnabled: Bool { environment.isEnabled() }

    func start(pollNanoseconds: UInt64 = 2_000_000_000) {
        guard pollingTask == nil else { return }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.syncIfNeeded()
                try? await Task.sleep(nanoseconds: pollNanoseconds)
            }
        }
    }

    /// Take one pane off the page and keep it off.
    func hide(surfaceID: String, stableKey: String) async -> Result<Void, RemoteExposureStore.ExposureError> {
        let result = await store.unexpose(surfaceID)
        if case .success = result {
            pendingShow.remove(surfaceID)
            MobileRemoteControlSettings.setHidden(true, paneKey: stableKey, defaults: defaults)
        }
        return result
    }

    /// Put a hidden pane back.
    func show(surfaceID: String, stableKey: String) async {
        MobileRemoteControlSettings.setHidden(false, paneKey: stableKey, defaults: defaults)
        pendingShow.insert(surfaceID)
        await syncIfNeeded()
        store.refresh()
    }

    /// Send the panes when they changed or the heartbeat is due.
    func syncIfNeeded() async {
        guard !isSyncing else { return }
        let enabled = environment.isEnabled()
        keepOutOfAppNap(enabled)
        guard enabled || wasEnabled else { return }

        var entries: [[String: Any]] = []
        var keyBySurface: [String: String] = [:]
        if enabled {
            var hidden = MobileRemoteControlSettings.hiddenPaneKeys(defaults: defaults)
            for pane in environment.panes() {
                keyBySurface[pane.surfaceID] = pane.stableKey
                // `/rc on` in a hidden pane is a newer choice than the hiding.
                if hidden.contains(pane.stableKey),
                   let exposure = store.exposure(pane.surfaceID), !exposure.isAutomatic {
                    MobileRemoteControlSettings.setHidden(false, paneKey: pane.stableKey, defaults: defaults)
                    hidden.remove(pane.stableKey)
                }
                if !hidden.contains(pane.stableKey) { entries.append(pane.spec) }
            }
            // A `/rc off` from before the setting was on is not a wish to hide.
            if !wasEnabled { pendingShow.formUnion(entries.compactMap { $0["surface_id"] as? String }) }
        }
        let show = pendingShow
        let params: [String: Any] = [
            "app_socket": environment.appSocket(),
            "entries": entries,
            "show": show.sorted(),
        ]
        let payload = try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys])
        let isDue = lastSentAt.map { now().timeIntervalSince($0) >= Self.heartbeatSeconds } ?? true
        guard payload != lastPayload || isDue else { return }

        isSyncing = true
        defer { isSyncing = false }
        let daemon = self.daemon
        let raw = await Task.detached {
            daemon.rpcCallRaw(method: "remote.sync", params: params)
        }.value
        let reply = raw?.data(using: .utf8)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        guard let reply, reply["error"] == nil else {
            // The poll retries; the same failure is worth one line, not one
            // every two seconds.
            report(reply?["error"].map { "\($0)" } ?? "the daemon did not answer")
            return
        }
        report((reply["rejected"] as? [String]).flatMap { $0.isEmpty ? nil : $0.joined(separator: "; ") })
        wasEnabled = enabled
        pendingShow.subtract(show)
        lastPayload = payload
        lastSentAt = now()
        let newlyHidden = (reply["hidden"] as? [String] ?? []).filter { keyBySurface[$0] != nil }
        guard !newlyHidden.isEmpty else { return }
        for surfaceID in newlyHidden {
            guard let key = keyBySurface[surfaceID] else { continue }
            MobileRemoteControlSettings.setHidden(true, paneKey: key, defaults: defaults)
        }
        // The next pass would take the entry that `/rc off` just removed for a
        // newer `/rc on`.
        await store.refreshNow()
    }

    /// The phone is used while this Mac sits unattended. App Nap would delay
    /// the heartbeat of a covered window past the TTL and empty the page.
    private func keepOutOfAppNap(_ wanted: Bool) {
        if wanted, napActivity == nil {
            napActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "All panes are shown on the mobile page"
            )
        } else if !wanted, let activity = napActivity {
            ProcessInfo.processInfo.endActivity(activity)
            napActivity = nil
        }
    }

    private func report(_ failure: String?) {
        guard failure != reportedFailure else { return }
        reportedFailure = failure
        if let failure { RemoteWorkLog.error("Could not show all panes on the mobile page: \(failure)") }
    }
}

extension AppDelegate {
    /// Every pane of every main window, in sidebar order.
    func mobilePanes() -> [MobilePaneSync.Pane] {
        var attention: [UUID: TerminalNotification] = [:]
        for notification in TerminalNotificationStore.shared.notifications where !notification.isRead {
            guard let surfaceID = notification.surfaceId, attention[surfaceID] == nil else { continue }
            attention[surfaceID] = notification
        }
        let appSocket = TerminalController.shared.socketPath
        return mainWindowContexts.values
            .sorted { $0.windowId.uuidString < $1.windowId.uuidString }
            .flatMap(\.tabManager.tabs)
            .flatMap { $0.mobilePanes(appSocket: appSocket, attention: attention) }
    }
}

extension Workspace {
    func mobilePanes(
        appSocket: String,
        attention: [UUID: TerminalNotification]
    ) -> [MobilePaneSync.Pane] {
        sidebarOrderedPanelIds().compactMap { panelId in
            guard let panel = panels[panelId] else { return nil }
            let title = Self.mobileTitle(panelTitle(panelId: panelId) ?? "")
            guard var spec = mobileEnableSpec(
                panelId: panelId, panel: panel, title: title,
                ttlSeconds: MobilePaneSync.ttlSeconds, appSocket: appSocket
            ) else { return nil }
            spec["workspace_id"] = id.uuidString
            spec["workspace_title"] = Self.mobileTitle(self.title)
            if let unread = attention[panelId] {
                spec["attention"] = [
                    "id": unread.id.uuidString,
                    "text": String((unread.body.isEmpty ? unread.title : unread.body)
                        .prefix(MobilePaneSync.maxAttentionCharacters)),
                    "at": Int(unread.createdAt.timeIntervalSince1970),
                ] as [String: Any]
            }
            return MobilePaneSync.Pane(stableKey: mobileStableKey(panelId: panelId), spec: spec)
        }
    }

    func mobileStableKey(panelId: UUID) -> String {
        mobileOriginSurface(panelId: panelId) ?? panelId.uuidString
    }

    func mobileOriginSurface(panelId: UUID) -> String? {
        guard let surfaceID = terminalPanel(for: panelId)?.peerPaneSession?.originSurface.surfaceID,
              !surfaceID.isEmpty else { return nil }
        return surfaceID.map { String(format: "%02x", $0) }.joined()
    }

    /// Claude animates a spinner in its title: braille dots or a half-filled
    /// circle. Left in, the title would differ at every poll and each one would
    /// be sent to the daemon. The mark can also outlive the turn it stood for.
    nonisolated static func mobileTitle(_ title: String) -> String {
        String(title.drop { character in
            character.isWhitespace
                || character.unicodeScalars.allSatisfy { 
                    (0x2800...0x28FF).contains($0.value) || (0x25D0...0x25D3).contains($0.value) || $0.value == 0x2733
                }
        })
    }
}
