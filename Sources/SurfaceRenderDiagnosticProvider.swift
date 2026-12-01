import Foundation

enum SurfaceRenderDiagnostics {
    static let id = "surface-render"

    /// `RenderBackingProblem` raw values; any other string is recorded as `other`.
    static let allowedProblems: Set<String> = ["no_contents", "stale_size"]
    /// How long output may wait for a frame before the renderer is probed.
    static let stallAfter: TimeInterval = 3
    /// How long a probed renderer has to answer before the surface is suspected.
    static let probeTimeout: TimeInterval = 2

    @MainActor
    static func makeProvider(center: DiagnosticCenter) -> SampledDiagnosticProvider {
        SampledDiagnosticProvider(
            id: id,
            title: "Surface & Render",
            symptom: "Blank pane or render stall",
            isImplemented: true,
            recorder: DiagnosticSessionRecorder(id: id),
            sampler: SurfaceRenderSampler()
        )
    }

    @MainActor
    static func liveSurfaceStates() -> [SurfaceRenderState] {
        var states: [SurfaceRenderState] = []
        for context in AppDelegate.shared?.mainWindowContexts.values.map({ $0 }) ?? [] {
            for workspace in context.tabManager.tabs {
                for panel in workspace.panels.values {
                    guard let terminal = panel as? TerminalPanel else { continue }
                    let snapshot = terminal.surface.diagnosticRenderSnapshot()
                    states.append(SurfaceRenderState(
                        surfaceID: terminal.surface.id,
                        workspaceID: workspace.id,
                        frameKey: snapshot.frameKey,
                        outputBytes: snapshot.outputBytes,
                        onScreen: snapshot.onScreen,
                        realized: snapshot.realized,
                        visibleRequested: snapshot.visibleRequested,
                        paused: snapshot.paused,
                        blankChecks: snapshot.blankChecks,
                        blankRebuilds: snapshot.blankRebuilds,
                        blankPending: snapshot.blankPending,
                        problem: snapshot.problem
                    ))
                }
            }
        }
        return states.sorted { $0.surfaceID.uuidString < $1.surfaceID.uuidString }
    }
}

/// What a surface's renderer said when asked to present one frame.
enum RenderProbeAnswer: String, Equatable {
    case presented
    case discarded
    case backendFailed = "backend_failed"
    case rejected
}

/// Asks a surface's renderer for one frame. Ghostty draws only when content
/// changes, so output without a frame is normal when the visible rows did not
/// change (a scrolled-back viewport); only a renderer that does not answer a
/// forced render is stuck.
@MainActor
protocol RenderLivenessProbing: AnyObject {
    /// Starts a probe; false when the surface is gone or another probe is pending.
    func start(surfaceID: UUID) -> Bool
    /// The answer once it arrives; nil while the renderer has not answered.
    func answer(surfaceID: UUID) -> RenderProbeAnswer?
    func cancel(surfaceID: UUID)
}

/// Probes live surfaces with `TerminalSurface.requestRenderTokenProbe`.
@MainActor
final class TerminalRenderLivenessProbe: RenderLivenessProbing {
    private var pending: [UUID: (probe: RenderTokenProbe, token: UInt64, accepted: Bool)] = [:]

    func start(surfaceID: UUID) -> Bool {
        guard pending[surfaceID] == nil, let surface = Self.surface(surfaceID),
              let request = surface.requestRenderTokenProbe() else { return false }
        pending[surfaceID] = request
        return true
    }

    func answer(surfaceID: UUID) -> RenderProbeAnswer? {
        guard let request = pending[surfaceID] else { return nil }
        guard request.accepted else {
            pending[surfaceID] = nil
            return .rejected
        }
        guard let result = request.probe.poll(token: request.token) else { return nil }
        pending[surfaceID] = nil
        switch result.outcome {
        case .presented: return .presented
        case .discarded: return .discarded
        case .backendFailed: return .backendFailed
        case .rejected, .unknown, .timeout: return .rejected
        }
    }

    func cancel(surfaceID: UUID) {
        guard let request = pending.removeValue(forKey: surfaceID) else { return }
        request.probe.cancel(token: request.token)
    }

    private static func surface(_ id: UUID) -> TerminalSurface? {
        for context in AppDelegate.shared?.mainWindowContexts.values.map({ $0 }) ?? [] {
            for workspace in context.tabManager.tabs {
                if let panel = workspace.panels[id] as? TerminalPanel { return panel.surface }
            }
        }
        return nil
    }
}

