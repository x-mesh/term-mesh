import AppKit
import SwiftUI
import Combine
import Bonsplit
@MainActor
final class MenuBarExtraController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu(title: "Term-Mesh")
    private let notificationStore: TerminalNotificationStore
    private let onShowNotifications: () -> Void
    private let onOpenNotification: (TerminalNotification) -> Void
    private let onJumpToLatestUnread: () -> Void
    private let onCheckForUpdates: () -> Void
    private let onRestartAndUpdateBrew: () -> Void
    private let brewUpdateViewModel: BrewSelfUpdateViewModel?
    private let onOpenPreferences: () -> Void
    private let onQuitApp: () -> Void
    private var notificationsCancellable: AnyCancellable?
    private var brewUpdateCancellable: AnyCancellable?
    private var peerServerObserver: NSObjectProtocol?
    private var languageObserver: NSObjectProtocol?
    private let buildHintTitle: String?

    private let stateHintItem = NSMenuItem(title: "No unread notifications", action: nil, keyEquivalent: "")
    private let buildHintItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let notificationListSeparator = NSMenuItem.separator()
    private let notificationSectionSeparator = NSMenuItem.separator()
    private let showNotificationsItem = NSMenuItem(title: "Show Notifications", action: nil, keyEquivalent: "")
    private let jumpToUnreadItem = NSMenuItem(title: "Jump to Latest Unread", action: nil, keyEquivalent: "")
    private let markAllReadItem = NSMenuItem(title: "Mark All Read", action: nil, keyEquivalent: "")
    private let clearAllItem = NSMenuItem(title: "Clear All", action: nil, keyEquivalent: "")
    private let checkForUpdatesItem = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")
    private let brewUpdateItem = NSMenuItem(title: "Restart and Update term-mesh", action: nil, keyEquivalent: "")
    private let preferencesItem = NSMenuItem(title: "Preferences…", action: nil, keyEquivalent: "")
    private let quitItem = NSMenuItem(title: "Quit Term-Mesh", action: nil, keyEquivalent: "")

    private let profileSubmenuItem = NSMenuItem(title: "CLI Profile", action: nil, keyEquivalent: "")
    private let profileSubmenu = NSMenu(title: "CLI Profile")
    private let keepAwakeSubmenuItem = NSMenuItem(title: "Keep Mac Awake", action: nil, keyEquivalent: "")
    private let keepAwakeSubmenu = NSMenu(title: "Keep Mac Awake")
    private var profileObserver: NSObjectProtocol?


    private var notificationItems: [NSMenuItem] = []
    private let maxInlineNotificationItems = 6

    init(
        notificationStore: TerminalNotificationStore,
        brewUpdateViewModel: BrewSelfUpdateViewModel? = nil,
        onShowNotifications: @escaping () -> Void,
        onOpenNotification: @escaping (TerminalNotification) -> Void,
        onJumpToLatestUnread: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void,
        onRestartAndUpdateBrew: @escaping () -> Void = {},
        onOpenPreferences: @escaping () -> Void,
        onQuitApp: @escaping () -> Void
    ) {
        self.notificationStore = notificationStore
        self.brewUpdateViewModel = brewUpdateViewModel
        self.onShowNotifications = onShowNotifications
        self.onOpenNotification = onOpenNotification
        self.onJumpToLatestUnread = onJumpToLatestUnread
        self.onCheckForUpdates = onCheckForUpdates
        self.onRestartAndUpdateBrew = onRestartAndUpdateBrew
        self.onOpenPreferences = onOpenPreferences
        self.onQuitApp = onQuitApp
        self.buildHintTitle = MenuBarBuildHintFormatter.menuTitle()
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        buildMenu()
        statusItem.menu = menu
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.image = MenuBarIconRenderer.makeImage(unreadCount: 0)
            button.toolTip = "Term-Mesh"
        }

        notificationsCancellable = notificationStore.$notifications
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshUI()
            }

        if let brewUpdateViewModel {
            brewUpdateCancellable = brewUpdateViewModel.$state
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.refreshUI()
                }
        }

        peerServerObserver = NotificationCenter.default.addObserver(
            forName: .peerServerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshUI() }
        }

        profileObserver = NotificationCenter.default.addObserver(
            forName: .cliActiveProfileChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateProfileSubmenu() }
        }

        // AppKit menus are built once and mutated in place, so they need an
        // explicit signal to re-title themselves when the language changes.
        languageObserver = LanguageSettings.observeChanges { [weak self] in
            self?.applyLocalizedTitles()
            self?.updateProfileSubmenu()
            self?.refreshUI()
        }

        refreshUI()
    }

    private func buildMenu() {
        menu.autoenablesItems = false
        menu.delegate = self

        stateHintItem.isEnabled = false
        menu.addItem(stateHintItem)
        if let buildHintTitle {
            buildHintItem.title = buildHintTitle
            buildHintItem.isEnabled = false
            menu.addItem(buildHintItem)
        }

        menu.addItem(notificationListSeparator)
        notificationSectionSeparator.isHidden = true
        menu.addItem(notificationSectionSeparator)

        showNotificationsItem.target = self
        showNotificationsItem.action = #selector(showNotificationsAction)
        menu.addItem(showNotificationsItem)

        jumpToUnreadItem.target = self
        jumpToUnreadItem.action = #selector(jumpToUnreadAction)
        menu.addItem(jumpToUnreadItem)

        markAllReadItem.target = self
        markAllReadItem.action = #selector(markAllReadAction)
        menu.addItem(markAllReadItem)

        clearAllItem.target = self
        clearAllItem.action = #selector(clearAllAction)
        menu.addItem(clearAllItem)

        menu.addItem(.separator())

        brewUpdateItem.target = self
        brewUpdateItem.action = #selector(restartAndUpdateBrewAction)
        brewUpdateItem.isHidden = true
        menu.addItem(brewUpdateItem)

        profileSubmenuItem.submenu = profileSubmenu
        menu.addItem(profileSubmenuItem)
        updateProfileSubmenu()

        checkForUpdatesItem.target = self
        checkForUpdatesItem.action = #selector(checkForUpdatesAction)
        menu.addItem(checkForUpdatesItem)

        preferencesItem.target = self
        preferencesItem.action = #selector(preferencesAction)
        menu.addItem(preferencesItem)

        menu.addItem(.separator())

        // Sidebar-first peer UX: connecting/opening lives in the sidebar;
        // the menu keeps host management + server controls. The raw
        // socket-path connect dialogs stay as DEBUG-only tools.
        keepAwakeSubmenuItem.submenu = keepAwakeSubmenu
        menu.addItem(keepAwakeSubmenuItem)
        updateKeepAwakeSubmenu()

        menu.addItem(PeerMenu.addRemoteHostItem())
        menu.addItem(PeerMenu.connectionsItem())
#if DEBUG
        menu.addItem(PeerMenu.item())
        menu.addItem(PeerMenu.relayWorkspaceItem())
#endif
        menu.addItem(PeerServerMenu.startItem())
        menu.addItem(PeerServerMenu.stopItem())
        menu.addItem(.separator())

        quitItem.target = self
        quitItem.action = #selector(quitAction)
        menu.addItem(quitItem)

        applyLocalizedTitles()
    }

    /// Re-titles every statically-worded item from the app-language bundle.
    ///
    /// `NSMenuItem` titles are plain strings, so the SwiftUI `\.locale`
    /// environment never reaches them. Items whose text is derived from data
    /// (notification lines, profile names) are titled by their own builders.
    private func applyLocalizedTitles() {
        showNotificationsItem.title = LanguageSettings.localized("Show Notifications")
        jumpToUnreadItem.title = LanguageSettings.localized("Jump to Latest Unread")
        markAllReadItem.title = LanguageSettings.localized("Mark All Read")
        clearAllItem.title = LanguageSettings.localized("Clear All")
        checkForUpdatesItem.title = LanguageSettings.localized("Check for Updates…")
        preferencesItem.title = LanguageSettings.localized("Preferences…")
        quitItem.title = LanguageSettings.localized("Quit Term-Mesh")
        profileSubmenuItem.title = LanguageSettings.localized("CLI Profile")
        profileSubmenu.title = profileSubmenuItem.title
        keepAwakeSubmenuItem.title = LanguageSettings.localized("Keep Mac Awake")
        keepAwakeSubmenu.title = keepAwakeSubmenuItem.title
    }

    private func updateKeepAwakeSubmenu() {
        let status = PeerKeepAwakeController.shared.status
        PeerKeepAwakeMenu.shared.populate(keepAwakeSubmenu)
        keepAwakeSubmenuItem.image = NSImage(
            systemSymbolName: PeerKeepAwakeMenu.symbolName(for: status),
            accessibilityDescription: status.summary
        )
        keepAwakeSubmenuItem.toolTip = status.summary
        let title = LanguageSettings.localized("Keep Mac Awake")
        if case .holding(let connections) = status {
            keepAwakeSubmenuItem.title = "\(title) · \(connections)"
        } else {
            keepAwakeSubmenuItem.title = title
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshUI()
        updateProfileSubmenu()
        updateKeepAwakeSubmenu()
    }

    func refreshForDebugControls() {
        refreshUI()
    }

    private func refreshUI() {
        let snapshot = NotificationMenuSnapshotBuilder.make(
            notifications: notificationStore.notifications,
            maxInlineNotificationItems: maxInlineNotificationItems
        )
        let actualUnreadCount = snapshot.unreadCount

        let displayedUnreadCount: Int
#if DEBUG
        displayedUnreadCount = MenuBarIconDebugSettings.displayedUnreadCount(actualUnreadCount: actualUnreadCount)
#else
        displayedUnreadCount = actualUnreadCount
#endif

        stateHintItem.title = snapshot.stateHintTitle

        applyShortcut(KeyboardShortcutSettings.shortcut(for: .showNotifications), to: showNotificationsItem)
        applyShortcut(KeyboardShortcutSettings.shortcut(for: .jumpToUnread), to: jumpToUnreadItem)

        jumpToUnreadItem.isEnabled = snapshot.hasUnreadNotifications
        markAllReadItem.isEnabled = snapshot.hasUnreadNotifications
        clearAllItem.isEnabled = snapshot.hasNotifications

        rebuildInlineNotificationItems(recentNotifications: snapshot.recentNotifications)
        refreshBrewUpdateItem()

        if let button = statusItem.button {
            let peerActive = PeerHostCoordinator.shared.isRunning
            button.image = MenuBarIconRenderer.makeImage(
                unreadCount: displayedUnreadCount,
                peerActive: peerActive
            )
            var toolTip = displayedUnreadCount == 0
                ? "Term-Mesh"
                : "Term-Mesh: " + NotificationMenuSnapshotBuilder.stateHintTitle(
                    unreadCount: displayedUnreadCount
                )
            if peerActive {
                toolTip += " · " + LanguageSettings.localized("Peer server: on")
            }
            button.toolTip = toolTip
        }
    }

    private func applyShortcut(_ shortcut: StoredShortcut, to item: NSMenuItem) {
        guard let keyEquivalent = shortcut.menuItemKeyEquivalent else {
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            return
        }
        item.keyEquivalent = keyEquivalent
        item.keyEquivalentModifierMask = shortcut.modifierFlags
    }

    private func rebuildInlineNotificationItems(recentNotifications: [TerminalNotification]) {
        for item in notificationItems {
            menu.removeItem(item)
        }
        notificationItems.removeAll(keepingCapacity: true)

        notificationListSeparator.isHidden = recentNotifications.isEmpty
        notificationSectionSeparator.isHidden = recentNotifications.isEmpty
        guard !recentNotifications.isEmpty else { return }

        let insertionIndex = menu.index(of: showNotificationsItem)
        guard insertionIndex >= 0 else { return }

        for (offset, notification) in recentNotifications.enumerated() {
            let tabTitle = AppDelegate.shared?.tabTitle(for: notification.tabId)
            let item = makeNotificationItem(notification: notification, tabTitle: tabTitle)
            menu.insertItem(item, at: insertionIndex + offset)
            notificationItems.append(item)
        }
    }

    private func makeNotificationItem(notification: TerminalNotification, tabTitle: String?) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(openNotificationItemAction(_:)), keyEquivalent: "")
        item.target = self
        item.attributedTitle = MenuBarNotificationLineFormatter.attributedTitle(notification: notification, tabTitle: tabTitle)
        item.toolTip = MenuBarNotificationLineFormatter.tooltip(notification: notification, tabTitle: tabTitle)
        item.representedObject = NotificationMenuItemPayload(notification: notification)
        return item
    }

    @objc private func openNotificationItemAction(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? NotificationMenuItemPayload else { return }
        onOpenNotification(payload.notification)
    }

    @objc private func showNotificationsAction() {
        onShowNotifications()
    }

    @objc private func jumpToUnreadAction() {
        onJumpToLatestUnread()
    }

    @objc private func markAllReadAction() {
        notificationStore.markAllRead()
    }

    @objc private func clearAllAction() {
        notificationStore.clearAll()
    }

    private func refreshBrewUpdateItem() {
        guard let vm = brewUpdateViewModel else {
            brewUpdateItem.isHidden = true
            return
        }
        guard BrewSelfUpdater.isApplicationsInstall,
              case let .readyToInstall(installed, latest) = vm.state else {
            brewUpdateItem.isHidden = true
            return
        }
        brewUpdateItem.isHidden = false
        brewUpdateItem.title = String(
            format: LanguageSettings.localized("Restart and Update term-mesh (%@ → %@)"),
            installed,
            latest
        )
    }

    @objc private func restartAndUpdateBrewAction() {
        onRestartAndUpdateBrew()
    }

    @objc private func checkForUpdatesAction() {
        onCheckForUpdates()
    }

    @objc private func preferencesAction() {
        onOpenPreferences()
    }

    @objc private func quitAction() {
        onQuitApp()
    }

    // MARK: - CLI Profile submenu

    private func updateProfileSubmenu() {
        profileSubmenu.removeAllItems()
        let cliFamilies = AgentRolePreset.supportedCLIs
        for cli in cliFamilies {
            let familyItem = NSMenuItem(title: cli.capitalized, action: nil, keyEquivalent: "")
            familyItem.isEnabled = false
            profileSubmenu.addItem(familyItem)

            let profiles = CLIPathSettings.profiles(for: cli)
            let active = CLIPathSettings.activeProfile(for: cli)

            if profiles.isEmpty {
                let emptyItem = NSMenuItem(
                    title: "  " + LanguageSettings.localized("(no profiles)"),
                    action: nil,
                    keyEquivalent: ""
                )
                emptyItem.isEnabled = false
                profileSubmenu.addItem(emptyItem)
            } else {
                for profile in profiles {
                    let item = NSMenuItem(
                        title: "  \(profile.name)",
                        action: #selector(switchProfileAction(_:)),
                        keyEquivalent: ""
                    )
                    item.target = self
                    item.state = (active?.id == profile.id) ? .on : .off
                    item.representedObject = ProfileMenuItemPayload(profile: profile)
                    profileSubmenu.addItem(item)
                }
            }

            let hasFocusedAgent = focusedAgentPaneInfo(for: cli) != nil
            let applyItem = NSMenuItem(
                title: "  " + LanguageSettings.localized("Apply to Active Pane (Restart)"),
                action: #selector(applyProfileToActivePaneAction(_:)),
                keyEquivalent: ""
            )
            applyItem.target = self
            applyItem.representedObject = cli
            applyItem.isEnabled = hasFocusedAgent
            if !hasFocusedAgent {
                applyItem.toolTip = String(
                    format: LanguageSettings.localized("Focus a %@ agent pane to enable"),
                    cli
                )
            }
            profileSubmenu.addItem(applyItem)

            profileSubmenu.addItem(.separator())
        }
    }

    /// Returns the panel ID and agent info if the currently focused pane belongs to a
    /// pane-mode agent of the given CLI family.
    private func focusedAgentPaneInfo(for cli: String) -> (panelId: UUID, teamName: String, agentName: String)? {
        guard let panelId = AppDelegate.shared?.tabManager?.selectedWorkspace?.focusedPanelId else {
            return nil
        }
        for (teamName, team) in TeamOrchestrator.shared.teams {
            if let agent = team.agents.first(where: {
                $0.panelId == panelId && ($0.cli.isEmpty ? "claude" : $0.cli) == cli
            }) {
                return (panelId, teamName, agent.name)
            }
        }
        return nil
    }

    @objc private func switchProfileAction(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? ProfileMenuItemPayload else { return }
        CLIPathSettings.setActiveProfile(payload.profile, for: payload.profile.family)
        NotificationCenter.default.post(name: .cliActiveProfileChanged, object: payload.profile)
        updateProfileSubmenu()
    }

    @objc private func applyProfileToActivePaneAction(_ sender: NSMenuItem) {
        guard let cli = sender.representedObject as? String,
              let info = focusedAgentPaneInfo(for: cli) else { return }

        let alert = NSAlert()
        alert.messageText = "Restart \(info.agentName) with new profile?"
        alert.informativeText = "The current pane will be terminated and restarted with the active \(cli) profile."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let panelId = info.panelId
        #if DEBUG
        dlog("[cliProfile.applyToPane] hard-restarting panelId=\(panelId.uuidString.prefix(8)) cli=\(cli)")
        #endif
        Task { @MainActor in
            _ = await TeamOrchestrator.shared.restartAgentPaneHard(panelId: panelId)
        }
    }
}

