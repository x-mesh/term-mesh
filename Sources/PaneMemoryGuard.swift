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
    let alerts: [Alert]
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
        }
    ) {
        self.daemon = daemon
        self.defaults = defaults
        self.findPane = findPane
        self.post = post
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
        let wanted = PaneMemoryGuardAction.current(defaults: defaults).rawValue
        DispatchQueue.global(qos: .utility).async { [weak self, daemon] in
            let status = Self.fetch(daemon: daemon, wanted: wanted)
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                if let status { self.show(status.alerts) }
            }
        }
    }

    /// Read the guard's state, and correct its action when it differs: a
    /// restarted daemon starts with the default.
    nonisolated static func fetch(daemon: DaemonService, wanted: String) -> PaneMemoryGuardStatus? {
        guard let reply = daemon.rpcCallRaw(method: "memory_guard.status", params: [:]),
              let status = try? JSONDecoder().decode(PaneMemoryGuardStatus.self, from: Data(reply.utf8)),
              status.supported else { return nil }
        if status.action != wanted {
            _ = daemon.rpcCallRaw(method: "memory_guard.configure", params: ["action": wanted])
        }
        return status
    }

    func show(_ alerts: [PaneMemoryGuardStatus.Alert]) {
        let live = Set(alerts.map(\.surfaceID))
        shown = shown.filter { live.contains($0.key) }
        for alert in alerts where shown[alert.surfaceID] != alert.sequence {
            shown[alert.surfaceID] = alert.sequence
            post(Self.request(for: alert, pane: findPane(alert.surfaceID)))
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
