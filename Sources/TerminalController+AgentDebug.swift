import Foundation
import AppKit
import Bonsplit

#if DEBUG
extension TerminalController {

    func v2DebugAgentRenderStats(params: [String: Any]) -> V2CallResult {
        let wanted = (params["agent"] ?? params["agent_name"]) as? String
        var agents: [[String: Any]] = []
        for context in AppDelegate.shared?.mainWindowContexts.values ?? [:].values {
            for workspace in context.tabManager.tabs {
                for panel in workspace.panels.values.compactMap({ $0 as? AgentPanel }) {
                    guard wanted == nil || panel.agentName == wanted else { continue }
                    let metrics = panel.session.renderMetricsForDebug()
                    agents.append([
                        "agent": panel.agentName,
                        "team": panel.teamName,
                        "panel_id": panel.id.uuidString,
                        "batches": metrics.batches,
                        "lines": metrics.lines,
                        "bytes": metrics.bytes,
                        "revisions": metrics.revisions,
                        "auto_scrolls": metrics.autoScrolls,
                        "entries": metrics.entries,
                        "rendered_rows": metrics.renderedRows,
                        "apply_total_ms": metrics.applyTotalMs,
                        "apply_max_ms": metrics.applyMaxMs,
                        "bottom_y": metrics.bottomY,
                        "viewport_height": metrics.viewportHeight,
                        "following": metrics.following,
                        "follow_drops": metrics.followDrops,
                        "transcript_width": metrics.transcriptWidth,
                        "transcript_width_applies": metrics.transcriptWidthApplies,
                    ])
                }
            }
        }
        return .ok(["agents": agents, "count": agents.count])
    }

    /// A window-edge drag without a pointer: the width moves a step at a
    /// time with main free in between, and the pointer reads as held so the
    /// transcript width policy behaves as it does under a real drag.
    // Main thread only. A second drag overlapping the first would save the
    // first one's override as the value to restore and leave it installed.
    nonisolated(unsafe) private static var dragResizeRunning = false