private final class NotificationMenuItemPayload: NSObject {
    let notification: TerminalNotification

    init(notification: TerminalNotification) {
        self.notification = notification
        super.init()
    }
}

private final class ProfileMenuItemPayload: NSObject {
    let profile: CliProfile

    init(profile: CliProfile) {
        self.profile = profile
        super.init()
    }
}

extension Notification.Name {
    static let cliActiveProfileChanged = Notification.Name("cliActiveProfileChanged")
}

struct NotificationMenuSnapshot {
    let unreadCount: Int
    let hasNotifications: Bool
    let recentNotifications: [TerminalNotification]

    var hasUnreadNotifications: Bool {
        unreadCount > 0
    }

    var stateHintTitle: String {
        NotificationMenuSnapshotBuilder.stateHintTitle(unreadCount: unreadCount)
    }
}

enum NotificationMenuSnapshotBuilder {
    static let defaultInlineNotificationLimit = 6

    static func make(
        notifications: [TerminalNotification],
        maxInlineNotificationItems: Int = defaultInlineNotificationLimit
    ) -> NotificationMenuSnapshot {
        let unreadCount = notifications.reduce(into: 0) { count, notification in
            if !notification.isRead {
                count += 1
            }
        }

        let inlineLimit = max(0, maxInlineNotificationItems)
        return NotificationMenuSnapshot(
            unreadCount: unreadCount,
            hasNotifications: !notifications.isEmpty,
            recentNotifications: Array(notifications.prefix(inlineLimit))
        )
    }

