import AppKit
import Foundation
import Carbon.HIToolbox
import Bonsplit
import WebKit

#if DEBUG
extension TerminalController {
    private func v2DebugDragOkResponse(_ response: String) -> V2CallResult {
        response.starts(with: "OK")
            ? .ok([:])
            : .err(code: "internal_error", message: response, data: nil)
    }

    private func v2DebugDragBoolResponse(_ response: String, key: String) -> V2CallResult {
        if response.starts(with: "ERROR") {
            return .err(code: "internal_error", message: response, data: nil)
        }
        return .ok([key: response.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"])
    }

    private func v2DebugDragCoordinateArgs(_ params: [String: Any]) -> String? {
        func number(_ key: String) -> Double? {
            if let value = params[key] as? Double { return value }
            if let value = params[key] as? Int { return Double(value) }
            if let value = params[key] as? NSNumber { return value.doubleValue }
            if let value = params[key] as? String { return Double(value) }
            return nil
        }

        guard let x = number("x"), let y = number("y") else { return nil }
        return "\(x) \(y)"
    }

    /// Synthesize a click at a point in the main window, in window coordinates
    /// with a top-left origin. Temporary probe for titlebar hit routing.
    func v2DebugWindowClick(params: [String: Any]) -> V2CallResult {
        func number(_ key: String) -> Double? {
            if let value = params[key] as? Double { return value }
            if let value = params[key] as? Int { return Double(value) }
            if let value = params[key] as? NSNumber { return value.doubleValue }
            if let value = params[key] as? String { return Double(value) }
            return nil
        }
        guard let x = number("x"), let y = number("y") else {
            return .err(code: "invalid_params", message: "Missing x/y", data: nil)
        }
        var modifierFlags: NSEvent.ModifierFlags = []
        for token in (v2String(params, "modifiers") ?? "").split(separator: "+") {
            switch token.trimmingCharacters(in: .whitespaces).lowercased() {
            case "cmd", "command", "super": modifierFlags.insert(.command)
            case "ctrl", "control": modifierFlags.insert(.control)
            case "opt", "option", "alt": modifierFlags.insert(.option)
            case "shift": modifierFlags.insert(.shift)
            default:
                return .err(code: "invalid_params", message: "Unknown modifier \(token)", data: nil)
            }
        }

        var outcome: [String: Any] = [:]
        _ = v2MainExec(timeout: 5) {
            guard let window = self.debugMainTerminalWindow() else { return }
            let location = NSPoint(x: x, y: window.frame.height - y)
            let hit = window.contentView?.superview?.hitTest(location)
            outcome["hit"] = hit.map { String(describing: type(of: $0)) } ?? "none"
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(
                    with: type,
                    location: location,
                    modifierFlags: modifierFlags,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0
                ) else { continue }
                window.sendEvent(event)
            }
            outcome["sent"] = true
        }
        guard !outcome.isEmpty else {
            return .err(code: "internal_error", message: "no window", data: nil)
        }
        return .ok(outcome)
    }

    /// `debug.omnibar.drag`: reproduces clicks and drag-selections in the
    /// browser omnibar for the omnibar hang investigation.
    ///
    /// AppKit's text mouse tracking pulls the rest of a gesture from the event
    /// queue, so the dragged and mouse-up events are posted first and the
    /// mouse-down is sent last; the tracking loop then consumes them exactly
    /// as it would a real drag.
    ///
    /// The field is found by class name rather than by type because some
    /// builds under comparison declare it `private` to its file.
    ///
    /// `target`:
    /// - `editor`: press inside the field editor's frame.
    /// - `field_edge`: press inside the field but outside the editor, so the
    ///   field's own `mouseDown` runs.
    /// - `field_direct`: deliver the press to the field's `mouseDown` itself,
    ///   as when the field wins the hit test; needed when the editor covers
    ///   the whole field and no `field_edge` point exists.
    /// - `focus`: one plain click to start editing.
    /// - `set_text`: select everything and type `text` through the editor, as
    ///   a user retyping the address does, so the inline completion runs.
    func v2DebugOmnibarDrag(params: [String: Any]) -> V2CallResult {
        let target = v2String(params, "target") ?? "editor"
        guard ["editor", "field_edge", "field_direct", "focus", "set_text"].contains(target) else {
            return .err(code: "invalid_params", message: "target must be editor, field_edge, field_direct, focus or set_text", data: nil)
        }
        // The gesture runs synchronously on the main thread, so its size is
        // bounded the way a real drag is.
        let drags = min(max(1, v2Int(params, "drags") ?? 10), 200)
        let steps = min(max(1, v2Int(params, "steps") ?? 60), 500)
        let clickCount = max(1, v2Int(params, "click_count") ?? 1)
        let mainTimeout = Double(max(1, v2Int(params, "main_timeout_s") ?? 30))

        var outcome: [String: Any] = [:]
        var failure: V2CallResult?
        let answered = v2MainExec(timeout: mainTimeout) {
            guard let window = self.debugMainTerminalWindow(),
                  let root = window.contentView?.superview ?? window.contentView else {
                failure = .err(code: "not_found", message: "no main window", data: nil)
                return
            }
            @MainActor func omnibars(in view: NSView) -> [NSTextField] {
                let here: [NSTextField] = String(describing: type(of: view)) == "OmnibarNativeTextField"
                    ? [view as? NSTextField].compactMap { $0 } : []
                return here + view.subviews.flatMap(omnibars(in:))
            }
            let candidates = omnibars(in: root)
            guard let field = candidates.first(where: {
                !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 0
            }) else {
                failure = .err(code: "not_found", message: "no visible omnibar",
                               data: ["omnibars": candidates.count, "window": window.title])
                return
            }
            let fieldFrameInWindow = field.convert(field.bounds, to: nil)
            // A window that is not key spends the first click on becoming key
            // and drops it, so the gesture would never reach the field.
            if !window.isKeyWindow {
                window.makeKeyAndOrderFront(nil)
            }
            let centerHit = root.hitTest(field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil))
            outcome["omnibars"] = candidates.count
            outcome["field_in_window"] = NSStringFromRect(fieldFrameInWindow)
            outcome["window_content"] = NSStringFromRect(window.contentLayoutRect)
            outcome["window_is_key"] = window.isKeyWindow
            outcome["app_is_active"] = NSApp.isActive
            outcome["center_hit"] = centerHit.map { String(describing: type(of: $0)) } ?? "none"
            outcome["center_hit_is_field"] = centerHit === field

            @MainActor func send(_ type: NSEvent.EventType, at point: NSPoint, clicks: Int, post: Bool) {
                guard let event = NSEvent.mouseEvent(
                    with: type,
                    location: point,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: clicks,
                    pressure: type == .leftMouseUp ? 0 : 1
                ) else { return }
                if post {
                    NSApp.postEvent(event, atStart: false)
                } else {
                    window.sendEvent(event)
                }
            }

            let fieldCenter = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
            if target == "focus" {
                send(.leftMouseUp, at: fieldCenter, clicks: 1, post: true)
                send(.leftMouseDown, at: fieldCenter, clicks: 1, post: false)
                outcome["editing"] = field.currentEditor() != nil
                return
            }

            guard let editor = field.currentEditor() as? NSTextView else {
                failure = .err(code: "invalid_state", message: "omnibar is not editing; send target=focus first", data: nil)
                return
            }
            if target == "set_text" {
                editor.selectAll(nil)
                let text = String((self.v2String(params, "text") ?? "").prefix(4_096))
                editor.insertText(text, replacementRange: editor.selectedRange())
                outcome["text"] = editor.string
                outcome["selection"] = NSStringFromRange(editor.selectedRange())
                return
            }
            let editorFrameInField = field.convert(editor.bounds, from: editor)
            let pressInField: NSPoint?
            if target == "editor" || target == "field_direct" {
                // A long address scrolls the editor wider than the field, so
                // the press is kept inside the visible part of both.
                let visible = editorFrameInField.intersection(field.bounds)
                pressInField = NSPoint(x: visible.minX + min(12, visible.width / 2), y: visible.midY)
            } else {
                let b = field.bounds
                let candidates = [
                    NSPoint(x: b.midX, y: b.minY + 0.5),
                    NSPoint(x: b.midX, y: b.maxY - 0.5),
                    NSPoint(x: b.minX + 0.5, y: b.midY),
                    NSPoint(x: b.maxX - 0.5, y: b.midY),
                ]
                pressInField = candidates.first { point in
                    let hit = root.hitTest(field.convert(point, to: nil))
                    return hit === field
                }
            }
            guard let pressInField else {
                failure = .err(code: "not_found", message: "no point in the field lies outside its editor",
                               data: ["field": NSStringFromRect(field.bounds), "editor": NSStringFromRect(editorFrameInField)])
                return
            }
            let press = field.convert(pressInField, to: nil)
            let hit = root.hitTest(field.convert(pressInField, to: nil))
            let end = field.convert(NSPoint(x: field.bounds.maxX - 2, y: pressInField.y), to: nil)

            var worstMs = 0.0
            for drag in 0..<drags {
                for step in 1...steps {
                    let fraction = CGFloat(step) / CGFloat(steps)
                    let x = press.x + (end.x - press.x) * fraction - (step % 2 == 0 ? 0 : 3)
                    send(.leftMouseDragged, at: NSPoint(x: x, y: press.y), clicks: clickCount, post: true)
                }
                send(.leftMouseUp, at: end, clicks: clickCount, post: true)
                let start = Date()
                if target == "field_direct" {
                    if let down = NSEvent.mouseEvent(
                        with: .leftMouseDown,
                        location: press,
                        modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber,
                        context: nil,
                        eventNumber: 0,
                        clickCount: clickCount + (drag % 2),
                        pressure: 1
                    ) {
                        field.mouseDown(with: down)
                    }
                } else {
                    send(.leftMouseDown, at: press, clicks: clickCount + (drag % 2), post: false)
                }
                worstMs = max(worstMs, Date().timeIntervalSince(start) * 1000)
            }
            outcome["hit"] = hit.map { String(describing: type(of: $0)) } ?? "none"
            outcome["hit_is_field"] = hit === field
            outcome["hit_is_editor"] = hit === editor
            outcome["editor_textkit2"] = editor.textLayoutManager != nil
            outcome["field"] = NSStringFromRect(field.bounds)
            outcome["editor_in_field"] = NSStringFromRect(editorFrameInField)
            outcome["drags"] = drags
            outcome["worst_drag_ms"] = Int(worstMs.rounded())
            outcome["text_length"] = (editor.string as NSString).length
            outcome["selection"] = NSStringFromRange(editor.selectedRange())
        }
        if let failure { return failure }
        guard answered else {
            return .err(code: "timeout", message: "main thread did not return from the omnibar gesture",
                        data: ["main_timeout_s": Int(mainTimeout)])
        }
        return .ok(outcome)
    }

