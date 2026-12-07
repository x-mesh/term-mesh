import AppKit
import Foundation
import UserNotifications

enum NotificationBadgeSettings {
    static let dockBadgeEnabledKey = "notificationDockBadgeEnabled"
    static let defaultDockBadgeEnabled = true

    static func isDockBadgeEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: dockBadgeEnabledKey) == nil {
            return defaultDockBadgeEnabled
        }
        return defaults.bool(forKey: dockBadgeEnabledKey)
    }
}

enum TaggedRunBadgeSettings {
    static let environmentKey = "TERMMESH_TAG"
    static let environmentKeyLegacy = "CMUX_TAG"
    private static let maxTagLength = 10

    static func normalizedTag(from env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        normalizedTag(env[environmentKey] ?? env[environmentKeyLegacy])
    }

    static func normalizedTag(_ rawTag: String?) -> String? {
        guard var tag = rawTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty else {
            return nil
        }
        if tag.count > maxTagLength {
            tag = String(tag.prefix(maxTagLength))
        }
        return tag
    }
}

enum AppFocusState {
    /// Thread-safe storage for focus override.
    /// Written from socket background threads and read from main thread.
    private static let _lock = NSLock()
    private static var _overrideIsFocused: Bool?
    static var overrideIsFocused: Bool? {
        get { _lock.withLock { _overrideIsFocused } }
        set { _lock.withLock { _overrideIsFocused = newValue } }
    }

    static func isAppActive() -> Bool {
        if let overrideIsFocused {
            return overrideIsFocused
        }
        return NSApp.isActive
    }

    static func isAppFocused() -> Bool {
        if let overrideIsFocused {
            return overrideIsFocused
        }
        guard NSApp.isActive else { return false }
        guard let keyWindow = NSApp.keyWindow, keyWindow.isKeyWindow else { return false }
        // Only treat the app as "focused" for notification suppression when a main terminal window
        // is key. If Settings/About/debug panels are key, we still want notifications to show.
        if let raw = keyWindow.identifier?.rawValue {
            return raw == "term-mesh.main" || raw.hasPrefix("term-mesh.main.")
        }
        return false
    }
}

struct TerminalNotification: Identifiable, Hashable {
    let id: UUID
    let tabId: UUID
    let surfaceId: UUID?
    let title: String
    let subtitle: String
    let body: String
    let createdAt: Date
    var isRead: Bool
}

struct SidebarNotificationSummary: Equatable {
    var unreadCount = 0
    var latestUnreadText: String?
    var latestText: String?

    var displayText: String? { latestUnreadText ?? latestText }
}

@MainActor
final class TerminalNotificationStore: ObservableObject {
    static let shared = TerminalNotificationStore()

    static let categoryIdentifier = "com.termmesh.app.userNotification"
    static let actionShowIdentifier = "com.termmesh.app.userNotification.show"

    @Published private(set) var notifications: [TerminalNotification] = [] {
        didSet {
            sidebarSummaryCache = Self.makeSidebarSummaries(from: notifications)
            refreshDockBadge()
        }
    }
    private(set) var sidebarSummaryCache: [UUID: SidebarNotificationSummary] = [:]

    private let center = UNUserNotificationCenter.current()
    private var hasRequestedAuthorization = false
    private var hasPromptedForSettings = false
    private var userDefaultsObserver: NSObjectProtocol?

