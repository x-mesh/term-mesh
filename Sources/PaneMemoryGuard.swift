import AppKit
import Foundation
import UserNotifications

/// What the daemon does with a pane whose jobs are about to exhaust memory.
enum PaneMemoryGuardAction: String, CaseIterable {
    case warn
    case pause
    case terminate

    static let defaultsKey = "paneMemoryGuard.action"
    static let `default` = PaneMemoryGuardAction.pause

    static func current(defaults: UserDefaults = .standard) -> PaneMemoryGuardAction {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .default
    }
}

/// The reply to `memory_guard.status`.
struct PaneMemoryGuardStatus: Decodable, Equatable {
    struct Alert: Decodable, Equatable {
        let surfaceID: String
        let footprintBytes: UInt64
        let action: String
        let sequence: UInt64

        enum CodingKeys: String, CodingKey {
            case surfaceID = "surface_id"
            case footprintBytes = "footprint_bytes"
            case action, sequence
        }
    }

    let supported: Bool
    let action: String
    let appPID: Int32?
    let alerts: [Alert]

    enum CodingKeys: String, CodingKey {
        case supported, action, alerts
        case appPID = "app_pid"
    }
}

/// Reports the daemon's memory guard and carries the person's answer back.
///
/// The daemon acts by itself: the app can be the process macOS suspends, so it
/// must not be the one that decides.
@MainActor
final class PaneMemoryGuard {
    nonisolated static let categoryIdentifier = "com.termmesh.app.memoryGuardPaused"
    nonisolated static let resumeActionIdentifier = "com.termmesh.app.memoryGuard.resume"
    nonisolated static let terminateActionIdentifier = "com.termmesh.app.memoryGuard.terminate"
    nonisolated static let surfaceKey = "memoryGuardSurface"

    struct Pane {
        let title: String
        let workspaceID: UUID
        let panelID: UUID
    }

    private let daemon: DaemonService
    private let defaults: UserDefaults
    private let findPane: @MainActor (String) -> Pane?
    private let post: @MainActor (UNNotificationRequest) -> Void
    private let postInApp: @MainActor (Pane, UNNotificationContent) -> Void
    private var pollInFlight = false
    /// Alerts shown, by pane. The daemon numbers alerts from 1 in each image,
    /// so a stored number is compared for equality, not order.
    private var shown: [String: UInt64] = [:]

    init(
        daemon: DaemonService,
        defaults: UserDefaults = .standard,
        findPane: @escaping @MainActor (String) -> Pane?,
        post: @escaping @MainActor (UNNotificationRequest) -> Void = {
            UNUserNotificationCenter.current().add($0)
        },
        postInApp: @escaping @MainActor (Pane, UNNotificationContent) -> Void = {
            TerminalNotificationStore.shared.addNotification(
                tabId: $0.workspaceID, surfaceId: $0.panelID, title: $1.title, subtitle: "", body: $1.body
            )
        }
    ) {
        self.daemon = daemon
        self.defaults = defaults
        self.findPane = findPane
        self.post = post
        self.postInApp = postInApp
    }