    /// `defaults` is injectable so a test can pin the language. Without it the
    /// expected strings are whatever language the machine running the test is
    /// set to, which is a test that passes in California and fails in Seoul.
    static func stateHintTitle(
        unreadCount: Int,
        defaults: UserDefaults = .standard
    ) -> String {
        guard unreadCount != 0 else {
            return LanguageSettings.localized("No unread notifications", defaults: defaults)
        }
        // Two keys rather than a plural variation: Korean has no plural form,
        // and this keeps the lookup in the .strings table that
        // `LanguageSettings.localized` reads.
        let key = unreadCount == 1 ? "%lld unread notification" : "%lld unread notifications"
        return String(
            format: LanguageSettings.localized(key, defaults: defaults),
            locale: LanguageSettings.currentLocale(defaults: defaults),
            unreadCount
        )
    }
}

enum MenuBarBadgeLabelFormatter {
    static func badgeText(for unreadCount: Int) -> String? {
        guard unreadCount > 0 else { return nil }
        if unreadCount > 9 {
            return "9+"
        }
        return String(unreadCount)
    }
}

enum MenuBarNotificationLineFormatter {
    static let defaultMaxMenuTextWidth: CGFloat = 280
    static let defaultMaxMenuTextLines = 3

    static func plainTitle(notification: TerminalNotification, tabTitle: String?) -> String {
        let dot = notification.isRead ? "  " : "● "
        let timeText = notification.createdAt.formatted(date: .omitted, time: .shortened)
        var lines: [String] = []
        lines.append("\(dot)\(notification.title)  \(timeText)")

        let detail = notification.body.isEmpty ? notification.subtitle : notification.body
        if !detail.isEmpty {
            lines.append(detail)
        }

        if let tabTitle, !tabTitle.isEmpty {
            lines.append(tabTitle)
        }

        return lines.joined(separator: "\n")
    }