    private init() {
        userDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDockBadge() }
        }
        refreshDockBadge()
    }

    deinit {
        if let userDefaultsObserver {
            NotificationCenter.default.removeObserver(userDefaultsObserver)
        }
    }

    static func dockBadgeLabel(unreadCount: Int, isEnabled: Bool, runTag: String? = nil) -> String? {
        let unreadLabel: String? = {
            guard isEnabled, unreadCount > 0 else { return nil }
            if unreadCount > 99 {
                return "99+"
            }
            return String(unreadCount)
        }()

        if let tag = TaggedRunBadgeSettings.normalizedTag(runTag) {
            if let unreadLabel {
                return "\(tag):\(unreadLabel)"
            }
            return tag
        }

        return unreadLabel
    }

    var unreadCount: Int {
        notifications.filter { !$0.isRead }.count
    }

    func unreadCount(forTabId tabId: UUID) -> Int {
        notifications.filter { $0.tabId == tabId && !$0.isRead }.count
    }

    func hasUnreadNotification(forTabId tabId: UUID, surfaceId: UUID?) -> Bool {
        notifications.contains { $0.tabId == tabId && $0.surfaceId == surfaceId && !$0.isRead }
    }

    /// Newest first: `addNotification` inserts at the front.
    func latestUnreadNotificationID(forTabId tabId: UUID, surfaceId: UUID?) -> UUID? {
        notifications.first { $0.tabId == tabId && $0.surfaceId == surfaceId && !$0.isRead }?.id
    }

    func latestNotification(forTabId tabId: UUID) -> TerminalNotification? {
        if let unread = notifications.first(where: { $0.tabId == tabId && !$0.isRead }) {
            return unread
        }
        return notifications.first(where: { $0.tabId == tabId })
    }

    /// One pass for the whole sidebar. Rows receive the resulting value
    /// snapshot instead of each subscribing to this store and rescanning the
    /// complete notification list during workspace selection changes.
    static func makeSidebarSummaries(
        from notifications: [TerminalNotification]
    ) -> [UUID: SidebarNotificationSummary] {
        notifications.reduce(into: [:]) { result, notification in
            var summary = result[notification.tabId] ?? SidebarNotificationSummary()
            let text = Self.sidebarDisplayText(for: notification)
            if summary.latestText == nil {
                summary.latestText = text
            }
            if !notification.isRead {
                summary.unreadCount += 1
                if summary.latestUnreadText == nil {
                    summary.latestUnreadText = text
                }
            }
            result[notification.tabId] = summary
        }
    }

    private static func sidebarDisplayText(for notification: TerminalNotification) -> String? {
        let text = notification.body.isEmpty ? notification.title : notification.body
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func addNotification(tabId: UUID, surfaceId: UUID?, title: String, subtitle: String, body: String) {
        clearNotifications(forTabId: tabId, surfaceId: surfaceId)

        let isActiveTab = AppDelegate.shared?.tabManager?.selectedTabId == tabId
        let focusedSurfaceId = AppDelegate.shared?.tabManager?.focusedSurfaceId(for: tabId)
        let isFocusedSurface = surfaceId == nil || focusedSurfaceId == surfaceId
        let isFocusedPanel = isActiveTab && isFocusedSurface
        let isAppFocused = AppFocusState.isAppFocused()
        if isAppFocused && isFocusedPanel {
            return
        }

        if WorkspaceAutoReorderSettings.isEnabled() {
            AppDelegate.shared?.tabManager?.moveTabToTop(tabId)
        }

        // The card that says someone is waiting should also be named after
        // them. A workspace title normally follows the focused pane, so an
        // agent asking from an unfocused pane leaves the card reading
        // whatever was focused instead - a notification renames it the same
        // way focusing the pane would have. `applyProcessTitle` keeps a
        // user-set custom name authoritative.
        if let surfaceId,
           let manager = AppDelegate.shared?.contextContainingTabId(tabId)?.tabManager
               ?? AppDelegate.shared?.tabManager,
           let tab = manager.tabs.first(where: { $0.id == tabId }),
           let paneTitle = tab.panelTitles[surfaceId],
           !paneTitle.isEmpty {
            tab.applyProcessTitle(paneTitle)
        }

        let notification = TerminalNotification(
            id: UUID(),
            tabId: tabId,
            surfaceId: surfaceId,
            title: title,
            subtitle: subtitle,
            body: body,
            createdAt: Date(),
            isRead: false
        )
        notifications.insert(notification, at: 0)
        scheduleUserNotification(notification)
    }

    func markRead(id: UUID) {
        guard let index = notifications.firstIndex(where: { $0.id == id }) else { return }
        if notifications[index].isRead { return }
        notifications[index].isRead = true
        center.removeDeliveredNotifications(withIdentifiers: [id.uuidString])
    }

    func markRead(forTabId tabId: UUID) {
        var idsToClear: [String] = []
        for index in notifications.indices {
            if notifications[index].tabId == tabId && !notifications[index].isRead {
                notifications[index].isRead = true
                idsToClear.append(notifications[index].id.uuidString)
            }
        }
        if !idsToClear.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: idsToClear)
        }
    }

    func markRead(forTabId tabId: UUID, surfaceId: UUID?) {
        var idsToClear: [String] = []
        for index in notifications.indices {
            if notifications[index].tabId == tabId,
               notifications[index].surfaceId == surfaceId,
               !notifications[index].isRead {
                notifications[index].isRead = true
                idsToClear.append(notifications[index].id.uuidString)
            }
        }
        if !idsToClear.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: idsToClear)
            center.removePendingNotificationRequests(withIdentifiers: idsToClear)
        }
    }

    func markUnread(forTabId tabId: UUID) {
        for index in notifications.indices {
            if notifications[index].tabId == tabId {
                notifications[index].isRead = false
            }
        }
    }

    func markAllRead() {
        var idsToClear: [String] = []
        for index in notifications.indices {
            if !notifications[index].isRead {
                notifications[index].isRead = true
                idsToClear.append(notifications[index].id.uuidString)
            }
        }
        if !idsToClear.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: idsToClear)
            center.removePendingNotificationRequests(withIdentifiers: idsToClear)
        }
    }

    func remove(id: UUID) {
        notifications.removeAll { $0.id == id }
        center.removeDeliveredNotifications(withIdentifiers: [id.uuidString])
    }

    func clearAll() {
        let ids = notifications.map { $0.id.uuidString }
        notifications.removeAll()
        if !ids.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    func clearNotifications(forTabId tabId: UUID, surfaceId: UUID?) {
        let ids = notifications
            .filter { $0.tabId == tabId && $0.surfaceId == surfaceId }
            .map { $0.id.uuidString }
        notifications.removeAll { $0.tabId == tabId && $0.surfaceId == surfaceId }
        if !ids.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: ids)
            center.removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    func clearNotifications(forTabId tabId: UUID) {
        let ids = notifications
            .filter { $0.tabId == tabId }
            .map { $0.id.uuidString }
        notifications.removeAll { $0.tabId == tabId }
        if !ids.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: ids)
            center.removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    private func scheduleUserNotification(_ notification: TerminalNotification) {
        ensureAuthorization { [weak self] authorized in
            guard let self, authorized else { return }

            let content = UNMutableNotificationContent()
            let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? "Term-Mesh"
            content.title = notification.title.isEmpty ? appName : notification.title
            content.subtitle = notification.subtitle
            content.body = notification.body
            content.sound = UNNotificationSound.default
            content.categoryIdentifier = Self.categoryIdentifier
            content.userInfo = [
                "tabId": notification.tabId.uuidString,
                "notificationId": notification.id.uuidString,
            ]
            if let surfaceId = notification.surfaceId {
                content.userInfo["surfaceId"] = surfaceId.uuidString
            }

            let request = UNNotificationRequest(
                identifier: notification.id.uuidString,
                content: content,
                trigger: nil
            )

            self.center.add(request) { error in
                if let error {
                    NSLog("Failed to schedule notification: \(error)")
                }
            }
        }
    }

    private func ensureAuthorization(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        center.getNotificationSettings { [weak self] settings in
            let status = settings.authorizationStatus
            // The settings callback arrives off-main; the flags it reads and sets
            // belong to the main actor.
            DispatchQueue.main.async {
                guard let self else {
                    completion(false)
                    return
                }

                switch status {
                case .authorized, .provisional, .ephemeral:
                    completion(true)
                case .denied:
                    self.promptToEnableNotifications()
                    completion(false)
                case .notDetermined:
                    self.requestAuthorizationIfNeeded(completion)
                @unknown default:
                    completion(false)
                }
            }
        }
    }

    private func requestAuthorizationIfNeeded(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard !hasRequestedAuthorization else {
            completion(false)
            return
        }
        hasRequestedAuthorization = true
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    private func promptToEnableNotifications() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.hasPromptedForSettings else { return }
            self.hasPromptedForSettings = true

            let alert = NSAlert()
            alert.messageText = "Enable Notifications for term-mesh"
            alert.informativeText = "Notifications are disabled for term-mesh. Enable them in System Settings to see alerts."
            alert.addButton(withTitle: "Open Settings")
            alert.addButton(withTitle: "Not Now")
            alert.presentAsSheet { response in
                guard response == .alertFirstButtonReturn else { return }
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private func refreshDockBadge() {
        let label = Self.dockBadgeLabel(
            unreadCount: unreadCount,
            isEnabled: NotificationBadgeSettings.isDockBadgeEnabled(),
            runTag: TaggedRunBadgeSettings.normalizedTag()
        )
        NSApp?.dockTile.badgeLabel = label
    }
}
