import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class MobilePaneSyncTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var enabled = true
    private var panes: [MobilePaneSync.Pane] = []
    private var time = Date(timeIntervalSince1970: 1_000)
    private let daemon = ScriptedDaemon()
    private var store: RemoteExposureStore!

    override func setUp() async throws {
        suite = "mobile-pane-sync-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        daemon.replies["remote.sync"] = #"{"status":"ok","hidden":[],"rejected":[]}"#
        daemon.replies["remote.off"] = #"{"status":"ok","removed":true}"#
        store = RemoteExposureStore(daemon: daemon, now: { [unowned self] in self.time })
        panes = [pane("A"), pane("B")]
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func pane(_ id: String, title: String = "t") -> MobilePaneSync.Pane {
        .init(stableKey: "key-\(id)", spec: ["surface_id": id, "title": title])
    }

    private func makeSync() -> MobilePaneSync {
        MobilePaneSync(
            daemon: daemon, store: store,
            environment: .init(
                isEnabled: { [unowned self] in self.enabled },
                appSocket: { "/tmp/app.sock" },
                panes: { [unowned self] in self.panes }
            ),
            defaults: defaults, now: { [unowned self] in self.time }
        )
    }

    private var syncs: [[String: Any]] {
        daemon.calls.filter { $0.method == "remote.sync" }.map(\.params)
    }

    private func ids(_ params: [String: Any]?) -> [String] {
        (params?["entries"] as? [[String: Any]] ?? []).compactMap { $0["surface_id"] as? String }
    }

    func testOffSendsNothing() async {
        enabled = false
        await makeSync().syncIfNeeded()
        XCTAssertTrue(syncs.isEmpty)
    }

    func testSendsOnChangeAndOnHeartbeatOnly() async {
        let sync = makeSync()
        await sync.syncIfNeeded()
        XCTAssertEqual(ids(syncs.last), ["A", "B"])
        XCTAssertEqual(syncs.last?["show"] as? [String], ["A", "B"], "an old /rc off is not a wish to hide")
        await sync.syncIfNeeded()
        let settled = syncs.count
        await sync.syncIfNeeded()
        XCTAssertEqual(syncs.count, settled, "nothing changed")

        panes.append(pane("C"))
        await sync.syncIfNeeded()
        XCTAssertEqual(ids(syncs.last), ["A", "B", "C"])
        let changed = syncs.count

        time += MobilePaneSync.heartbeatSeconds
        await sync.syncIfNeeded()
        XCTAssertEqual(syncs.count, changed + 1, "a restarted daemon gets the panes back")
    }

    func testTurningOffClearsThePanesOnce() async {
        let sync = makeSync()
        await sync.syncIfNeeded()
        enabled = false
        await sync.syncIfNeeded()
        XCTAssertEqual(ids(syncs.last), [])
        let count = syncs.count
        await sync.syncIfNeeded()
        XCTAssertEqual(syncs.count, count)
    }

    func testAFailedClearIsRetried() async {
        let sync = makeSync()
        await sync.syncIfNeeded()
        enabled = false
        daemon.replies["remote.sync"] = nil
        await sync.syncIfNeeded()
        daemon.replies["remote.sync"] = #"{"status":"ok"}"#
        let count = syncs.count
        await sync.syncIfNeeded()
        XCTAssertEqual(syncs.count, count + 1)
    }

    func testAHiddenPaneStaysHiddenAfterRelaunchUnderANewPanelID() async {
        let sync = makeSync()
        await sync.syncIfNeeded()
        _ = await sync.hide(surfaceID: "A", stableKey: "key-A")
        await sync.syncIfNeeded()
        XCTAssertEqual(ids(syncs.last), ["B"])

        panes = [.init(stableKey: "key-A", spec: ["surface_id": "A2"]), pane("B")]
        let relaunched = makeSync()
        await relaunched.syncIfNeeded()
        XCTAssertEqual(ids(syncs.last), ["B"])

        await relaunched.show(surfaceID: "A2", stableKey: "key-A")
        XCTAssertEqual(ids(syncs.last), ["A2", "B"])
        XCTAssertEqual(syncs.last?["show"] as? [String], ["A2"])
    }

    func testAnRcOffReportedByTheDaemonIsRemembered() async {
        let sync = makeSync()
        daemon.replies["remote.sync"] = #"{"status":"ok","hidden":["B"]}"#
        await sync.syncIfNeeded()
        XCTAssertEqual(MobileRemoteControlSettings.hiddenPaneKeys(defaults: defaults), ["key-B"])
    }

    func testAnRcOffOfAManualPaneIsNotUndoneByTheStaleEntry() async {
        daemon.replies["remote.on"] = #"{"status":"ok","entry":{"surface_id":"B","expires_at":9999,"auto":false}}"#
        _ = await store.expose(["surface_id": "B"])
        daemon.replies["remote.list"] = #"{"entries":[]}"#
        daemon.replies["remote.sync"] = #"{"status":"ok","hidden":["B"]}"#
        let sync = makeSync()
        await sync.syncIfNeeded()
        await sync.syncIfNeeded()
        XCTAssertEqual(ids(syncs.last), ["A"])
        XCTAssertEqual(MobileRemoteControlSettings.hiddenPaneKeys(defaults: defaults), ["key-B"])
    }

    func testAnRcOnInAHiddenPaneBringsItBack() async {
        MobileRemoteControlSettings.setHidden(true, paneKey: "key-A", defaults: defaults)
        daemon.replies["remote.on"] = #"{"status":"ok","entry":{"surface_id":"A","expires_at":9999,"auto":false}}"#
        _ = await store.expose(["surface_id": "A"])
        await makeSync().syncIfNeeded()
        XCTAssertEqual(ids(syncs.last), ["A", "B"])
        XCTAssertTrue(MobileRemoteControlSettings.hiddenPaneKeys(defaults: defaults).isEmpty)
    }

    func testTheHiddenListDropsItsOldestChoices() {
        for index in 0...MobileRemoteControlSettings.maxHiddenPanes {
            MobileRemoteControlSettings.setHidden(true, paneKey: "k\(index)", defaults: defaults)
        }
        let keys = MobileRemoteControlSettings.hiddenPaneKeys(defaults: defaults)
        XCTAssertEqual(keys.count, MobileRemoteControlSettings.maxHiddenPanes)
        XCTAssertFalse(keys.contains("k0"))
    }

    func testASpinnerFrameDoesNotChangeTheTitle() {
        XCTAssertEqual(Workspace.mobileTitle("⠂ Fix login"), "Fix login")
        XCTAssertEqual(Workspace.mobileTitle("✳ Fix login"), "Fix login")
        XCTAssertEqual(Workspace.mobileTitle("◐ Fix login"), "Fix login")
        XCTAssertEqual(Workspace.mobileTitle("◑ Fix login"), "Fix login")
        XCTAssertEqual(Workspace.mobileTitle("한글 제목"), "한글 제목")
    }

    func testAWorkspaceListsItsPanesWithTheirPlaceAndNotification() throws {
        let workspace = Workspace(title: "◐ web")
        let panelID = try XCTUnwrap(workspace.panels.keys.first)
        let unread = TerminalNotification(
            id: UUID(), tabId: workspace.id, surfaceId: panelID, title: "Claude", subtitle: "",
            body: "Needs your input" + String(repeating: ".", count: 500), createdAt: time, isRead: false
        )
        let listed = workspace.mobilePanes(appSocket: "/tmp/app.sock", attention: [panelID: unread])
        let spec = try XCTUnwrap(listed.first?.spec)
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(spec["surface_id"] as? String, panelID.uuidString)
        XCTAssertEqual(spec["workspace_id"] as? String, workspace.id.uuidString)
        XCTAssertEqual(spec["workspace_title"] as? String, "web")
        XCTAssertEqual(spec["custom_title"] as? Bool, false)
        XCTAssertEqual(spec["ttl_secs"] as? Int, MobilePaneSync.ttlSeconds)
        let text = try XCTUnwrap((spec["attention"] as? [String: Any])?["text"] as? String)
        XCTAssertTrue(text.hasPrefix("Needs your input"))
        XCTAssertEqual(text.count, MobilePaneSync.maxAttentionCharacters)
    }
}
