import AppKit
import Foundation
import Carbon.HIToolbox
import Bonsplit
import WebKit
import PeerProto

#if DEBUG
/// Mutable result box for `v2DebugPeerDemuxProbe`, filled by a detached
/// probe Task and read after a semaphore hand-off. `@unchecked Sendable`
/// because the semaphore serialises the single writer → single reader.
private final class PeerDemuxProbeResult: @unchecked Sendable {
    var a: String = ""
    var b: String = ""
    var aCount: Int = 0
    var bCount: Int = 0
}

/// One scenario's outcome for `v2DebugPeerCoalesceProbe` (Phase P7).
private struct CoalesceScenarioResult {
    var chunksSubmitted: Int
    var framesSent: Int
    var bytesTotal: Int
    var maxFrameBytes: Int
}

/// Mutable result box for `v2DebugPeerCoalesceProbe`, filled by a
/// detached probe Task and read after a semaphore hand-off (same shape
/// as `PeerDemuxProbeResult` above). `@unchecked Sendable` because the
/// semaphore serialises the single writer → single reader.
private final class CoalesceProbeResult: @unchecked Sendable {
    var burst: CoalesceScenarioResult?
    var isolated: CoalesceScenarioResult?
    var capped: CoalesceScenarioResult?
}

/// Thread-safe call counter for `v2DebugPeerCoalesceProbe`'s synthetic
/// `PtyDataCoalescer.send` closures. `@unchecked Sendable` — all mutation
/// goes through `lock`.
private final class CoalesceProbeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var frames = 0
    private(set) var bytes = 0
    private(set) var maxFrame = 0
    func record(_ n: Int) {
        lock.lock(); defer { lock.unlock() }
        frames += 1
        bytes += n
        maxFrame = max(maxFrame, n)
    }
}

/// Mutable result box for `v2DebugPeerCapabilitiesProbe` (Phase P3), filled
/// by a detached probe Task and read after a semaphore hand-off (same
/// shape as `PeerDemuxProbeResult`/`CoalesceProbeResult` above).
/// `@unchecked Sendable` because the semaphore serialises the single
/// writer → single reader. `roundTrip*` fields stay nil if the throwaway
/// loopback handshake itself couldn't be set up (best-effort bonus check,
/// not the probe's core guarantee).
private final class CapabilitiesProbeResult: @unchecked Sendable {
    var selfAdvertised: [String] = []
    var roundTripSawPtyDataCoalesce: Bool?
    var roundTripSawReplayRing: Bool?
    var roundTripSawUnknown: Bool?
}
#endif

extension TerminalController {
    // MARK: - V2 Debug / Test-only Methods

#if DEBUG
    /// Resolve the main terminal window without depending on one AppKit/SwiftUI
    /// identifier shape. SwiftUI's primary `WindowGroup` uses
    /// `term-mesh-primary-AppWindow-*`, while AppDelegate-created windows use
    /// `term-mesh.main.*`; AppDelegate registration is the shared truth.
    func debugMainTerminalWindow() -> NSWindow? {
        guard let appDelegate = AppDelegate.shared else { return nil }
        let preferred = [NSApp.mainWindow, NSApp.keyWindow].compactMap { $0 }
        return preferred.first(where: appDelegate.isMainTerminalWindow)
            ?? NSApp.windows.first(where: appDelegate.isMainTerminalWindow)
            ?? appDelegate.mainWindowContexts.values
                .compactMap(\.window)
                .first(where: \.isVisible)
    }

    /// Exercise the same addressed presentation route used by buttons and
    /// shortcuts without asking an E2E test to drive AppKit menus. The target
    /// must already have registered its window-local coordinator.
    func v2DebugSheetRequest(params: [String: Any]) -> V2CallResult {
        guard let windowID = v2UUID(params, "window_id"),
              let kind = v2String(params, "kind") else {
            return .err(code: "invalid_params", message: "Missing window_id/kind", data: nil)
        }

        var result: V2CallResult = .err(code: "not_found", message: "Window not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let appDelegate = AppDelegate.shared,
                  appDelegate.windowForMainWindowId(windowID) != nil else {
                return
            }
            guard appDelegate.mainWindowSheetCoordinator(for: windowID) != nil else {
                result = .err(
                    code: "unavailable",
                    message: "Window sheet coordinator is not registered",
                    data: nil
                )
                return
            }

            let name: Notification.Name
            switch kind {
            case "project": name = .projectCreationRequested
            case "team": name = .teamCreationRequested
            default:
                result = .err(code: "invalid_params", message: "Unsupported sheet kind", data: nil)
                return
            }
            MainWindowPresentationRouter.post(name: name, windowID: windowID)
            result = .ok(["window_id": windowID.uuidString, "requested": kind])
        }
        return result
    }

    func v2DebugSheetState(params: [String: Any]) -> V2CallResult {
        guard let windowID = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing window_id", data: nil)
        }