    nonisolated static var notificationCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: [
                UNNotificationAction(
                    identifier: resumeActionIdentifier,
                    title: LanguageSettings.localized("Resume")
                ),
                UNNotificationAction(
                    identifier: terminateActionIdentifier,
                    title: LanguageSettings.localized("End Processes"),
                    options: [.destructive]
                ),
            ],
            intentIdentifiers: []
        )
    }

    func poll() {
        guard !pollInFlight else { return }
        pollInFlight = true
        let setting = PaneMemoryGuardAction.current(defaults: defaults)
        UNUserNotificationCenter.current().getNotificationSettings { [weak self, daemon] settings in
            let notifies = settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional
            DispatchQueue.global(qos: .utility).async {
                let status = Self.fetch(daemon: daemon, wanted: Self.action(for: setting, notifies: notifies))
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.pollInFlight = false
                    if let status { self.show(status.alerts, notifies: notifies) }
                }
            }
        }
    }

    /// Only a notification offers to resume a pane, so without one the guard
    /// warns instead of leaving processes paused with no way back.
    nonisolated static func action(
        for setting: PaneMemoryGuardAction, notifies: Bool
    ) -> PaneMemoryGuardAction {
        setting == .pause && !notifies ? .warn : setting
    }

    /// Read the guard's state, and configure it when it differs: a restarted
    /// daemon only warns, and it pauses only while the app it knows runs.
    nonisolated static func fetch(
        daemon: DaemonService, wanted: PaneMemoryGuardAction, appPID: Int32 = getpid()
    ) -> PaneMemoryGuardStatus? {
        guard let reply = daemon.rpcCallRaw(method: "memory_guard.status", params: [:]),
              let status = try? JSONDecoder().decode(PaneMemoryGuardStatus.self, from: Data(reply.utf8)),
              status.supported else { return nil }
        if status.action != wanted.rawValue || status.appPID != appPID {
            _ = daemon.rpcCallRaw(
                method: "memory_guard.configure",
                params: ["action": wanted.rawValue, "app_pid": Int(appPID)]
            )
        }
        return status
    }

    func show(_ alerts: [PaneMemoryGuardStatus.Alert], notifies: Bool = true) {
        let live = Set(alerts.map(\.surfaceID))
        shown = shown.filter { live.contains($0.key) }
        for alert in alerts where shown[alert.surfaceID] != alert.sequence {
            let pane = findPane(alert.surfaceID)
            // Only a pane can show an in-app alert: try again once it is found.
            guard notifies || pane != nil else { continue }
            shown[alert.surfaceID] = alert.sequence
            let request = Self.request(for: alert, pane: pane)
            if notifies {
                post(request)
            } else if let pane {
                postInApp(pane, request.content)
            }
        }
    }

    static func request(
        for alert: PaneMemoryGuardStatus.Alert, pane: Pane?
    ) -> UNNotificationRequest {
        let action = PaneMemoryGuardAction(rawValue: alert.action) ?? .warn
        let content = UNMutableNotificationContent()
        let body: String
        switch action {
        case .warn:
            content.title = LanguageSettings.localized("A pane is using a lot of memory")
            body = LanguageSettings.localized("%@ is using %@. This Mac is low on memory.")
        case .pause:
            content.title = LanguageSettings.localized("Paused a pane's processes")
            body = LanguageSettings.localized("%@ was using %@, and this Mac was about to run out of memory. Resume or end the processes.")
            content.categoryIdentifier = categoryIdentifier
        case .terminate:
            content.title = LanguageSettings.localized("Ended a pane's processes")
            body = LanguageSettings.localized("%@ was using %@, and this Mac was about to run out of memory.")
        }
        content.body = String(
            format: body,
            pane?.title ?? LanguageSettings.localized("A pane"),
            ByteCountFormatter.string(fromByteCount: Int64(clamping: alert.footprintBytes), countStyle: .memory)
        )
        content.sound = .default
        content.userInfo[surfaceKey] = alert.surfaceID
        if let pane {
            content.userInfo["tabId"] = pane.workspaceID.uuidString
            content.userInfo["surfaceId"] = pane.panelID.uuidString
        }
        return UNNotificationRequest(
            identifier: "memory-guard-\(alert.surfaceID)", content: content, trigger: nil
        )
    }

    /// The daemon call a notification button asks for.
    nonisolated static func call(
        actionIdentifier: String, userInfo: [AnyHashable: Any]
    ) -> (method: String, surfaceID: String)? {
        guard let surfaceID = userInfo[surfaceKey] as? String else { return nil }
        switch actionIdentifier {
        case resumeActionIdentifier: return ("memory_guard.resume", surfaceID)
        case terminateActionIdentifier: return ("memory_guard.terminate", surfaceID)
        default: return nil
        }
    }

    /// Carry a pressed button to the daemon. False when the response is not
    /// for the guard, such as a click on the notification itself.
    nonisolated static func answer(
        actionIdentifier: String, request: UNNotificationRequest, daemon: DaemonService
    ) -> Bool {
        guard let call = call(actionIdentifier: actionIdentifier, userInfo: request.content.userInfo) else {
            return false
        }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = daemon.rpcCallRaw(method: call.method, params: ["surface_id": call.surfaceID])
        }
        return true
    }
}

extension AppDelegate {
    /// The pane that shows the daemon surface with this hex id, in any window.
    func memoryGuardPane(surfaceID: String) -> PaneMemoryGuard.Pane? {
        let managers = mainWindowContexts.values.map(\.tabManager) + [tabManager].compactMap { $0 }
        for workspace in managers.flatMap(\.tabs) {
            for panelID in workspace.panels.keys {
                guard let id = workspace.peerSurfaceID(forPanelID: panelID),
                      id.map({ String(format: "%02x", $0) }).joined() == surfaceID else { continue }
                return PaneMemoryGuard.Pane(
                    title: workspace.panelTitle(panelId: panelID) ?? workspace.title,
                    workspaceID: workspace.id,
                    panelID: panelID
                )
            }
        }
        return nil
    }
}