struct SurfaceRenderState {
    let surfaceID: UUID
    let workspaceID: UUID
    /// IOSurface ID and seed of the layer contents; nil when the layer holds no IOSurface.
    let frameKey: UInt64?
    /// Bytes the surface's PTY has written so far.
    var outputBytes: Int = 0
    /// The surface's window is visible, not minimized, and not occluded.
    var onScreen: Bool = true
    let realized: Bool
    let visibleRequested: Bool
    let paused: Bool
    let blankChecks: Int
    let blankRebuilds: Int
    let blankPending: Bool
    let problem: String?
}

/// Records per-surface render state. Surfaces and workspaces get anonymous
/// numbers in first-seen order; UUIDs never reach the record.
///
/// Ghostty draws only when content changes, so neither an unchanged frame nor
/// output without a frame proves a stall. Output that stays unpainted for
/// `stallAfter` only triggers a probe; the surface is suspected when its
/// renderer does not answer within `probeTimeout` or reports a backend
/// failure. Judged only while the frame can be observed: an IOSurface is
/// attached, the renderer is realized, requested visible, and not paused, and
/// the window is on screen. One probe runs at a time.
@MainActor
final class SurfaceRenderSampler: DiagnosticSampler {
    typealias StateProvider = @MainActor () -> [SurfaceRenderState]

    private struct Tracked {
        var previous: SurfaceRenderState
        var lastFrameChangeAt: Date?
        /// When output first arrived that no frame has followed yet.
        var unpaintedOutputSince: Date?
        var probeStartedAt: Date?
        var suspected = false
    }

    private let states: StateProvider
    private let probe: RenderLivenessProbing
    private var probing: UUID?
    private var surfaceNumbers: [UUID: Int] = [:]
    private var workspaceNumbers: [UUID: Int] = [:]
    private var tracked: [UUID: Tracked] = [:]

    init(
        states: @escaping StateProvider = { SurfaceRenderDiagnostics.liveSurfaceStates() },
        probe: RenderLivenessProbing? = nil
    ) {
        self.states = states
        self.probe = probe ?? TerminalRenderLivenessProbe()
    }

    func reset() {
        if let probing { probe.cancel(surfaceID: probing) }
        probing = nil
        surfaceNumbers = [:]
        workspaceNumbers = [:]
        tracked = [:]
    }

    func sample(now: Date) -> [DiagnosticSampleRecord] {
        let current = states()
        var records: [DiagnosticSampleRecord] = []
        var seen = Set<UUID>()
        for state in current {
            seen.insert(state.surfaceID)
            let surface = "s\(number(for: state.surfaceID, in: &surfaceNumbers))"
            let workspace = "w\(number(for: state.workspaceID, in: &workspaceNumbers))"
            let problem = Self.sanitizedProblem(state.problem)
            let entry = tracked[state.surfaceID]
            let previous = entry?.previous

            let frameChanged: String
            var lastFrameChangeAt = entry?.lastFrameChangeAt
            if let previous, let seed = state.frameKey {
                // An IOSurface appearing where there was none is a new frame too.
                let changed = previous.frameKey.map { $0 != seed } ?? true
                frameChanged = String(changed)
                if changed { lastFrameChangeAt = now }
            } else {
                frameChanged = "none"
            }
            let frameAge = lastFrameChangeAt.map {
                String(max(0, Int((now.timeIntervalSince($0) * 1000).rounded())))
            } ?? "none"
            let outputDelta = previous.map { Self.delta(state.outputBytes, $0.outputBytes) } ?? 0
            let checksDelta = previous.map { Self.delta(state.blankChecks, $0.blankChecks) } ?? 0
            let rebuildsDelta = previous.map { Self.delta(state.blankRebuilds, $0.blankRebuilds) } ?? 0

            records.append(DiagnosticSampleRecord("render.sample", [
                ("surface", surface),
                ("workspace", workspace),
                ("frame_changed", frameChanged),
                ("last_frame_age_ms", frameAge),
                ("out_bytes_delta", String(outputDelta)),
                ("on_screen", String(state.onScreen)),
                ("realized", String(state.realized)),
                ("visible_requested", String(state.visibleRequested)),
                ("paused", String(state.paused)),
                ("blank_checks_delta", String(checksDelta)),
                ("blank_rebuilds_delta", String(rebuildsDelta)),
                ("blank_pending", String(state.blankPending)),
                ("problem", problem),
            ]))

            var next = Tracked(
                previous: state,
                lastFrameChangeAt: lastFrameChangeAt,
                unpaintedOutputSince: entry?.unpaintedOutputSince,
                probeStartedAt: entry?.probeStartedAt,
                suspected: entry?.suspected ?? false
            )
            defer { tracked[state.surfaceID] = next }
            guard let before = previous else { continue }
            let observable = state.frameKey != nil && before.frameKey != nil
                && state.realized && state.visibleRequested && !state.paused && state.onScreen
            if !observable || frameChanged == "true" {
                if next.probeStartedAt != nil { endProbe(state.surfaceID, &next) }
                if next.suspected, frameChanged == "true" {
                    records.append(DiagnosticSampleRecord("render.stall_end", [
                        ("surface", surface), ("workspace", workspace),
                    ]))
                }
                next.unpaintedOutputSince = nil
                next.suspected = false
            } else {
                if outputDelta > 0, next.unpaintedOutputSince == nil {
                    next.unpaintedOutputSince = now
                }
                judgeStall(state.surfaceID, surface: surface, workspace: workspace,
                           now: now, entry: &next, records: &records)
            }
            func transition(_ field: String, _ from: String, _ to: String) {
                records.append(DiagnosticSampleRecord("render.transition", [
                    ("surface", surface), ("field", field), ("from", from), ("to", to),
                ]))
            }
            if before.realized != state.realized {
                transition("realized", String(before.realized), String(state.realized))
            }
            if before.visibleRequested != state.visibleRequested {
                transition("visible_requested", String(before.visibleRequested), String(state.visibleRequested))
            }
            if before.paused != state.paused {
                transition("paused", String(before.paused), String(state.paused))
            }
            let beforeProblem = Self.sanitizedProblem(before.problem)
            if beforeProblem != problem {
                transition("problem", beforeProblem, problem)
            }
            if state.blankRebuilds > before.blankRebuilds {
                transition("blank_rebuilds", String(before.blankRebuilds), String(state.blankRebuilds))
            }
        }
        if let probing, !seen.contains(probing) {
            probe.cancel(surfaceID: probing)
            self.probing = nil
        }
        tracked = tracked.filter { seen.contains($0.key) }
        return records
    }