        var result: V2CallResult = .err(code: "not_found", message: "Window not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let appDelegate = AppDelegate.shared,
                  let window = appDelegate.windowForMainWindowId(windowID) else { return }
            let coordinator = appDelegate.mainWindowSheetCoordinator(for: windowID)
            result = .ok([
                "window_id": windowID.uuidString,
                "coordinator_registered": coordinator != nil,
                "active_sheet": coordinator?.activeSheetID ?? NSNull(),
                "attached_sheet": window.attachedSheet != nil,
                "attached_sheet_texts": window.attachedSheet.map { Self.visibleTexts(in: $0.contentView) } ?? [],
            ])
        }
        return result
    }

    /// The labels and button titles a sheet shows, so a test can read an
    /// alert it cannot screenshot: window captures leave sheets out.
    private static func visibleTexts(in view: NSView?) -> [String] {
        guard let view, !view.isHidden else { return [] }
        var texts: [String] = []
        if let button = view as? NSButton, !button.title.isEmpty {
            texts.append(button.title)
        } else if let field = view as? NSTextField, !field.stringValue.isEmpty {
            texts.append(field.stringValue)
        }
        for subview in view.subviews { texts += visibleTexts(in: subview) }
        return texts
    }

    func v2DebugSheetDismiss(params: [String: Any]) -> V2CallResult {
        guard let windowID = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing window_id", data: nil)
        }

        var result: V2CallResult = .err(code: "not_found", message: "Window not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let coordinator = AppDelegate.shared?.mainWindowSheetCoordinator(for: windowID) else {
                return
            }
            coordinator.dismiss()
            result = .ok(["window_id": windowID.uuidString])
        }
        return result
    }

    /// A host's rows under Peer Hosts in display order, with the center of each
    /// in global display coordinates, as mouse events take them. `left` first
    /// moves the window there, so that a test can drag between two windows.
    func v2DebugSidebarPeerRows(params: [String: Any]) -> V2CallResult {
        guard let windowID = v2UUID(params, "window_id"), let hostID = v2String(params, "host") else {
            return .err(code: "invalid_params", message: "Missing window_id or host", data: nil)
        }
        let left = (params["left"] as? NSNumber)?.doubleValue
        var result: V2CallResult = .err(code: "not_found", message: "Window or host not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            let store = RemoteHostStore.shared
            guard let app = AppDelegate.shared,
                  let manager = app.tabManagerFor(windowId: windowID),
                  let window = app.mainWindow(for: windowID),
                  let host = store.sortedHosts.first(where: { $0.id == hostID }) else { return }
            if let left { window.setFrameOrigin(NSPoint(x: left, y: window.frame.minY)) }
            let top = (NSScreen.screens.first?.frame.maxY ?? 0) - window.frame.maxY
            let rows = PeerWorkspaceOrder.groups(host.workspaces, saved: store.workspaceOrders[hostID] ?? [])
                .flatMap(\.items)
                .map { workspace -> [String: Any] in
                    var row: [String: Any] = ["title": workspace.title]
                    let key = PeerWorkspaceRowFrames.Key(
                        window: ObjectIdentifier(manager), hostID: hostID, id: workspace.id
                    )
                    if let frame = PeerWorkspaceRowFrames.frames[key] {
                        row["x"] = window.frame.minX + frame.midX
                        row["y"] = top + frame.midY
                        row["height"] = frame.height
                    }
                    return row
                }
            result = .ok(["rows": rows])
        }
        return result
    }

    func v2DebugSidebarProjects(params: [String: Any]) -> V2CallResult {
        guard let windowID = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing window_id", data: nil)
        }
        var result: V2CallResult = .err(code: "not_found", message: "Window not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let manager = AppDelegate.shared?.tabManagerFor(windowId: windowID) else { return }
            let rows = manager.tabs.compactMap { workspace -> [String: Any]? in
                guard !workspace.isPeerMirror else { return nil }
                let declared = WorkspaceProjectNames.shared.identity(for: workspace.id)
                let runtimeTeam = TeamOrchestrator.shared.teams.values.first {
                    $0.workspaceId == workspace.id
                }
                let panelPaths = workspace.panelDirectories.values.filter { !$0.isEmpty }
                let directories = panelPaths.isEmpty
                    ? (workspace.currentDirectory.isEmpty ? [] : [workspace.currentDirectory])
                    : Array(panelPaths)
                let identity = TeamOrchestrator.sidebarProjectIdentity(
                    declared: declared,
                    runtimeTeamName: runtimeTeam?.id,
                    inferred: projectIdentity(forWorkingDirectories: directories)
                )
                guard !identity.isUnknown else { return nil }
                return [
                    "workspace_id": workspace.id.uuidString,
                    "project_name": identity.label,
                    "project_key": identity.key,
                    "project_id": WorkspaceProjectNames.shared.projectID(for: workspace.id)
                        ?? runtimeTeam?.remotePresentationProjectID
                        ?? NSNull(),
                ]
            }
            result = .ok(["window_id": windowID.uuidString, "projects": rows])
        }
        return result
    }

    func v2DebugShortcutSet(params: [String: Any]) -> V2CallResult {
        guard let name = v2String(params, "name"),
              let combo = v2String(params, "combo") else {
            return .err(code: "invalid_params", message: "Missing name/combo", data: nil)
        }
        let resp = setShortcut("\(name) \(combo)")
        return resp == "OK"
            ? .ok([:])
            : .err(code: "internal_error", message: resp, data: nil)
    }

    /// Legacy entry point of the removed Activity window. Each former tab
    /// (`logs`, `connections`, `remote_work`, or `diagnostics`) opens the
    /// Diagnostics section that now holds it; with no tab it opens Live, where
    /// the window used to start. The payload is Diagnostics' own, plus the
    /// requested `tab` and `redirected`. Main-actor exception: it orders an
    /// AppKit window front, through `v2DebugDiagnosticsShow`.
    func v2DebugActivityShow(params: [String: Any]) -> V2CallResult {
        let tab = v2String(params, "tab") ?? "logs"
        guard let section = DiagnosticsWindowController.Section(legacyActivityTab: tab) else {
            return .err(
                code: "invalid_params",
                message: "tab must be one of logs, connections, remote_work, diagnostics",
                data: nil
            )
        }
        var diagnosticsParams = params
        diagnosticsParams["section"] = section.rawValue
        let redirected = v2DebugDiagnosticsShow(params: diagnosticsParams)
        guard case .ok(let payload) = redirected, var dictionary = payload as? [String: Any] else {
            return redirected
        }
        dictionary["redirected"] = true
        dictionary["window"] = "diagnostics"
        dictionary["tab"] = tab
        return .ok(dictionary)
    }

    /// Shows the standalone Diagnostics window. This is the only diagnostics
    /// debug command with a focus exception because it explicitly asks AppKit
    /// to present a window.
    func v2DebugDiagnosticsShow(params: [String: Any]) -> V2CallResult {
        let section: DiagnosticsWindowController.Section?
        if let requested = v2String(params, "section") {
            guard let parsed = DiagnosticsWindowController.Section(key: requested) else {
                return .err(code: "invalid_params", message: "section must be overview, live, topology, or investigate", data: nil)
            }
            section = parsed
        } else {
            section = nil
        }
        var result: V2CallResult = .err(code: "internal_error", message: "Diagnostics did not open", data: nil)
        _ = v2MainExec(timeout: 5) {
            result = .ok(DiagnosticsWindowController.shared.show(section: section))
        }
        guard v2Bool(params, "snapshot") == true, case .ok(let shown) = result,
              var payload = shown as? [String: Any] else { return result }
        Thread.sleep(forTimeInterval: 0.4)
        _ = v2MainExec(timeout: 5) {
            guard let view = DiagnosticsWindowController.shared.window?.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("term-mesh-diagnostics-\(UUID().uuidString).png")
            guard let png = bitmap.representation(using: .png, properties: [:]),
                  (try? png.write(to: url)) != nil else { return }
            payload["snapshot_path"] = url.path
        }
        return .ok(payload)
    }

    func v2DebugDiagnosticsStatus() -> V2CallResult {
        var payload: [String: Any] = [:]
        _ = v2MainExec(timeout: 5) {
            payload = DiagnosticsWindowController.shared.model.debugSnapshot(
                window: DiagnosticsWindowController.shared.window
            )
        }
        return .ok(payload)
    }

    func v2DebugDiagnosticsSetSection(params: [String: Any]) -> V2CallResult {
        guard let raw = v2String(params, "section"),
              let section = DiagnosticsWindowController.Section(key: raw) else {
            return .err(code: "invalid_params", message: "section must be overview, live, topology, or investigate", data: nil)
        }
        var payload: [String: Any] = [:]
        _ = v2MainExec(timeout: 5) {
            DiagnosticsWindowController.shared.setSection(section)
            payload = DiagnosticsWindowController.shared.model.debugSnapshot(
                window: DiagnosticsWindowController.shared.window
            )
        }
        return .ok(payload)
    }

    func v2DebugDiagnosticsSetFrame(params: [String: Any]) -> V2CallResult {
        guard let width = v2Int(params, "width"), let height = v2Int(params, "height"),
              width >= 800, height >= 600 else {
            return .err(code: "invalid_params", message: "width and height must be at least 800x600", data: nil)
        }
        var payload: [String: Any] = [:]
        _ = v2MainExec(timeout: 5) {
            DiagnosticsWindowController.shared.setFrame(width: CGFloat(width), height: CGFloat(height))
            payload = DiagnosticsWindowController.shared.model.debugSnapshot(
                window: DiagnosticsWindowController.shared.window
            )
        }
        return .ok(payload)
    }

    func v2DebugDiagnosticsSnapshot(params: [String: Any]) -> V2CallResult {
        var payload: [String: Any] = [:]
        _ = v2MainExec(timeout: 5) {
            DiagnosticsWindowController.shared.model.refresh()
            payload = DiagnosticsWindowController.shared.model.debugSnapshot(
                window: DiagnosticsWindowController.shared.window
            )
        }
        return .ok(payload)
    }

    func v2DebugDiagnosticsProvider(params: [String: Any]) -> V2CallResult {
        guard let action = v2String(params, "action") else {
            return .err(code: "invalid_params", message: "action must be start, stop, delete, probe (input-focus), or tick (sampled providers)", data: nil)
        }
        let providerID = v2String(params, "id") ?? "input-focus"
        var payload: [String: Any] = [:]
        var invalid = false
        var unknownProvider = false
        _ = v2MainExec(timeout: 5) {
            let model = DiagnosticsWindowController.shared.model
            if providerID != model.inputFocusProvider.id {
                guard let provider = model.sampledProvider(providerID) else {
                    unknownProvider = true
                    return
                }
                switch action {
                case "start": model.start(id: providerID)
                case "stop": model.stop(id: providerID)
                case "delete": _ = model.delete(id: providerID)
                case "tick": provider.tick(); provider.flushWrites()
                default: invalid = true
                }
                provider.refresh()
                payload = model.debugSnapshot(window: DiagnosticsWindowController.shared.window)
                return
            }
            switch action {
            case "start": model.startInputFocus()
            case "stop": model.stopInputFocus()
            case "delete": _ = model.deleteInputFocus()
            case "probe":
                _ = IMETrace.record(
                    "debug.probe",
                    surface: nil,
                    ["shape=n=1,syl=1", "route=debug"]
                )
            default: invalid = true
            }
            model.inputFocusProvider.refresh()
            payload = model.debugSnapshot(window: DiagnosticsWindowController.shared.window)
        }
        guard !unknownProvider else {
            return .err(code: "not_found", message: "Unknown diagnostics provider id", data: nil)
        }
        guard !invalid else {
            let actions = providerID == "input-focus" ? "start, stop, delete, or probe" : "start, stop, delete, or tick"
            return .err(code: "invalid_params", message: "action must be \(actions)", data: nil)
        }
        return .ok(payload)
    }

    /// The main menu as AppKit holds it: every item's title, key equivalent,
    /// modifiers and enabled state. Moving a menu item can drop its key
    /// equivalent or register one twice, and neither shows until the key is
    /// pressed; comparing two dumps does. Main-actor exception: it reads
    /// `NSApp.mainMenu`.
    func v2DebugMenuDump() -> V2CallResult {
        func modifierNames(_ mask: NSEvent.ModifierFlags) -> [String] {
            var names: [String] = []
            if mask.contains(.control) { names.append("ctrl") }
            if mask.contains(.option) { names.append("opt") }
            if mask.contains(.shift) { names.append("shift") }
            if mask.contains(.command) { names.append("cmd") }
            return names
        }
        func dump(_ menu: NSMenu) -> [[String: Any]] {
            // SwiftUI fills a submenu when it is about to open; ask for that
            // so a menu nobody has opened yet is not reported empty.
            menu.update()
            return menu.items.map { item in
                var entry: [String: Any] = [
                    "title": item.title,
                    "separator": item.isSeparatorItem,
                    "enabled": item.isEnabled,
                    "key": item.keyEquivalent,
                    "modifiers": item.keyEquivalent.isEmpty ? [] : modifierNames(item.keyEquivalentModifierMask),
                ]
                if let submenu = item.submenu {
                    entry["children"] = dump(submenu)
                }
                return entry
            }
        }
        var result: V2CallResult = .err(code: "not_found", message: "No main menu", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let menu = NSApp.mainMenu else { return }
            result = .ok(["menus": dump(menu)])
        }
        return result
    }

    func v2DebugShortcutSimulate(params: [String: Any]) -> V2CallResult {
        guard let combo = v2String(params, "combo") else {
            return .err(code: "invalid_params", message: "Missing combo", data: nil)
        }
        let resp = simulateShortcut(combo)
        return resp == "OK"
            ? .ok([:])
            : .err(code: "internal_error", message: resp, data: nil)
    }

    func v2DebugType(params: [String: Any]) -> V2CallResult {
        guard let text = params["text"] as? String else {
            return .err(code: "invalid_params", message: "Missing text", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "No window", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let window = NSApp.keyWindow
                ?? NSApp.mainWindow
                ?? NSApp.windows.first(where: { $0.isVisible })
                ?? NSApp.windows.first else {
                result = .err(code: "not_found", message: "No window", data: nil)
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            guard let fr = window.firstResponder else {
                result = .err(code: "not_found", message: "No first responder", data: nil)
                return
            }
            if let client = fr as? NSTextInputClient {
                client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                result = .ok([:])
                return
            }
            fr.insertText(text)
            result = .ok([:])
        }
        return result
    }

    func v2DebugActivateApp() -> V2CallResult {
        let resp = activateApp()
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    /// What this process is actually running.
    ///
    /// Every other way of asking reports the wrong thing at least sometimes.
    /// `--version` reads the file on disk, which a package manager may have
    /// replaced under a process that kept the old image; the bundle's
    /// Info.plist has the same problem; and `strings` on the binary finds
    /// nothing useful because most of the code lives outside it. All three
    /// misled a debugging session on 2026-07-30 — an hour went into "did that
    /// fix get built or not".
    ///
    /// These values are baked in at compile time, so they describe the code
    /// that is executing rather than whatever is on disk now.
    func v2DebugAppBuild() -> V2CallResult {
        let info = Bundle.main.infoDictionary
        var payload: [String: Any] = [
            "version": info?["CFBundleShortVersionString"] as? String ?? "unknown",
            "build": info?["CFBundleVersion"] as? String ?? "unknown",
            "bundle_id": Bundle.main.bundleIdentifier ?? "unknown",
            "executable": Bundle.main.executablePath ?? "unknown",
            "started_at": ISO8601DateFormatter().string(from: Self.processStart),
        ]
        if let path = Bundle.main.executablePath,
           let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let modified = attrs[.modificationDate] as? Date {
            // When this is newer than `started_at`, the file was replaced
            // underneath a still-running process: the code answering you is
            // not the code on disk.
            payload["executable_mtime"] = ISO8601DateFormatter().string(from: modified)
            payload["stale_process"] = modified > Self.processStart
        }
        return .ok(payload)
    }

    /// When this process began, captured on first touch of the type.
    static let processStart = Date()

    func v2DebugToggleCommandPalette(params: [String: Any]) -> V2CallResult {
        let requestedWindowId = v2UUID(params, "window_id")
        var result: V2CallResult = .ok([:])
        var openedWindowId: UUID?
        _ = v2MainExec(timeout: 5) {
            let targetWindow: NSWindow?
            if let requestedWindowId {
                guard let window = AppDelegate.shared?.mainWindow(for: requestedWindowId) else {
                    result = .err(
                        code: "not_found",
                        message: "Window not found",
                        data: ["window_id": requestedWindowId.uuidString, "window_ref": self.v2Ref(kind: .window, uuid: requestedWindowId)]
                    )
                    return
                }
                targetWindow = window
            } else {
                targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
            }
            if let targetWindow,
               let windowId = AppDelegate.shared?.mainWindowId(for: targetWindow),
               AppDelegate.shared?.isCommandPaletteVisible(windowId: windowId) != true {
                openedWindowId = windowId
            }
            NotificationCenter.default.post(name: .commandPaletteToggleRequested, object: targetWindow)
        }
        if let openedWindowId {
            // Parked: this wait can run for up to its budget, and holding the
            // "socket command executing" depth that long suppresses activation
            // for windows the user makes in the meantime.
            let ready = withSocketCommandExecutionParked {
                waitForCommandPaletteInputFocus(windowId: openedWindowId)
            }
            // Giving up used to look identical to success, so a caller that
            // opened and immediately typed got an ok and lost the text.
            if case .ok(let payload) = result {
                var merged = (payload as? [String: Any]) ?? [:]
                merged["input_focus_ready"] = ready
                result = .ok(merged)
            }
        }
        return result
    }

    /// Opening the palette is only useful to a caller once keystrokes land in
    /// it, and SwiftUI moves the first responder on a later render pass than
    /// the one that shows the palette. Returning before that happened made
    /// this command's completion a signal the caller could not act on: text
    /// and navigation keys sent right after it went to whatever held focus
    /// before, silently. Runs off-main, one poll per render pass.
    /// Returns whether the palette owned input by the time it gave up.
    @discardableResult
    private func waitForCommandPaletteInputFocus(
        windowId: UUID,
        timeout: TimeInterval = 2.0
    ) -> Bool {
        guard !Thread.isMainThread else { return false }
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            var owned = false
            // `timeout` is what actually bounds this call: v2MainExec waits a
            // further 4x once the body has started, so a fixed 1s here made the
            // real worst case 5s per poll against a 2s budget. Spend at most a
            // fifth of what is left.
            let execBudget = max(0.05, min(remaining / 5, 0.25))
            _ = v2MainExec(timeout: execBudget) {
                guard let window = AppDelegate.shared?.mainWindow(for: windowId),
                      let responder = window.firstResponder else { return }
                owned = AppDelegate.shared?.isCommandPaletteInputResponder(responder) ?? false
                if owned {
                    // How long the palette was on screen without owning input.
                    // The keyboard path opens through the same SwiftUI work and
                    // does not wait, so this is the size of the window a person
                    // can type into and lose the keystroke. Recorded on the
                    // main thread, like every other AppDelegate access here.
                    AppDelegate.shared?.noteCommandPaletteFocusWait(
                        seconds: Date().timeIntervalSince(start)
                    )
                }
            }
            if owned { return true }
            // The overlay moves the first responder from an 80ms timer, so
            // polling faster only floods the main queue with hops that contend
            // with the render pass being waited for.
            Thread.sleep(forTimeInterval: min(0.02, max(0, deadline.timeIntervalSinceNow)))
        }
        _ = v2MainExec(timeout: 0.25) {
            AppDelegate.shared?.noteCommandPaletteFocusWaitTimeout()
        }
        return false
    }

    /// Inspect (and with `simulate: true`, force) a terminal's automatic
    /// blank-pane recovery. Targets `surface_id` or the focused panel.
    func v2DebugBlankRecoveryState(params: [String: Any]) -> V2CallResult {
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        let simulate = params["simulate"] as? Bool ?? false
        var result: V2CallResult = .err(code: "internal_error", message: "Failed to read recovery state", data: nil)
        let completed = v2MainExec(timeout: 5) {
            guard let ws = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = self.v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId, let terminalPanel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "not_found", message: "No terminal surface", data: nil)
                return
            }
            var simulatedAccepted: Bool?
            if simulate {
                simulatedAccepted = terminalPanel.surface.performAutoBlankRebuild(
                    problem: "simulated",
                    trigger: "debug"
                )
            }
            var injected: Bool?
            #if DEBUG
            if params["inject"] as? Bool ?? false {
                injected = terminalPanel.surface.debugInjectRendererUnrealize()
            }
            #endif
            let st = terminalPanel.surface.autoBlankRecoveryState()
            result = .ok([
                "surface_id": surfaceId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: surfaceId),
                "checks": st.checks,
                "rebuilds": st.rebuilds,
                "last_reason": self.v2OrNull(st.lastReason),
                "pending": st.pending,
                "current_problem": self.v2OrNull(st.currentProblem),
                "simulated_accepted": self.v2OrNull(simulatedAccepted),
                "injected": self.v2OrNull(injected)
            ])
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

    /// Set the open command palette's raw query (mode prefixes like ">" / "@"
    /// included). Exists because debug.type inserts into the AppKit first
    /// responder, which the palette's SwiftUI field never becomes under
    /// synthetic activation — this drives the same binding user typing feeds.
    func v2DebugCommandPaletteSetQuery(params: [String: Any]) -> V2CallResult {
        guard let query = params["query"] as? String else {
            return .err(code: "invalid_params", message: "Missing query", data: nil)
        }
        let requestedWindowId = v2UUID(params, "window_id")
        var result: V2CallResult = .ok([:])
        _ = v2MainExec(timeout: 5) {
            let targetWindow: NSWindow?
            if let requestedWindowId {
                guard let window = AppDelegate.shared?.mainWindow(for: requestedWindowId) else {
                    result = .err(
                        code: "not_found",
                        message: "Window not found",
                        data: ["window_id": requestedWindowId.uuidString, "window_ref": self.v2Ref(kind: .window, uuid: requestedWindowId)]
                    )
                    return
                }
                targetWindow = window
            } else {
                targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
            }
            NotificationCenter.default.post(
                name: .commandPaletteSetQueryRequested,
                object: targetWindow,
                userInfo: ["query": query]
            )
        }
        return result
    }

    func v2DebugOpenCommandPaletteRenameTabInput(params: [String: Any]) -> V2CallResult {
        let requestedWindowId = v2UUID(params, "window_id")
        var result: V2CallResult = .ok([:])
        _ = v2MainExec(timeout: 5) {
            let targetWindow: NSWindow?
            if let requestedWindowId {
                guard let window = AppDelegate.shared?.mainWindow(for: requestedWindowId) else {
                    result = .err(
                        code: "not_found",
                        message: "Window not found",
                        data: [
                            "window_id": requestedWindowId.uuidString,
                            "window_ref": self.v2Ref(kind: .window, uuid: requestedWindowId)
                        ]
                    )
                    return
                }
                targetWindow = window
            } else {
                targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
            }
            NotificationCenter.default.post(name: .commandPaletteRenameTabRequested, object: targetWindow)
        }
        return result
    }

    func v2DebugCommandPaletteVisible(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }
        var visible = false
        _ = v2MainExec(timeout: 5) {
            visible = AppDelegate.shared?.isCommandPaletteVisible(windowId: windowId) ?? false
        }
        return .ok([
            "window_id": windowId.uuidString,
            "window_ref": self.v2Ref(kind: .window, uuid: windowId),
            "visible": visible
        ])
    }

    func v2DebugCommandPaletteSelection(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }
        var visible = false
        var selectedIndex = 0
        _ = v2MainExec(timeout: 5) {
            visible = AppDelegate.shared?.isCommandPaletteVisible(windowId: windowId) ?? false
            selectedIndex = AppDelegate.shared?.commandPaletteSelectionIndex(windowId: windowId) ?? 0
        }
        return .ok([
            "window_id": windowId.uuidString,
            "window_ref": self.v2Ref(kind: .window, uuid: windowId),
            "visible": visible,
            "selected_index": max(0, selectedIndex)
        ])
    }

    func v2DebugCommandPaletteResults(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }
        let requestedLimit = params["limit"] as? Int
        let limit = max(1, min(CommandPaletteDebugSnapshot.maxResults, requestedLimit ?? 20))

        var visible = false
        var selectedIndex = 0
        var snapshot = CommandPaletteDebugSnapshot.empty
        var previewLines: [String]?
        var navCandidateKeyCount = 0
        var navModifierRejectCount = 0
        var navLastEventModifiersRaw: Int?
        var firstResponderInPalette = false
        var focusWaitMs: Int?

        _ = v2MainExec(timeout: 5) {
            visible = AppDelegate.shared?.isCommandPaletteVisible(windowId: windowId) ?? false
            selectedIndex = AppDelegate.shared?.commandPaletteSelectionIndex(windowId: windowId) ?? 0
            snapshot = AppDelegate.shared?.commandPaletteSnapshot(windowId: windowId) ?? .empty
            navCandidateKeyCount = AppDelegate.shared?.commandPaletteNavigationCandidateKeyCount ?? 0
            navModifierRejectCount = AppDelegate.shared?.commandPaletteNavigationModifierRejectCount ?? 0
            navLastEventModifiersRaw = AppDelegate.shared?.commandPaletteLastNavigationEventModifiersRaw
            focusWaitMs = AppDelegate.shared?.commandPaletteLastFocusWaitMs
            if let previewPanelId = snapshot.switcher?.previewPanelId {
                previewLines = CommandPaletteTerminalPreviewLoader.shared.tail(for: previewPanelId)
            }
            // Whether keystrokes actually land in the palette right now. The
            // AppKit first responder is the authority here: a field editor
            // holding focus says nothing about which field it belongs to, and
            // the view's own focus state is read through a stale copy.
            if let window = AppDelegate.shared?.mainWindow(for: windowId),
               let responder = window.firstResponder {
                firstResponderInPalette =
                    AppDelegate.shared?.isCommandPaletteInputResponder(responder) ?? false
            }
        }

        let rows = Array(snapshot.results.prefix(limit)).map { row in
            [
                "command_id": row.commandId,
                "title": row.title,
                "shortcut_hint": v2OrNull(row.shortcutHint),
                "trailing_label": v2OrNull(row.trailingLabel),
                "score": row.score
            ] as [String: Any]
        }

        return .ok([
            "window_id": windowId.uuidString,
            "window_ref": self.v2Ref(kind: .window, uuid: windowId),
            "visible": visible,
            "selected_index": max(0, selectedIndex),
            "query": snapshot.query,
            "mode": snapshot.mode,
            "results": rows,
            "search_focused": snapshot.searchFocused,
            "rename_focused": snapshot.renameFocused,
            "nav_ignored_empty_count": snapshot.navigationIgnoredEmptyCount,
            "nav_candidate_key_count": navCandidateKeyCount,
            "nav_modifier_reject_count": navModifierRejectCount,
            "nav_last_event_modifiers_raw": v2OrNull(navLastEventModifiersRaw),
            "first_responder_in_palette": firstResponderInPalette,
            "last_focus_wait_ms": v2OrNull(focusWaitMs),
            "switcher": v2OrNull(snapshot.switcher.map { switcher -> [String: Any] in
                [
                    "style": switcher.style,
                    "grouping": switcher.grouping,
                    "host_scope": v2OrNull(switcher.hostScope),
                    "selected_row_id": v2OrNull(switcher.selectedRowId),
                    "selected_command_id": v2OrNull(switcher.selectedCommandId),
                    "preview_panel_id": v2OrNull(switcher.previewPanelId?.uuidString),
                    "preview_lines": v2OrNull(previewLines),
                    "rows": Array(switcher.rows.prefix(limit)).map { row in
                        [
                            "id": row.id,
                            "kind": row.kind,
                            "title": row.title,
                            "command_id": v2OrNull(row.commandId),
                            "pane_cursor": v2OrNull(row.paneCursor)
                        ] as [String: Any]
                    }
                ]
            })
        ])
    }

    func v2DebugCommandPaletteSwitcherStyle(params: [String: Any]) -> V2CallResult {
        var style: CommandPaletteSwitcherStyle?
        var grouping: CommandPaletteSwitcherGrouping?
        if let raw = params["style"] {
            guard let value = (raw as? String).flatMap(CommandPaletteSwitcherStyle.init(rawValue:)) else {
                return .err(
                    code: "invalid_params",
                    message: "style must be one of \(CommandPaletteSwitcherStyle.allCases.map(\.rawValue))",
                    data: ["style": raw]
                )
            }
            style = value
        }
        if let raw = params["grouping"] {
            guard let value = (raw as? String).flatMap(CommandPaletteSwitcherGrouping.init(rawValue:)) else {
                return .err(
                    code: "invalid_params",
                    message: "grouping must be one of \(CommandPaletteSwitcherGrouping.allCases.map(\.rawValue))",
                    data: ["grouping": raw]
                )
            }
            grouping = value
        }

        var currentStyle = CommandPaletteSwitcherSettings.defaultStyle
        var currentGrouping = CommandPaletteSwitcherSettings.defaultGrouping
        let answered = v2MainExec(timeout: 5) {
            if let style {
                UserDefaults.standard.set(style.rawValue, forKey: CommandPaletteSwitcherSettings.styleKey)
            }
            if let grouping {
                UserDefaults.standard.set(grouping.rawValue, forKey: CommandPaletteSwitcherSettings.groupingKey)
            }
            currentStyle = CommandPaletteSwitcherSettings.style()
            currentGrouping = CommandPaletteSwitcherSettings.grouping()
        }
        guard answered else {
            return .err(code: "timeout", message: "main thread did not answer", data: nil)
        }
        return .ok([
            "style": currentStyle.rawValue,
            "grouping": currentGrouping.rawValue
        ])
    }

    func v2DebugCommandPaletteRenameInputInteraction(params: [String: Any]) -> V2CallResult {
        let requestedWindowId = v2UUID(params, "window_id")
        var result: V2CallResult = .ok([:])
        _ = v2MainExec(timeout: 5) {
            let targetWindow: NSWindow?
            if let requestedWindowId {
                guard let window = AppDelegate.shared?.mainWindow(for: requestedWindowId) else {
                    result = .err(
                        code: "not_found",
                        message: "Window not found",
                        data: [
                            "window_id": requestedWindowId.uuidString,
                            "window_ref": self.v2Ref(kind: .window, uuid: requestedWindowId)
                        ]
                    )
                    return
                }
                targetWindow = window
            } else {
                targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
            }
            NotificationCenter.default.post(name: .commandPaletteRenameInputInteractionRequested, object: targetWindow)
        }
        return result
    }

    func v2DebugCommandPaletteRenameInputDeleteBackward(params: [String: Any]) -> V2CallResult {
        let requestedWindowId = v2UUID(params, "window_id")
        var result: V2CallResult = .ok([:])
        _ = v2MainExec(timeout: 5) {
            let targetWindow: NSWindow?
            if let requestedWindowId {
                guard let window = AppDelegate.shared?.mainWindow(for: requestedWindowId) else {
                    result = .err(
                        code: "not_found",
                        message: "Window not found",
                        data: [
                            "window_id": requestedWindowId.uuidString,
                            "window_ref": self.v2Ref(kind: .window, uuid: requestedWindowId)
                        ]
                    )
                    return
                }
                targetWindow = window
            } else {
                targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
            }
            NotificationCenter.default.post(name: .commandPaletteRenameInputDeleteBackwardRequested, object: targetWindow)
        }
        return result
    }

    func v2DebugCommandPaletteRenameInputSelection(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }

        var result: V2CallResult = .ok([
            "window_id": windowId.uuidString,
            "window_ref": self.v2Ref(kind: .window, uuid: windowId),
            "focused": false,
            "selection_location": 0,
            "selection_length": 0,
            "text_length": 0
        ])

        _ = v2MainExec(timeout: 5) {
            guard let window = AppDelegate.shared?.mainWindow(for: windowId) else {
                result = .err(
                    code: "not_found",
                    message: "Window not found",
                    data: ["window_id": windowId.uuidString, "window_ref": self.v2Ref(kind: .window, uuid: windowId)]
                )
                return
            }
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else {
                return
            }
            let selectedRange = editor.selectedRange()
            let textLength = (editor.string as NSString).length
            result = .ok([
                "window_id": windowId.uuidString,
                "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                "focused": true,
                "selection_location": max(0, selectedRange.location),
                "selection_length": max(0, selectedRange.length),
                "text_length": max(0, textLength)
            ])
        }

        return result
    }

    func v2DebugCommandPaletteRenameInputSelectAll(params: [String: Any]) -> V2CallResult {
        if let rawEnabled = params["enabled"] {
            guard let enabled = rawEnabled as? Bool else {
                return .err(
                    code: "invalid_params",
                    message: "enabled must be a bool",
                    data: ["enabled": rawEnabled]
                )
            }
            _ = v2MainExec(timeout: 5) {
                UserDefaults.standard.set(
                    enabled,
                    forKey: CommandPaletteRenameSelectionSettings.selectAllOnFocusKey
                )
            }
        }

        var enabled = CommandPaletteRenameSelectionSettings.defaultSelectAllOnFocus
        _ = v2MainExec(timeout: 5) {
            enabled = CommandPaletteRenameSelectionSettings.selectAllOnFocusEnabled()
        }

        return .ok([
            "enabled": enabled
        ])
    }

    func v2DebugSidebarVisible(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }
        var visibility: Bool?
        _ = v2MainExec(timeout: 5) {
            visibility = AppDelegate.shared?.sidebarVisibility(windowId: windowId)
        }
        guard let visible = visibility else {
            return .err(
                code: "not_found",
                message: "Window not found",
                data: ["window_id": windowId.uuidString, "window_ref": self.v2Ref(kind: .window, uuid: windowId)]
            )
        }
        return .ok([
            "window_id": windowId.uuidString,
            "window_ref": self.v2Ref(kind: .window, uuid: windowId),
            "visible": visible
        ])
    }

    func v2DebugIsTerminalFocused(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        let resp = isTerminalFocused(surfaceId)
        if resp.hasPrefix("ERROR") {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        return .ok(["focused": resp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"])
    }

    func v2DebugReadTerminalText(params: [String: Any]) -> V2CallResult {
        let surfaceArg = v2String(params, "surface_id") ?? ""
        let resp = readTerminalText(surfaceArg)
        guard resp.hasPrefix("OK ") else {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        let b64 = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        return .ok(["base64": b64])
    }

    func v2DebugRenderStats(params: [String: Any]) -> V2CallResult {
        let surfaceArg = v2String(params, "surface_id") ?? ""
        let resp = renderStats(surfaceArg)
        guard resp.hasPrefix("OK ") else {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        let jsonStr = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return .err(code: "internal_error", message: "render_stats JSON decode failed", data: ["payload": String(jsonStr.prefix(200))])
        }
        return .ok(["stats": obj])
    }

    func v2DebugRenderToken(params: [String: Any]) -> V2CallResult {
        guard !Thread.isMainThread else {
            return .err(code: "unavailable", message: "Render-token probe requires a socket worker", data: nil)
        }
        guard let tabManager = v2ResolveTabManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var request: (probe: RenderTokenProbe, token: UInt64, accepted: Bool)?
        var error: V2CallResult?
        let completed = v2MainExec(timeout: 2) {
            guard let workspace = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else {
                error = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = self.v2UUID(params, "surface_id") ?? workspace.focusedPanelId
            guard let surfaceId, let panel = workspace.terminalPanel(for: surfaceId) else {
                error = .err(code: "not_found", message: "No terminal surface", data: nil)
                return
            }
            guard let started = panel.surface.requestRenderTokenProbe() else {
                error = .err(code: "busy", message: "Render token already pending or surface unavailable", data: nil)
                return
            }
            request = started
        }
        guard completed else {
            return .err(code: "timeout", message: "Main thread busy", data: nil)
        }
        if let error { return error }
        guard let request else {
            return .err(code: "internal_error", message: "Render-token request did not start", data: nil)
        }

        let result = request.probe.wait(token: request.token, timeout: 1)
        return .ok([
            "token": result.token,
            "accepted": request.accepted,
            "outcome": result.outcome.rawValue,
            "latency_ms": result.latencyMilliseconds,
            "callback_on_main": v2OrNull(result.callbackOnMain.map { $0 as Any }),
            "callback_status": v2OrNull(result.callbackStatus.map { $0 as Any }),
        ])
    }

    /// Deliberately off-main: this is the one query that must answer while the
    /// main thread is blocked inside `ghostty_surface_free`. Wrapping it in
    /// `v2MainExec` would make it time out for precisely as long as the window
    /// it reports on, which is what it exists to observe.
    func v2DebugSurfaceFreeStatus(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid surface_id", data: nil)
        }
        let snapshot = SurfaceFreeTelemetry.shared.snapshot(surfaceId: surfaceId)
        return .ok([
            "surface_id": surfaceId.uuidString,
            "started_count": snapshot.startedCount,
            "completed_count": snapshot.completedCount,
            "last_duration_ms": v2OrNull(snapshot.lastDurationMs),
            "max_duration_ms": v2OrNull(snapshot.maxDurationMs),
        ])
    }

    /// Off-main: returns the census the 2 s sampler last stored, so it also answers
    /// while the main thread is stuck in the layout pass the census describes.
    func v2DebugLayoutCensus() -> V2CallResult {
        let census = LayoutHangDiagnostics.latestCensusSnapshot()
        guard !census.isEmpty else {
            return .err(code: "unavailable", message: "No census sampled yet", data: nil)
        }
        return .ok(["census": census])
    }

    func v2DebugLayout() -> V2CallResult {
        let resp = layoutDebug()
        guard resp.hasPrefix("OK ") else {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        let jsonStr = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return .err(code: "internal_error", message: "layout_debug JSON decode failed", data: ["payload": String(jsonStr.prefix(200))])
        }
        return .ok(["layout": obj])
    }

    func v2DebugBonsplitUnderflowCount() -> V2CallResult {
        let resp = bonsplitUnderflowCount()
        guard resp.hasPrefix("OK ") else { return .err(code: "internal_error", message: resp, data: nil) }
        let n = Int(resp.split(separator: " ").last ?? "0") ?? 0
        return .ok(["count": n])
    }

    func v2DebugResetBonsplitUnderflowCount() -> V2CallResult {
        let resp = resetBonsplitUnderflowCount()
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    func v2DebugEmptyPanelCount() -> V2CallResult {
        let resp = emptyPanelCount()
        guard resp.hasPrefix("OK ") else { return .err(code: "internal_error", message: resp, data: nil) }
        let n = Int(resp.split(separator: " ").last ?? "0") ?? 0
        return .ok(["count": n])
    }

    func v2DebugResetEmptyPanelCount() -> V2CallResult {
        let resp = resetEmptyPanelCount()
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    /// Exercises exactly what the board row's "show pane" does.
    func v2DebugReviewBoardReveal(params: [String: Any]) -> V2CallResult {
        guard let team = params["team_name"] as? String,
              let agent = params["agent_name"] as? String else {
            return .err(code: "invalid_params", message: "team_name and agent_name are required", data: nil)
        }
        var revealed = false
        let completed = v2MainExec(timeout: 2) {
            revealed = TeamOrchestrator.shared.revealAgentPane(teamName: team, agentName: agent)
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return .ok(["revealed": revealed])
    }

    /// Opens the Review Board in every window and switches every open panel to
    /// a tab. The tab is the panel's `@State`, and synthesized clicks do not
    /// reach its buttons, so a socket has no other way to show the Background
    /// tab. A panel that this call opens mounts after the request, so call it
    /// a second time to select the tab there.
    func v2DebugReviewBoardTab(params: [String: Any]) -> V2CallResult {
        guard let raw = params["tab"] as? String,
              let tab = ReviewBoardPanelView.DebugTab(rawValue: raw) else {
            return .err(code: "invalid_params", message: "tab must be review or background", data: nil)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .debugReviewBoardSelectTab, object: tab)
        }
        return .ok(["tab": raw])
    }

    /// Closes the Review Board in every window, so a test that opened it can
    /// hand the next test the closed board every window starts with.
    func v2DebugReviewBoardClose() -> V2CallResult {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .debugReviewBoardClose, object: nil)
        }
        return .ok([:])
    }

    /// How many windows show the Review Board, and the tab each one shows.
    func v2DebugReviewBoardState() -> V2CallResult {
        var tabs: [String] = []
        let completed = v2MainExec(timeout: 2) {
            tabs = ReviewBoardDebugPanels.tabs.values
                .map { $0 == .background ? "background" : "review" }
                .sorted()
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return .ok(["panels": tabs.count, "tabs": tabs])
    }

    func v2DebugTeamAttachRemote(params: [String: Any]) -> V2CallResult {
        guard let team = params["team"] as? String, !team.isEmpty,
              let host = params["host"] as? String, !host.isEmpty,
              let dir = params["dir"] as? String, !dir.isEmpty else {
            return .err(code: "invalid_params", message: "team, host and dir are required", data: nil)
        }
        let name = params["name"] as? String ?? "remote"
        let model = params["model"] as? String ?? "sonnet"
        let cli = params["cli"] as? String ?? "claude"
        Task { @MainActor in
            do {
                _ = try await TeamOrchestrator.shared.attachRemoteAgent(
                    teamName: team,
                    agentName: name,
                    hostKey: host,
                    workingDirectory: dir,
                    model: model,
                    cli: cli
                )
            } catch {
                #if DEBUG
                dlog("attachRemoteAgent failed: \(error)")
                #endif
            }
        }
        return .ok(["started": true])
    }

    /// Drive what the New Project sheet's Create button does, without the
    /// sheet. The interesting half is the wiring — a workspace opened and a
    /// team standing in it — and that is unreachable from a socket otherwise.
    /// Brings a pane team back from its live snapshot or archive the way the
    /// Resume Team picker does (`TeamOrchestrator.restoreFleet`), so an E2E
    /// can resume a team a normal quit archived. Returns once the restore is
    /// requested; the caller waits for the team in `team.list`.
    func v2DebugTeamRestoreFleet(params: [String: Any]) -> V2CallResult {
        guard let teamUuid = params["team_uuid"] as? String, !teamUuid.isEmpty else {
            return .err(code: "invalid_params", message: "team_uuid is required", data: nil)
        }
        DispatchQueue.main.async { [weak self] in
            guard let tabManager = self?.tabManager else { return }
            TeamOrchestrator.shared.restoreFleet(teamUuid: teamUuid, tabManager: tabManager)
        }
        return .ok(["requested": true])
    }

    func v2DebugProjectCreate(params: [String: Any]) -> V2CallResult {
        guard let directory = params["directory"] as? String, !directory.isEmpty else {
            return .err(code: "invalid_params", message: "directory is required", data: nil)
        }
        let templateName = params["template"] as? String
        let smartPreset = (params["preset_id"] as? String).flatMap { presetId in
            SmartTeamPreset.builtIn.first { $0.id == presetId }
        }
        if params["preset_id"] != nil, smartPreset == nil {
            return .err(code: "invalid_params", message: "unknown smart preset_id", data: nil)
        }
        let leaderMode = params["leader_cli"] as? String ?? smartPreset?.leaderMode ?? "claude"
        let leaderModel = params["leader_model"] as? String
            ?? smartPreset?.leaderModel
            ?? AgentRolePreset.defaultModel(for: leaderMode)
        let leaderEndpoint: LeaderEndpoint = if let hostKey = params["leader_host"] as? String,
                                                !hostKey.isEmpty {
            .peer(hostKey: hostKey)
        } else {
            .local
        }
        var result: V2CallResult = .err(code: "internal_error", message: "not run", data: nil)
        _ = v2MainExec(timeout: 20) {
            MainActor.assumeIsolated {
                // Mirrors what New Project's Create does: rows in, one
                // workspace and one team out.
                if let roles = params["roles"] as? [String] {
                    // Mirrors New Project's Create for a remote project too:
                    // prepare the checkouts, then create the team pointed at
                    // what was made.
                    if let hostKey = params["host"] as? String,
                       let remotePath = params["remote_path"] as? String,
                       let host = RemoteHostStore.shared.sortedHosts.first(where: { $0.id == hostKey }),
                       let sshTarget = host.sshTarget {
                        let plan = PeerProjectBootstrap.plan(
                            projectRoot: (remotePath as NSString).deletingLastPathComponent,
                            projectName: (remotePath as NSString).lastPathComponent,
                            agents: roles,
                            isolateAgents: (params["isolate"] as? Bool) ?? true
                        )
                        let gitURL = params["git_url"] as? String
                        let presets = AgentRolePresetManager.shared.presets
                        let missingRoles = plan.agentCheckouts.map(\.agent).filter {
                            Self.debugProjectPreset(named: $0, presets: presets) == nil
                        }
                        guard missingRoles.isEmpty else {
                            result = .err(
                                code: "invalid_params",
                                message: "unknown agent role(s): \(missingRoles.joined(separator: ", "))",
                                data: nil
                            )
                            return
                        }
                        guard let tabManager = self.tabManager else {
                            result = .err(code: "unavailable", message: "no TabManager", data: nil)
                            return
                        }
                        let operationID = UUID().uuidString
                        self.debugProjectBootstrapStatus[operationID] = [
                            "state": "running",
                            "team": URL(fileURLWithPath: directory).lastPathComponent,
                        ]
                        Task { @MainActor in
                            let outcome: PeerProjectBootstrap.Outcome
                            do {
                                outcome = try await PeerProjectBootstrap.run(
                                    sshTarget: sshTarget, port: host.sshPort,
                                    identityFile: host.identityFile,
                                    plan: plan, gitURL: (gitURL?.isEmpty ?? true) ? nil : gitURL,
                                    baseCommit: nil,
                                    primaryPolicy: .keep,
                                    // The project's name, the same one the team is
                                    // created under below — not `remotePath`'s leaf,
                                    // which is the host's own directory convention
                                    // and would pin a different id on every machine.
                                    memMeshProjectID: PeerProjectBootstrap.memMeshProjectID(
                                        for: URL(fileURLWithPath: directory).lastPathComponent
                                    )
                                )
                            } catch {
                                self.debugProjectBootstrapStatus[operationID] = [
                                    "state": "failed",
                                    "team": URL(fileURLWithPath: directory).lastPathComponent,
                                    "error": PeerProjectBootstrap.remoteFailureDescription(
                                        error, gitURL: (gitURL?.isEmpty ?? true) ? nil : gitURL
                                    ),
                                ]
                                return
                            }
                            // Same rule as production: only what this run made.
                            let createdPaths = PeerProjectBootstrap.createdPaths(
                                hostKey: hostKey, plan: plan, primaryOwned: outcome.primaryOwned
                            )
                            let rows: [TeamAgentRow] = plan.agentCheckouts.compactMap { checkout in
                                guard var preset = Self.debugProjectPreset(
                                    named: checkout.agent, presets: presets
                                ) else { return nil }
                                if let workerCLI = params["worker_cli"] as? String,
                                   !workerCLI.isEmpty {
                                    preset.cli = workerCLI
                                    preset.model = AgentRolePreset.defaultModel(for: workerCLI)
                                }
                                var row = TeamAgentRow(preset: preset, customInstructions: "")
                                row.hostKey = hostKey
                                row.hostDirectory = checkout.path
                                row.hostBranch = checkout.branch
                                return row
                            }
                            precondition(rows.count == plan.agentCheckouts.count)
                            let team = TeamOrchestrator.shared.createTeam(
                                named: URL(fileURLWithPath: directory).lastPathComponent,
                                rows: rows,
                                workingDirectory: directory,
                                leaderMode: leaderMode,
                                leaderModel: leaderModel,
                                leaderEndpoint: leaderEndpoint,
                                // The leader's machine is not always the
                                // agents'. Reusing `remote_path` for both made
                                // this probe unable to express the mixed
                                // placement New Project supports — a leader on
                                // a Mac peer got the Linux agents' `/root/...`
                                // and died on `mkdir: Read-only file system`,
                                // which looked like a product bug and was the
                                // probe. Production computes a separate
                                // `leaderProjectPath`; `leader_directory` is
                                // how a caller says the same thing here.
                                leaderWorkingDirectory: (params["leader_directory"] as? String)
                                    .flatMap { $0.isEmpty ? nil : $0 } ?? remotePath,
                                checkoutMode: (params["isolate"] as? Bool) ?? true
                                    ? "isolated" : "shared",
                                projectSource: ProjectSource(
                                    hostKey: hostKey,
                                    projectPath: remotePath,
                                    gitURL: gitURL ?? "",
                                    isolateAgents: (params["isolate"] as? Bool) ?? true,
                                    kind: (gitURL?.isEmpty ?? true) ? .existingFolder : .clone
                                ),
                                createdPaths: createdPaths,
                                tabManager: tabManager
                            )
                            if let team {
                                self.debugProjectBootstrapStatus[operationID] = [
                                    "state": "succeeded",
                                    "team": team.id,
                                    "workspace_id": team.workspaceId.uuidString,
                                    "checkouts": plan.agentCheckouts.map {
                                        ["agent": $0.agent, "path": $0.path, "branch": $0.branch]
                                    },
                                ]
                            } else {
                                self.debugProjectBootstrapStatus[operationID] = [
                                    "state": "failed",
                                    "team": URL(fileURLWithPath: directory).lastPathComponent,
                                    "error": "team creation failed after checkout preparation",
                                ]
                            }
                        }
                        result = .ok([
                            "team": URL(fileURLWithPath: directory).lastPathComponent,
                            "operation_id": operationID,
                            "primary": plan.primaryPath,
                            "checkouts": plan.agentCheckouts.map { ["agent": $0.agent, "path": $0.path, "branch": $0.branch] },
                        ])
                        return
                    }
                    let presets = AgentRolePresetManager.shared.presets
                    let rows: [TeamAgentRow]
                    if let smartPreset {
                        let resolved = smartPreset.usesExactResolution
                            ? smartPreset.resolveExactly()
                            : smartPreset.resolve(with: ProviderDetector.shared)
                        rows = resolved.compactMap { agent in
                            guard var role = presets.first(where: { $0.name == agent.role }) else {
                                return nil
                            }
                            role.cli = agent.cli
                            role.model = agent.model
                            let badge: TeamAgentRow.ProviderBadge = switch agent.status {
                            case .normal: .none
                            case .best: .best(reason: agent.reason)
                            case .fallback(let wanted): .fallback(wanted: wanted)
                            }
                            return TeamAgentRow(
                                preset: role,
                                customInstructions: agent.customInstructions,
                                providerBadge: badge
                            )
                        }
                    } else {
                        rows = roles.compactMap { role in
                            guard let preset = presets.first(where: { $0.name == role }) else { return nil }
                            return TeamAgentRow(preset: preset, customInstructions: "")
                        }
                    }
                    guard let tabManager = self.tabManager else {
                        result = .err(code: "unavailable", message: "no TabManager", data: nil)
                        return
                    }
                    let team = TeamOrchestrator.shared.createTeam(
                        named: URL(fileURLWithPath: directory).lastPathComponent,
                        rows: rows,
                        workingDirectory: directory,
                        leaderMode: leaderMode,
                        leaderModel: leaderModel,
                        leaderEndpoint: leaderEndpoint,
                        leaderWorkingDirectory: params["leader_directory"] as? String,
                        tabManager: tabManager
                    )
                    result = .ok([
                        "team": team?.id ?? "",
                        "workspace_id": team?.workspaceId.uuidString ?? "",
                        "rows": rows.map(\.preset.name),
                    ])
                    return
                }
                let manager = SavedTeamTemplateManager.shared
                let template: SavedTeamTemplate? = templateName.flatMap { name in
                    manager.templates.first { $0.name == name }
                } ?? manager.templates.first
                guard let tabManager = self.tabManager else {
                    result = .err(code: "unavailable", message: "no TabManager", data: nil)
                    return
                }
                // `createTeam` opens the workspace itself. Opening one here
                // too is what left an orphan beside every project.
                var payload: [String: Any] = [
                    "templates_available": manager.templates.map(\.name),
                ]
                if let template {
                    let remoteSlots = template.agents.filter { ($0.hostKey ?? "").isEmpty == false }
                    let agents = template.agents.filter { ($0.hostKey ?? "").isEmpty }.map { slot in
                        (
                            name: slot.roleName,
                            cli: slot.cli,
                            model: slot.model,
                            effort: "",
                            agentType: slot.roleName,
                            color: AgentRolePresetManager.shared.presets
                                .first { $0.name == slot.roleName }?.color ?? "green",
                            instructions: "",
                            customInstructions: slot.customInstructions
                        )
                    }
                    let team = TeamOrchestrator.shared.createTeam(
                        name: URL(fileURLWithPath: directory).lastPathComponent,
                        agents: agents,
                        workingDirectory: directory,
                        leaderSessionId: UUID().uuidString,
                        leaderMode: template.leaderMode,
                        tabManager: tabManager
                    )
                    payload["template"] = template.name
                    payload["team"] = team?.id ?? ""
                    payload["workspace_id"] = team?.workspaceId.uuidString ?? ""
                    if let team {
                        payload["remote_slots"] = remoteSlots.map(\.roleName)
                        for slot in remoteSlots {
                            guard let hostKey = slot.hostKey else { continue }
                            let dir = slot.hostDirectory ?? ""
                            Task { @MainActor in
                                _ = try? await TeamOrchestrator.shared.attachRemoteAgent(
                                    teamName: team.id,
                                    agentName: slot.roleName,
                                    hostKey: hostKey,
                                    workingDirectory: dir.isEmpty ? directory : dir,
                                    agentType: slot.roleName,
                                    model: slot.model,
                                    cli: slot.cli
                                )
                            }
                        }
                    }
                }
                result = .ok(payload)
            }
        }
        return result
    }

    func v2DebugProjectCreateStatus(params: [String: Any]) -> V2CallResult {
        guard let operationID = params["operation_id"] as? String,
              !operationID.isEmpty else {
            return .err(code: "invalid_params", message: "operation_id is required", data: nil)
        }
        guard let status = debugProjectBootstrapStatus[operationID] else {
            return .err(code: "not_found", message: "project creation operation not found", data: nil)
        }
        return .ok(status)
    }

    static func debugProjectPreset(
        named name: String,
        presets: [AgentRolePreset]
    ) -> AgentRolePreset? {
        presets.first(where: { $0.name == name })
            ?? AgentRolePresetManager.builtInPresets.first(where: { $0.name == name })
    }

    /// Calls the real `ProjectCreationFlow.create` entry point. Unlike
    /// `debug.project.create`, this exists specifically to prove that its
    /// duplicate-name rejection happens before checkouts, teams or workspaces
    /// are mutated.
    func v2DebugProjectCreationAttempt(params: [String: Any]) -> V2CallResult {
        guard let name = params["name"] as? String, !name.isEmpty,
              let directory = params["directory"] as? String, !directory.isEmpty,
              let tabManager
        else {
            return .err(code: "invalid_params", message: "name and directory are required", data: nil)
        }
        let operationID = UUID().uuidString
        let beforeTeams = TeamOrchestrator.shared.teams.count
        let beforeWorkspaces = tabManager.tabs.count
        let beforeParticipants = TeamOrchestrator.shared.teams.values.reduce(0) {
            $0 + 1 + $1.agents.count
        }
        let beforeOwnedCheckouts = TeamOrchestrator.shared.teams.values.reduce(0) {
            $0 + $1.remoteProjectLocations.filter(\.owned).count
        }
        let beforeProcesses = ProcessTreeSnapshot.currentDescendantPIDs(
            of: ProcessInfo.processInfo.processIdentifier
        )?.count ?? -1
        let windowID = AppDelegate.shared?.windowId(for: tabManager)
        let sheetWasOpen = windowID.flatMap {
            AppDelegate.shared?.mainWindowSheetCoordinator(for: $0)?.activeSheetID
        } == MainWindowSheet.projectCreation.id
        debugProjectCreationStatus[operationID] = [
            "state": "running", "name": name,
            "before_team_count": beforeTeams,
            "before_workspace_count": beforeWorkspaces,
            "before_participant_count": beforeParticipants,
            "before_owned_checkout_count": beforeOwnedCheckouts,
            "before_process_count": beforeProcesses,
            "sheet_was_open": sheetWasOpen,
        ]
        let roles = params["roles"] as? [String] ?? []
        let hostKey = (params["host"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // New Project lets agents run on another machine than the leader and
        // the source; these two say so for the agent rows only.
        let agentHostKey = (params["agent_host"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let agentDirectory = (params["agent_directory"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if agentDirectory != nil, agentHostKey == nil {
            return .err(code: "invalid_params", message: "agent_directory needs agent_host", data: nil)
        }
        if let agentHostKey {
            let known: Bool = v2MainSync {
                PeerHostProfileStore.shared.profiles.contains { $0.stableKey == agentHostKey }
                    || RemoteHostStore.shared.sortedHosts.contains { $0.id == agentHostKey }
            }
            guard known else {
                return .err(code: "invalid_params", message: "unknown agent_host: \(agentHostKey)", data: nil)
            }
        }
        let leaderMode = params["leader_cli"] as? String
            ?? (hostKey == nil ? "repl" : "claude")
        let leaderModel = params["leader_model"] as? String
            ?? AgentRolePreset.defaultModel(for: leaderMode)
        let workerCLI = params["worker_cli"] as? String
        let workerModel = params["worker_model"] as? String
        let isolate = params["isolate"] as? Bool ?? true
        let gitURL = params["git_url"] as? String ?? ""
        // Without an answer the attempt stops at `needs_decision`: a socket
        // caller never resets a checkout by leaving something out.
        let leaderPrimaryPolicy: PeerProjectBootstrap.PrimaryPolicy
        switch params["leader_work"] as? String {
        case nil where params["leader_work"] == nil: leaderPrimaryPolicy = .align
        case "backup": leaderPrimaryPolicy = .alignAfterBackup
        case "as_is": leaderPrimaryPolicy = .keep
        default:
            return .err(code: "invalid_params", message: "leader_work must be backup or as_is", data: nil)
        }
        let presets = AgentRolePresetManager.shared.presets
        let missingRoles = roles.filter {
            Self.debugProjectPreset(named: $0, presets: presets) == nil
        }
        guard missingRoles.isEmpty else {
            return .err(
                code: "invalid_params",
                message: "unknown agent role(s): \(missingRoles.joined(separator: ", "))",
                data: nil
            )
        }
        let rows = roles.compactMap { roleName -> TeamAgentRow? in
            guard var preset = Self.debugProjectPreset(named: roleName, presets: presets)
            else { return nil }
            if let workerCLI, !workerCLI.isEmpty {
                preset.cli = workerCLI
                preset.model = AgentRolePreset.defaultModel(for: workerCLI)
            }
            if let workerModel, !workerModel.isEmpty {
                preset.model = workerModel
            }
            var row = TeamAgentRow(preset: preset, customInstructions: "")
            row.hostKey = agentHostKey ?? hostKey
            if let agentDirectory { row.hostDirectory = agentDirectory }
            return row
        }
        precondition(rows.count == roles.count)
        Task { @MainActor in
            let source = ProjectSource(
                hostKey: hostKey, projectPath: directory, gitURL: gitURL,
                isolateAgents: isolate, kind: gitURL.isEmpty ? .existingFolder : .clone
            )
            let leader = ProjectLeader(
                mode: leaderMode, model: leaderModel,
                endpoint: hostKey.map { .peer(hostKey: $0) } ?? .local
            )
            let formDirectory = hostKey == nil
                ? directory : FileManager.default.homeDirectoryForCurrentUser.path
            do {
                let created = try await ProjectCreationFlow.create(
                    name: name, directory: formDirectory, rows: rows, source: source,
                    leader: leader, leaderPrimaryPolicy: leaderPrimaryPolicy, tabManager: tabManager
                )
                let createdTeam = TeamOrchestrator.shared.teams[name]
                let checkouts = createdTeam?.agents.compactMap { agent -> [String: Any]? in
                    guard let path = agent.originalAgentWorkDir, !path.isEmpty else { return nil }
                    return ["agent": agent.name, "path": path]
                } ?? []
                self.debugProjectCreationStatus[operationID] = [
                    "state": "created", "name": name,
                    "working_directory": createdTeam?.workingDirectory ?? NSNull(),
                    "agent_count": createdTeam?.agents.count ?? 0,
                    "checkouts": checkouts,
                    "creation_result": String(describing: created),
                    "before_team_count": beforeTeams,
                    "before_workspace_count": beforeWorkspaces,
                    "after_team_count": TeamOrchestrator.shared.teams.count,
                    "after_workspace_count": tabManager.tabs.count,
                    "after_participant_count": TeamOrchestrator.shared.teams.values.reduce(0) {
                        $0 + 1 + $1.agents.count
                    },
                    "after_owned_checkout_count": TeamOrchestrator.shared.teams.values.reduce(0) {
                        $0 + $1.remoteProjectLocations.filter(\.owned).count
                    },
                    "after_process_count": ProcessTreeSnapshot.currentDescendantPIDs(
                        of: ProcessInfo.processInfo.processIdentifier
                    )?.count ?? -1,
                ]
            } catch let ProjectCreationFlow.CreationError.leaderWorkAtRisk(work) {
                self.debugProjectCreationStatus[operationID] = [
                    "state": "needs_decision", "name": name,
                    "host": work.hostKey ?? "local", "host_name": work.host,
                    "path": work.path, "reason": work.reason,
                    "work_at_risk": work.kinds.map(\.rawValue),
                    "decisions": ["backup", "as_is"],
                    "before_team_count": beforeTeams,
                    "before_workspace_count": beforeWorkspaces,
                    "after_team_count": TeamOrchestrator.shared.teams.count,
                    "after_workspace_count": tabManager.tabs.count,
                ]
            } catch let ProjectCreationFlow.CreationError.nameConflict(conflict) {
                let kind = Self.debugProjectConflictKind(conflict)
                let action = Self.debugProjectConflictAction(conflict)
                self.debugProjectCreationStatus[operationID] = [
                    "state": "conflict", "name": name,
                    "conflict": kind, "action": action,
                    "location": Self.debugProjectConflictLocation(conflict),
                    "sheet_stays_open": windowID.flatMap {
                        AppDelegate.shared?.mainWindowSheetCoordinator(for: $0)?.activeSheetID
                    } == MainWindowSheet.projectCreation.id,
                    "shows_creation_failure_actions": false,
                    "progress_state": "conflict",
                    "before_team_count": beforeTeams,
                    "before_workspace_count": beforeWorkspaces,
                    "after_team_count": TeamOrchestrator.shared.teams.count,
                    "after_workspace_count": tabManager.tabs.count,
                    "before_participant_count": beforeParticipants,
                    "after_participant_count": TeamOrchestrator.shared.teams.values.reduce(0) {
                        $0 + 1 + $1.agents.count
                    },
                    "before_owned_checkout_count": beforeOwnedCheckouts,
                    "after_owned_checkout_count": TeamOrchestrator.shared.teams.values.reduce(0) {
                        $0 + $1.remoteProjectLocations.filter(\.owned).count
                    },
                    "before_process_count": beforeProcesses,
                    "after_process_count": ProcessTreeSnapshot.currentDescendantPIDs(
                        of: ProcessInfo.processInfo.processIdentifier
                    )?.count ?? -1,
                ]
            } catch {
                self.debugProjectCreationStatus[operationID] = [
                    "state": "failed", "name": name,
                    "error": error.localizedDescription,
                    "before_team_count": beforeTeams,
                    "before_workspace_count": beforeWorkspaces,
                    "after_team_count": TeamOrchestrator.shared.teams.count,
                    "after_workspace_count": tabManager.tabs.count,
                ]
            }
        }
        return .ok(["started": true, "operation_id": operationID])
    }

    func v2DebugLeaderParticipationConfigure(params: [String: Any]) -> V2CallResult {
        guard let modeRaw = params["mode"] as? String,
              let mode = LeaderParticipationSettings.Mode(rawValue: modeRaw) else {
            return .err(
                code: "invalid_params", message: "mode must be off, shadow, or canary", data: nil
            )
        }
        let percent = min(100, max(0, params["percent"] as? Int ?? 0))
        let killSwitch = params["kill_switch"] as? Bool ?? false
        let projects = (params["projects"] as? [String] ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        TeamOrchestrator.shared.updateLeaderParticipationSettings { settings in
            settings.mode = mode
            settings.canaryPercent = percent
            settings.killSwitch = killSwitch
            settings.optInProjects = Set(projects)
        }
        return .ok([
            "mode": modeRaw, "percent": percent,
            "kill_switch": killSwitch, "projects": projects,
        ])
    }

    /// Without `request_id`, lists the newest requests on the team's board,
    /// completed ones included, so an E2E can assert that something never
    /// reached it. `limit` (default 100, at most 500) bounds the list;
    /// `count` is the board's total and `truncated` says whether some were
    /// left out.
    func v2DebugLeaderRequestStatus(params: [String: Any]) -> V2CallResult {
        guard let team = params["team"] as? String, !team.isEmpty else {
            return .err(code: "invalid_params", message: "team is required", data: nil)
        }
        guard let rawRequestID = params["request_id"] else {
            let limit = params["limit"] as? Int ?? 100
            guard (1...500).contains(limit) else {
                return .err(
                    code: "invalid_params", message: "limit must be 1 to 500", data: nil
                )
            }
            let requests = TeamDataStore.shared.listLeaderRequests(
                teamName: team, includeCompleted: true
            ) ?? []
            return .ok([
                "count": requests.count,
                "truncated": requests.count > limit,
                "requests": requests.suffix(limit).map {
                    TeamDataStore.shared.leaderRequestDictionary($0, includeContent: false)
                },
            ])
        }
        guard let requestID = rawRequestID as? String, !requestID.isEmpty else {
            return .err(
                code: "invalid_params", message: "request_id must be a non-empty string",
                data: nil
            )
        }
        guard let request = TeamDataStore.shared.listLeaderRequests(
            teamName: team, includeCompleted: true
        )?.first(where: { $0.id == requestID }) else {
            return .err(code: "not_found", message: "leader request not found", data: nil)
        }
        return .ok(TeamDataStore.shared.leaderRequestDictionary(request, includeContent: false))
    }

    nonisolated static func debugProjectConflictKind(
        _ conflict: TeamOrchestrator.ProjectNameConflict
    ) -> String {
        switch conflict {
        case .exactLive: "exact_live"
        case .exactDetached: "exact_detached"
        case .incomplete: "incomplete"
        case .localNameCollision: "local_name_collision"
        case .remoteNameCollision: "remote_name_collision"
        case .reservedByAnotherRequest: "reserved"
        case .none: "none"
        }
    }

    /// Evaluate a New Project name exactly as the sheet does, and create
    /// nothing.
    ///
    /// `debug.project.creation_attempt` reports the same verdict, but reaches
    /// it by creating the Project whenever there is no conflict — so it can
    /// assert that a name *is* blocked and never that it is not. The rule that
    /// an unconfirmed remote roster must not block is exactly an absence, so
    /// it needs a read-only answer.
    func v2DebugProjectNameConflict(params: [String: Any]) -> V2CallResult {
        guard let raw = params["name"] as? String,
              case let name = raw.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty
        else {
            return .err(code: "invalid_params", message: "name is required", data: nil)
        }
        var result: V2CallResult = .err(
            code: "internal_error", message: "conflict evaluation timed out", data: nil
        )
        _ = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                let identity = TeamOrchestrator.ProjectCreationIdentity(
                    projectID: params["project_id"] as? String,
                    hostKey: params["host_key"] as? String,
                    workingDirectory: params["working_directory"] as? String
                )
                let conflict = TeamOrchestrator.shared.projectNameConflict(
                    name: name, identity: identity, currentTabManager: self.tabManager
                )
                var payload: [String: Any] = [
                    "name": name,
                    "conflict": Self.debugProjectConflictKind(conflict),
                    "action": Self.debugProjectConflictAction(conflict),
                    "location": Self.debugProjectConflictLocation(conflict),
                    "blocks_create": conflict.blocksCreate,
                ]
                if let record = conflict.record {
                    payload["roster_verified"] = record.rosterVerified
                    payload["leader_ready"] = record.leaderReady
                    payload["leader_process_active_known"] = record.leaderProcessActiveKnown
                    payload["can_open_remote"] = record.canOpenRemoteProject
                    payload["can_repair_leader"] = record.canRepairRemoteLeaderProcess
                    payload["project_id"] = record.identity.projectID ?? NSNull()
                }
                result = .ok(payload)
            }
        }
        return result
    }

    /// Put a host's Project roster into the state a failed read leaves it in —
    /// the previous entries kept, the host still reading connected — and take
    /// it back out again.
    ///
    /// That combination is what let a deleted Project keep blocking its own
    /// name, and it cannot be produced from outside the app: it needs a real
    /// name-resolution or transport failure on a live machine. Injecting it is
    /// the only way the rule that came out of it stays tested.
    func v2DebugPeerRosterFailure(params: [String: Any]) -> V2CallResult {
        guard let handle = params["host"] as? String, !handle.isEmpty else {
            return .err(code: "invalid_params", message: "host is required", data: nil)
        }
        let reason = (params["reason"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var result: V2CallResult = .err(code: "not_found", message: "host not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                guard let host = RemoteHostStore.shared.sortedHosts.first(where: {
                    $0.id == handle
                        || $0.displayName.caseInsensitiveCompare(handle) == .orderedSame
                }) else { return }
                RemoteHostStore.shared.setDebugRosterFailure(
                    hostKey: host.id,
                    reason: (reason?.isEmpty ?? true) ? nil : reason
                )
                let updated = RemoteHostStore.shared.sortedHosts.first { $0.id == host.id }
                let verified: Bool = updated?.teamRosterIsVerified ?? false
                result = .ok([
                    "host": host.id,
                    "last_roster_failure": updated?.lastRosterFailure ?? NSNull(),
                    "team_roster_verified": verified,
                ])
            }
        }
        return result
    }

    nonisolated static func debugProjectConflictLocation(
        _ conflict: TeamOrchestrator.ProjectNameConflict
    ) -> String {
        let record: TeamOrchestrator.ProjectConflictRecord? = switch conflict {
        case .exactLive(let record), .exactDetached(let record),
             .incomplete(let record), .localNameCollision(let record),
             .remoteNameCollision(let record):
            record
        case .none, .reservedByAnotherRequest:
            nil
        }
        guard let record else { return "none" }
        return switch record.location {
        case .currentWindow: "current_window"
        case .otherWindow: "other_window"
        case .detached: "detached"
        case .remote(_, let hostName): "remote:\(hostName)"
        }
    }

    nonisolated static func debugProjectConflictAction(
        _ conflict: TeamOrchestrator.ProjectNameConflict
    ) -> String {
        switch conflict {
        case .exactLive(let record), .exactDetached(let record):
            record.canRepairRemoteLeaderProcess ? "repair_leader" : "open_existing"
        case .incomplete:
            "resume_setup"
        case .localNameCollision:
            "rename"
        case .remoteNameCollision(let record):
            // A leaderless remote Project offers repair, never an Open Existing
            // that adoption is guaranteed to refuse.
            if record.canRepairRemoteLeaderProcess {
                "repair_leader"
            } else if record.canOpenRemoteProject {
                "open_existing"
            } else {
                "rename"
            }
        case .reservedByAnotherRequest:
            "wait"
        case .none:
            "create"
        }
    }

    func v2DebugProjectCreationStatus(params: [String: Any]) -> V2CallResult {
        guard let operationID = params["operation_id"] as? String,
              !operationID.isEmpty else {
            return .err(code: "invalid_params", message: "operation_id is required", data: nil)
        }
        guard let status = debugProjectCreationStatus[operationID] else {
            return .err(code: "not_found", message: "creation operation not found", data: nil)
        }
        return .ok(status)
    }

    func v2DebugProjectDelete(params: [String: Any]) -> V2CallResult {
        guard let team = params["team"] as? String, !team.isEmpty,
              let tabManager else {
            return .err(code: "invalid_params", message: "team is required", data: nil)
        }
        let operationID = UUID().uuidString
        let removalScope: TeamOrchestrator.ProjectRemovalScope =
            (params["state_only"] as? Bool) == true ? .stateOnly : .fullDelete
        debugProjectDeletionStatus[operationID] = ["state": "running", "team": team]
        Task { @MainActor in
            do {
                try await TeamOrchestrator.shared.deleteProject(
                    teamName: team,
                    tabManager: tabManager,
                    removalScope: removalScope
                )
                #if DEBUG
                dlog("debug.project.delete complete team=\(team)")
                #endif
                self.debugProjectDeletionStatus[operationID] = [
                    "state": "succeeded", "team": team,
                ]
            } catch {
                #if DEBUG
                dlog("debug.project.delete failed team=\(team) error=\(error)")
                #endif
                self.debugProjectDeletionStatus[operationID] = [
                    "state": "failed", "team": team,
                    "error": String(describing: error),
                ]
            }
        }
        return .ok(["started": true, "operation_id": operationID])
    }

    func v2DebugProjectDeleteStatus(params: [String: Any]) -> V2CallResult {
        guard let operationID = params["operation_id"] as? String,
              !operationID.isEmpty else {
            return .err(code: "invalid_params", message: "operation_id is required", data: nil)
        }
        guard let status = debugProjectDeletionStatus[operationID] else {
            return .err(code: "not_found", message: "deletion operation not found", data: nil)
        }
        return .ok(status)
    }

    func v2DebugProjectReattachLeader(params: [String: Any]) -> V2CallResult {
        guard let team = params["team"] as? String, !team.isEmpty else {
            return .err(code: "invalid_params", message: "team is required", data: nil)
        }
        Task { @MainActor in
            let attached = await TeamOrchestrator.shared.recoverRemoteLeaderIfNeeded(
                teamName: team
            )
            dlog("debug.project.reattach_leader team=\(team) attached=\(attached)")
        }
        return .ok(["started": true])
    }

    func v2DebugProjectRestorePresentation(params: [String: Any]) -> V2CallResult {
        guard let team = params["team"] as? String, !team.isEmpty,
              let tabManager
        else {
            return .err(code: "invalid_params", message: "team is required", data: nil)
        }
        Task { @MainActor in
            let restored = await TeamOrchestrator.shared.restoreDetachedProjectPresentation(
                teamName: team,
                tabManager: tabManager
            )
            dlog("debug.project.restore_presentation team=\(team) restored=\(restored)")
        }
        return .ok(["started": true])
    }

    func v2DebugProjectRemotePresentations(params: [String: Any]) -> V2CallResult {
        guard let handle = params["host"] as? String, !handle.isEmpty,
              let host = RemoteHostStore.shared.sortedHosts.first(where: {
                  $0.id == handle
                      || $0.displayName.caseInsensitiveCompare(handle) == .orderedSame
              })
        else {
            return .err(code: "invalid_params", message: "connected host is required", data: nil)
        }
        return .ok([
            "host": host.id,
            "projects": host.teams.map(Self.debugRemoteProjectDictionary),
        ])
    }

    func v2DebugProjectAdoptRemote(params: [String: Any]) -> V2CallResult {
        guard let handle = params["host"] as? String, !handle.isEmpty,
              let projectID = params["project_id"] as? String, !projectID.isEmpty,
              let tabManager,
              let host = RemoteHostStore.shared.sortedHosts.first(where: {
                  $0.id == handle
                      || $0.displayName.caseInsensitiveCompare(handle) == .orderedSame
              }),
              let remote = host.teams.first(where: { $0.projectID == projectID })
        else {
            return .err(
                code: "invalid_params",
                message: "connected host and exact project_id are required",
                data: nil
            )
        }
        Task { @MainActor in
            let adopted = await TeamOrchestrator.shared.adoptRemoteProjectPresentation(
                remote,
                host: host,
                tabManager: tabManager
            )
            dlog("debug.project.adopt_remote project=\(projectID) adopted=\(adopted)")
        }
        return .ok([
            "started": true,
            "team": remote.name,
            "project_id": remote.projectID,
            "source": remote.isGUILive ? "gui_live" : "daemon_durable",
            "workspace_id": remote.liveWorkspaceID.base64EncodedString(),
            "roster_verified": remote.rosterVerified,
            "leader_surface_id": remote.leaderSurfaceID.base64EncodedString(),
        ])
    }

    func v2DebugProjectLayout(params: [String: Any]) -> V2CallResult {
        guard let teamName = params["team"] as? String,
              let team = TeamOrchestrator.shared.teams[teamName],
              let tabManager = AppDelegate.shared?.tabManagerFor(tabId: team.workspaceId),
              let workspace = tabManager.tabs.first(where: { $0.id == team.workspaceId }),
              let projectID = team.remotePresentationProjectID
                ?? team.teamUuid.map(TeamOrchestrator.remoteProjectPresentationID(teamUUID:)),
              let snapshot = workspace.projectPresentationLayoutSnapshot(projectID: projectID),
              let liveData = try? JSONEncoder().encode(snapshot),
              let liveObject = try? JSONSerialization.jsonObject(with: liveData)
        else {
            return .err(
                code: "not_found",
                message: "team project layout is unavailable",
                data: nil
            )
        }
        let persistedObject: Any
        if let persisted = ProjectPresentationLayoutStore.shared.snapshot(projectID: projectID),
           let data = try? JSONEncoder().encode(persisted),
           let object = try? JSONSerialization.jsonObject(with: data) {
            persistedObject = object
        } else {
            persistedObject = NSNull()
        }
        return .ok(["live": liveObject, "persisted": persistedObject])
    }

    private static func debugRemoteProjectDictionary(_ remote: RemoteTeamSummary) -> [String: Any] {
        [
            "name": remote.name,
            "team_uuid": remote.teamUUID,
            "project_id": remote.projectID,
            "working_directory": remote.workingDirectory,
            "leader_surface_id": remote.leaderSurfaceID.base64EncodedString(),
            "revision": remote.presentationRevision,
            "leader_process_active": remote.leaderProcessActive,
            "leader_process_active_known": remote.leaderProcessActiveKnown,
            "members": remote.members.map { member in
                [
                    "name": member.name,
                    "agent_instance_id": member.agentInstanceID,
                    "surface_id": member.surfaceID.base64EncodedString(),
                ] as [String: Any]
            },
        ]
    }

    func v2DebugPeerShellInspect(params: [String: Any]) -> V2CallResult {
        guard let handle = params["host"] as? String, !handle.isEmpty,
              let host = RemoteHostStore.shared.sortedHosts.first(where: {
                  $0.id == handle
                      || $0.displayName.caseInsensitiveCompare(handle) == .orderedSame
              })
        else {
            return .err(code: "invalid_params", message: "connected host is required", data: nil)
        }
        debugPeerShellInspection = nil
        Task { @MainActor in
            do {
                let items = try await TeamOrchestrator.shared.inspectPeerShells(host: host)
                debugPeerShellInspection = [
                    "ok": true,
                    "items": items.map { item in
                        [
                            "id": item.id.base64EncodedString(),
                            "title": item.title,
                            "directory": item.workingDirectory,
                            "busy": item.isBusy,
                            "state": Self.peerShellStateLabel(item.state),
                        ] as [String: Any]
                    },
                ]
            } catch {
                debugPeerShellInspection = [
                    "ok": false,
                    "error": String(describing: error),
                ]
            }
        }
        return .ok(["started": true])
    }

    func v2DebugPeerShellClose(params: [String: Any]) -> V2CallResult {
        guard let handle = params["host"] as? String, !handle.isEmpty,
              let encodedIDs = params["surface_ids"] as? [String], !encodedIDs.isEmpty,
              let host = RemoteHostStore.shared.sortedHosts.first(where: {
                  $0.id == handle
                      || $0.displayName.caseInsensitiveCompare(handle) == .orderedSame
              })
        else {
            return .err(
                code: "invalid_params",
                message: "connected host and surface_ids are required",
                data: nil
            )
        }
        let surfaceIDs = Set(encodedIDs.compactMap { Data(base64Encoded: $0) })
        guard surfaceIDs.count == encodedIDs.count else {
            return .err(
                code: "invalid_params",
                message: "surface_ids must be base64 encoded",
                data: nil
            )
        }
        debugPeerShellInspection = nil
        let force = (params["force"] as? Bool) ?? false
        Task { @MainActor in
            do {
                let closed = try await TeamOrchestrator.shared.closePeerShells(
                    host: host,
                    surfaceIDs: surfaceIDs,
                    force: force
                )
                debugPeerShellInspection = ["ok": true, "closed": closed]
            } catch {
                debugPeerShellInspection = [
                    "ok": false,
                    "error": String(describing: error),
                ]
            }
        }
        return .ok(["started": true])
    }

    func v2DebugPeerShellFixture(params: [String: Any]) -> V2CallResult {
        let staleCount = max(1, min((params["stale_count"] as? Int) ?? 7, 32))
        debugPeerShellInspection = nil
        Task { @MainActor in
            do {
                guard await PeerHostCoordinator.shared.setRunning(true),
                      let sockPath = PeerHostCoordinator.shared.currentSocketPath
                else { throw NSError(domain: "PeerShellCleanupFixture", code: 1) }
                let hostID = "cleanup-force-fixture"
                let fixture = try await RemoteHostStore.shared.installPeerShellCleanupFixture(
                    hostID: hostID, sockPath: sockPath, staleCount: staleCount
                )
                debugPeerShellInspection = [
                    "ok": true, "host": hostID,
                    "surface_ids": fixture.stale.map { $0.base64EncodedString() },
                    "survivor_id": fixture.survivor.base64EncodedString(),
                ]
            } catch {
                debugPeerShellInspection = ["ok": false, "error": String(describing: error)]
            }
        }
        return .ok(["started": true])
    }

    func v2DebugPeerShellStatus() -> V2CallResult {
        .ok(debugPeerShellInspection ?? ["pending": true])
    }

    private static func peerShellStateLabel(
        _ state: TeamOrchestrator.PeerShellCleanupItem.State
    ) -> String {
        switch state {
        case .inUse: return "in_use"
        case .managedOrphan: return "managed_orphan"
        case .missingDirectory: return "missing_directory"
        case .unclaimed: return "unclaimed"
        }
    }

    func v2DebugReviewBoardDelegate(params: [String: Any]) -> V2CallResult {
        guard let root = params["root"] as? String, !root.isEmpty,
              let title = params["title"] as? String, !title.isEmpty else {
            return .err(code: "invalid_params", message: "root and title are required", data: nil)
        }
        let name = params["name"] as? String ?? URL(fileURLWithPath: root).lastPathComponent
        let body = params["body"] as? String ?? ""
        Task { @MainActor in
            try? await ReviewBoardCoordinatorService.shared.delegate(
                projectRoot: root,
                projectName: name,
                title: title,
                body: body
            )
        }
        return .ok(["started": true])
    }

    func v2DebugFocusNotification(params: [String: Any]) -> V2CallResult {
        guard let wsId = v2String(params, "workspace_id") else {
            return .err(code: "invalid_params", message: "Missing workspace_id", data: nil)
        }
        let surfaceId = v2String(params, "surface_id")
        let args = surfaceId != nil ? "\(wsId) \(surfaceId!)" : wsId
        let resp = focusFromNotification(args)
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    /// Test-only: inject raw bytes through the host peer-relay re-encode path
    /// (`sendPeerInputBytes`), exactly as a connected peer client's Input frame
    /// would. Lets socket e2e exercise `trailingIncompleteEscape` /
    /// `peerPendingInputTail` (the vim ESC + ":wq!" freeze regression) without a
    /// live peer server. params: `surface_id`, `bytes_hex` (hex of raw bytes,
    /// e.g. "1b3a777121" = ESC ':wq!').
    /// Test-only: drive the peer scrollback browse exactly where the wheel
    /// does — through the pane's scroll-view browse handler — so socket e2e
    /// can walk enter → page-up → page-down → exit without synthesizing
    /// NSEvents. `up` steps into history. Without `at_local_top` the command
    /// reads the pane's Ghostty scrollbar exactly as the real wheel path does
    /// (local top, and how many rows the local scrollback holds) and reports
    /// what it used. `at_local_top: true` treats the local scrollback as empty
    /// and at its top, with the view's own screen rows; `false` as not at its
    /// top. Pair with `debug.peer.read_grid` to assert
    /// what the swapped screen actually shows.
    func v2DebugPeerBrowseWheel(params: [String: Any]) -> V2CallResult {
        guard let surfaceArg = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        let up = (params["up"] as? Bool) ?? true
        let atLocalTopOverride = params["at_local_top"] as? Bool
        var result: V2CallResult = .err(code: "not_found", message: "Surface not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let surface = self.resolveGridSurface(surfaceArg) else {
                return
            }
            guard let handler = surface.hostedView.scrollbackBrowseHandler else {
                result = .ok(["ok": false, "error": "no_browse_handler"])
                return
            }
            let (consumed, localTop) = MainActor.assumeIsolated {
                let localTop: ScrollbackBrowse.LocalTop?
                switch atLocalTopOverride {
                case .some(true):
                    let screenRows = surface.hostedView.debugScrollbar.map { UInt32(clamping: $0.len) } ?? 0
                    localTop = ScrollbackBrowse.LocalTop(historyRows: 0, screenRows: screenRows)
                case .some(false): localTop = nil
                case nil: localTop = surface.hostedView.localScrollbackTop
                }
                return (handler.handleBrowseWheel(up: up, localTop: localTop), localTop)
            }
            var payload: [String: Any] = ["ok": true, "consumed": consumed, "at_local_top": localTop != nil]
            if let localTop {
                payload["local_top_rows"] = localTop.historyRows
                payload["local_screen_rows"] = localTop.screenRows
            }
            result = .ok(payload)
        }
        return result
    }

    /// Test-only: scroll a pane's local view with a Ghostty binding, the way
    /// shift+home and shift+page_up do, so a test can put the local
    /// scrollback at its top or partway up before driving the wheel.
    /// params: `surface_id`, optional `action` (`scroll_to_top`,
    /// `scroll_page_up`, `scroll_page_down` or `scroll_to_bottom`; omit it
    /// to only read). Returns the scrollbar Ghostty last reported, which
    /// arrives asynchronously after a scroll, so poll until it changes.
    /// Main thread: it runs a Ghostty binding and reads view state.
    func v2DebugTerminalScroll(params: [String: Any]) -> V2CallResult {
        guard let surfaceArg = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        let action = v2String(params, "action")
        let allowed: Set<String> = ["scroll_to_top", "scroll_page_up", "scroll_page_down", "scroll_to_bottom"]
        if let action, !allowed.contains(action) {
            return .err(code: "invalid_params", message: "Unsupported action \(action)", data: nil)
        }
        var result: V2CallResult = .err(code: "not_found", message: "Surface not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let surface = self.resolveGridSurface(surfaceArg) else {
                return
            }
            result = MainActor.assumeIsolated {
                let view = surface.hostedView
                let performed = action.map { view.debugPerformScrollBinding($0) }
                if (params["flash_scroller"] as? Bool) == true { view.debugFlashScroller() }
                var payload: [String: Any] = [
                    "ok": true,
                    "at_local_top": view.isAtLocalScrollbackTop,
                ]
                if let performed { payload["performed"] = performed }
                if let bar = view.debugScrollbar {
                    payload["scrollbar"] = ["total": bar.total, "offset": bar.offset, "len": bar.len]
                }
                payload["geometry"] = view.debugScrollGeometry
                return .ok(payload)
            }
        }
        return result
    }

    func v2DebugPeerInjectInput(params: [String: Any]) -> V2CallResult {
        guard let surfaceArg = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        guard let hex = v2String(params, "bytes_hex"), let data = Self.dataFromHex(hex) else {
            return .err(code: "invalid_params", message: "Missing/invalid bytes_hex", data: nil)
        }
        guard let tabManager else {
            return .err(code: "internal_error", message: "No TabManager", data: nil)
        }
        var result: V2CallResult = .err(code: "not_found", message: "Surface not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let surface = self.resolveTerminalSurface(from: surfaceArg, tabManager: tabManager) else {
                result = .err(code: "not_found", message: "Surface not found", data: nil)
                return
            }
            debugInjectPeerInput(surface, bytes: data)
            result = .ok(["bytes": data.count])
        }
        return result
    }

    /// Test-only: paste a local file into a terminal through the same
    /// `RemotePasteTransfer` path a Shelf image takes, so a remote-pane paste
    /// can be reproduced without pressing Cmd+V in the app. The transfer runs
    /// asynchronously and reports its outcome in the remote work log.
    func v2DebugPasteRemoteFile(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        guard let path = v2String(params, "path"), FileManager.default.fileExists(atPath: path) else {
            return .err(code: "invalid_params", message: "Missing or nonexistent path", data: nil)
        }
        var result: V2CallResult = .err(code: "not_found", message: "Terminal surface not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            guard let app = AppDelegate.shared else { return }
            for windowContext in app.mainWindowContexts.values {
                for workspace in windowContext.tabManager.tabs {
                    guard let panel = workspace.terminalPanel(for: surfaceId) else { continue }
                    panel.surface.pasteShelfImage(at: path)
                    result = .ok(["started": true, "peer_pane": panel.peerPaneSession != nil])
                    return
                }
            }
        }
        return result
    }

    /// Test-only: exercise the real client-side `PeerSessionDemux` end to
    /// end so socket e2e can assert P1's PtyData isolation contract without
    /// standing up a live 2-node peer session. Runs the exact routing the
    /// shared subscription loop uses:
    ///   register(A,B) → interleaved route(A/B) → deregister(B) →
    ///   route(A,B-again) → finishAll → drain both streams.
    /// Returns each surface's delivered bytes as text plus chunk counts, so
    /// the caller asserts: (1) A never received B's bytes and vice-versa
    /// (2-pane isolation); (2) A kept receiving after B detached (residual
    /// stream continuity); (3) B's post-detach frame was dropped, not
    /// mis-routed to A.
    func v2DebugPeerDemuxProbe(params: [String: Any]) -> V2CallResult {
        let sidA = Data("SURFACE_A".utf8)
        let sidB = Data("SURFACE_B".utf8)
        let box = PeerDemuxProbeResult()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            let demux = PeerSessionDemux()
            let streamA = await demux.register(surfaceID: sidA)
            let streamB = await demux.register(surfaceID: sidB)
            // Interleave two surfaces' PtyData on the single shared loop.
            await demux.route(surfaceID: sidA, byteSeq: 1, payload: Data("a1".utf8))
            await demux.route(surfaceID: sidB, byteSeq: 1, payload: Data("b1".utf8))
            await demux.route(surfaceID: sidA, byteSeq: 2, payload: Data("a2".utf8))
            await demux.route(surfaceID: sidB, byteSeq: 2, payload: Data("b2".utf8))
            // Detach B (pane close): its stream finishes and later B frames
            // must be dropped, never delivered to the surviving A consumer.
            await demux.deregister(surfaceID: sidB)
            await demux.route(surfaceID: sidA, byteSeq: 3, payload: Data("a3".utf8))
            await demux.route(surfaceID: sidB, byteSeq: 3, payload: Data("bX".utf8))
            await demux.finishAll()
            var aBytes = Data(); var aCount = 0
            for await chunk in streamA { aBytes.append(chunk.payload); aCount += 1 }
            var bBytes = Data(); var bCount = 0
            for await chunk in streamB { bBytes.append(chunk.payload); bCount += 1 }
            box.a = String(decoding: aBytes, as: UTF8.self)
            box.b = String(decoding: bBytes, as: UTF8.self)
            box.aCount = aCount
            box.bCount = bCount
            sem.signal()
        }
        if sem.wait(timeout: .now() + 5) == .timedOut {
            return .err(code: "internal_error", message: "demux probe timed out", data: nil)
        }
        return .ok([
            "a": box.a,
            "b": box.b,
            "a_count": box.aCount,
            "b_count": box.bCount,
        ])
    }

    /// Private serial queue for `v2DebugPeerReadGrid`'s background read hop.
    /// Deliberately separate from `AutoReplyPoller`'s `pollQueue` — that queue
    /// is owned by the auto-reply poll loop's own batching/coalescing state;
    /// sharing it here would mix an unrelated caller's work items into that
    /// loop's ownership.
    private static let debugReadGridQueue = DispatchQueue(label: "term-mesh.debug.read-grid", qos: .userInitiated)
    // Ghostty drops the oldest rows to stay under this.
    private static let debugReadGridMaxVTBytes = 4 * 1_024 * 1_024

    /// Test-only: the relay of one terminal pane that shows a remote or
    /// daemon-owned shell, by the app's `surface_id`.
    ///
    /// `action` `status` (default) answers `{ok, generation}`; `drop` closes
    /// the pane's owned transport the way an unexpected EOF does, so the
    /// ordinary reconnect path runs, and answers the generation before it.
    /// The generation advances once a reconnect has committed.
    func v2DebugPeerPaneRelay(params: [String: Any]) -> V2CallResult {
        guard let surfaceArg = v2String(params, "surface_id"), let uuid = UUID(uuidString: surfaceArg) else {
            return .err(code: "invalid_params", message: "Missing or invalid surface_id", data: nil)
        }
        let action = v2String(params, "action") ?? "status"
        guard action == "status" || action == "drop" else {
            return .err(code: "invalid_params", message: "action must be status or drop", data: nil)
        }
        var generation: UInt64?
        var dropped = false
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                guard let appDelegate = AppDelegate.shared,
                      let located = appDelegate.locateSurface(surfaceId: uuid),
                      let workspace = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
                      let relay = (workspace.panels[uuid] as? TerminalPanel)?.peerPaneSession?.relaySession
                else { return }
                generation = relay.resumeGenerationForTesting
                if action == "drop" { dropped = relay.debugDropOwnedTransport() }
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "pane_relay timed out", data: nil)
        }
        guard let generation else {
            return .ok(["ok": false, "error": "no_relay"])
        }
        if action == "drop" && !dropped {
            return .ok(["ok": false, "error": "no_owned_transport", "generation": generation])
        }
        return .ok(["ok": true, "generation": generation])
    }

    /// Test-only: read a surface's currently rendered grid (viewport text +
    /// dimensions) — the render-axis regression infra P5 proposes. Clones
    /// `AutoReplyPoller.tick()`'s threading pattern rather than the legacy
    /// `v2DebugReadTerminalText` wrapper: resolve the surface and acquire a
    /// `SurfaceReadLease` on the MainActor, then hop the actual
    /// `ghostty_surface_read_text` call onto a private serial queue so a slow
    /// read never blocks socket dispatch or the main thread; release the
    /// lease immediately after, mirroring `AutoReplyPoller.swift:162-178`.
    ///
    /// Works on any live `TerminalSurface`: a regular local pane (resolved
    /// exactly how `AutoReplyPoller` resolves an agent panel — panel UUID via
    /// `AppDelegate.locateSurface`) or, as a fallback, a peer relay-viewer
    /// surface (resolved via
    /// `PeerRelayWorkspaceWindowController.debugRelaySurface`). The latter
    /// works because "reading a remote pane's grid" is really just reading
    /// the local surface that renders it — no wire round trip needed.
    ///
    /// params: `surface_id`. Returns `{ok: true, grid_text, rows, cols}` on
    /// success, or `{ok: false, error: "unknown_surface"}` when neither
    /// lookup resolves — an expected outcome here, not a JSON-RPC error.
    ///
    /// With `vt_rows`, also `grid_vt`: the last `vt_rows` rows of the screen,
    /// scrollback included, as VT text carrying each cell's SGR, so a test
    /// can compare colors and not only characters.
    func v2DebugPeerReadGrid(params: [String: Any]) -> V2CallResult {
        guard let surfaceArg = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }

        struct LeaseBox: @unchecked Sendable {
            let lease: SurfaceReadLease
        }
        var box: LeaseBox?
        _ = v2MainExec(timeout: 5) {
            if let surface = self.resolveGridSurface(surfaceArg), let lease = surface.beginReadLease() {
                box = LeaseBox(lease: lease)
            }
        }
        guard let box else {
            return .ok(["ok": false, "error": "unknown_surface"])
        }

        struct ReadResult: @unchecked Sendable {
            var gridText: String = ""
            var cols: Int = 0
            var rows: Int = 0
            var paddingLeft: Double = 0
            var paddingTop: Double = 0
            var paddingMetricsValid = false
            var gridVT: String?
        }
        let vtRows = (params["vt_rows"] as? NSNumber)?.intValue ?? 0
        let sem = DispatchSemaphore(value: 0)
        var out = ReadResult()
        Self.debugReadGridQueue.async {
            let ptr = box.lease.surface
            let size = ghostty_surface_size(ptr)
            var metrics = ghostty_surface_grid_metrics_s()
            let hasMetrics = ghostty_surface_grid_metrics(ptr, &metrics)
            out.cols = Int(size.columns)
            out.rows = Int(size.rows)
            out.paddingMetricsValid = hasMetrics
            if hasMetrics {
                out.paddingLeft = metrics.padding_left
                out.paddingTop = metrics.padding_top
            }
            out.gridText = Self.readViewportGridText(ptr) ?? ""
            if vtRows > 0 {
                var text = ghostty_text_s()
                if ghostty_surface_read_screen_tail_vt(ptr, UInt(vtRows), UInt(Self.debugReadGridMaxVTBytes), &text) {
                    if let bytes = text.text, text.text_len > 0 {
                        out.gridVT = String(data: Data(bytes: bytes, count: Int(text.text_len)), encoding: .utf8)
                    } else {
                        out.gridVT = ""
                    }
                    ghostty_surface_free_text(ptr, &text)
                }
            }
            box.lease.release()
            sem.signal()
        }
        if sem.wait(timeout: .now() + 5) == .timedOut {
            box.lease.release()
            return .err(code: "internal_error", message: "read_grid timed out", data: nil)
        }
        var result: [String: Any] = [
            "ok": true,
            "grid_text": out.gridText,
            "rows": out.rows,
            "cols": out.cols,
            "padding_left": out.paddingLeft,
            "padding_top": out.paddingTop,
            "padding_metrics_valid": out.paddingMetricsValid,
        ]
        if let gridVT = out.gridVT { result["grid_vt"] = gridVT }
        return .ok(result)
    }

    /// Read the surface's current VIEWPORT (not full scrollback) as plain
    /// text — the "grid" P5 wants to diff render output against. Mirrors
    /// `readPaneSnapshot`'s selection (`GhosttyPaneSurfaceProvider.swift`)
    /// but without its ANSI clear/home + bare-LF-to-CRLF framing: this is a
    /// raw introspection read, not a byte stream meant to replay into
    /// another terminal. `nonisolated` so it can run on
    /// `debugReadGridQueue` (a plain background queue, not the MainActor),
    /// matching `AutoReplyPoller.readScrollback`'s pattern.
    nonisolated static func readViewportGridText(_ surface: ghostty_surface_t) -> String? {
        let topLeft = ghostty_point_s(
            tag: GHOSTTY_POINT_VIEWPORT,
            coord: GHOSTTY_POINT_COORD_TOP_LEFT,
            x: 0, y: 0
        )
        let bottomRight = ghostty_point_s(
            tag: GHOSTTY_POINT_VIEWPORT,
            coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
            x: 0, y: 0
        )
        let selection = ghostty_selection_s(
            top_left: topLeft,
            bottom_right: bottomRight,
            rectangle: true
        )
        var text = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let ptr = text.text, text.text_len > 0 else { return "" }
        let data = Data(bytes: ptr, count: Int(text.text_len))
        return String(data: data, encoding: .utf8)
    }

    /// A3 resolution order: regular local surface first (exactly how
    /// `AutoReplyPoller.tick()` resolves an agent panel — panel UUID via
    /// `AppDelegate.locateSurface` -> `workspace.panels[uuid] as? TerminalPanel`),
    /// falling back to a peer relay-viewer surface keyed by the same UUID
    /// string reinterpreted as the peer wire surfaceID's raw bytes (see
    /// `PeerRelayWorkspaceWindowController.debugRelaySurface`). Must run on
    /// the MainActor — both lookups touch MainActor-only state — so this is
    /// only ever called from inside a `v2MainExec` body.
    private func resolveGridSurface(_ surfaceArg: String) -> TerminalSurface? {
        guard let uuid = UUID(uuidString: surfaceArg) else { return nil }
        if let appDelegate = AppDelegate.shared,
           let located = appDelegate.locateSurface(surfaceId: uuid),
           let workspace = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
           let panel = workspace.panels[uuid] as? TerminalPanel {
            return panel.surface
        }
        let peerSurfaceID = withUnsafeBytes(of: uuid.uuid) { Data($0) }
        return PeerRelayWorkspaceWindowController.debugRelaySurface(forSurfaceID: peerSurfaceID)
    }

    /// Decode an even-length hex string into Data. Returns nil on any
    /// non-hex character or odd length.
    static func dataFromHex(_ hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        func nibble(_ b: UInt8) -> UInt8? {
            switch b {
            case 0x30...0x39: return b - 0x30          // 0-9
            case 0x61...0x66: return b - 0x61 + 10     // a-f
            case 0x41...0x46: return b - 0x41 + 10     // A-F
            default: return nil
            }
        }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    /// Test-only: arm (creating its `PtyTapHub` if needed) and/or query the
    /// Phase P4 attach-time replay decision for a surface — see
    /// `GhosttyPaneSurfaceProvider.debugReplayProbe`. The first call against
    /// a given surface_id wires the real PTY tap callback so subsequent
    /// output on that surface accumulates into the ring buffer; a later
    /// call reports the current buffer-vs-snapshot mode. Uses the DEBUG-only
    /// `GhosttyPaneSurfaceProvider.debugProbeShared` singleton (not
    /// whatever provider `PeerServerHost` uses for real hosting) so the hub
    /// persists across separate socket round-trips. params: `surface_id`.
    /// Returns `{ok: true, mode, bytes, chunks, bytes_text}` or
    /// `{ok: false, error: "unknown_surface"}` — an expected outcome here,
    /// not an RPC-level error, mirroring `v2DebugPeerReadGrid`'s contract.
    func v2DebugPeerReplayProbe(params: [String: Any]) -> V2CallResult {
        guard let surfaceArg = v2String(params, "surface_id"),
              let uuid = UUID(uuidString: surfaceArg) else {
            return .err(code: "invalid_params", message: "Missing/invalid surface_id", data: nil)
        }
        let peerSurfaceID = withUnsafeBytes(of: uuid.uuid) { Data($0) }
        var result: (mode: String, bytes: Int, chunks: Int, text: String)?
        _ = v2MainExec(timeout: 5) {
            result = GhosttyPaneSurfaceProvider.debugProbeShared.debugReplayProbe(surfaceID: peerSurfaceID)
        }
        guard let result else {
            return .ok(["ok": false, "error": "unknown_surface"])
        }
        return .ok([
            "ok": true,
            "mode": result.mode,
            "bytes": result.bytes,
            "chunks": result.chunks,
            "bytes_text": result.text,
        ])
    }

    /// Test-only: fire-and-forget headless remote-pane open (Phase 1
    /// remote pane primitive). With no `sock_path`, brings the in-app
    /// peer server up and loopback-mirrors one of this instance's own
    /// surfaces. The async flow's outcome lands in
    /// `debug.peer.pane_status`'s `last_open_result`, which the test
    /// polls — the socket handler must not block on the attach.
    func v2DebugPeerOpenRemotePane(params: [String: Any]) -> V2CallResult {
        let sockPath = v2String(params, "sock_path")
        let sshTarget = v2String(params, "ssh_target")
        let remoteSockPath = v2String(params, "remote_sock_path")
        let sshPort = (params["ssh_port"] as? NSNumber)?.intValue
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                PeerClientCoordinator.shared.debugOpenRemotePane(
                    sockPath: sockPath, sshTarget: sshTarget, remoteSockPath: remoteSockPath, sshPort: sshPort)
            }
        } else {
            DispatchQueue.main.async {
                PeerClientCoordinator.shared.debugOpenRemotePane(
                    sockPath: sockPath, sshTarget: sshTarget, remoteSockPath: remoteSockPath, sshPort: sshPort)
            }
        }
        return .ok(["ok": true, "started": true])
    }

    /// Test-only: what the retrieval sidebar's "Link to Workspace" does for
    /// remote pane `surface_id` of workspace `workspace_id`: open another
    /// view of its surface in `target_workspace_id`, bound `.linked`, without
    /// taking focus. Returns the new pane's `surface_id`.
    ///
    /// Parsing stays on the socket thread; the link runs on the main actor
    /// and this thread waits for its answer (up to 20 s, the attach is a
    /// network round trip).
    func v2DebugPeerLinkRemotePane(params: [String: Any]) -> V2CallResult {
        guard let sourceID = v2UUID(params, "workspace_id"),
              let panelID = v2UUID(params, "surface_id"),
              let targetID = v2UUID(params, "target_workspace_id")
        else {
            return .err(
                code: "invalid_params",
                message: "Need workspace_id, surface_id and target_workspace_id",
                data: nil
            )
        }
        guard !Thread.isMainThread else {
            return .err(code: "unavailable", message: "Cannot wait for a link on the main thread", data: nil)
        }
        /// `lock` orders the link's finish against the caller's deadline:
        /// whichever takes it first decides whether the pane is kept.
        final class Outcome: @unchecked Sendable {
            let lock = NSLock()
            var found = false
            var finished = false
            var abandoned = false
            var linked: UUID?
            var error: String?
        }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        let link = Task { @MainActor in
            defer { done.signal() }
            let appDelegate = AppDelegate.shared
            guard let source = appDelegate?.tabManagerFor(tabId: sourceID)?.tabs.first(where: { $0.id == sourceID }),
                  let target = appDelegate?.tabManagerFor(tabId: targetID)?.tabs.first(where: { $0.id == targetID }),
                  source.panels[panelID] != nil
            else { return }
            outcome.found = true
            let linked = await source.linkRemotePane(panelID: panelID, to: target, focus: false)
            outcome.lock.lock()
            let abandoned = outcome.abandoned
            if !abandoned {
                outcome.finished = true
                outcome.linked = linked
                if linked == nil { outcome.error = source.retrievalStore.errorMessage }
            }
            outcome.lock.unlock()
            // The caller already answered "timeout": a pane opened after that
            // is one no test knows about, so close it again.
            if abandoned, let linked {
                _ = target.closePanel(linked, force: true)
            }
        }
        if done.wait(timeout: .now() + 20) == .timedOut {
            outcome.lock.lock()
            let finished = outcome.finished
            if !finished { outcome.abandoned = true }
            outcome.lock.unlock()
            if !finished {
                link.cancel()
                return .err(code: "timeout", message: "The link did not finish within 20 s", data: nil)
            }
        }
        guard outcome.found else {
            return .err(code: "not_found", message: "No such workspace or pane", data: nil)
        }
        guard let linked = outcome.linked else {
            return .err(
                code: "link_failed",
                message: outcome.error ?? "The target cannot take a linked pane",
                data: nil
            )
        }
        return .ok(["surface_id": linked.uuidString])
    }

    /// Test-only: save (`ssh_target`, optional `display_name`, `ssh_port`) as
    /// a host profile, as the host editor does, or delete every profile for
    /// that target with `delete: true`. Returns the saved profile's id.
    func v2DebugPeerProfileSet(params: [String: Any]) -> V2CallResult {
        guard let target = v2String(params, "ssh_target"), !target.isEmpty else {
            return .err(code: "invalid_params", message: "Missing ssh_target", data: nil)
        }
        let delete = (params["delete"] as? Bool) ?? false
        let displayName = v2String(params, "display_name") ?? ""
        let port = (params["ssh_port"] as? NSNumber)?.intValue
        // A fixed socket on the target, for a host the test knows exactly
        // (another app's peer socket on the same Mac).
        let remoteSocket = v2String(params, "remote_socket") ?? ""
        guard remoteSocket.isEmpty || remoteSocket.hasPrefix("/") else {
            return .err(code: "invalid_params", message: "remote_socket must be absolute", data: nil)
        }
        let id: UUID? = v2MainSync {
            let store = PeerHostProfileStore.shared
            store.deleteAll(forSSHTarget: target)
            guard !delete else { return nil }
            let profile = PeerHostProfile(
                displayName: displayName, sshTarget: target, remoteSocket: remoteSocket, sshPort: port
            )
            store.upsert(profile)
            return profile.id
        }
        return .ok(["profile_id": id.map { $0.uuidString as Any } ?? NSNull()])
    }

    /// Test-only: what Option+Return in the switcher does to a pane, moving
    /// it into `workspace_id` as a split. It takes the tab-drop path, so a
    /// relay viewer is copied there and every other pane moves.
    func v2DebugSurfaceBringHere(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id"),
              let workspaceId = v2UUID(params, "workspace_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id or workspace_id", data: nil)
        }
        let accepted: Bool? = v2MainSync {
            guard let app = AppDelegate.shared,
                  let located = app.locateSurface(surfaceId: surfaceId),
                  let source = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
                  let destination = app.tabManagerFor(tabId: workspaceId)?.tabs.first(where: { $0.id == workspaceId })
            else { return nil }
            return destination.bringPanelHere(from: source, panelId: surfaceId)
        }
        guard let accepted else {
            return .err(code: "not_found", message: "No surface \(surfaceId) or workspace \(workspaceId)", data: nil)
        }
        return .ok(["accepted": accepted])
    }

    /// Test-only: the banner a new terminal shows when it runs in the app
    /// because the background service could not take it. `action: "state"`
    /// (default) reports it; `"dismiss"` clicks its Dismiss button.
    /// `daemon_owned` says whether the pane shows a background-service shell;
    /// `pty_delivery` how its session reaches Ghostty (relaySocket for the
    /// helper, manualSurface), or null before a session is bound.
    func v2DebugDaemonFallbackBanner(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        let action = v2String(params, "action") ?? "state"
        guard ["state", "dismiss"].contains(action) else {
            return .err(code: "invalid_params", message: "action must be state or dismiss", data: nil)
        }
        let result: [String: Any]? = v2MainSync {
            guard let located = AppDelegate.shared?.locateSurface(surfaceId: surfaceId),
                  let workspace = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
                  let panel = workspace.panels[surfaceId] as? TerminalPanel
            else { return nil }
            let view = panel.hostedView
            let state = view.daemonFallbackBannerState
            let pressed = action == "dismiss" ? view.pressDaemonFallbackDismiss() : false
            return [
                "showing": state != nil,
                "reason_code": state?.code as Any? ?? NSNull(),
                "text": state?.text as Any? ?? NSNull(),
                "daemon_owned": panel.daemonOwnedSurfaceSpec != nil,
                "waiting": view.showsShellWait,
                "tab_badge": workspace.surfaceIdFromPanelId(surfaceId)
                    .flatMap { workspace.bonsplitController.tab($0)?.hostBadge?.label } as Any? ?? NSNull(),
                "pty_delivery": panel.peerPaneSession.map {
                    String(describing: $0.relaySession.ptyDelivery)
                } as Any? ?? NSNull(),
                "pressed": pressed,
            ]
        }
        guard let result else {
            return .err(code: "not_found", message: "No terminal pane \(surfaceId)", data: nil)
        }
        return .ok(result)
    }

    /// Test-only: the relay-pane offer an ssh login put on pane `surface_id`.
    /// `action: "state"` (default) reports whether it shows; `"open"` and
    /// `"dismiss"` click that button, as a person would. Clicking runs the
    /// same flow as the button, including its surface picker.
    func v2DebugSSHRelaySuggestion(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        let action = v2String(params, "action") ?? "state"
        guard ["state", "open", "dismiss"].contains(action) else {
            return .err(code: "invalid_params", message: "action must be state, open or dismiss", data: nil)
        }
        let result: (found: Bool, showing: Bool, pressed: Bool) = v2MainSync {
            guard let located = AppDelegate.shared?.locateSurface(surfaceId: surfaceId),
                  let workspace = located.tabManager.tabs.first(where: { $0.id == located.workspaceId }),
                  let panel = workspace.panels[surfaceId] as? TerminalPanel
            else { return (false, false, false) }
            let view = panel.hostedView
            let showing = view.isShowingSSHRelaySuggestion
            guard action != "state" else { return (true, showing, false) }
            return (true, showing, view.pressSSHRelaySuggestion(open: action == "open"))
        }
        guard result.found else {
            return .err(code: "not_found", message: "No terminal pane \(surfaceId)", data: nil)
        }
        return .ok(["showing": result.showing, "pressed": result.pressed])
    }

    /// Test-only: what the terminal menu's "Detach (Keep Running on Host)"
    /// (`action: "detach"`) and "End Shell on Host…" (`action: "end"`, after
    /// the confirmation) do for the pane `surface_id`. A pane that does not
    /// offer them (local, mirror, keep-alive) is left alone, as the menu
    /// would not show the items. Runs asynchronously; the test observes the
    /// pane list here and the surface on the host.
    func v2DebugPeerEndRemotePane(params: [String: Any]) -> V2CallResult {
        guard let panelId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        let action = v2String(params, "action") ?? "end"
        guard action == "end" || action == "detach" else {
            return .err(code: "invalid_params", message: "action must be end or detach", data: nil)
        }
        let run: @MainActor () -> Void = {
            let coordinator = PeerClientCoordinator.shared
            if action == "detach" {
                coordinator.detachRemotePane(panelId: panelId)
            } else {
                Task { await coordinator.endRemotePaneOnHost(panelId: panelId) }
            }
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { run() }
        } else {
            DispatchQueue.main.async { run() }
        }
        return .ok(["ok": true, "started": true])
    }

    /// Test-only: what the Settings picker does, so a socket test can switch
    /// the shared-size rule and have open relays and hosted panes re-arbitrate.
    /// Test-only: how this Mac answers a viewer's request to add a relay
    /// pane. `accept` writes the Settings toggle; `hide_host` names a saved
    /// host the request handler acts as if it did not have (null shows all).
    func v2DebugPeerAddOriginPaneSettings(params: [String: Any]) -> V2CallResult {
        let hide = params["hide_host"]
        guard hide == nil || hide is NSNull || hide is String else {
            return .err(code: "invalid_params", message: "hide_host must be a host id or null", data: nil)
        }
        let result: [String: Any] = v2MainSync {
            if let accept = params["accept"] as? Bool {
                UserDefaults.standard.set(accept, forKey: PeerFederationSettings.acceptAddedPanesKey)
            }
            if hide != nil {
                MainActor.assumeIsolated { AddOriginPaneHost.debugHiddenHostID = hide as? String }
            }
            return [
                "accept": PeerFederationSettings.acceptsAddedPanes(),
                "hide_host": MainActor.assumeIsolated { AddOriginPaneHost.debugHiddenHostID } as Any? ?? NSNull(),
            ]
        }
        return .ok(result)
    }

    func v2DebugPeerSetSharedSizeRule(params: [String: Any]) -> V2CallResult {
        guard let raw = v2String(params, "rule"), let rule = PeerSharedSizeRule(rawValue: raw) else {
            return .err(
                code: "invalid_params",
                message: "rule must be one of: \(PeerSharedSizeRule.allCases.map(\.rawValue).joined(separator: ", "))",
                data: nil
            )
        }
        v2MainSync {
            UserDefaults.standard.set(rule.rawValue, forKey: PeerFederationSettings.sharedSizeRuleKey)
            NotificationCenter.default.post(name: PeerFederationSettings.sharedSizeRuleDidChange, object: nil)
        }
        return .ok(["rule": rule.rawValue])
    }

    /// Test-only: fire-and-forget headless workspace mirror (2A
    /// snapshot by default; {live: true} for the 2B live mirror). Same
    /// polling contract as open_remote_pane.
    func v2DebugPeerOpenWorkspaceMirror(params: [String: Any]) -> V2CallResult {
        let sockPath = v2String(params, "sock_path")
        let live = (params["live"] as? Bool) ?? false
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                PeerClientCoordinator.shared.debugOpenWorkspaceMirror(sockPath: sockPath, live: live)
            }
        } else {
            DispatchQueue.main.async {
                PeerClientCoordinator.shared.debugOpenWorkspaceMirror(sockPath: sockPath, live: live)
            }
        }
        return .ok(["ok": true, "started": true])
    }

    /// Test-only: live-mirror state snapshot (subscription health, leaf
    /// count, shape hash) for e2e convergence assertions.
    func v2DebugPeerMirrorStatus(params _: [String: Any]) -> V2CallResult {
        var status: [String: Any] = [:]
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                status = PeerClientCoordinator.shared.debugMirrorStatus()
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "mirror status timed out", data: nil)
        }
        return .ok(["ok": true, "status": status])
    }

    /// Test-only: snapshot of remote-pane sessions + host-lease count
    /// for e2e assertions (pane open landed, teardown released lease).
    func v2DebugPeerPaneStatus(params _: [String: Any]) -> V2CallResult {
        var status: [String: Any] = [:]
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                status = PeerClientCoordinator.shared.debugPaneStatus()
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "pane status timed out", data: nil)
        }
        return .ok(["ok": true, "status": status])
    }

    /// Test-only: host-side layout-broadcast diagnostics — how many pushes
    /// removed a leaf, and which leaves the last one named.
    func v2DebugPeerHostStatus(params _: [String: Any]) -> V2CallResult {
        var status: [String: Any] = [:]
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                status = PeerHostCoordinator.shared.debugHostStatus()
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "host status timed out", data: nil)
        }
        return .ok(["ok": true, "status": status])
    }

    /// Test-only: drop the live mirror's layout subscription and nothing else.
    ///
    /// The only way to reach "the mirror resynced while every pane was fine".
    /// Killing the tunnel would take the panes down with it, which is the
    /// opposite of the case under test, and waiting for a real host to flap
    /// is not a test.
    func v2DebugPeerMirrorDropSubscription(params: [String: Any]) -> V2CallResult {
        // Optional: keep the subscription down this long, so a test can change
        // the host layout WHILE it is down and reach the reconnect's own
        // reconcile instead of racing the 2s first-attempt backoff.
        let hold = (params["hold_reconnect_s"] as? NSNumber)?.doubleValue ?? 0
        var dropped = false
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                dropped = PeerClientCoordinator.shared
                    .debugDropMirrorSubscription(holdReconnectSeconds: hold)
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "drop subscription timed out", data: nil)
        }
        guard dropped else {
            return .err(code: "not_found", message: "no live workspace mirror", data: nil)
        }
        return .ok(["ok": true, "dropped": true, "hold_reconnect_s": hold])
    }

    /// Put a daemon pane no daemon has first in a workspace's served layout,
    /// as a host from before #1421 listed one whose shell had ended, or take
    /// it away (no `workspace_id`). Each workspace it enters or leaves pushes
    /// its layout again.
    func v2DebugPeerPhantomDaemonPane(params: [String: Any]) -> V2CallResult {
        let workspaceID = v2UUID(params, "workspace_id")
        let surfaceID = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let ownerSurfaceID = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                let previous = GhosttyPaneSurfaceProvider.debugPhantomDaemonPane?.workspaceID
                GhosttyPaneSurfaceProvider.debugPhantomDaemonPane = workspaceID.map {
                    GhosttyPaneSurfaceProvider.PhantomDaemonPane(
                        workspaceID: $0, surfaceID: surfaceID, sessionOwnerSurfaceID: ownerSurfaceID
                    )
                }
                // The workspace that lost the pane re-announces its layout too,
                // so its subscribers stop seeing it.
                for changed in Set([previous, workspaceID].compactMap { $0 }) {
                    NotificationCenter.default.post(
                        name: .peerWorkspaceLayoutDidChange, object: nil,
                        userInfo: ["workspaceID": changed]
                    )
                }
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "set phantom_daemon_pane timed out", data: nil)
        }
        guard workspaceID != nil else { return .ok(["ok": true, "cleared": true]) }
        return .ok([
            "ok": true,
            "surface_id": surfaceID.base64EncodedString(),
            "session_owner_surface_id": ownerSurfaceID.map { String(format: "%02x", $0) }.joined(),
        ])
    }

    func v2DebugPeerMirrorReconcileAttachDelay(params: [String: Any]) -> V2CallResult {
        let seconds = max(0, (params["seconds"] as? NSNumber)?.doubleValue ?? 0)
        var respawned = false
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                PeerWorkspaceMirrorController.debugReconcileAttachDelaySeconds = seconds
                if (params["respawn_all"] as? Bool) == true {
                    respawned = PeerClientCoordinator.shared.debugRespawnAllMirrorPanes()
                }
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "set attach delay timed out", data: nil)
        }
        return .ok(["ok": true, "seconds": seconds, "respawned": respawned])
    }

    /// Test-only: close one mirror pane's owned host transport while keeping
    /// its panel/helper alive. This drives the production unexpected-EOF
    /// reconnect path rather than the layout-subscription-only path.
    func v2DebugPeerMirrorDropPaneTransport(params: [String: Any]) -> V2CallResult {
        let requested: Data?
        if let encoded = v2String(params, "surface_id") {
            guard let decoded = Data(base64Encoded: encoded) else {
                return .err(
                    code: "invalid_params", message: "surface_id must be base64 encoded",
                    data: nil
                )
            }
            requested = decoded
        } else {
            requested = nil
        }
        let modeName = v2String(params, "mode") ?? PeerWorkspaceMirrorController.DebugPaneTransportDrop.drop.rawValue
        guard let mode = PeerWorkspaceMirrorController.DebugPaneTransportDrop(rawValue: modeName) else {
            return .err(
                code: "invalid_params", message: "mode must be drop or wedge_pump",
                data: nil
            )
        }
        var droppedSurface: String?
        var failure: String?
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                let outcome = PeerClientCoordinator.shared
                    .debugDropMirrorPaneTransport(surfaceID: requested, mode: mode)
                droppedSurface = outcome.surface
                failure = outcome.error
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "drop pane transport timed out", data: nil)
        }
        if let failure {
            return .err(code: "not_found", message: failure, data: nil)
        }
        return .ok(["ok": true, "surface_id": droppedSurface ?? ""])
    }

    /// Test-only: end one mirrored pane's relay without tearing down its pane
    /// session — the state a heartbeat death leaves, and the one in which
    /// `relay_startup_state` still reads `started`.
    ///
    /// `surface_id` is base64, matching `mirror_status`'s `panes[].surface_id`;
    /// omitted, the first mirrored surface in sorted order is used.
    func v2DebugPeerMirrorEndPaneRelay(params: [String: Any]) -> V2CallResult {
        let requested: Data?
        if let encoded = v2String(params, "surface_id") {
            guard let decoded = Data(base64Encoded: encoded) else {
                return .err(code: "invalid_params", message: "surface_id must be base64 encoded", data: nil)
            }
            requested = decoded
        } else {
            requested = nil
        }
        var endedSurface: String?
        var failure: String?
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                let outcome = PeerClientCoordinator.shared
                    .debugEndMirrorPaneRelay(surfaceID: requested)
                endedSurface = outcome.surface
                failure = outcome.error
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "end pane relay timed out", data: nil)
        }
        if let failure {
            return .err(code: "not_found", message: failure, data: nil)
        }
        return .ok(["ok": true, "surface_id": endedSurface ?? ""])
    }

    /// Test-only: tear down one mirrored pane's SESSION while its panel stays
    /// in the tree — what `relayStartupFailure` leaves behind, and the state in
    /// which unmapping alone strands the panel as a ghost tab.
    func v2DebugPeerMirrorTeardownPaneSession(params: [String: Any]) -> V2CallResult {
        let requested: Data?
        if let encoded = v2String(params, "surface_id") {
            guard let decoded = Data(base64Encoded: encoded) else {
                return .err(code: "invalid_params", message: "surface_id must be base64 encoded", data: nil)
            }
            requested = decoded
        } else {
            requested = nil
        }
        var torndownSurface: String?
        var failure: String?
        let ok = v2MainExec(timeout: 5) {
            MainActor.assumeIsolated {
                let outcome = PeerClientCoordinator.shared
                    .debugTeardownMirrorPaneSession(surfaceID: requested)
                torndownSurface = outcome.surface
                failure = outcome.error
            }
        }
        guard ok else {
            return .err(code: "internal_error", message: "teardown pane session timed out", data: nil)
        }
        if let failure {
            return .err(code: "not_found", message: failure, data: nil)
        }
        return .ok(["ok": true, "surface_id": torndownSurface ?? ""])
    }

    /// What a wake does, now and without the network grace: the peer tunnel
    /// sweep. Reports how many pooled tunnels were dead and got replaced, so
    /// an e2e can kill a tunnel, simulate the wake, and assert on the count.
    func v2DebugAppSimulateWake(params: [String: Any]) -> V2CallResult {
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var replaced = -1
        Task { @MainActor in
            defer { semaphore.signal() }
            replaced = await AppDelegate.shared?.debugSimulateWake() ?? -1
        }
        // The sweep joins each restarting tunnel for up to 15s; bound above
        // that so a wedged host still answers instead of hanging the socket.
        guard semaphore.wait(timeout: .now() + 60) == .success else {
            return .err(code: "timeout", message: "wake recovery did not finish within 60s", data: nil)
        }
        return .ok(["ok": true, "replaced": replaced])
    }

    /// Test-only: run the real tunnel spawn against a target that cannot
    /// answer, and report which error came back and how long it took.
    ///
    /// The budget ordering (`sshConnectTimeoutSeconds` below
    /// `forwardSocketDeadlineSeconds`) is a claim about what a dead link
    /// produces: ssh reporting its own reason (`spawnFailed`) rather than
    /// being killed mid-handshake with an empty stderr tail
    /// (`socketNeverAppeared`). A unit test can only pin the two numbers'
    /// order; only spawning real ssh shows which branch that ordering
    /// actually reaches.
    func v2DebugPeerTunnelProbe(params: [String: Any]) -> V2CallResult {
        guard let target = v2String(params, "target"), !target.isEmpty else {
            return .err(code: "invalid_params", message: "target is required", data: nil)
        }
        let remoteSock = v2String(params, "remote_sock")
            ?? "/tmp/term-mesh-probe-\(UUID().uuidString).sock"
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var payload: [String: Any] = [:]
        // Bounded above the tunnel's own deadline so a hung probe still
        // answers instead of wedging the socket command.
        let budget = PeerSSHTunnel.forwardSocketDeadlineSeconds + 20
        let task = Task.detached {
            defer { semaphore.signal() }
            let tunnel = PeerSSHTunnel(sshTarget: target, remoteSockPath: remoteSock)
            let started = Date()
            var kind = "connected"
            var detail = ""
            do {
                try await tunnel.start()
            } catch let error as PeerSSHTunnelError {
                switch error {
                case .spawnFailed(let message): kind = "spawn_failed"; detail = message
                case .socketNeverAppeared(let message):
                    kind = "socket_never_appeared"; detail = message
                case .alreadyRunning: kind = "already_running"
                case .invalidArgument(let message): kind = "invalid_argument"; detail = message
                }
            } catch {
                kind = "other"
                detail = String(describing: error)
            }
            let elapsed = Date().timeIntervalSince(started)
            await tunnel.stop().value
            payload = [
                "ok": true,
                "outcome": kind,
                "detail": detail,
                "elapsed_ms": Int(elapsed * 1000),
                "ssh_connect_timeout_s": PeerSSHTunnel.sshConnectTimeoutSeconds,
                "forward_socket_deadline_s": Int(PeerSSHTunnel.forwardSocketDeadlineSeconds),
            ]
        }
        guard semaphore.wait(timeout: .now() + budget) == .success else {
            task.cancel()
            return .err(code: "internal_error", message: "tunnel probe timed out", data: nil)
        }
        return .ok(payload)
    }

    /// Test-only: exercises the real `PtyDataCoalescer` (Phase P7) with
    /// synthetic, precisely-timed chunk submissions. `pumpByteStream`'s
    /// owning `PeerServerSession` actor is package-internal to PeerProto
    /// (and there is no live 2-node peer session in this test environment
    /// either way), so this drives the exact same production
    /// `PtyDataCoalescer` type `pumpByteStream` uses directly — mirrors
    /// `debug.peer.demux_probe`'s approach of exercising a real PeerProto
    /// type with synthetic input rather than a live session.
    ///
    /// Runs three fixed scenarios, each against a fresh coalescer:
    ///   burst:    5x 100-byte chunks ~1ms apart (all inside the 6ms
    ///             default window) -> expect fewer frames sent than
    ///             chunks submitted (coalescing merged them).
    ///   isolated: 3x 50-byte chunks ~30ms apart (each outside the 6ms
    ///             window, with margin for scheduling jitter) -> expect
    ///             one frame per chunk (leading-edge sends every isolated
    ///             write immediately, no merging).
    ///   capped:   12x 8KB chunks back-to-back (~0.5ms apart, ~96KB
    ///             total -- comfortably over the 64KB default cap within
    ///             a single window) -> expect the byte cap to force a
    ///             flush before the window would otherwise elapse, and no
    ///             single sent frame to exceed the cap.
    /// Returns each scenario's chunk/frame counts + byte totals so the
    /// caller asserts merging occurred where expected (or correctly
    /// didn't for isolated writes).
    func v2DebugPeerCoalesceProbe(params: [String: Any]) -> V2CallResult {
        let box = CoalesceProbeResult()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            box.burst = await Self.runCoalesceScenario(chunkCount: 5, chunkSize: 100, gapNs: 1_000_000)
            box.isolated = await Self.runCoalesceScenario(chunkCount: 3, chunkSize: 50, gapNs: 30_000_000)
            box.capped = await Self.runCoalesceScenario(chunkCount: 12, chunkSize: 8 * 1024, gapNs: 500_000)
            sem.signal()
        }
        if sem.wait(timeout: .now() + 10) == .timedOut {
            return .err(code: "internal_error", message: "coalesce probe timed out", data: nil)
        }
        guard let burst = box.burst, let isolated = box.isolated, let capped = box.capped else {
            return .err(code: "internal_error", message: "coalesce probe produced no result", data: nil)
        }
        func encode(_ r: CoalesceScenarioResult) -> [String: Any] {
            [
                "chunks_submitted": r.chunksSubmitted,
                "frames_sent": r.framesSent,
                "bytes_total": r.bytesTotal,
                "max_frame_bytes": r.maxFrameBytes,
            ]
        }
        return .ok([
            "ok": true,
            "burst": encode(burst),
            "isolated": encode(isolated),
            "capped": encode(capped),
        ])
    }

    /// Submits `chunkCount` synthetic chunks of `chunkSize` bytes to a
    /// fresh `PtyDataCoalescer`, `gapNs` apart, then flushes and reports
    /// how many frames the coalescer actually sent.
    private static func runCoalesceScenario(
        chunkCount: Int,
        chunkSize: Int,
        gapNs: UInt64
    ) async -> CoalesceScenarioResult {
        let counter = CoalesceProbeCounter()
        let coalescer = PtyDataCoalescer { payload, _ in
            counter.record(payload.count)
            return true
        }
        var seq: UInt64 = 0
        for i in 0..<chunkCount {
            let chunk = Data(repeating: UInt8(65 + (i % 26)), count: chunkSize)
            await coalescer.submit(chunk, startSeq: seq)
            seq &+= UInt64(chunk.count)
            if i < chunkCount - 1 {
                try? await Task.sleep(nanoseconds: gapNs)
            }
        }
        await coalescer.flushRemaining()
        return CoalesceScenarioResult(
            chunksSubmitted: chunkCount,
            framesSent: counter.frames,
            bytesTotal: counter.bytes,
            maxFrameBytes: counter.maxFrame
        )
    }

    /// Test-only: proves the P3 capability plumbing works. There is no
    /// live 2-node peer session in this test environment (the same
    /// situation `debug.peer.demux_probe`/`debug.peer.coalesce_probe` are
    /// in), so this reports two things:
    ///   1. `self_advertised` -- this build's `PeerCapability.supported`
    ///      list, i.e. what any real Hello this app sends will contain.
    ///      Guaranteed, side-effect-free.
    ///   2. As a best-effort bonus, `round_trip_*` booleans from a real,
    ///      throwaway `PeerServer` + `PeerSession` handshake completed
    ///      entirely within this process against a temp Unix socket --
    ///      proving the full generate -> wire -> parse -> store path, not
    ///      just that the constant exists. If the throwaway loopback
    ///      can't be set up for any reason, the `round_trip_*` fields are
    ///      simply omitted -- `self_advertised` alone already covers the
    ///      probe's core guarantee (see tests_v2/test_peer_capabilities.py
    ///      for why a real 2-node/2-machine check isn't possible here).
    func v2DebugPeerCapabilitiesProbe(params: [String: Any]) -> V2CallResult {
        let box = CapabilitiesProbeResult()
        box.selfAdvertised = PeerCapability.supported
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            let sockPath = "/tmp/tm-peer-caps-probe-\(UUID().uuidString.prefix(8)).sock"
            defer { try? FileManager.default.removeItem(atPath: sockPath) }
            let provider = StaticSurfaceProvider(surfaces: [])
            let server = PeerServer(socketPath: sockPath, provider: provider)
            do {
                try await server.start()
            } catch {
                sem.signal()
                return
            }
            defer { Task { await server.stop() } }

            let deadline = Date().addingTimeInterval(2)
            while !FileManager.default.fileExists(atPath: sockPath) {
                if Date() > deadline {
                    sem.signal()
                    return
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }

            do {
                let transport = try await UnixSocketTransport.connect(socketPath: sockPath)
                let session = PeerSession(
                    read: { try await transport.read() },
                    write: { try await transport.write($0) }
                )
                let info = try await session.handshake()
                box.roundTripSawPtyDataCoalesce = info.hasHostCapability(PeerCapability.ptyDataCoalesceV1)
                box.roundTripSawReplayRing = info.hasHostCapability(PeerCapability.replayRingV1)
                box.roundTripSawUnknown = info.hasHostCapability("totally.unknown.v1")
                try? await session.sendGoodbye(reason: "capabilities-probe done")
                await transport.close()
            } catch {
                // Best-effort bonus check only -- self_advertised above
                // already covers the probe's core guarantee.
            }
            sem.signal()
        }
        if sem.wait(timeout: .now() + 5) == .timedOut {
            return .err(code: "internal_error", message: "capabilities probe timed out", data: nil)
        }
        var result: [String: Any] = [
            "ok": true,
            "self_advertised": box.selfAdvertised,
        ]
        if let coalesce = box.roundTripSawPtyDataCoalesce {
            result["round_trip_ptydata_coalesce_v1"] = coalesce
        }
        if let replay = box.roundTripSawReplayRing {
            result["round_trip_replay_ring_v1"] = replay
        }
        if let unknown = box.roundTripSawUnknown {
            result["round_trip_unknown_capability"] = unknown
        }
        return .ok(result)
    }

    /// Drive the exact Test Relay transport path against two explicit remote
    /// sockets. This is DEBUG-only and exists for the destructive split-route
    /// E2E: configured can be a listener that drops the handshake while
    /// discovered is an isolated live daemon. The operation is async so socket
    /// dispatch and MainActor remain unblocked; poll the returned id.
    func v2DebugPeerRouteProbe(params: [String: Any]) -> V2CallResult {
        guard let sshTarget = params["ssh_target"] as? String, !sshTarget.isEmpty,
              let configured = params["configured_socket"] as? String, !configured.isEmpty,
              let discovered = params["discovered_socket"] as? String, !discovered.isEmpty
        else {
            return .err(
                code: "invalid_params",
                message: "ssh_target, configured_socket, and discovered_socket are required",
                data: nil
            )
        }
        let operationID = UUID().uuidString
        debugPeerRouteProbeStatus[operationID] = ["state": "running"]
        Task { @MainActor in
            let result = await PeerHostDoctor.testResolvedRoute(
                sshTarget: sshTarget, port: nil, identityFile: nil,
                configuredSocket: configured, discoveredSocket: discovered,
                selectedSocket: configured
            )
            self.debugPeerRouteProbeStatus[operationID] =
                Self.debugPeerRouteProbePayload(result)
        }
        return .ok(["operation_id": operationID])
    }

    func v2DebugPeerRouteProbeStatus(params: [String: Any]) -> V2CallResult {
        guard let operationID = params["operation_id"] as? String,
              let status = debugPeerRouteProbeStatus[operationID] else {
            return .err(code: "not_found", message: "route probe not found", data: nil)
        }
        return .ok(status)
    }

    nonisolated private static func debugPeerRouteProbePayload(
        _ result: PeerHostTestResult
    ) -> [String: Any] {
        switch result {
        case .ok(let details, _):
            return debugPeerRouteDetailsPayload(
                details, state: "succeeded", message: ""
            )
        case .relayFailed(let details, let message):
            return debugPeerRouteDetailsPayload(
                details, state: "failed", message: message
            )
        case .daemonMissing:
            return ["state": "failed", "message": "daemon missing"]
        case .appNotRunning(let details, let installedVersion):
            return debugPeerRouteDetailsPayload(
                details,
                state: "app_not_running",
                message: installedVersion.map { "term-mesh v\($0) is installed but not running" }
                    ?? "term-mesh is installed but not running"
            )
        case .sshFailed(let message):
            return ["state": "failed", "message": message]
        }
    }

    nonisolated private static func debugPeerRouteDetailsPayload(
        _ details: PeerRelayTestDetails, state: String, message: String
    ) -> [String: Any] {
        [
            "state": state,
            "message": message,
            "configured_socket": details.configuredSocket ?? NSNull(),
            "discovered_socket": details.discoveredSocket ?? NSNull(),
            "discovered_verified": details.discoveredVerified ?? NSNull(),
            "connected_socket": details.connectedSocket,
            "connected_verified": details.connectedVerified,
            "session_owner_socket": details.sessionOwnerSocket ?? NSNull(),
            "session_owner_verified": details.sessionOwnerVerified,
            "route_verified": details.routeVerified,
            "ui_summary": PeerHostEditorView.relayRouteSummary(details),
            "ui_discovered": PeerHostEditorView.relayDiscoveredValue(details),
            "ui_warnings": PeerHostEditorView.relayRouteWarnings(details),
        ]
    }

    func v2DebugFlashCount(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        let resp = flashCount(surfaceId)
        guard resp.hasPrefix("OK ") else { return .err(code: "internal_error", message: resp, data: nil) }
        let n = Int(resp.split(separator: " ").last ?? "0") ?? 0
        return .ok(["count": n])
    }

    func v2DebugResetFlashCounts() -> V2CallResult {
        let resp = resetFlashCounts()
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    func v2DebugPanelSnapshot(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        let label = v2String(params, "label") ?? ""
        let args = label.isEmpty ? surfaceId : "\(surfaceId) \(label)"
        let resp = panelSnapshot(args)
        guard resp.hasPrefix("OK ") else { return .err(code: "internal_error", message: resp, data: nil) }
        let payload = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = payload.split(separator: " ", maxSplits: 4).map(String.init)
        guard parts.count == 5 else {
            return .err(code: "internal_error", message: "panel_snapshot parse failed", data: ["payload": payload])
        }
        return .ok([
            "surface_id": parts[0],
            "changed_pixels": Int(parts[1]) ?? -1,
            "width": Int(parts[2]) ?? 0,
            "height": Int(parts[3]) ?? 0,
            "path": parts[4]
        ])
    }

    func v2DebugPanelSnapshotReset(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing surface_id", data: nil)
        }
        let resp = panelSnapshotReset(surfaceId)
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    /// `debug.card_ring.status`: how many card rings are sweeping right now.
    /// For measurement only: `limit` replaces the sweep slot pool, and `fps`
    /// sets the frame rate later sweeps ask for (0 = the display's rate).
    func v2DebugCardRingStatus(params: [String: Any]) -> V2CallResult {
        var newLimit: Int?
        if let raw = params["limit"] {
            guard let value = (raw as? NSNumber)?.intValue, value >= 0 else {
                return .err(code: "invalid_params", message: "limit must be a non-negative integer", data: nil)
            }
            newLimit = value
        }
        var newFrameRate: Float?
        if let raw = params["fps"] {
            guard let value = (raw as? NSNumber)?.floatValue, value >= 0, value <= 240 else {
                return .err(code: "invalid_params", message: "fps must be between 0 and 240", data: nil)
            }
            newFrameRate = value
        }
        var active = 0
        var limit = 0
        var fps: Float = 0
        // Card ring state lives on the main thread; this is a debug call, not a hot path.
        let completed = v2MainExec(timeout: 2) {
            if let newLimit { CardRingView.debugSetLapLimit(newLimit) }
            if let newFrameRate { CardRingView.debugSetLapFrameRate(newFrameRate) }
            active = CardRingView.debugActiveLaps
            limit = CardRingView.debugLapLimit
            fps = CardRingView.debugLapFrameRate
        }
        guard completed else {
            return .err(code: "timeout", message: "main thread did not answer", data: nil)
        }
        return .ok(["active_laps": active, "limit": limit, "fps": fps])
    }

    func v2DebugScreenshot(params: [String: Any]) -> V2CallResult {
        let label = v2String(params, "label") ?? ""
        let resp = captureScreenshot(label, windowIdentifier: v2String(params, "window_identifier"))
        guard resp.hasPrefix("OK ") else {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        let payload = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = payload.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            return .err(code: "internal_error", message: "screenshot parse failed", data: ["payload": payload])
        }
        return .ok([
            "screenshot_id": parts[0],
            "path": parts[1]
        ])
    }
#endif

    struct ReadScreenOptions {
        let surfaceArg: String
        let includeScrollback: Bool
        let lineLimit: Int?
    }

    struct ReadScreenParseError: Error {
        let message: String
    }

    func parseReadScreenArgs(_ args: String) -> Result<ReadScreenOptions, ReadScreenParseError> {
        let tokens = args
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        var surfaceArg: String?
        var includeScrollback = false
        var lineLimit: Int?
        var idx = 0

        while idx < tokens.count {
            let token = tokens[idx]
            switch token {
            case "--scrollback":
                includeScrollback = true
                idx += 1
            case "--lines":
                guard idx + 1 < tokens.count, let parsed = Int(tokens[idx + 1]), parsed > 0 else {
                    return .failure(ReadScreenParseError(message: "ERROR: --lines must be greater than 0"))
                }
                lineLimit = parsed
                includeScrollback = true
                idx += 2
            default:
                guard surfaceArg == nil else {
                    return .failure(ReadScreenParseError(message: "ERROR: Usage: read_screen [id|idx] [--scrollback] [--lines <n>]"))
                }
                surfaceArg = token
                idx += 1
            }
        }

        return .success(
            ReadScreenOptions(
                surfaceArg: surfaceArg ?? "",
                includeScrollback: includeScrollback,
                lineLimit: lineLimit
            )
        )
    }

    func tailTerminalLines(_ text: String, maxLines: Int) -> String {
        guard maxLines > 0 else { return "" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > maxLines else { return text }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    func readTerminalTextBase64(surfaceArg: String, includeScrollback: Bool = false, lineLimit: Int? = nil) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        let trimmedSurfaceArg = surfaceArg.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = "ERROR: No tab selected"
        _ = v2MainExec(timeout: 5) {
            guard let tabId = tabManager.selectedTabId,
                  let tab = tabManager.tabs.first(where: { $0.id == tabId }) else {
                return
            }

            let panelId: UUID?
            if trimmedSurfaceArg.isEmpty {
                panelId = tab.focusedPanelId
            } else {
                panelId = self.resolveSurfaceId(from: trimmedSurfaceArg, tab: tab)
            }

            guard let panelId,
                  let terminalPanel = tab.terminalPanel(for: panelId) else {
                result = "ERROR: Terminal surface not found"
                return
            }

            result = self.readTerminalTextBase64(
                terminalPanel: terminalPanel,
                includeScrollback: includeScrollback,
                lineLimit: lineLimit
            )
        }
        return result
    }

    func readScreenText(_ args: String) -> String {
        let options: ReadScreenOptions
        switch parseReadScreenArgs(args) {
        case .success(let parsed):
            options = parsed
        case .failure(let error):
            return error.message
        }

        let response = self.readTerminalTextBase64(
            surfaceArg: options.surfaceArg,
            includeScrollback: options.includeScrollback,
            lineLimit: options.lineLimit
        )
        guard response.hasPrefix("OK ") else { return response }

        let payload = String(response.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.isEmpty {
            return ""
        }

        guard let data = Data(base64Encoded: payload) else {
            return "ERROR: Failed to decode terminal text"
        }
        return String(decoding: data, as: UTF8.self)
    }

    func helpText() -> String {
        var text = """
        Hierarchy: Workspace (sidebar tab) > Pane (split region) > Surface (nested tab) > Panel (terminal/browser)

        Available commands:
          ping                        - Check if server is running
          auth <password>             - Authenticate this connection (required in password mode)
          list_workspaces             - List all workspaces with IDs
          new_workspace               - Create a new workspace
          select_workspace <id|ref>   - Select workspace by ID or ref (e.g. workspace:1)
          current_workspace           - Get current workspace ID
          close_workspace <id|ref>    - Close workspace by ID or ref (e.g. workspace:1)

        Split & surface commands:
          new_split <direction> [panel]   - Split panel (left/right/up/down)
          drag_surface_to_split <id|idx> <direction> - Move surface into a new split (drag-to-edge)
          new_pane [--type=terminal|browser] [--direction=left|right|up|down] [--url=...]
          new_surface [--type=terminal|browser] [--pane=<pane-id|ref>] [--url=...]
          list_surfaces [workspace]       - List surfaces for workspace (current if omitted)
          list_panes                      - List all panes with IDs
          list_pane_surfaces [--pane=<pane-id|ref>] - List surfaces in pane
          focus_surface <id|ref>          - Focus surface by ID or ref (e.g. surface:1)
          focus_pane <pane-id|ref>        - Focus a pane by ID or ref (e.g. pane:1)
          focus_surface_by_panel <panel_id> - Focus surface by panel ID
          close_surface [id|ref]          - Close surface (collapse split)
          refresh_surfaces                - Force refresh all terminals
          surface_health [workspace]      - Check view health of all surfaces

        Input commands:
          send <text>                     - Send text to current terminal
          send_key <key>                  - Send special key (ctrl-c, ctrl-d, enter, tab, escape)
          send_surface <id|idx> <text>    - Send text to a specific terminal
          send_key_surface <id|idx> <key> - Send special key to a specific terminal
          read_screen [id|idx] [--scrollback] [--lines N] - Read terminal text (plain text)

        Notification commands:
          notify <title>|<subtitle>|<body>   - Notify focused panel
          notify_surface <id|idx> <payload>  - Notify a specific surface
          notify_target <workspace_id> <surface_id> <payload> - Notify by workspace+surface
          list_notifications              - List all notifications
          clear_notifications             - Clear all notifications
          rainbow_banner [keyword]        - Show rainbow banner overlay (keywords: ULTRATHINK, MEGATHINK, IMPORTANT, CRITICAL, RAINBOW)
          set_app_focus <active|inactive|clear> - Override app focus state
          simulate_app_active             - Trigger app active handler
          set_status <key> <value> [--icon=X] [--color=#hex] [--tab=X] - Set a status entry
          clear_status <key> [--tab=X] - Remove a status entry
          list_status [--tab=X]   - List all status entries
          log [--level=X] [--source=X] [--tab=X] -- <message> - Append a log entry
          clear_log [--tab=X]     - Clear log entries
          list_log [--limit=N] [--tab=X] - List log entries
          set_progress <0.0-1.0> [--label=X] [--tab=X] - Set progress bar
          clear_progress [--tab=X] - Clear progress bar
          report_git_branch <branch> [--status=dirty] [--files=N] [--tab=X] [--panel=Y] - Report git branch
          clear_git_branch [--tab=X] [--panel=Y] - Clear git branch
          report_ports <port1> [port2...] [--tab=X] [--panel=Y] - Report listening ports
          report_tty <tty_name> [--tab=X] [--panel=Y] - Register TTY for batched port scanning
          ports_kick [--tab=X] [--panel=Y] - Request batched port scan for panel
          report_pwd <path> [--tab=X] [--panel=Y] - Report current working directory
          report_ssh_auth_sock [<path>] --tab=X --panel=Y [--shell=PID --seq=N] - Report the shell's SSH_AUTH_SOCK (empty clears; older seq from the same shell is ignored)
          clear_ports [--tab=X] [--panel=Y] - Clear listening ports
          sidebar_state [--tab=X] - Dump sidebar metadata
          reset_sidebar [--tab=X] - Clear sidebar metadata

        Browser commands:
          open_browser [url]              - Create browser panel with optional URL
          navigate <panel_id> <url>       - Navigate browser to URL
          browser_back <panel_id>         - Go back in browser history
          browser_forward <panel_id>      - Go forward in browser history
          browser_reload <panel_id>       - Reload browser page
          get_url <panel_id>              - Get current URL of browser panel
          focus_webview <panel_id>        - Move keyboard focus into the WKWebView (for tests)
          is_webview_focused <panel_id>   - Return true/false if WKWebView is first responder

          help                            - Show this help
        """
#if DEBUG
        text += """

          focus_notification <workspace|idx> [surface|idx] - Focus via notification flow
          flash_count <id|idx>            - Read flash count for a panel
          reset_flash_counts              - Reset flash counters
          screenshot [label]              - Capture window screenshot
          set_shortcut <name> <combo|clear> - Set a keyboard shortcut (test-only)
          simulate_shortcut <combo>       - Simulate a keyDown shortcut (test-only)
          simulate_type <text>            - Insert text into the current first responder (test-only)
          simulate_file_drop <id|idx> <path[|path...]> - Simulate dropping file path(s) on terminal (test-only)
          seed_drag_pasteboard_fileurl    - Seed NSDrag pasteboard with public.file-url (test-only)
          seed_drag_pasteboard_tabtransfer - Seed NSDrag pasteboard with tab transfer type (test-only)
          seed_drag_pasteboard_sidebar_reorder - Seed NSDrag pasteboard with sidebar reorder type (test-only)
          seed_drag_pasteboard_types <types> - Seed NSDrag pasteboard with comma/space-separated types (fileurl, tabtransfer, sidebarreorder, or raw UTI)
          clear_drag_pasteboard           - Clear NSDrag pasteboard (test-only)
          drop_hit_test <x 0-1> <y 0-1> - Hit-test file-drop overlay at normalised coords (test-only)
          drag_hit_chain <x 0-1> <y 0-1> - Return hit-view chain at normalised coords (test-only)
          overlay_hit_gate <event|none> - Return true/false if file-drop overlay would capture hit-testing for event type (test-only)
          overlay_drop_gate [external|local] - Return true/false if file-drop overlay would capture drag destination routing (test-only)
          portal_hit_gate <event|none> - Return true/false if terminal portal should pass hit-testing to SwiftUI drag targets (test-only)
          sidebar_overlay_gate [active|inactive] - Return true/false if sidebar outside-drop overlay would capture (test-only)
          terminal_drop_overlay_probe [deferred|direct] - Trigger focused terminal drop-overlay show path and report animation counts (test-only)
          activate_app                    - Bring app + main window to front (test-only)
          is_terminal_focused <id|idx>    - Return true/false if terminal surface is first responder (test-only)
          read_terminal_text [id|idx]     - Read visible terminal text (base64, test-only)
          render_stats [id|idx]           - Read terminal render stats (draw counters, test-only)
          layout_debug                    - Dump bonsplit layout + selected panel bounds (test-only)
          bonsplit_underflow_count        - Count bonsplit arranged-subview underflow events (test-only)
          reset_bonsplit_underflow_count  - Reset bonsplit underflow counter (test-only)
          empty_panel_count               - Count EmptyPanelView appearances (test-only)
          reset_empty_panel_count         - Reset EmptyPanelView appearance count (test-only)
        """
#endif
        return text
    }

#if DEBUG
    func debugShortcutName(for action: KeyboardShortcutSettings.Action) -> String {
        let snakeCase = action.rawValue.replacingOccurrences(
            of: "([a-z0-9])([A-Z])",
            with: "$1_$2",
            options: .regularExpression
        )
        return snakeCase.lowercased()
    }

    func debugShortcutAction(named rawName: String) -> KeyboardShortcutSettings.Action? {
        let normalized = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")

        for action in KeyboardShortcutSettings.Action.allCases {
            let snakeCaseName = debugShortcutName(for: action)
            if normalized == snakeCaseName || normalized == snakeCaseName.replacingOccurrences(of: "_", with: "") {
                return action
            }
        }
        return nil
    }

    func debugShortcutSupportedNames() -> String {
        KeyboardShortcutSettings.Action.allCases
            .map(debugShortcutName(for:))
            .sorted()
            .joined(separator: ", ")
    }

    func setShortcut(_ args: String) -> String {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            return "ERROR: Usage: set_shortcut <name> <combo|clear>"
        }

        let name = parts[0]
        let combo = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)

        guard let action = debugShortcutAction(named: name) else {
            return "ERROR: Unknown shortcut name. Supported: \(debugShortcutSupportedNames())"
        }

        if combo.lowercased() == "clear" || combo.lowercased() == "default" || combo.lowercased() == "reset" {
            UserDefaults.standard.removeObject(forKey: action.defaultsKey)
            return "OK"
        }

        guard let parsed = parseShortcutCombo(combo) else {
            return "ERROR: Invalid combo. Example: cmd+ctrl+h"
        }

        let shortcut = StoredShortcut(
            key: parsed.storedKey,
            command: parsed.modifierFlags.contains(.command),
            shift: parsed.modifierFlags.contains(.shift),
            option: parsed.modifierFlags.contains(.option),
            control: parsed.modifierFlags.contains(.control)
        )
        guard let data = try? JSONEncoder().encode(shortcut) else {
            return "ERROR: Failed to encode shortcut"
        }
        UserDefaults.standard.set(data, forKey: action.defaultsKey)
        return "OK"
    }

	    func simulateShortcut(_ args: String) -> String {
	        let combo = args.trimmingCharacters(in: .whitespacesAndNewlines)
	        guard !combo.isEmpty else {
	            return "ERROR: Usage: simulate_shortcut <combo>"
	        }
	        guard let parsed = parseShortcutCombo(combo) else {
	            return "ERROR: Invalid combo. Example: cmd+ctrl+h"
	        }

	        // Stamp at socket-handler arrival so event.timestamp includes any wait
	        // before the main-thread event dispatch.
	        let requestTimestamp = ProcessInfo.processInfo.systemUptime
	
	        var result = "ERROR: Failed to create event"
	        _ = v2MainExec(timeout: 5) {
	            // Prefer the current active-tab-manager window so shortcut simulation stays
	            // scoped to the intended window even when NSApp.keyWindow is stale.
	            let targetWindow: NSWindow? = {
	                if let activeTabManager = self.tabManager,
	                   let windowId = AppDelegate.shared?.windowId(for: activeTabManager),
	                   let window = AppDelegate.shared?.mainWindow(for: windowId) {
	                    return window
	                }
	                return NSApp.keyWindow
	                    ?? NSApp.mainWindow
	                    ?? NSApp.windows.first(where: { $0.isVisible })
	                    ?? NSApp.windows.first
	            }()
	            if let targetWindow {
	                NSApp.activate(ignoringOtherApps: true)
	                targetWindow.makeKeyAndOrderFront(nil)
	            }
	            let windowNumber = targetWindow?.windowNumber ?? 0
	            guard let keyDownEvent = NSEvent.keyEvent(
	                with: .keyDown,
	                location: .zero,
	                modifierFlags: parsed.modifierFlags,
	                timestamp: requestTimestamp,
	                windowNumber: windowNumber,
	                context: nil,
	                characters: parsed.characters,
	                charactersIgnoringModifiers: parsed.charactersIgnoringModifiers,
	                isARepeat: false,
	                keyCode: parsed.keyCode
	            ) else {
	                result = "ERROR: NSEvent.keyEvent returned nil"
	                return
	            }
	            let keyUpEvent = NSEvent.keyEvent(
	                with: .keyUp,
	                location: .zero,
	                modifierFlags: parsed.modifierFlags,
	                timestamp: requestTimestamp + 0.0001,
	                windowNumber: windowNumber,
	                context: nil,
	                characters: parsed.characters,
	                charactersIgnoringModifiers: parsed.charactersIgnoringModifiers,
	                isARepeat: false,
	                keyCode: parsed.keyCode
	            )
	            // Socket-driven shortcut simulation should reuse the exact same matching logic as the
	            // app-level shortcut monitor (so tests are hermetic), while still falling back to the
	            // normal responder chain for plain typing.
	            PaneCursorJumpDebug.lastSimulatedInput = CACurrentMediaTime()
	            if let delegate = AppDelegate.shared, delegate.debugHandleCustomShortcut(event: keyDownEvent) {
	                result = "OK"
	                return
	            }
	            NSApp.sendEvent(keyDownEvent)
	            if let keyUpEvent {
	                NSApp.sendEvent(keyUpEvent)
	            }
	            result = "OK"
	        }
	        return result
	    }

    func activateApp() -> String {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.unhide(nil)
            let hasMainTerminalWindow = !(AppDelegate.shared?.mainWindowContexts.isEmpty ?? true)
                || NSApp.windows.contains { window in
                    guard let raw = window.identifier?.rawValue else { return false }
                    return raw == "term-mesh.main" || raw.hasPrefix("term-mesh.main.")
                }

            if !hasMainTerminalWindow {
                AppDelegate.shared?.openNewMainWindow(nil)
            }

            if let window = NSApp.mainWindow
                ?? NSApp.keyWindow
                ?? NSApp.windows.first(where: { win in
                    guard let raw = win.identifier?.rawValue else { return false }
                    return raw == "term-mesh.main" || raw.hasPrefix("term-mesh.main.")
                })
                ?? NSApp.windows.first {
                window.makeKeyAndOrderFront(nil)
            }
        }
        return "OK"
    }

    func simulateType(_ args: String) -> String {
        let raw = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return "ERROR: Usage: simulate_type <text>"
        }

        // Socket commands are line-based; allow callers to express control chars with backslash escapes.
        let text = unescapeSocketText(raw)

	        var result = "ERROR: No window"
	        _ = v2MainExec(timeout: 5) {
	            // Like simulate_shortcut, prefer a visible window so debug automation doesn't
	            // fail during key window transitions.
	            guard let window = NSApp.keyWindow
	                ?? NSApp.mainWindow
	                ?? NSApp.windows.first(where: { $0.isVisible })
	                ?? NSApp.windows.first else { return }
	            NSApp.activate(ignoringOtherApps: true)
	            window.makeKeyAndOrderFront(nil)
	            guard let fr = window.firstResponder else {
	                result = "ERROR: No first responder"
	                return
	            }

            if let client = fr as? NSTextInputClient {
                client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                result = "OK"
                return
            }

            // Fall back to the responder chain insertText action.
            fr.insertText(text)
            result = "OK"
        }
        return result
    }


    /// Return the hit-test chain at normalized (0-1) coordinates in the main window's
    /// content area. Used by regression tests to detect root-level drag destinations
    /// shadowing pane-local Bonsplit drop targets.
    func dragHitChain(_ args: String) -> String {
        let parts = args.split(separator: " ").map(String.init)
        guard parts.count == 2,
              let nx = Double(parts[0]), let ny = Double(parts[1]),
              (0...1).contains(nx), (0...1).contains(ny) else {
            return "ERROR: Usage: drag_hit_chain <x 0-1> <y 0-1>"
        }

        var result = "ERROR: No window"
        _ = v2MainExec(timeout: 5) {
            guard let window = self.debugMainTerminalWindow(),
                  let contentView = window.contentView,
                  let themeFrame = contentView.superview else { return }

            let pointInTheme = NSPoint(
                x: contentView.frame.minX + (contentView.bounds.width * nx),
                y: contentView.frame.maxY - (contentView.bounds.height * ny)
            )

            let overlay = objc_getAssociatedObject(window, &fileDropOverlayKey) as? NSView
            if let overlay { overlay.isHidden = true }
            defer { overlay?.isHidden = false }

            guard let hit = themeFrame.hitTest(pointInTheme) else {
                result = "none"
                return
            }

            var chain: [String] = []
            var current: NSView? = hit
            var depth = 0
            while let view = current, depth < 8 {
                chain.append(self.debugDragHitViewDescriptor(view))
                current = view.superview
                depth += 1
            }
            result = chain.joined(separator: "->")
        }
        return result
    }

    func debugDragHitViewDescriptor(_ view: NSView) -> String {
        let className = String(describing: type(of: view))
        let pointer = String(describing: Unmanaged.passUnretained(view).toOpaque())
        let types = view.registeredDraggedTypes
        let renderedTypes: String
        if types.isEmpty {
            renderedTypes = "-"
        } else {
            let raw = types.map(\.rawValue)
            renderedTypes = raw.count <= 4
                ? raw.joined(separator: ",")
                : raw.prefix(4).joined(separator: ",") + ",+\(raw.count - 4)"
        }
        return "\(className)@\(pointer){dragTypes=\(renderedTypes)}"
    }

    func unescapeSocketText(_ input: String) -> String {
        var out = ""
        var escaping = false
        for ch in input {
            if escaping {
                switch ch {
                case "n":
                    out.append("\n")
                case "r":
                    out.append("\r")
                case "t":
                    out.append("\t")
                case "\\":
                    out.append("\\")
                default:
                    out.append("\\")
                    out.append(ch)
                }
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else {
                out.append(ch)
            }
        }
        if escaping {
            out.append("\\")
        }
        return out
    }

    static func responderChainContains(_ start: NSResponder?, target: NSResponder) -> Bool {
        var r = start
        var hops = 0
        while let cur = r, hops < 64 {
            if cur === target { return true }
            r = cur.nextResponder
            hops += 1
        }
        return false
    }

    func isTerminalFocused(_ args: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !panelArg.isEmpty else { return "ERROR: Usage: is_terminal_focused <panel_id|idx>" }

        var result = "false"
        _ = v2MainExec(timeout: 5) {
            guard let tabId = tabManager.selectedTabId,
                  let tab = tabManager.tabs.first(where: { $0.id == tabId }) else {
                result = "false"
                return
            }

            guard let panelId = self.resolveSurfaceId(from: panelArg, tab: tab),
                  let terminalPanel = tab.terminalPanel(for: panelId) else {
                result = "false"
                return
            }
            result = terminalPanel.hostedView.isSurfaceViewFirstResponder() ? "true" : "false"
        }
        return result
    }

    func readTerminalText(_ args: String) -> String {
        self.readTerminalTextBase64(surfaceArg: args)
    }

    struct RenderStatsResponse: Codable {
        let panelId: String
        let metalDrawableCount: Int
        let metalLastDrawableTime: Double
        let presentCount: Int
        let lastPresentTime: Double
        let layerClass: String
        let layerContentsKey: String
        let inWindow: Bool
        let windowIsKey: Bool
        let windowOcclusionVisible: Bool
        let appIsActive: Bool
        let isActive: Bool
        let desiredFocus: Bool
        let isFirstResponder: Bool
        let resizeLayoutCalls: UInt64
        let resizeDrawableCandidates: UInt64
        let resizeDrawableWrites: UInt64
    }

    func renderStats(_ args: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)

        var result = "ERROR: No tab selected"
        _ = v2MainExec(timeout: 5) {
            guard let tabId = tabManager.selectedTabId,
                  let tab = tabManager.tabs.first(where: { $0.id == tabId }) else {
                return
            }

            let panelId: UUID?
            if panelArg.isEmpty {
                panelId = tab.focusedPanelId
            } else {
                panelId = self.resolveSurfaceId(from: panelArg, tab: tab)
            }

            guard let panelId,
                  let terminalPanel = tab.terminalPanel(for: panelId) else {
                result = "ERROR: Terminal surface not found"
                return
            }

            let stats = terminalPanel.hostedView.debugRenderStats()
            let payload = RenderStatsResponse(
                panelId: panelId.uuidString,
                metalDrawableCount: stats.metalDrawableCount,
                metalLastDrawableTime: stats.metalLastDrawableTime,
                presentCount: stats.presentCount,
                lastPresentTime: stats.lastPresentTime,
                layerClass: stats.layerClass,
                layerContentsKey: stats.layerContentsKey,
                inWindow: stats.inWindow,
                windowIsKey: stats.windowIsKey,
                windowOcclusionVisible: stats.windowOcclusionVisible,
                appIsActive: stats.appIsActive,
                isActive: stats.isActive,
                desiredFocus: stats.desiredFocus,
                isFirstResponder: stats.isFirstResponder,
                resizeLayoutCalls: stats.resizeLayoutCalls,
                resizeDrawableCandidates: stats.resizeDrawableCandidates,
                resizeDrawableWrites: stats.resizeDrawableWrites
            )

            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(payload),
                  let json = String(data: data, encoding: .utf8) else {
                result = "ERROR: Failed to encode render_stats"
                return
            }

            result = "OK \(json)"
        }

        return result
    }

    struct ParsedShortcutCombo {
        let storedKey: String
        let keyCode: UInt16
        let modifierFlags: NSEvent.ModifierFlags
        let characters: String
        let charactersIgnoringModifiers: String
    }

    func parseShortcutCombo(_ combo: String) -> ParsedShortcutCombo? {
        let raw = combo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        let parts = raw
            .split(separator: "+")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }

        var flags: NSEvent.ModifierFlags = []
        var keyToken: String?

        for part in parts {
            let lower = part.lowercased()
            switch lower {
            case "cmd", "command", "super":
                flags.insert(.command)
            case "ctrl", "control":
                flags.insert(.control)
            case "opt", "option", "alt":
                flags.insert(.option)
            case "shift":
                flags.insert(.shift)
            default:
                // Treat as the key component.
                if keyToken == nil {
                    keyToken = part
                } else {
                    // Multiple non-modifier tokens is ambiguous.
                    return nil
                }
            }
        }

        guard var keyToken else { return nil }
        keyToken = keyToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyToken.isEmpty else { return nil }

        // Normalize a few named keys.
        let storedKey: String
        let keyCode: UInt16
        let charactersIgnoringModifiers: String

        switch keyToken.lowercased() {
        case "esc", "escape":
            storedKey = "\u{1b}"
            keyCode = UInt16(kVK_Escape)
            charactersIgnoringModifiers = storedKey
        case "left":
            storedKey = "←"
            keyCode = 123
            charactersIgnoringModifiers = storedKey
        case "right":
            storedKey = "→"
            keyCode = 124
            charactersIgnoringModifiers = storedKey
        case "down":
            storedKey = "↓"
            keyCode = 125
            charactersIgnoringModifiers = storedKey
        case "up":
            storedKey = "↑"
            keyCode = 126
            charactersIgnoringModifiers = storedKey
        case "enter", "return":
            storedKey = "\r"
            keyCode = UInt16(kVK_Return)
            charactersIgnoringModifiers = storedKey
        case "backspace", "delete", "del":
            storedKey = "\u{7f}"
            keyCode = UInt16(kVK_Delete)
            charactersIgnoringModifiers = storedKey
        default:
            let key = keyToken.lowercased()
            guard let code = keyCodeForShortcutKey(key) else { return nil }
            storedKey = key
            keyCode = code

            // Replicate a common system behavior: Ctrl+letter yields a control character in
            // charactersIgnoringModifiers (e.g. Ctrl+H => backspace). This is important for
            // testing keyCode fallback matching.
            if flags.contains(.control),
               key.count == 1,
               let scalar = key.unicodeScalars.first,
               scalar.isASCII,
               scalar.value >= 97, scalar.value <= 122 { // a-z
                let upper = scalar.value - 32
                let controlValue = upper - 64 // 'A' => 1
                charactersIgnoringModifiers = String(UnicodeScalar(controlValue)!)
            } else {
                charactersIgnoringModifiers = storedKey
            }
        }

        // For our shortcut matcher, characters aren't important beyond exercising edge cases.
        let chars = charactersIgnoringModifiers

        return ParsedShortcutCombo(
            storedKey: storedKey,
            keyCode: keyCode,
            modifierFlags: flags,
            characters: chars,
            charactersIgnoringModifiers: charactersIgnoringModifiers
        )
    }

    func keyCodeForShortcutKey(_ key: String) -> UInt16? {
        // Matches macOS ANSI key codes for common printable keys and a few named specials.
        switch key {
        case "a": return 0   // kVK_ANSI_A
        case "s": return 1   // kVK_ANSI_S
        case "d": return 2   // kVK_ANSI_D
        case "f": return 3   // kVK_ANSI_F
        case "h": return 4   // kVK_ANSI_H
        case "g": return 5   // kVK_ANSI_G
        case "z": return 6   // kVK_ANSI_Z
        case "x": return 7   // kVK_ANSI_X
        case "c": return 8   // kVK_ANSI_C
        case "v": return 9   // kVK_ANSI_V
        case "b": return 11  // kVK_ANSI_B
        case "q": return 12  // kVK_ANSI_Q
        case "w": return 13  // kVK_ANSI_W
        case "e": return 14  // kVK_ANSI_E
        case "r": return 15  // kVK_ANSI_R
        case "y": return 16  // kVK_ANSI_Y
        case "t": return 17  // kVK_ANSI_T
        case "1": return 18  // kVK_ANSI_1
        case "2": return 19  // kVK_ANSI_2
        case "3": return 20  // kVK_ANSI_3
        case "4": return 21  // kVK_ANSI_4
        case "6": return 22  // kVK_ANSI_6
        case "5": return 23  // kVK_ANSI_5
        case "=": return 24  // kVK_ANSI_Equal
        case "9": return 25  // kVK_ANSI_9
        case "7": return 26  // kVK_ANSI_7
        case "-": return 27  // kVK_ANSI_Minus
        case "8": return 28  // kVK_ANSI_8
        case "0": return 29  // kVK_ANSI_0
        case "]": return 30  // kVK_ANSI_RightBracket
        case "o": return 31  // kVK_ANSI_O
        case "u": return 32  // kVK_ANSI_U
        case "[": return 33  // kVK_ANSI_LeftBracket
        case "i": return 34  // kVK_ANSI_I
        case "p": return 35  // kVK_ANSI_P
        case "l": return 37  // kVK_ANSI_L
        case "j": return 38  // kVK_ANSI_J
        case "'": return 39  // kVK_ANSI_Quote
        case "k": return 40  // kVK_ANSI_K
        case ";": return 41  // kVK_ANSI_Semicolon
        case "\\": return 42 // kVK_ANSI_Backslash
        case ",": return 43  // kVK_ANSI_Comma
        case "/": return 44  // kVK_ANSI_Slash
        case "n": return 45  // kVK_ANSI_N
        case "m": return 46  // kVK_ANSI_M
        case ".": return 47  // kVK_ANSI_Period
        case "`": return 50  // kVK_ANSI_Grave
        default:
            return nil
        }
    }