    /// `debug.input.dispatch_latency`: how long an input event waits in the
    /// app's event queue before AppKit dispatches it.
    ///
    /// A socket call that only needs the main queue keeps answering while the
    /// main thread spins a nested run loop, because that loop drains the main
    /// queue; input events, though, are only dispatched by the application's
    /// own event loop. This posts an application-defined event and times its
    /// arrival at a local monitor, which is what a click or key would wait.
    func v2DebugInputDispatchLatency(params: [String: Any]) -> V2CallResult {
        let timeout = Double(max(1, v2Int(params, "timeout_ms") ?? 10_000)) / 1000.0
        let token = Int.random(in: 1...Int(Int32.max))
        let dispatched = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var postedAt: TimeInterval?
        var dispatchedAt: TimeInterval?
        var monitor: Any?
        let requestedAt = ProcessInfo.processInfo.systemUptime

        DispatchQueue.main.async {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined) { event in
                guard event.subtype.rawValue == 0x7E, event.data1 == token else { return event }
                lock.lock()
                dispatchedAt = ProcessInfo.processInfo.systemUptime
                lock.unlock()
                dispatched.signal()
                return nil
            }
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            postedAt = now
            lock.unlock()
            if let event = NSEvent.otherEvent(
                with: .applicationDefined,
                location: .zero,
                modifierFlags: [],
                timestamp: now,
                windowNumber: 0,
                context: nil,
                subtype: 0x7E,
                data1: token,
                data2: 0
            ) {
                NSApp.postEvent(event, atStart: false)
            }
        }