    static func menuTitle(
        notification: TerminalNotification,
        tabTitle: String?,
        maxWidth: CGFloat = defaultMaxMenuTextWidth,
        maxLines: Int = defaultMaxMenuTextLines
    ) -> String {
        let base = plainTitle(notification: notification, tabTitle: tabTitle)
        return wrappedAndTruncated(base, maxWidth: maxWidth, maxLines: maxLines)
    }

    static func attributedTitle(notification: TerminalNotification, tabTitle: String?) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: menuTitle(notification: notification, tabTitle: tabTitle),
            attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.systemFontSize),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )
    }

    static func tooltip(notification: TerminalNotification, tabTitle: String?) -> String {
        plainTitle(notification: notification, tabTitle: tabTitle)
    }

    private static func wrappedAndTruncated(_ text: String, maxWidth: CGFloat, maxLines: Int) -> String {
        let width = max(60, maxWidth)
        let lines = max(1, maxLines)
        let font = NSFont.menuFont(ofSize: NSFont.systemFontSize)
        let wrapped = wrappedLines(for: text, maxWidth: width, font: font)
        guard wrapped.count > lines else { return wrapped.joined(separator: "\n") }

        var clipped = Array(wrapped.prefix(lines))
        clipped[lines - 1] = truncateLine(clipped[lines - 1], maxWidth: width, font: font)
        return clipped.joined(separator: "\n")
    }

    private static func wrappedLines(for text: String, maxWidth: CGFloat, font: NSFont) -> [String] {
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: maxWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        _ = layout.glyphRange(for: container)

        let fullText = text as NSString
        var rows: [String] = []
        var glyphIndex = 0
        while glyphIndex < layout.numberOfGlyphs {
            var glyphRange = NSRange()
            layout.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &glyphRange)
            if glyphRange.length == 0 { break }

            let charRange = layout.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let row = fullText.substring(with: charRange).trimmingCharacters(in: .newlines)
            rows.append(row)
            glyphIndex = NSMaxRange(glyphRange)
        }

        if rows.isEmpty {
            return [text]
        }
        return rows
    }

    private static func truncateLine(_ line: String, maxWidth: CGFloat, font: NSFont) -> String {
        let ellipsis = "…"
        let full = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if full.isEmpty { return ellipsis }

        if measuredWidth(full + ellipsis, font: font) <= maxWidth {
            return full + ellipsis
        }

        var chars = Array(full)
        while !chars.isEmpty {
            chars.removeLast()
            let candidateBase = String(chars).trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = (candidateBase.isEmpty ? "" : candidateBase) + ellipsis
            if measuredWidth(candidate, font: font) <= maxWidth {
                return candidate
            }
        }
        return ellipsis
    }

    private static func measuredWidth(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }
}