#endif

    #if !DEBUG
    static func responderChainContains(_ start: NSResponder?, target: NSResponder) -> Bool {
        var responder = start
        var hops = 0
        while let current = responder, hops < 64 {
            if current === target { return true }
            responder = current.nextResponder
            hops += 1
        }
        return false
    }
    #endif

    func listWindows() -> String {
        let summaries = v2MainSync { AppDelegate.shared?.listMainWindowSummaries() } ?? []
        guard !summaries.isEmpty else { return "No windows" }

        let lines = summaries.enumerated().map { idx, item in
            let selected = item.isKeyWindow ? "*" : " "
            let selectedWs = item.selectedWorkspaceId?.uuidString ?? "none"
            return "\(selected) \(idx): \(item.windowId.uuidString) selected_workspace=\(selectedWs) workspaces=\(item.workspaceCount)"
        }
        return lines.joined(separator: "\n")
    }

    func currentWindow() -> String {
        guard let tabManager else { return "ERROR: TabManager not available" }
        guard let windowId = v2ResolveWindowId(tabManager: tabManager) else { return "ERROR: No active window" }
        return windowId.uuidString
    }

    func focusWindow(_ arg: String) -> String {
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let windowId = UUID(uuidString: trimmed) else { return "ERROR: Invalid window id" }

        let ok = v2MainSync { AppDelegate.shared?.focusMainWindow(windowId: windowId) ?? false }
        guard ok else { return "ERROR: Window not found" }

        if let tm = v2MainSync({ AppDelegate.shared?.tabManagerFor(windowId: windowId) }) {
            setActiveTabManager(tm)
        }
        return "OK"
    }

    func newWindow() -> String {
        guard let windowId = v2MainSync({ AppDelegate.shared?.createMainWindow() }) else {
            return "ERROR: Failed to create window"
        }
        if self.socketCommandAllowsInAppFocusMutations(),
           let tm = v2MainSync({ AppDelegate.shared?.tabManagerFor(windowId: windowId) }) {
            setActiveTabManager(tm)
        }
        return "OK \(windowId.uuidString)"
    }

    func closeWindow(_ arg: String) -> String {
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let windowId = UUID(uuidString: trimmed) else { return "ERROR: Invalid window id" }
        let ok = v2MainSync { AppDelegate.shared?.closeMainWindow(windowId: windowId) ?? false }
        return ok ? "OK" : "ERROR: Window not found"
    }

    func moveWorkspaceToWindow(_ args: String) -> String {
        let parts = args.split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return "ERROR: Usage move_workspace_to_window <workspace_id> <window_id>" }
        guard let wsId = UUID(uuidString: parts[0]) else { return "ERROR: Invalid workspace id" }
        guard let windowId = UUID(uuidString: parts[1]) else { return "ERROR: Invalid window id" }

        var ok = false
        let focus = self.socketCommandAllowsInAppFocusMutations()
        v2MainSync {
            guard let srcTM = AppDelegate.shared?.tabManagerFor(tabId: wsId),
                  let dstTM = AppDelegate.shared?.tabManagerFor(windowId: windowId),
                  let ws = srcTM.detachWorkspace(tabId: wsId) else {
                ok = false
                return
            }
            dstTM.attachWorkspace(ws, select: focus)
            if focus {
                _ = AppDelegate.shared?.focusMainWindow(windowId: windowId)
                setActiveTabManager(dstTM)
            }
            ok = true
        }

        return ok ? "OK" : "ERROR: Move failed"
    }

    func listWorkspaces() -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        var result: String = ""
        _ = v2MainExec(timeout: 5) {
            let tabs = tabManager.tabs.map { tab in
                let selected = tab.id == tabManager.selectedTabId ? "*" : " "
                let ref = self.v2EnsureHandleRef(kind: .workspace, uuid: tab.id)
                return "\(selected) \(ref): \(tab.id.uuidString) \(tab.title)"
            }
            result = tabs.joined(separator: "\n")
        }
        return result.isEmpty ? "No workspaces" : result
    }

    func newWorkspace() -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        var newTabId: UUID?
        let focus = self.socketCommandAllowsInAppFocusMutations()
        #if DEBUG
        let startedAt = ProcessInfo.processInfo.systemUptime
        #endif
        _ = v2MainExec(timeout: 5) {
            let workspace = tabManager.addTab(select: focus)
            newTabId = workspace.id
        }
        #if DEBUG
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0
        dlog(
            "socket.new_workspace focus=\(focus ? 1 : 0) ms=\(String(format: "%.2f", elapsedMs)) main=\(Thread.isMainThread ? 1 : 0)"
        )
        #endif
        return "OK \(newTabId?.uuidString ?? "unknown")"
    }

    func newSplit(_ args: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        guard !parts.isEmpty else {
            return "ERROR: Invalid direction. Use left, right, up, or down."
        }

        let directionArg = parts[0]
        let panelArg = parts.count > 1 ? parts[1] : ""

        guard let direction = parseSplitDirection(directionArg) else {
            return "ERROR: Invalid direction. Use left, right, up, or down."
        }

        var result = "ERROR: Failed to create split"
        _ = v2MainExec(timeout: 5) {
            guard let tabId = tabManager.selectedTabId,
                  let tab = tabManager.tabs.first(where: { $0.id == tabId }) else {
                return
            }

            // If panel arg provided, resolve it; otherwise use focused panel
            let surfaceId: UUID?
            if !panelArg.isEmpty {
                surfaceId = self.resolveSurfaceId(from: panelArg, tab: tab)
                if surfaceId == nil {
                    result = "ERROR: Panel not found"
                    return
                }
            } else {
                surfaceId = tab.focusedPanelId
            }

            guard let targetSurface = surfaceId else {
                result = "ERROR: No surface to split"
                return
            }

            if let newPanelId = DaemonOwnedPanes.terminalSplit(
                in: tab,
                from: targetSurface,
                orientation: direction.orientation,
                insertFirst: direction.insertFirst,
                focus: self.socketCommandAllowsInAppFocusMutations()
            )?.id {
                result = "OK \(newPanelId.uuidString)"
            }
        }
        return result
    }

    func listSurfaces(_ tabArg: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }
        var result = ""
        _ = v2MainExec(timeout: 5) {
            guard let tab = self.resolveTab(from: tabArg, tabManager: tabManager) else {
                result = "ERROR: Tab not found"
                return
            }
            let panels = self.orderedPanels(in: tab)
            let focusedId = tab.focusedPanelId
            let lines = panels.map { panel in
                let selected = panel.id == focusedId ? "*" : " "
                let ref = self.v2EnsureHandleRef(kind: .surface, uuid: panel.id)
                return "\(selected) \(ref): \(panel.id.uuidString)"
            }
            result = lines.isEmpty ? "No surfaces" : lines.joined(separator: "\n")
        }
        return result
    }

    func focusSurface(_ arg: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Missing panel id or index" }

        var success = false
        _ = v2MainExec(timeout: 5) {
            guard let tabId = tabManager.selectedTabId,
                  let tab = tabManager.tabs.first(where: { $0.id == tabId }) else {
                return
            }

            if let uuid = UUID(uuidString: trimmed),
               tab.panels[uuid] != nil {
                guard tab.surfaceIdFromPanelId(uuid) != nil else { return }
                tabManager.focusSurface(tabId: tab.id, surfaceId: uuid)
                success = true
                return
            }

            if let uuid = self.v2ResolveHandleRef(trimmed),
               tab.panels[uuid] != nil {
                guard tab.surfaceIdFromPanelId(uuid) != nil else { return }
                tabManager.focusSurface(tabId: tab.id, surfaceId: uuid)
                success = true
            }
        }

        return success ? "OK" : "ERROR: Panel not found"
    }

    func notifyCurrent(_ args: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        var result = "OK"
        _ = v2MainExec(timeout: 5) {
            guard let tabId = tabManager.selectedTabId else {
                result = "ERROR: No tab selected"
                return
            }
            let surfaceId = tabManager.focusedSurfaceId(for: tabId)
            let (title, subtitle, body) = self.parseNotificationPayload(args)
            self.notifications.addNotification(
                tabId: tabId,
                surfaceId: surfaceId,
                title: title,
                subtitle: subtitle,
                body: body
            )
        }
        return result
    }

    func notifySurface(_ args: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Missing surface id or index" }

        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        let surfaceArg = parts[0]
        let payload = parts.count > 1 ? parts[1] : ""

        var result = "OK"
        _ = v2MainExec(timeout: 5) {
            guard let tabId = tabManager.selectedTabId,
                  let tab = tabManager.tabs.first(where: { $0.id == tabId }) else {
                result = "ERROR: No tab selected"
                return
            }
            guard let surfaceId = self.resolveSurfaceId(from: surfaceArg, tab: tab) else {
                result = "ERROR: Surface not found"
                return
            }
            let (title, subtitle, body) = self.parseNotificationPayload(payload)
            self.notifications.addNotification(
                tabId: tabId,
                surfaceId: surfaceId,
                title: title,
                subtitle: subtitle,
                body: body
            )
        }
        return result
    }

    func notifyTarget(_ args: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Usage: notify_target <workspace_id> <surface_id> <title>|<subtitle>|<body>" }

        let parts = trimmed.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return "ERROR: Usage: notify_target <workspace_id> <surface_id> <title>|<subtitle>|<body>" }

        let tabArg = parts[0]
        let panelArg = parts[1]
        let payload = parts.count > 2 ? parts[2] : ""

        var result = "OK"
        _ = v2MainExec(timeout: 5) {
            guard let tab = self.resolveTab(from: tabArg, tabManager: tabManager) else {
                result = "ERROR: Tab not found"
                return
            }
            guard let panelId = UUID(uuidString: panelArg),
                  tab.panels[panelId] != nil else {
                result = "ERROR: Panel not found"
                return
            }
            let (title, subtitle, body) = self.parseNotificationPayload(payload)
            self.notifications.addNotification(
                tabId: tab.id,
                surfaceId: panelId,
                title: title,
                subtitle: subtitle,
                body: body
            )
        }
        return result
    }

    func triggerRainbowBanner(_ args: String) -> String {
        let keywords = ["ULTRATHINK", "MEGATHINK", "IMPORTANT", "CRITICAL", "RAINBOW"]
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        // If a specific keyword is passed, use it; otherwise default to "RAINBOW".
        let keyword = trimmed.isEmpty ? "RAINBOW" : trimmed.uppercased()
        let display = keywords.first(where: { keyword.contains($0) }) ?? keyword
        DispatchQueue.main.async {
            RainbowBannerStore.shared.trigger(keyword: display)
        }
        return "OK"
    }

    func listNotifications() -> String {
        var result = ""
        _ = v2MainExec(timeout: 5) {
            let lines = self.notifications.notifications.enumerated().map { index, notification in
                let surfaceText = notification.surfaceId?.uuidString ?? "none"
                let readText = notification.isRead ? "read" : "unread"
                return "\(index):\(notification.id.uuidString)|\(notification.tabId.uuidString)|\(surfaceText)|\(readText)|\(notification.title)|\(notification.subtitle)|\(notification.body)"
            }
            result = lines.joined(separator: "\n")
        }
        return result.isEmpty ? "No notifications" : result
    }

    func clearNotifications() -> String {
        DispatchQueue.main.async {
            self.notifications.clearAll()
        }
        return "OK"
    }

    func setAppFocusOverride(_ arg: String) -> String {
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch trimmed {
        case "active", "1", "true":
            AppFocusState.overrideIsFocused = true
            return "OK"
        case "inactive", "0", "false":
            AppFocusState.overrideIsFocused = false
            return "OK"
        case "clear", "none", "":
            AppFocusState.overrideIsFocused = nil
            return "OK"
        default:
            return "ERROR: Expected active, inactive, or clear"
        }
    }

    func simulateAppDidBecomeActive() -> String {
        DispatchQueue.main.async {
            AppDelegate.shared?.applicationDidBecomeActive(
                Notification(name: NSApplication.didBecomeActiveNotification)
            )
        }
        return "OK"
    }