        let arrived = dispatched.wait(timeout: .now() + timeout) == .success
        DispatchQueue.main.async {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
        lock.lock()
        let posted = postedAt
        let delivered = dispatchedAt
        lock.unlock()
        guard arrived, let posted, let delivered else {
            return .ok([
                "dispatched": false,
                "waited_ms": Int(((ProcessInfo.processInfo.systemUptime - requestedAt) * 1000).rounded()),
                "posted": posted != nil,
            ])
        }
        return .ok([
            "dispatched": true,
            "latency_ms": Int(((delivered - posted) * 1000).rounded()),
        ])
    }

    /// `debug.appearance.set`: the titlebar sun/moon toggle, for tests. Writes
    /// the mode in-process so the defaults observer applies it, which an
    /// external `defaults write` does not trigger.
    func v2DebugAppearanceSet(params: [String: Any]) -> V2CallResult {
        guard let raw = v2String(params, "mode"), AppearanceMode(rawValue: raw) != nil else {
            return .err(code: "invalid_params", message: "mode must be system, light, dark or auto", data: nil)
        }
        let completed = v2MainExec(timeout: 2) {
            UserDefaults.standard.set(raw, forKey: AppearanceSettings.appearanceModeKey)
        }
        guard completed else {
            return .err(code: "timeout", message: "main thread did not answer", data: nil)
        }
        return .ok(["mode": raw])
    }

