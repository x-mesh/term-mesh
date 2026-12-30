import UserNotifications
import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class PaneMemoryGuardTests: XCTestCase {
    private func alert(_ sequence: UInt64, action: String = "pause") -> PaneMemoryGuardStatus.Alert {
        .init(surfaceID: "ab12", footprintBytes: 45 << 30, action: action, sequence: sequence)
    }

    func testEachAlertIsShownOnceAndAgainAfterItEnds() {
        var posted: [UNNotificationRequest] = []
        let memoryGuard = PaneMemoryGuard(
            daemon: ScriptedDaemon(), findPane: { _ in nil }, post: { posted.append($0) }
        )
        memoryGuard.show([alert(1)])
        memoryGuard.show([alert(1)])
        XCTAssertEqual(posted.count, 1)
        memoryGuard.show([alert(2)])
        XCTAssertEqual(posted.count, 2)
        memoryGuard.show([])
        memoryGuard.show([alert(2)])
        XCTAssertEqual(posted.count, 3)
    }

    func testOnlyAPauseOffersButtonsAndEveryAlertOpensItsPane() {
        let pane = PaneMemoryGuard.Pane(title: "pytest", workspaceID: UUID(), panelID: UUID())
        let paused = PaneMemoryGuard.request(for: alert(1), pane: pane).content
        XCTAssertEqual(paused.categoryIdentifier, PaneMemoryGuard.categoryIdentifier)
        XCTAssertTrue(paused.body.contains("pytest"), paused.body)
        XCTAssertTrue(paused.body.contains("45"), paused.body)
        XCTAssertEqual(paused.userInfo["tabId"] as? String, pane.workspaceID.uuidString)
        XCTAssertEqual(paused.userInfo["surfaceId"] as? String, pane.panelID.uuidString)

        for action in ["warn", "terminate"] {
            let content = PaneMemoryGuard.request(for: alert(1, action: action), pane: pane).content
            XCTAssertEqual(content.categoryIdentifier, "", action)
        }
    }

    func testButtonsMapToDaemonCalls() {
        let info: [AnyHashable: Any] = [PaneMemoryGuard.surfaceKey: "ab12"]
        let resume = PaneMemoryGuard.call(
            actionIdentifier: PaneMemoryGuard.resumeActionIdentifier, userInfo: info)
        XCTAssertEqual(resume?.method, "memory_guard.resume")
        XCTAssertEqual(resume?.surfaceID, "ab12")
        XCTAssertEqual(
            PaneMemoryGuard.call(
                actionIdentifier: PaneMemoryGuard.terminateActionIdentifier, userInfo: info)?.method,
            "memory_guard.terminate"
        )
        XCTAssertNil(PaneMemoryGuard.call(
            actionIdentifier: UNNotificationDefaultActionIdentifier, userInfo: info))
        XCTAssertNil(PaneMemoryGuard.call(
            actionIdentifier: PaneMemoryGuard.resumeActionIdentifier, userInfo: [:]))
    }

    func testAPressedButtonReachesTheDaemonWithThePaneOfItsNotification() {
        let request = PaneMemoryGuard.request(for: alert(1), pane: nil)
        for button in PaneMemoryGuard.notificationCategory.actions {
            let daemon = ScriptedDaemon()
            let called = expectation(description: button.identifier)
            daemon.handlers = ["memory_guard.resume", "memory_guard.terminate"].reduce(into: [:]) {
                $0[$1] = { _ in called.fulfill(); return "{}" }
            }
            XCTAssertTrue(PaneMemoryGuard.answer(
                actionIdentifier: button.identifier, request: request, daemon: daemon))
            wait(for: [called], timeout: 5)
            XCTAssertEqual(daemon.calls.map(\.method), [
                button.identifier == PaneMemoryGuard.resumeActionIdentifier
                    ? "memory_guard.resume" : "memory_guard.terminate",
            ])
            XCTAssertEqual(daemon.calls.first?.params["surface_id"] as? String, "ab12")
        }
        XCTAssertEqual(PaneMemoryGuard.notificationCategory.actions.count, 2)
    }

    func testAClickOnTheNotificationIsLeftToOpenThePane() {
        let daemon = ScriptedDaemon()
        XCTAssertFalse(PaneMemoryGuard.answer(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            request: PaneMemoryGuard.request(for: alert(1), pane: nil), daemon: daemon))
        XCTAssertTrue(daemon.calls.isEmpty)
    }

    func testTheDaemonIsConfiguredWhenItsActionOrItsAppDiffers() {
        let daemon = ScriptedDaemon()
        daemon.replies["memory_guard.status"] = """
        {"supported":true,"action":"pause","app_pid":7,"alerts":[],"paused":[]}
        """
        XCTAssertNotNil(PaneMemoryGuard.fetch(daemon: daemon, wanted: .pause, appPID: 7))
        XCTAssertEqual(daemon.calls.map(\.method), ["memory_guard.status"])
        _ = PaneMemoryGuard.fetch(daemon: daemon, wanted: .warn, appPID: 7)
        XCTAssertEqual(daemon.calls.last?.params["action"] as? String, "warn")
        _ = PaneMemoryGuard.fetch(daemon: daemon, wanted: .pause, appPID: 8)
        XCTAssertEqual(daemon.calls.last?.method, "memory_guard.configure")
        XCTAssertEqual(daemon.calls.last?.params["app_pid"] as? Int, 8)
    }

    func testWithoutNotificationsAPauseBecomesAWarningShownInTheApp() {
        XCTAssertEqual(PaneMemoryGuard.action(for: .pause, notifies: false), .warn)
        XCTAssertEqual(PaneMemoryGuard.action(for: .pause, notifies: true), .pause)
        XCTAssertEqual(PaneMemoryGuard.action(for: .terminate, notifies: false), .terminate)

        let pane = PaneMemoryGuard.Pane(title: "pytest", workspaceID: UUID(), panelID: UUID())
        var found: PaneMemoryGuard.Pane?
        var posted = 0
        var inApp: [UUID] = []
        let memoryGuard = PaneMemoryGuard(
            daemon: ScriptedDaemon(), findPane: { _ in found },
            post: { _ in posted += 1 }, postInApp: { pane, _ in inApp.append(pane.panelID) }
        )
        memoryGuard.show([alert(1, action: "warn")], notifies: false)
        XCTAssertEqual(inApp, [])
        found = pane
        memoryGuard.show([alert(1, action: "warn")], notifies: false)
        memoryGuard.show([alert(1, action: "warn")], notifies: false)
        XCTAssertEqual(posted, 0)
        XCTAssertEqual(inApp, [pane.panelID])
    }

    func testAnOlderDaemonIsLeftAlone() {
        let daemon = ScriptedDaemon()
        XCTAssertNil(PaneMemoryGuard.fetch(daemon: daemon, wanted: .warn))
        XCTAssertEqual(daemon.calls.map(\.method), ["memory_guard.status"])
    }

    func testAnUnknownSettingReadsAsPause() throws {
        let suite = "PaneMemoryGuardTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(PaneMemoryGuardAction.current(defaults: defaults), .pause)
        defaults.set("bogus", forKey: PaneMemoryGuardAction.defaultsKey)
        XCTAssertEqual(PaneMemoryGuardAction.current(defaults: defaults), .pause)
        defaults.set("terminate", forKey: PaneMemoryGuardAction.defaultsKey)
        XCTAssertEqual(PaneMemoryGuardAction.current(defaults: defaults), .terminate)
    }
}