#if DEBUG
    func focusFromNotification(_ args: String) -> String {
        guard let tabManager else { return "ERROR: TabManager not available" }
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        let tabArg = parts.first ?? ""
        let surfaceArg = parts.count > 1 ? parts[1] : ""

        var result = "OK"
        _ = v2MainExec(timeout: 5) {
            guard let tab = self.resolveTab(from: tabArg, tabManager: tabManager) else {
                result = "ERROR: Tab not found"
                return
            }
            let surfaceId = surfaceArg.isEmpty ? nil : self.resolveSurfaceId(from: surfaceArg, tab: tab)
            if !surfaceArg.isEmpty && surfaceId == nil {
                result = "ERROR: Surface not found"
                return
            }
            tabManager.focusTabFromNotification(tab.id, surfaceId: surfaceId)
        }
        return result
    }

    func flashCount(_ args: String) -> String {
        guard let tabManager else { return "ERROR: TabManager not available" }
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Missing surface id or index" }

        var result = "ERROR: Surface not found"
        _ = v2MainExec(timeout: 5) {
            guard let tabId = tabManager.selectedTabId,
                  let tab = tabManager.tabs.first(where: { $0.id == tabId }) else {
                result = "ERROR: No tab selected"
                return
            }
            guard let surfaceId = self.resolveSurfaceId(from: trimmed, tab: tab) else {
                result = "ERROR: Surface not found"
                return
            }
            let count = GhosttySurfaceScrollView.flashCount(for: surfaceId)
            result = "OK \(count)"
        }
        return result
    }

    func resetFlashCounts() -> String {
        DispatchQueue.main.async {
            GhosttySurfaceScrollView.resetFlashCounts()
        }
        return "OK"
    }