    func v2DebugWindowDragResize(params: [String: Any]) -> V2CallResult {
        let delta = (params["delta"] as? NSNumber)?.doubleValue ?? -300
        let steps = max(2, (params["steps"] as? NSNumber)?.intValue ?? 40)
        let intervalMs = (params["interval_ms"] as? NSNumber)?.doubleValue ?? 16
        var window: NSWindow?
        var originalFrame = NSRect.zero
        var isPointerHeld: (() -> Bool)?
        var busy = false
        _ = v2MainExec(timeout: 5) {
            guard !Self.dragResizeRunning else {
                busy = true
                return
            }
            let contexts = Array(AppDelegate.shared?.mainWindowContexts.values ?? [:].values)
            let withAgents = contexts.first { context in
                context.tabManager.tabs.contains { workspace in
                    workspace.panels.values.contains { $0 is AgentPanel }
                }
            }
            guard let found = (withAgents ?? contexts.first)?.window else { return }
            Self.dragResizeRunning = true
            window = found
            originalFrame = found.frame
            isPointerHeld = TranscriptWidthPolicy.isPointerHeld
            TranscriptWidthPolicy.isPointerHeld = { true }
        }
        if busy {
            return .err(code: "busy", message: "Another drag_resize is running", data: nil)
        }
        guard let window, let isPointerHeld else {
            return .err(code: "not_found", message: "No main window", data: nil)
        }
        // Left held, every pane would defer its width for the rest of the
        // process, so a restore a busy main thread cancels is queued instead.
        defer {
            // Only ever run on main, where every other use of `window` is.
            nonisolated(unsafe) let restore = {
                TranscriptWidthPolicy.isPointerHeld = isPointerHeld
                window.setFrame(originalFrame, display: true)
                Self.dragResizeRunning = false
            }
            if !v2MainExec(timeout: 10, restore) { DispatchQueue.main.async { restore() } }
        }
        Thread.sleep(forTimeInterval: 0.6)
        var samples: [Double] = []
        let start = DispatchTime.now().uptimeNanoseconds
        for step in 1...steps {
            _ = v2MainExec(timeout: 10) {
                var frame = originalFrame
                frame.size.width = originalFrame.width + delta * Double(step) / Double(steps)
                let stepStart = DispatchTime.now().uptimeNanoseconds
                window.setFrame(frame, display: true)
                window.layoutIfNeeded()
                window.displayIfNeeded()
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - stepStart) / 1_000_000)
            }
            Thread.sleep(forTimeInterval: intervalMs / 1000)
        }
        _ = v2MainExec(timeout: 10) {}
        let totalMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        guard !samples.isEmpty else {
            return .err(code: "timeout", message: "Main thread ran none of the resize steps", data: nil)
        }
        let sorted = samples.sorted()
        return .ok([
            "steps": steps,
            "total_ms": totalMs,
            "overrun_ms": totalMs - Double(steps) * intervalMs,
            "median_ms": sorted[sorted.count / 2],
            "p90_ms": sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))],
            "max_ms": sorted.last ?? 0,
            "sum_ms": samples.reduce(0, +),
        ])
    }

    /// Moves a workspace to a new window the way dragging its sidebar row out
    /// of the window does. A socket cannot start that drag.
    func v2DebugWorkspaceTearOff(params: [String: Any]) -> V2CallResult {
        guard let workspaceId = v2UUID(params, "workspace_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid workspace_id", data: nil)
        }
        var result: V2CallResult = .err(code: "unavailable", message: "AppDelegate not available", data: nil)
        let completed = v2MainExec(timeout: 5) {
            guard let app = AppDelegate.shared else { return }
            let outcome = app.tearOffWorkspace(workspaceId: workspaceId, dropPoint: nil)
            var payload: [String: Any] = ["outcome": outcome.outcome.rawValue]
            if let reason = outcome.reason { payload["reason"] = reason }
            if let windowId = outcome.windowId { payload["window_id"] = windowId.uuidString }
            result = .ok(payload)
        }
        if !completed { return .err(code: "timeout", message: "Main thread busy", data: nil) }
        return result
    }

    /// A divider drag without a pointer: the outermost visible divider of the
    /// asked orientation moves a step at a time with main free in between,
    /// through the path a pointer drag takes, then returns to where it was.
    func v2DebugPaneDividerDrag(params: [String: Any]) -> V2CallResult {
        let delta = (params["delta"] as? NSNumber)?.doubleValue ?? -200
        let steps = (params["steps"] as? NSNumber)?.intValue ?? 40
        let intervalMs = (params["interval_ms"] as? NSNumber)?.doubleValue ?? 16
        // One request holds the drag flag for steps × interval; keep that to
        // about a minute so a typo cannot lock out every later drag.
        guard (2...Self.dividerDragMaxSteps).contains(steps),
              intervalMs.isFinite, (0...Self.dividerDragMaxIntervalMs).contains(intervalMs),
              delta.isFinite, abs(delta) <= Self.dividerDragMaxDelta else {
            return .err(
                code: "invalid_params",
                message: "steps must be 2...\(Self.dividerDragMaxSteps), interval_ms 0...\(Int(Self.dividerDragMaxIntervalMs)), |delta| <= \(Int(Self.dividerDragMaxDelta))",
                data: nil
            )
        }
        // "side_by_side" is a divider between a left and a right pane.
        let wantsSideBySide = (params["orientation"] as? String).map { $0 != "stacked" } ?? true
        var splitView: NSSplitView?
        var origin: CGFloat = 0
        var isPointerHeld: (() -> Bool)?
        var busy = false
        _ = v2MainExec(timeout: 5) {
            guard !Self.dragResizeRunning else {
                busy = true
                return
            }
            let contexts = Array(AppDelegate.shared?.mainWindowContexts.values ?? [:].values)
            let active = contexts.first { $0.tabManager === AppDelegate.shared?.tabManager }
            let window = (active ?? contexts.first)?.window
            guard let found = window?.contentView.flatMap({
                Self.outermostVisibleSplitView(in: $0, isVertical: wantsSideBySide)
            }) else { return }
            Self.dragResizeRunning = true
            splitView = found
            let first = found.arrangedSubviews[0].frame
            origin = found.isVertical ? first.width : first.height
            isPointerHeld = TranscriptWidthPolicy.isPointerHeld
            TranscriptWidthPolicy.isPointerHeld = { true }
            BonsplitDebugDividerDrag.simulatedSplitView = found
        }
        if busy {
            return .err(code: "busy", message: "Another drag is running", data: nil)
        }
        guard let splitView, let isPointerHeld else {
            return .err(code: "not_found", message: "No visible divider of that orientation", data: nil)
        }
        // The divider goes back while the drag is still simulated, so the
        // model returns with it. Left on, every later resize would count as a
        // drag, so a restore a busy main thread cancels is queued instead.
        defer {
            // Only ever run on main, where every other use of `splitView` is.
            nonisolated(unsafe) let restore = {
                splitView.setPosition(origin, ofDividerAt: 0)
                splitView.window?.layoutIfNeeded()
                DispatchQueue.main.async {
                    BonsplitDebugDividerDrag.simulatedSplitView = nil
                    TranscriptWidthPolicy.isPointerHeld = isPointerHeld
                    Self.dragResizeRunning = false
                }
            }
            if !v2MainExec(timeout: 10, restore) { DispatchQueue.main.async { restore() } }
        }
        Thread.sleep(forTimeInterval: 0.6)
        var samples: [Double] = []
        var extent: CGFloat = 0
        var skipped = 0
        let start = DispatchTime.now().uptimeNanoseconds
        for step in 1...steps {
            let ran = v2MainExec(timeout: 10) {
                extent = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
                let stepStart = DispatchTime.now().uptimeNanoseconds
                splitView.setPosition(origin + delta * Double(step) / Double(steps), ofDividerAt: 0)
                splitView.window?.layoutIfNeeded()
                splitView.window?.displayIfNeeded()
                samples.append(Double(DispatchTime.now().uptimeNanoseconds - stepStart) / 1_000_000)
            }
            if !ran { skipped += 1 }
            Thread.sleep(forTimeInterval: intervalMs / 1000)
        }
        _ = v2MainExec(timeout: 10) {}
        let totalMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        // A step main did not run in time leaves the timings short and the
        // overrun computed for steps that never happened.
        guard skipped == 0, samples.count == steps else {
            return .err(
                code: "timeout",
                message: "Main thread ran \(steps - skipped) of \(steps) drag steps in time",
                data: ["steps": steps, "skipped_steps": skipped]
            )
        }
        let sorted = samples.sorted()
        return .ok([
            "steps": steps,
            "orientation": wantsSideBySide ? "side_by_side" : "stacked",
            "split_extent": Double(extent),
            "start_position": Double(origin),
            "total_ms": totalMs,
            "overrun_ms": totalMs - Double(steps) * intervalMs,
            "median_ms": sorted[sorted.count / 2],
            "p90_ms": sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))],
            "max_ms": sorted.last ?? 0,
            "sum_ms": samples.reduce(0, +),
        ])
    }

    private static let dividerDragMaxSteps = 600
    private static let dividerDragMaxIntervalMs = 100.0
    private static let dividerDragMaxDelta = 4000.0

    /// The largest split view of one orientation that is on screen: the
    /// selected workspace's, since the others are hidden.
    private static func outermostVisibleSplitView(in root: NSView, isVertical: Bool) -> NSSplitView? {
        var best: NSSplitView?
        var pending = [root]
        while let view = pending.popLast() {
            guard !view.isHidden else { continue }
            if let split = view as? NSSplitView,
               split.isVertical == isVertical,
               split.arrangedSubviews.count >= 2,
               !split.arrangedSubviews.contains(where: \.isHidden),
               split.bounds.width * split.bounds.height > (best.map { $0.bounds.width * $0.bounds.height } ?? 0) {
                best = split
            }
            pending.append(contentsOf: view.subviews)
        }
        return best
    }

    func v2DebugTerminalRendererStates() -> V2CallResult {
        var surfaces: [[String: Any]] = []
        for context in AppDelegate.shared?.mainWindowContexts.values ?? [:].values {
            for workspace in context.tabManager.tabs {
                for panel in workspace.panels.values.compactMap({ $0 as? TerminalPanel }) {
                    let state = panel.surface.debugRendererVisibilityState()
                    surfaces.append([
                        "workspace_id": workspace.id.uuidString,
                        "panel_id": panel.id.uuidString,
                        "requested": state.requested,
                        "realized": state.realized,
                        "unrealize_pending": state.unrealizePending,
                        "unrealize_schedule_count": state.unrealizeScheduleCount,
                        "in_window": panel.hostedView.window != nil,
                        "hidden": panel.hostedView.isHidden,
                    ])
                }
            }
        }
        return .ok([
            "surfaces": surfaces,
            "count": surfaces.count,
            "realized_count": surfaces.lazy.filter { $0["realized"] as? Bool == true }.count,
            "requested_count": surfaces.lazy.filter { $0["requested"] as? Bool == true }.count,
        ])
    }

    /// Read a natively-held agent's transcript as data.
    ///
    /// The pane path can only be checked by reading its pixels — strip the
    /// ANSI, guess where one message ends, hope a redraw did not eat the line
    /// being looked for. That is the same guessing the completion detector had
    /// to do, and it is why "did this instruction arrive intact?" was never a
    /// question that could be answered, only estimated.
    ///
    /// Here the transcript is a list of values, and each sent turn is the
    /// agent's own receipt. So a test can state what it sent, read what the
    /// agent confirmed, and compare — exactly, including newlines, which the
    /// terminal path destroys on the way in.
    func v2DebugAgentTranscript(params: [String: Any]) -> V2CallResult {
        let wanted = (params["agent"] ?? params["agent_name"]) as? String

        var agents: [[String: Any]] = []
        for context in AppDelegate.shared?.mainWindowContexts.values ?? [:].values {
            for workspace in context.tabManager.tabs {
                for panel in workspace.panels.values.compactMap({ $0 as? AgentPanel }) {
                    guard wanted == nil || panel.agentName == wanted else { continue }
                    agents.append([
                        "agent": panel.agentName,
                        "team": panel.teamName,
                        "panel_id": panel.id.uuidString,
                        "running": panel.session.isRunning,
                        "thinking": panel.session.isThinking,
                        "summary": panel.session.summary ?? "",
                        // What the rest of the app believes, beside what is
                        // actually true. These disagreed for most of an
                        // afternoon and comparing them is how that ended.
                        "runtime_state": TeamOrchestrator.shared.agentRuntimeStateForTesting(
                            teamName: panel.teamName, agentName: panel.agentName),
                        "in_flight": TeamOrchestrator.shared.isNativeTurnInFlight(
                            teamName: panel.teamName, agentName: panel.agentName),
                        "entries": panel.session.entries.map(Self.describe),
                    ])
                }
            }
        }
        return .ok(["agents": agents, "count": agents.count])
    }

    private static func describe(_ entry: AgentSession.Entry) -> [String: Any] {
        switch entry {
        case .said(_, let speaker, let text):
            return ["kind": "said",
                    "speaker": speaker == .person ? "person" : "leader",
                    "text": text]
        case .answered(_, let text):
            return ["kind": "answered", "text": text]
        case .thought(_, let body):
            return ["kind": "thought", "text": body ?? ""]
        case .tool(_, let call):
            var described: [String: Any] = [
                "kind": "tool", "name": call.name, "headline": call.headline,
                "result": call.result ?? "", "failed": call.failed,
                "running": call.isRunning]
            // A diff can be right in the model and stale on screen, and only a
            // screenshot tells those apart. Reporting what the model holds is
            // what makes the screenshot worth taking.
            if let change = call.change {
                described["change"] = [
                    "path": change.path, "added": change.added,
                    "removed": change.removed, "lines": change.lines.count,
                    "elided": change.elided, "everywhere": change.everywhere]
            }
            return described
        case .turnEnded(_, let end):
            return ["kind": "turn_ended", "stop": end.stop, "failed": end.failed,
                    "cost": end.cost ?? 0, "duration": end.duration ?? 0,
                    "tokens_in": end.tokensIn ?? 0, "tokens_out": end.tokensOut ?? 0]
        case .notice(_, let text):
            return ["kind": "notice", "text": text]
        }
    }
}
#endif