enum MenuBarBuildHintFormatter {
    static func menuTitle(
        appName: String = defaultAppName(),
        isDebugBuild: Bool = _isDebugAssertConfiguration()
    ) -> String? {
        guard isDebugBuild else { return nil }
        let normalized = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "term-mesh DEV"
        guard normalized.hasPrefix(prefix) else { return "Build: DEV" }

        let suffix = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if suffix.isEmpty {
            return "Build: DEV (untagged)"
        }
        return "Build Tag: \(suffix)"
    }

    private static func defaultAppName() -> String {
        let bundle = Bundle.main
        if let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
           !displayName.isEmpty {
            return displayName
        }
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
            return name
        }
        return ProcessInfo.processInfo.processName
    }
}

struct MenuBarBadgeRenderConfig {
    var badgeRect: NSRect
    var singleDigitFontSize: CGFloat
    var multiDigitFontSize: CGFloat
    var singleDigitYOffset: CGFloat
    var multiDigitYOffset: CGFloat
    var singleDigitXAdjust: CGFloat
    var multiDigitXAdjust: CGFloat
    var textRectWidthAdjust: CGFloat
}

enum MenuBarIconDebugSettings {
    static let previewEnabledKey = "menubarDebugPreviewEnabled"
    static let previewCountKey = "menubarDebugPreviewCount"
    static let badgeRectXKey = "menubarDebugBadgeRectX"
    static let badgeRectYKey = "menubarDebugBadgeRectY"
    static let badgeRectWidthKey = "menubarDebugBadgeRectWidth"
    static let badgeRectHeightKey = "menubarDebugBadgeRectHeight"
    static let singleDigitFontSizeKey = "menubarDebugSingleDigitFontSize"
    static let multiDigitFontSizeKey = "menubarDebugMultiDigitFontSize"
    static let singleDigitYOffsetKey = "menubarDebugSingleDigitYOffset"
    static let multiDigitYOffsetKey = "menubarDebugMultiDigitYOffset"
    static let singleDigitXAdjustKey = "menubarDebugSingleDigitXAdjust"
    static let legacySingleDigitXAdjustKey = "menubarDebugTextRectXAdjust"
    static let multiDigitXAdjustKey = "menubarDebugMultiDigitXAdjust"
    static let textRectWidthAdjustKey = "menubarDebugTextRectWidthAdjust"