#endif

    func parseSplitDirection(_ value: String) -> SplitDirection? {
        switch value.lowercased() {
        case "left", "l":
            return .left
        case "right", "r":
            return .right
        case "up", "u":
            return .up
        case "down", "d":
            return .down
        default:
            return nil
        }
    }

    func resolveTab(from arg: String, tabManager: TabManager) -> Tab? {
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard let selected = tabManager.selectedTabId else { return nil }
            return tabManager.tabs.first(where: { $0.id == selected })
        }

        if let uuid = UUID(uuidString: trimmed) {
            return tabManager.tabs.first(where: { $0.id == uuid })
        }

        if let uuid = self.v2ResolveHandleRef(trimmed) {
            return tabManager.tabs.first(where: { $0.id == uuid })
        }

        return nil
    }

    func orderedPanels(in tab: Workspace) -> [any Panel] {
        // Use bonsplit's tab ordering as the source of truth. This avoids relying on
        // Dictionary iteration order, and prevents indexing into panels that aren't
        // actually present in bonsplit anymore.
        let orderedTabIds = tab.bonsplitController.allTabIds
        var result: [any Panel] = []
        var seen = Set<UUID>()

        for tabId in orderedTabIds {
            guard let panelId = tab.panelIdFromSurfaceId(tabId),
                  let panel = tab.panels[panelId] else { continue }
            result.append(panel)
            seen.insert(panelId)
        }

        // Defensive: include any orphaned panels in a stable order at the end.
        let orphans = tab.panels.values
            .filter { !seen.contains($0.id) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        result.append(contentsOf: orphans)

        return result
    }

    func resolveTerminalPanel(from arg: String, tabManager: TabManager) -> TerminalPanel? {
        guard let tabId = tabManager.selectedTabId,
              let tab = tabManager.tabs.first(where: { $0.id == tabId }) else {
            return nil
        }

        if let uuid = UUID(uuidString: arg) {
            return tab.terminalPanel(for: uuid)
        }

        if let uuid = self.v2ResolveHandleRef(arg) {
            return tab.terminalPanel(for: uuid)
        }

        return nil
    }

    func resolveTerminalSurface(from arg: String, tabManager: TabManager, waitUpTo timeout: TimeInterval = 0.6) -> ghostty_surface_t? {
        guard let terminalPanel = resolveTerminalPanel(from: arg, tabManager: tabManager) else { return nil }
        return waitForTerminalSurface(terminalPanel, waitUpTo: timeout)
    }

    func waitForTerminalSurface(_ terminalPanel: TerminalPanel, waitUpTo timeout: TimeInterval = 0.6) -> ghostty_surface_t? {
        if let surface = terminalPanel.surface.surface { return surface }

        // This can be transient during bonsplit tree restructuring when the SwiftUI
        // view is temporarily detached and then reattached (surface creation is
        // gated on view/window/bounds). Pump the runloop briefly to allow pending
        // attach retries to execute.
        let deadline = Date().addingTimeInterval(timeout)
        while terminalPanel.surface.surface == nil && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }

        return terminalPanel.surface.surface
    }

    func resolveSurface(from arg: String, tabManager: TabManager) -> ghostty_surface_t? {
        // Backwards compatibility: resolve a terminal surface by panel UUID or a stable index.
        // Use a slightly longer wait to reduce flakiness during bonsplit/layout restructures.
        return resolveTerminalSurface(from: arg, tabManager: tabManager, waitUpTo: 2.0)
    }

    func resolveSurfaceId(from arg: String, tab: Workspace) -> UUID? {
        if let uuid = UUID(uuidString: arg), tab.panels[uuid] != nil {
            return uuid
        }

        if let uuid = self.v2ResolveHandleRef(arg), tab.panels[uuid] != nil {
            return uuid
        }

        return nil
    }

    func parseNotificationPayload(_ args: String) -> (String, String, String) {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("Notification", "", "") }
        let parts = trimmed.split(separator: "|", maxSplits: 2).map(String.init)
        let title = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = parts.count > 2 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let body = parts.count > 2
            ? parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
            : (parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "")
        return (title.isEmpty ? "Notification" : title, subtitle, body)
    }

    func closeWorkspace(_ tabId: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }
        let uuid: UUID
        if let directUUID = UUID(uuidString: tabId) {
            uuid = directUUID
        } else if let refUUID = self.v2ResolveHandleRef(tabId) {
            uuid = refUUID
        } else {
            return "ERROR: Invalid tab ID or ref"
        }

        var success = false
        _ = v2MainExec(timeout: 5) {
            if let tab = tabManager.tabs.first(where: { $0.id == uuid }) {
                tabManager.closeTab(tab)
                success = true
            }
        }
        return success ? "OK" : "ERROR: Tab not found"
    }

    func selectWorkspace(_ arg: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        var success = false
        _ = v2MainExec(timeout: 5) {
            // Try as UUID first
            if let uuid = UUID(uuidString: arg) {
                if let tab = tabManager.tabs.first(where: { $0.id == uuid }) {
                    tabManager.selectTab(tab)
                    success = true
                }
            }
            // Try as short ref (e.g. workspace:1)
            else if let uuid = self.v2ResolveHandleRef(arg),
                    let tab = tabManager.tabs.first(where: { $0.id == uuid }) {
                tabManager.selectTab(tab)
                success = true
            }
        }
        return success ? "OK" : "ERROR: Tab not found"
    }

    func currentWorkspace() -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        var result: String = ""
        _ = v2MainExec(timeout: 5) {
            if let id = tabManager.selectedTabId {
                result = id.uuidString
            }
        }
        return result.isEmpty ? "ERROR: No tab selected" : result
    }


}