    /// Test-only theme selection. Writes in process so the same defaults
    /// observer, override-file, and full Ghostty config reload path as the
    /// Settings picker is exercised.
    func v2DebugTerminalThemeSet(params: [String: Any]) -> V2CallResult {
        guard let light = v2String(params, "light"),
              let dark = v2String(params, "dark") else {
            return .err(code: "invalid_params", message: "light and dark are required", data: nil)
        }
        let completed = v2MainExec(timeout: 2) {
            UserDefaults.standard.set(light, forKey: TerminalSettingsOverride.themeLightKey)
            UserDefaults.standard.set(dark, forKey: TerminalSettingsOverride.themeDarkKey)
        }
        guard completed else {
            return .err(code: "timeout", message: "main thread did not answer", data: nil)
        }
        return .ok(["light": light, "dark": dark])
    }

    /// Test-only Settings window probe. With `show: true` it opens Settings
    /// the way the menu does, activating the app; `close: true` closes it.
    /// `resign_main_responders: true` clears each main window's first
    /// responder, as its did-resign-key observer does when Settings becomes
    /// key. A runner whose app is refused activation never gets that
    /// transition.
    func v2DebugSettingsWindow(params: [String: Any]) -> V2CallResult {
        let show = v2Bool(params, "show") ?? false
        let close = v2Bool(params, "close") ?? false
        let resignMainResponders = v2Bool(params, "resign_main_responders") ?? false
        let state: [String: Any] = v2MainSync {
            if show {
                SettingsWindowController.shared.show(navigateTo: nil)
            }
            if resignMainResponders {
                for window in AppDelegate.shared?.mainWindowContexts.values.compactMap(\.window) ?? [] {
                    window.makeFirstResponder(nil)
                }
            }
            let settings = NSApp.windows.first { $0.identifier?.rawValue == "term-mesh.settings" }
            if close {
                settings?.close()
            }
            let front = NSApp.orderedWindows.first { $0.isVisible }
            return [
                "visible": settings?.isVisible ?? false,
                "key": settings?.isKeyWindow ?? false,
                "front": settings != nil && front === settings,
                "app_active": NSApp.isActive,
                "key_window": NSApp.keyWindow.map { $0.identifier?.rawValue ?? String(describing: type(of: $0)) } ?? "",
            ]
        }
        return .ok(state)
    }