    static let defaultBadgeRect = NSRect(x: 5.38, y: 6.43, width: 10.75, height: 11.58)
    static let defaultSingleDigitFontSize: CGFloat = 6.7
    static let defaultMultiDigitFontSize: CGFloat = 6.7
    static let defaultSingleDigitYOffset: CGFloat = 0.6
    static let defaultMultiDigitYOffset: CGFloat = 0.6
    static let defaultSingleDigitXAdjust: CGFloat = -1.1
    static let defaultMultiDigitXAdjust: CGFloat = 2.42
    static let defaultTextRectWidthAdjust: CGFloat = 1.8

    static func displayedUnreadCount(actualUnreadCount: Int, defaults: UserDefaults = .standard) -> Int {
        guard defaults.bool(forKey: previewEnabledKey) else { return actualUnreadCount }
        let value = defaults.integer(forKey: previewCountKey)
        return max(0, min(value, 99))
    }

    static func badgeRenderConfig(defaults: UserDefaults = .standard) -> MenuBarBadgeRenderConfig {
        let x = value(defaults, key: badgeRectXKey, fallback: defaultBadgeRect.origin.x, range: 0...20)
        let y = value(defaults, key: badgeRectYKey, fallback: defaultBadgeRect.origin.y, range: 0...20)
        let width = value(defaults, key: badgeRectWidthKey, fallback: defaultBadgeRect.width, range: 4...14)
        let height = value(defaults, key: badgeRectHeightKey, fallback: defaultBadgeRect.height, range: 4...14)
        let singleFont = value(defaults, key: singleDigitFontSizeKey, fallback: defaultSingleDigitFontSize, range: 6...14)
        let multiFont = value(defaults, key: multiDigitFontSizeKey, fallback: defaultMultiDigitFontSize, range: 6...14)
        let singleY = value(defaults, key: singleDigitYOffsetKey, fallback: defaultSingleDigitYOffset, range: -3...4)
        let multiY = value(defaults, key: multiDigitYOffsetKey, fallback: defaultMultiDigitYOffset, range: -3...4)
        let singleX = value(
            defaults,
            key: singleDigitXAdjustKey,
            legacyKey: legacySingleDigitXAdjustKey,
            fallback: defaultSingleDigitXAdjust,
            range: -4...4
        )
        let multiX = value(defaults, key: multiDigitXAdjustKey, fallback: defaultMultiDigitXAdjust, range: -4...4)
        let widthAdjust = value(defaults, key: textRectWidthAdjustKey, fallback: defaultTextRectWidthAdjust, range: -3...5)

        return MenuBarBadgeRenderConfig(
            badgeRect: NSRect(x: x, y: y, width: width, height: height),
            singleDigitFontSize: singleFont,
            multiDigitFontSize: multiFont,
            singleDigitYOffset: singleY,
            multiDigitYOffset: multiY,
            singleDigitXAdjust: singleX,
            multiDigitXAdjust: multiX,
            textRectWidthAdjust: widthAdjust
        )
    }