extension TerminalController {
    /// Show this machine's daemon-held sessions now, rather than waiting for
    /// whatever would have triggered it. Exists so the behaviour can be driven
    /// and observed without a project and a second machine.
    ///
    /// Reports that it started, not how many it opened. Waiting for the count
    /// would mean blocking the main actor on work that needs the main actor —
    /// which this did, deadlocked for its whole timeout, and then answered
    /// `opened: 0` while the panes it had opened were appearing on screen. The
    /// count lands in the log; a probe that lies is worse than one that says
    /// less.
    func v2DebugSessionHostReconcile() -> V2CallResult {
        Task { @MainActor in
            await SessionHostPanes.reconcile()
        }
        return .ok(["started": true])
    }

#if DEBUG
    @MainActor
    func v2DebugPeerNativePorts(params: [String: Any]) -> V2CallResult {
        guard ProcessInfo.processInfo.environment["TERMMESH_UI_TEST_MODE"] == "1" else {
            return .err(code: "forbidden", message: "UI test mode is not enabled", data: nil)
        }
        guard let action = v2String(params, "action") else {
            return .err(code: "invalid_params", message: "Missing action", data: nil)
        }

        switch action {
        case "open":
            guard debugNativePortsRelayController == nil,
                  let peerPath = v2String(params, "host_sock_path"),
                  peerPath == ProcessInfo.processInfo.environment["TERMMESH_PEER_SERVER_PATH"],
                  peerPath != socketPath,
                  let target = v2String(params, "ssh_target"),
                  target == "localhost" || target == "127.0.0.1",
                  let workspaceID = v2UUID(params, "workspace_id") else {
                return .err(
                    code: "invalid_params",
                    message: "Expected the staged GUI peer socket, localhost SSH, and workspace_id",
                    data: nil
                )
            }
            debugNativePortsRelayStatus = ["state": "opening"]
            Task { @MainActor [weak self] in
                guard let self else { return }
                let tunnel = PeerSSHTunnel(sshTarget: target, remoteSockPath: peerPath)
                do {
                    try await tunnel.start()
                    let probe = try await PeerRelaySession.connect(hostSockPath: tunnel.localSockPath)
                    let workspaces: [Termmesh_Peer_V1_Workspace]
                    do {
                        workspaces = try await probe.session.listWorkspaces()
                    } catch {
                        await probe.cancel()
                        throw error
                    }
                    await probe.cancel()
                    let workspaceIDData = withUnsafeBytes(of: workspaceID.uuid) { Data($0) }
                    guard let workspace = workspaces.first(where: { $0.workspaceID == workspaceIDData }) else {
                        await tunnel.stop().value
                        self.debugNativePortsRelayStatus = ["state": "error", "message": "Fixture workspace was not listed by the GUI peer"]
                        return
                    }
                    let controller = PeerRelayWorkspaceWindowController(
                        hostSockPath: tunnel.localSockPath,
                        workspace: workspace,
                        hostDisplayName: "mac-sub native Ports fixture"
                    )
                    controller.attachTunnel(tunnel)
                    self.debugNativePortsRelayController = controller
                    controller.onClose = { [weak self, weak controller] in
                        guard let self, self.debugNativePortsRelayController === controller else { return }
                        self.debugNativePortsRelayController = nil
                        self.debugNativePortsRelayStatus = ["state": "closed"]
                    }
                    controller.debugShowWithoutActivation()
                    self.debugNativePortsRelayStatus = [
                        "state": "open",
                        "workspace_id": workspaceID.uuidString,
                        "host_sock_path": peerPath,
                        "ssh_target": target,
                    ]
                } catch {
                    await tunnel.stop().value
                    self.debugNativePortsRelayStatus = ["state": "error", "message": String(describing: error)]
                }
            }
            return .ok(["started": true])

        case "status":
            var result = debugNativePortsRelayStatus
            if let surfaceID = v2String(params, "surface_id"),
               let controller = debugNativePortsRelayController,
               let state = controller.debugNativePortsState(surfaceID: surfaceID) {
                result["pane"] = state
            }
            return .ok(result)

        case "focus":
            guard let surfaceID = v2String(params, "surface_id"),
                  let controller = debugNativePortsRelayController,
                  controller.debugNativePortsFocus(surfaceID: surfaceID) else {
                return .err(code: "unavailable", message: "Exact relay pane is unavailable", data: nil)
            }
            return .ok(["focused": true])

        case "click":
            guard let surfaceID = v2String(params, "surface_id"),
                  let controller = debugNativePortsRelayController,
                  controller.debugNativePortsClick(surfaceID: surfaceID) else {
                return .err(code: "unavailable", message: "Single-port relay button is unavailable", data: nil)
            }
            return .ok(["clicked": true])

        case "open_http":
            guard let surfaceID = v2String(params, "surface_id"),
                  let controller = debugNativePortsRelayController,
                  let result = controller.debugNativePortsOpenHTTP(surfaceID: surfaceID) else {
                return .err(code: "unavailable", message: "Ready HTTP menu item is unavailable", data: nil)
            }
            return .ok(result)

        case "close":
            guard let controller = debugNativePortsRelayController else {
                return .ok(["closed": true])
            }
            controller.window?.performClose(nil)
            debugNativePortsRelayController = nil
            debugNativePortsRelayStatus = ["state": "closed"]
            return .ok(["closed": true])

        default:
            return .err(code: "invalid_params", message: "action must be open, status, click, open_http, or close", data: nil)
        }
    }
    /// Drives the review board's workspace team switch for E2E tests. It runs
    /// the same model calls as the switch and its confirmation sheet; with no
    /// `members` it adopts the sheet's default selection.
    /// Drives the Send Task sheet: `present` opens it as the palette command
    /// does, `fill` sets its fields, `submit` presses Send (past an overlap
    /// warning; `fill`'s `send_delay_ms` holds each request in flight that
    /// long), `cancel` presses Cancel, `close` presses the Cancel alert's
    /// Close, and `state` reports what it shows and
    /// what the last send did.
    func v2DebugSendTaskSheet(params: [String: Any]) -> V2CallResult {
        guard let workspaceId = v2UUID(params, "workspace_id"),
              let action = v2String(params, "action"),
              ["present", "fill", "submit", "cancel", "close", "state"].contains(action) else {
            return .err(code: "invalid_params", message: "workspace_id and action (present, fill, submit, cancel, close, state) are required", data: nil)
        }
        var result: V2CallResult = .err(code: "not_found", message: "Workspace not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            switch action {
            case "present":
                guard TeamOrchestrator.shared.sendTaskDraft(workspaceId: workspaceId) != nil else {
                    result = .err(code: "switch_off", message: "The workspace's team switch is off", data: nil)
                    return
                }
                SendTaskSheet.request(workspaceId: workspaceId)
                result = .ok(["workspace_id": workspaceId.uuidString, "requested": "present"])
            case "fill", "submit", "cancel", "close":
                var info: [AnyHashable: Any] = ["action": action, "workspace_id": workspaceId]
                for key in ["task", "owned_files"] { if let value = params[key] as? String { info[key] = value } }
                if let delay = params["send_delay_ms"] as? NSNumber { info["send_delay_ms"] = delay.doubleValue }
                if let names = params["recipients"] as? [String] { info["recipients"] = names }
                NotificationCenter.default.post(name: .debugSendTaskSheet, object: nil, userInfo: info)
                result = .ok(["workspace_id": workspaceId.uuidString, "requested": action])
            default:
                let outcomes = SendTaskSheetDebugState.outcomes?.map { outcome -> [String: Any] in
                    ["name": outcome.name, "task_id": outcome.taskId ?? NSNull(), "error": outcome.error ?? NSNull()]
                }
                let sheetWindow = NSApp.windows.first { $0.identifier?.rawValue == SendTaskSheet.windowIdentifier }
                result = .ok([
                    "workspace_id": workspaceId.uuidString,
                    "presented": SendTaskSheetDebugState.presentedWorkspaceId == workspaceId,
                    "sheet_window_visible": sheetWindow?.isVisible ?? false,
                    "conflicts": SendTaskSheetDebugState.conflicts.map {
                        ["task_id": $0.taskId, "assignee": $0.assignee, "paths": $0.paths] as [String: Any]
                    },
                    "outcomes": outcomes ?? NSNull(),
                    "close_confirmation": SendTaskSheetDebugState.closeConfirmation.map {
                        ["sent": $0.sent, "in_flight": $0.inFlight] as [String: Any]
                    } ?? NSNull(),
                    "failures_shown": SendTaskSheetDebugState.failuresShown,
                ])
            }
        }
        return result
    }

    func v2DebugWorkspaceTeamSwitch(params: [String: Any]) -> V2CallResult {
        guard let workspaceId = v2UUID(params, "workspace_id"),
              let action = v2String(params, "action"),
              ["on", "off", "state", "present_sheet"].contains(action) else {
            return .err(code: "invalid_params", message: "workspace_id and action (on, off, state, present_sheet) are required", data: nil)
        }
        let explicitMembers = params["members"] != nil
            ? TeamOrchestrator.parseAdoptPanelsRequest([
                "workspace_id": workspaceId.uuidString,
                "leader_panel_id": (params["leader_panel_id"] as? String) ?? UUID().uuidString,
                "members": params["members"] ?? [],
            ])
            : nil
        if case .failure(let error)? = explicitMembers {
            return .err(code: error.code, message: error.description, data: nil)
        }
        let leaderOverride = v2UUID(params, "leader_panel_id")
        let force = (params["force"] as? Bool) ?? false

        var result: V2CallResult = .err(code: "not_found", message: "Workspace not found", data: nil)
        _ = v2MainExec(timeout: 5) {
            let orchestrator = TeamOrchestrator.shared
            guard let tabManager = AppDelegate.shared?.tabManagerFor(tabId: workspaceId),
                  let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else { return }
            switch action {
            case "present_sheet":
                NotificationCenter.default.post(name: .debugWorkspaceTeamSwitchPresentSheet, object: workspaceId)
                result = .ok(["workspace_id": workspaceId.uuidString, "requested": "present_sheet"])
            case "on":
                var request: TeamOrchestrator.AdoptPanelsRequest?
                if case .success(let parsed)? = explicitMembers {
                    request = parsed
                } else {
                    var draft = WorkspaceTeamAdoptDraft(workspace: workspace)
                    if let leaderOverride { draft.leaderPanelId = leaderOverride }
                    request = draft.request
                    if request == nil {
                        result = .err(code: "invalid_params", message: draft.validationError ?? "no request", data: nil)
                        return
                    }
                }
                guard let request else { return }
                switch orchestrator.enableWorkspaceTeam(request, tabManager: tabManager) {
                case .success:
                    result = .ok(Self.workspaceTeamSwitchPayload(workspaceId: workspaceId))
                case .failure(let error):
                    result = .err(code: error.code, message: error.description, data: nil)
                }
            case "off":
                let teamName = TeamOrchestrator.workspaceTeamName(for: workspaceId)
                let unfinished = orchestrator.unfinishedTaskCount(teamName: teamName)
                if unfinished > 0, !force {
                    result = .err(code: "unfinished_tasks", message: "\(unfinished) task(s) are not finished", data: ["unfinished": unfinished])
                    return
                }
                switch orchestrator.releaseWorkspaceTeam(workspaceId: workspaceId) {
                case .success:
                    result = .ok(Self.workspaceTeamSwitchPayload(workspaceId: workspaceId))
                case .failure:
                    result = .err(code: "not_found", message: "No switch team in this workspace", data: nil)
                }
            default:
                orchestrator.refreshWorkspaceTeamSwitches()
                result = .ok(Self.workspaceTeamSwitchPayload(workspaceId: workspaceId))
            }
        }
        return result
    }

    @MainActor
    private static func workspaceTeamSwitchPayload(workspaceId: UUID) -> [String: Any] {
        let orchestrator = TeamOrchestrator.shared
        let teamName = TeamOrchestrator.workspaceTeamName(for: workspaceId)
        var payload: [String: Any] = ["workspace_id": workspaceId.uuidString, "team_name": teamName]
        switch orchestrator.workspaceTeamSwitchState(workspaceId: workspaceId) {
        case .off:
            payload["state"] = "off"
        case .on:
            payload["state"] = "on"
        case .otherTeam(let name):
            payload["state"] = "other_team"
            payload["other_team"] = name
        }
        if let team = orchestrator.teams[teamName] {
            payload["leader_panel_id"] = team.leaderPanelId.uuidString
            payload["members"] = team.agents.map { agent -> [String: Any] in
                var member: [String: Any] = ["name": agent.name, "agent_instance_id": agent.agentInstanceId]
                if let panelId = agent.panelId {
                    member["panel_id"] = panelId.uuidString
                    member["badge"] = orchestrator.workspaceTeamBadge(forPanelId: panelId)?.rawValue ?? NSNull()
                }
                return member
            }
            payload["unfinished"] = orchestrator.unfinishedTaskCount(teamName: teamName)
        }
        payload["saved"] = WorkspaceTeamSwitchStore.shared.record(for: workspaceId) != nil
        return payload
    }
#endif
}