    /// Drives the update-channel switch without its picker and alerts. Launch with
    /// TERMMESH_BREW_DRY_RUN=1 so alerts are answered in the log and no helper runs.
    /// `action`: "select" (with `channel`), "install", or "state" (default).
    func v2DebugBrewChannel(params: [String: Any]) -> V2CallResult {
        let action = v2String(params, "action") ?? "state"
        let channel = v2String(params, "channel").flatMap(UpdateChannel.init(rawValue:))
        if action == "select", channel == nil {
            return .err(code: "invalid_params", message: "select needs channel stable|preview", data: nil)
        }
        let state: [String: Any]? = v2MainSync {
            guard let updater = AppDelegate.shared?.brewSelfUpdater else { return nil }
            switch action {
            case "select": updater.selectChannel(channel!)
            case "install": _ = updater.triggerInstallAndRestart()
            default: break
            }
            let model = updater.viewModel
            return [
                "channel": model.channel?.rawValue ?? NSNull(),
                "target_channel": model.targetChannel?.rawValue ?? NSNull(),
                "waiting_for_stable": model.waitingForStable ?? NSNull(),
                "stable_switch_version": model.stableSwitchVersion ?? NSNull(),
                "stored_target": UserDefaults.standard.string(forKey: "BrewSelfUpdateTargetChannel") ?? NSNull(),
                "state": String(describing: model.state),
            ]
        }
        guard let state else {
            return .err(code: "unavailable", message: "no brew self-updater", data: nil)
        }
        return .ok(state)
    }

    func v2DebugDragSimulateFileDrop(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id"),
              let paths = v2String(params, "paths") else {
            return .err(code: "invalid_params", message: "Missing surface_id/paths", data: nil)
        }
        return v2DebugDragOkResponse(simulateFileDrop("\(surfaceId) \(paths)"))
    }

    func v2DebugDragSeedPasteboard(params: [String: Any]) -> V2CallResult {
        let payload = v2String(params, "types") ?? v2String(params, "type")
        guard let payload else {
            return .err(code: "invalid_params", message: "Missing type/types", data: nil)
        }
        return v2DebugDragOkResponse(seedDragPasteboardTypes(payload))
    }

    func v2DebugDragClearPasteboard() -> V2CallResult {
        return v2DebugDragOkResponse(clearDragPasteboard())
    }

    func v2DebugDragOverlayHitGate(params: [String: Any]) -> V2CallResult {
        return v2DebugDragBoolResponse(
            overlayHitGate(v2String(params, "event_type") ?? "none"),
            key: "captured"
        )
    }

    func v2DebugDragOverlayDropGate(params: [String: Any]) -> V2CallResult {
        return v2DebugDragBoolResponse(
            overlayDropGate(v2String(params, "source") ?? "external"),
            key: "captured"
        )
    }

    func v2DebugDragPortalHitGate(params: [String: Any]) -> V2CallResult {
        return v2DebugDragBoolResponse(
            portalHitGate(v2String(params, "event_type") ?? "none"),
            key: "pass_through"
        )
    }

    func v2DebugDragSidebarOverlayGate(params: [String: Any]) -> V2CallResult {
        return v2DebugDragBoolResponse(
            sidebarOverlayGate(v2String(params, "state") ?? "active"),
            key: "captured"
        )
    }

    func v2DebugDragDropHitTest(params: [String: Any]) -> V2CallResult {
        guard let args = v2DebugDragCoordinateArgs(params) else {
            return .err(code: "invalid_params", message: "Missing or invalid x/y", data: nil)
        }
        let response = dropHitTest(args).trimmingCharacters(in: .whitespacesAndNewlines)
        if response.starts(with: "ERROR") {
            return .err(code: "internal_error", message: response, data: nil)
        }
        return .ok(["surface_id": response])
    }

    func v2DebugDragHitChain(params: [String: Any]) -> V2CallResult {
        guard let args = v2DebugDragCoordinateArgs(params) else {
            return .err(code: "invalid_params", message: "Missing or invalid x/y", data: nil)
        }
        let response = dragHitChain(args).trimmingCharacters(in: .whitespacesAndNewlines)
        if response.starts(with: "ERROR") {
            return .err(code: "internal_error", message: response, data: nil)
        }
        return .ok(["chain": response])
    }