    /// Probes a surface whose output has gone unpainted for `stallAfter`, then
    /// reads the answer on later samples.
    private func judgeStall(
        _ id: UUID, surface: String, workspace: String, now: Date,
        entry: inout Tracked, records: inout [DiagnosticSampleRecord]
    ) {
        guard let since = entry.unpaintedOutputSince, !entry.suspected else { return }
        guard let startedAt = entry.probeStartedAt else {
            guard now.timeIntervalSince(since) >= SurfaceRenderDiagnostics.stallAfter,
                  probing == nil, probe.start(surfaceID: id) else { return }
            probing = id
            entry.probeStartedAt = now
            return
        }
        let unpaintedMs = String(Int((now.timeIntervalSince(since) * 1000).rounded()))
        if let answer = probe.answer(surfaceID: id) {
            endProbe(id, &entry, cancel: false)
            records.append(DiagnosticSampleRecord("render.probe", [
                ("surface", surface), ("answer", answer.rawValue), ("unpainted_ms", unpaintedMs),
            ]))
            if answer == .backendFailed {
                entry.suspected = true
                records.append(DiagnosticSampleRecord("render.stall_suspect", [
                    ("surface", surface), ("workspace", workspace),
                    ("reason", answer.rawValue), ("unpainted_ms", unpaintedMs),
                ]))
            } else {
                // The renderer answered, so the output simply changed nothing visible.
                entry.unpaintedOutputSince = nil
            }
        } else if now.timeIntervalSince(startedAt) >= SurfaceRenderDiagnostics.probeTimeout {
            endProbe(id, &entry)
            entry.suspected = true
            records.append(DiagnosticSampleRecord("render.stall_suspect", [
                ("surface", surface), ("workspace", workspace),
                ("reason", "unanswered"), ("unpainted_ms", unpaintedMs),
            ]))
        }
    }

    private func endProbe(_ id: UUID, _ entry: inout Tracked, cancel: Bool = true) {
        if cancel { probe.cancel(surfaceID: id) }
        entry.probeStartedAt = nil
        if probing == id { probing = nil }
    }

    private func number(for id: UUID, in numbers: inout [UUID: Int]) -> Int {
        if let existing = numbers[id] { return existing }
        let next = numbers.count + 1
        numbers[id] = next
        return next
    }

    /// A counter that went backwards means a new surface: its count is the delta.
    private static func delta(_ current: Int, _ previous: Int) -> Int {
        current >= previous ? current - previous : current
    }

    static func sanitizedProblem(_ raw: String?) -> String {
        guard let raw else { return "none" }
        return SurfaceRenderDiagnostics.allowedProblems.contains(raw) ? raw : "other"
    }
}