    static func copyPayload(defaults: UserDefaults = .standard) -> String {
        let config = badgeRenderConfig(defaults: defaults)
        let previewEnabled = defaults.bool(forKey: previewEnabledKey)
        let previewCount = max(0, min(defaults.integer(forKey: previewCountKey), 99))
        return """
        menubarDebugPreviewEnabled=\(previewEnabled)
        menubarDebugPreviewCount=\(previewCount)
        menubarDebugBadgeRectX=\(String(format: "%.2f", config.badgeRect.origin.x))
        menubarDebugBadgeRectY=\(String(format: "%.2f", config.badgeRect.origin.y))
        menubarDebugBadgeRectWidth=\(String(format: "%.2f", config.badgeRect.width))
        menubarDebugBadgeRectHeight=\(String(format: "%.2f", config.badgeRect.height))
        menubarDebugSingleDigitFontSize=\(String(format: "%.2f", config.singleDigitFontSize))
        menubarDebugMultiDigitFontSize=\(String(format: "%.2f", config.multiDigitFontSize))
        menubarDebugSingleDigitYOffset=\(String(format: "%.2f", config.singleDigitYOffset))
        menubarDebugMultiDigitYOffset=\(String(format: "%.2f", config.multiDigitYOffset))
        menubarDebugSingleDigitXAdjust=\(String(format: "%.2f", config.singleDigitXAdjust))
        menubarDebugMultiDigitXAdjust=\(String(format: "%.2f", config.multiDigitXAdjust))
        menubarDebugTextRectWidthAdjust=\(String(format: "%.2f", config.textRectWidthAdjust))
        """
    }