    func v2DebugTerminalDropOverlayProbe(params: [String: Any]) -> V2CallResult {
        let mode = v2String(params, "mode") ?? "deferred"
        let response = terminalDropOverlayProbe(mode).trimmingCharacters(in: .whitespacesAndNewlines)
        guard response.hasPrefix("OK ") else {
            return .err(code: "internal_error", message: response, data: nil)
        }

        var payload: [String: Any] = [:]
        for part in response.dropFirst(3).split(separator: " ") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = String(pair[0])
            let value = String(pair[1])
            switch key {
            case "animated":
                payload[key] = value == "1"
            case "before", "after":
                payload[key] = Int(value) ?? 0
            default:
                payload[key] = value
            }
        }
        return .ok(payload)
    }

    func simulateFileDrop(_ args: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        let parts = args.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            return "ERROR: Usage: simulate_file_drop <id|idx> <path[|path...]>"
        }

        let target = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPaths = parts[1]
        let paths = rawPaths
            .split(separator: "|")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !paths.isEmpty else {
            return "ERROR: Usage: simulate_file_drop <id|idx> <path[|path...]>"
        }

        var result = "ERROR: Surface not found"
        let completed = v2MainExec {
            guard let panel = self.resolveTerminalPanel(from: target, tabManager: tabManager) else { return }
            result = panel.hostedView.debugSimulateFileDrop(paths: paths)
                ? "OK"
                : "ERROR: Failed to simulate drop"
        }
        if !completed { return "ERROR: Main thread busy" }
        return result
    }

    func seedDragPasteboardFileURL() -> String {
        return seedDragPasteboardTypes("fileurl")
    }

    func seedDragPasteboardTabTransfer() -> String {
        return seedDragPasteboardTypes("tabtransfer")
    }

    func seedDragPasteboardSidebarReorder() -> String {
        return seedDragPasteboardTypes("sidebarreorder")
    }

    func seedDragPasteboardTypes(_ args: String) -> String {
        let raw = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return "ERROR: Usage: seed_drag_pasteboard_types <type[,type...]>"
        }

        let tokens = raw
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else {
            return "ERROR: Usage: seed_drag_pasteboard_types <type[,type...]>"
        }

        var types: [NSPasteboard.PasteboardType] = []
        for token in tokens {
            guard let mapped = dragPasteboardType(from: token) else {
                return "ERROR: Unknown drag type '\(token)'"
            }
            if !types.contains(mapped) {
                types.append(mapped)
            }
        }

        let completed = v2MainExec {
            _ = NSPasteboard(name: .drag).declareTypes(types, owner: nil)
        }
        if !completed { return "ERROR: Main thread busy" }
        return "OK"
    }

    func clearDragPasteboard() -> String {
        DispatchQueue.main.async {
            _ = NSPasteboard(name: .drag).clearContents()
        }
        return "OK"
    }

    func overlayHitGate(_ args: String) -> String {
        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !token.isEmpty else {
            return "ERROR: Usage: overlay_hit_gate <leftMouseDragged|rightMouseDragged|otherMouseDragged|mouseMoved|mouseEntered|mouseExited|flagsChanged|cursorUpdate|appKitDefined|systemDefined|applicationDefined|periodic|leftMouseDown|leftMouseUp|rightMouseDown|rightMouseUp|otherMouseDown|otherMouseUp|scrollWheel|none>"
        }

        let parsedEvent = parseOverlayEventType(token)
        guard parsedEvent.isKnown else {
            return "ERROR: Unknown event type '\(args.trimmingCharacters(in: .whitespacesAndNewlines))'"
        }
        let eventType = parsedEvent.eventType

        var shouldCapture = false
        let completed = v2MainExec {
            let pb = NSPasteboard(name: .drag)
            shouldCapture = DragOverlayRoutingPolicy.shouldCaptureFileDropOverlay(
                pasteboardTypes: pb.types,
                eventType: eventType
            )
        }
        if !completed { return "ERROR: Main thread busy" }
        return shouldCapture ? "true" : "false"
    }

    func overlayDropGate(_ args: String) -> String {
        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasLocalDraggingSource: Bool
        switch token {
        case "", "external":
            hasLocalDraggingSource = false
        case "local":
            hasLocalDraggingSource = true
        default:
            return "ERROR: Usage: overlay_drop_gate [external|local]"
        }

        var shouldCapture = false
        let completed = v2MainExec {
            let pb = NSPasteboard(name: .drag)
            shouldCapture = DragOverlayRoutingPolicy.shouldCaptureFileDropDestination(
                pasteboardTypes: pb.types,
                hasLocalDraggingSource: hasLocalDraggingSource
            )
        }
        if !completed { return "ERROR: Main thread busy" }
        return shouldCapture ? "true" : "false"
    }

    func portalHitGate(_ args: String) -> String {
        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !token.isEmpty else {
            return "ERROR: Usage: portal_hit_gate <leftMouseDragged|rightMouseDragged|otherMouseDragged|mouseMoved|mouseEntered|mouseExited|flagsChanged|cursorUpdate|appKitDefined|systemDefined|applicationDefined|periodic|leftMouseDown|leftMouseUp|rightMouseDown|rightMouseUp|otherMouseDown|otherMouseUp|scrollWheel|none>"
        }
        let parsedEvent = parseOverlayEventType(token)
        guard parsedEvent.isKnown else {
            return "ERROR: Unknown event type '\(args.trimmingCharacters(in: .whitespacesAndNewlines))'"
        }
        let eventType = parsedEvent.eventType

        var shouldPassThrough = false
        let completed = v2MainExec {
            let pb = NSPasteboard(name: .drag)
            shouldPassThrough = DragOverlayRoutingPolicy.shouldPassThroughPortalHitTesting(
                pasteboardTypes: pb.types,
                eventType: eventType
            )
        }
        if !completed { return "ERROR: Main thread busy" }
        return shouldPassThrough ? "true" : "false"
    }

    func sidebarOverlayGate(_ args: String) -> String {
        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasSidebarDragState: Bool
        switch token {
        case "", "active":
            hasSidebarDragState = true
        case "inactive":
            hasSidebarDragState = false
        default:
            return "ERROR: Usage: sidebar_overlay_gate [active|inactive]"
        }

        var shouldCapture = false
        let completed = v2MainExec {
            let pb = NSPasteboard(name: .drag)
            shouldCapture = DragOverlayRoutingPolicy.shouldCaptureSidebarExternalOverlay(
                hasSidebarDragState: hasSidebarDragState,
                pasteboardTypes: pb.types
            )
        }
        if !completed { return "ERROR: Main thread busy" }
        return shouldCapture ? "true" : "false"
    }

    func terminalDropOverlayProbe(_ args: String) -> String {
        guard let tabManager = tabManager else { return "ERROR: TabManager not available" }

        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let useDeferredPath: Bool
        switch token {
        case "", "deferred":
            useDeferredPath = true
        case "direct":
            useDeferredPath = false
        default:
            return "ERROR: Usage: terminal_drop_overlay_probe [deferred|direct]"
        }

        var result = "ERROR: No selected workspace"
        let completed = v2MainExec {
            guard let selectedId = tabManager.selectedTabId,
                  let workspace = tabManager.tabs.first(where: { $0.id == selectedId }) else {
                return
            }

            let terminalPanel = workspace.focusedTerminalPanel
                ?? self.orderedPanels(in: workspace).compactMap { $0 as? TerminalPanel }.first
            guard let terminalPanel else {
                result = "ERROR: No terminal panel available"
                return
            }

            let probe = terminalPanel.hostedView.debugProbeDropOverlayAnimation(
                useDeferredPath: useDeferredPath
            )
            let animated = probe.after > probe.before
            let mode = useDeferredPath ? "deferred" : "direct"
            result = String(
                format: "OK mode=%@ animated=%d before=%d after=%d bounds=%.1fx%.1f",
                mode,
                animated ? 1 : 0,
                probe.before,
                probe.after,
                probe.bounds.width,
                probe.bounds.height
            )
        }
        if !completed { return "ERROR: Main thread busy" }
        return result
    }

    func parseOverlayEventType(_ token: String) -> (isKnown: Bool, eventType: NSEvent.EventType?) {
        switch token {
        case "leftmousedragged":
            return (true, .leftMouseDragged)
        case "rightmousedragged":
            return (true, .rightMouseDragged)
        case "othermousedragged":
            return (true, .otherMouseDragged)
        case "mousemove", "mousemoved":
            return (true, .mouseMoved)
        case "mouseentered":
            return (true, .mouseEntered)
        case "mouseexited":
            return (true, .mouseExited)
        case "flagschanged":
            return (true, .flagsChanged)
        case "cursorupdate":
            return (true, .cursorUpdate)
        case "appkitdefined":
            return (true, .appKitDefined)
        case "systemdefined":
            return (true, .systemDefined)
        case "applicationdefined":
            return (true, .applicationDefined)
        case "periodic":
            return (true, .periodic)
        case "leftmousedown":
            return (true, .leftMouseDown)
        case "leftmouseup":
            return (true, .leftMouseUp)
        case "rightmousedown":
            return (true, .rightMouseDown)
        case "rightmouseup":
            return (true, .rightMouseUp)
        case "othermousedown":
            return (true, .otherMouseDown)
        case "othermouseup":
            return (true, .otherMouseUp)
        case "scrollwheel":
            return (true, .scrollWheel)
        case "none":
            return (true, nil)
        default:
            return (false, nil)
        }
    }

    func dragPasteboardType(from token: String) -> NSPasteboard.PasteboardType? {
        let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "fileurl", "file-url", "public.file-url":
            return .fileURL
        case "tabtransfer", "tab-transfer", "com.splittabbar.tabtransfer":
            return DragOverlayRoutingPolicy.bonsplitTabTransferType
        case "sidebarreorder", "sidebar-reorder", "sidebar_tab_reorder",
            "com.termmesh.sidebar-tab-reorder":
            return DragOverlayRoutingPolicy.sidebarTabReorderType
        default:
            // Allow explicit UTI strings for ad-hoc debug probes.
            guard token.contains(".") else { return nil }
            return NSPasteboard.PasteboardType(token)
        }
    }

    /// Hit-tests the file-drop overlay's coordinate-to-terminal mapping.
    /// Takes normalised (0-1) x,y within the content area where (0,0) is the
    /// top-left corner and (1,1) is the bottom-right corner.  Returns the
    /// surface UUID of the terminal under that point, or "none".
    func dropHitTest(_ args: String) -> String {
        let parts = args.split(separator: " ").map(String.init)
        guard parts.count == 2,
              let nx = Double(parts[0]), let ny = Double(parts[1]),
              (0...1).contains(nx), (0...1).contains(ny) else {
            return "ERROR: Usage: drop_hit_test <x 0-1> <y 0-1>"
        }

        var result = "ERROR: No window"
        let completed = v2MainExec {
            guard let window = self.debugMainTerminalWindow(),
                  let tabManager = self.tabManager,
                  let tabID = tabManager.selectedTabId,
                  let workspace = tabManager.tabs.first(where: { $0.id == tabID }) else { return }

            // The contract is normalized terminal-container coordinates, not
            // whole-window content coordinates. The latter includes the
            // sidebar and can place x=0.75 past a visible right-hand terminal.
            let container = workspace.bonsplitController.layoutSnapshot().containerFrame
            guard container.width > 0, container.height > 0 else { return }
            let windowPoint = NSPoint(
                x: container.x + (container.width * nx),
                y: container.y + container.height - (container.height * ny)
            )

            if let overlay = objc_getAssociatedObject(window, &fileDropOverlayKey) as? FileDropOverlayView,
               let terminal = overlay.terminalUnderPoint(windowPoint),
               let surfaceId = terminal.terminalSurface?.id {
                result = surfaceId.uuidString.uppercased()
                return
            }

            result = "none"
        }
        if !completed { return "ERROR: Main thread busy" }
        return result
    }
}
#endif