    private static func value(
        _ defaults: UserDefaults,
        key: String,
        legacyKey: String? = nil,
        fallback: CGFloat,
        range: ClosedRange<CGFloat>
    ) -> CGFloat {
        if let parsed = parse(defaults.object(forKey: key), fallback: fallback, range: range) {
            return parsed
        }
        if let legacyKey, let parsed = parse(defaults.object(forKey: legacyKey), fallback: fallback, range: range) {
            return parsed
        }
        return fallback
    }

    private static func parse(
        _ object: Any?,
        fallback: CGFloat,
        range: ClosedRange<CGFloat>
    ) -> CGFloat? {
        guard let number = object as? NSNumber else {
            return nil
        }
        let candidate = CGFloat(number.doubleValue)
        guard candidate.isFinite else { return fallback }
        return max(range.lowerBound, min(candidate, range.upperBound))
    }
}

enum MenuBarIconRenderer {

    static func makeImage(unreadCount: Int, peerActive: Bool = false) -> NSImage {
        let badgeText = MenuBarBadgeLabelFormatter.badgeText(for: unreadCount)
        let config = MenuBarIconDebugSettings.badgeRenderConfig()
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }

        // When `peerActive` is true we need a colored accent on the
        // dot. NSImage can't mix template + non-template in one
        // bitmap, so fall back to a non-template image and paint the
        // glyph in `labelColor`, which auto-adjusts to the menu-bar
        // appearance closely enough that the result still reads as a
        // standard status item.
        let glyphColor: NSColor = peerActive ? .labelColor : .white
        let glyphRect = NSRect(x: 0.5, y: 0.5, width: 15.0, height: 17.0)
        drawGlyph(in: glyphRect, color: glyphColor)

        if let text = badgeText {
            drawBadge(text: text, in: config.badgeRect, config: config)
        }

        if peerActive {
            // Larger blue dot at the bottom-right indicates the
            // local peer-federation server is listening.
            let dot = NSBezierPath(ovalIn: NSRect(x: 11.5, y: 0.5, width: 6, height: 6))
            NSColor.systemBlue.setFill()
            dot.fill()
        }

        image.isTemplate = !peerActive
        return image
    }

    private static func drawGlyph(in rect: NSRect, color: NSColor = .white) {
        // Hub-and-spoke mesh: central hub + 6 outer nodes connected by spokes and ring.
        let cx = rect.midX
        let cy = rect.midY
        let r: CGFloat = min(rect.width, rect.height) * 0.48

        var nodes: [(CGFloat, CGFloat)] = [(cx, cy)]  // center hub
        for i in 0..<6 {
            let angle = CGFloat(i) * .pi / 3.0 + .pi / 6.0
            nodes.append((cx + r * cos(angle), cy + r * sin(angle)))
        }

        // Hub to all outer + outer ring
        var edges: [(Int, Int)] = []
        for i in 1...6 { edges.append((0, i)) }
        for i in 1...6 { edges.append((i, i == 6 ? 1 : i + 1)) }

        let hubRadius: CGFloat = 2.2
        let nodeRadius: CGFloat = 1.6

        // Draw edges
        color.setStroke()
        for (a, b) in edges {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: nodes[a].0, y: nodes[a].1))
            path.line(to: NSPoint(x: nodes[b].0, y: nodes[b].1))
            path.lineWidth = 0.9
            path.stroke()
        }

        // Draw nodes
        color.setFill()
        for (i, (nx, ny)) in nodes.enumerated() {
            let nr = (i == 0) ? hubRadius : nodeRadius
            let dot = NSBezierPath(ovalIn: NSRect(
                x: nx - nr, y: ny - nr, width: nr * 2, height: nr * 2
            ))
            dot.fill()
        }
    }

    private static func drawBadge(text: String, in rect: NSRect, config: MenuBarBadgeRenderConfig) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let fontSize: CGFloat = text.count > 1 ? config.multiDigitFontSize : config.singleDigitFontSize
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: NSColor.systemBlue,
            .paragraphStyle: paragraph,
        ]
        let yOffset: CGFloat = text.count > 1 ? config.multiDigitYOffset : config.singleDigitYOffset
        let xAdjust: CGFloat = text.count > 1 ? config.multiDigitXAdjust : config.singleDigitXAdjust
        let textRect = NSRect(
            x: rect.origin.x + xAdjust,
            y: rect.origin.y + yOffset,
            width: rect.width + config.textRectWidthAdjust,
            height: rect.height
        )
        (text as NSString).draw(in: textRect, withAttributes: attrs)
    }
}
