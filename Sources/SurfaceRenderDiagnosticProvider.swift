import Foundation

enum SurfaceRenderDiagnostics {
    static let id = "surface-render"

    /// `RenderBackingProblem` raw values; any other string is recorded as `other`.
    static let allowedProblems: Set<String> = ["no_contents", "stale_size"]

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
                        frameSeed: snapshot.frameSeed,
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

struct SurfaceRenderState {
    let surfaceID: UUID
    let workspaceID: UUID
    /// IOSurface seed of the layer contents; nil when the layer holds no IOSurface.
    let frameSeed: UInt32?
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
/// Ghostty draws only when content changes, so an unchanged frame is normal
/// for an idle terminal. The record shows whether a frame landed between
/// samples; it does not judge a stall.
@MainActor
final class SurfaceRenderSampler: DiagnosticSampler {
    typealias StateProvider = @MainActor () -> [SurfaceRenderState]

    private struct Tracked {
        var previous: SurfaceRenderState
        var lastFrameChangeAt: Date?
    }

    private let states: StateProvider
    private var surfaceNumbers: [UUID: Int] = [:]
    private var workspaceNumbers: [UUID: Int] = [:]
    private var tracked: [UUID: Tracked] = [:]

    init(states: @escaping StateProvider = { SurfaceRenderDiagnostics.liveSurfaceStates() }) {
        self.states = states
    }

    func reset() {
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
            if let previous, let seed = state.frameSeed {
                // An IOSurface appearing where there was none is a new frame too.
                let changed = previous.frameSeed.map { $0 != seed } ?? true
                frameChanged = String(changed)
                if changed { lastFrameChangeAt = now }
            } else {
                frameChanged = "none"
            }
            let frameAge = lastFrameChangeAt.map {
                String(max(0, Int((now.timeIntervalSince($0) * 1000).rounded())))
            } ?? "none"
            let checksDelta = previous.map { Self.delta(state.blankChecks, $0.blankChecks) } ?? 0
            let rebuildsDelta = previous.map { Self.delta(state.blankRebuilds, $0.blankRebuilds) } ?? 0

            records.append(DiagnosticSampleRecord("render.sample", [
                ("surface", surface),
                ("workspace", workspace),
                ("frame_changed", frameChanged),
                ("last_frame_age_ms", frameAge),
                ("realized", String(state.realized)),
                ("visible_requested", String(state.visibleRequested)),
                ("paused", String(state.paused)),
                ("blank_checks_delta", String(checksDelta)),
                ("blank_rebuilds_delta", String(rebuildsDelta)),
                ("blank_pending", String(state.blankPending)),
                ("problem", problem),
            ]))

            defer { tracked[state.surfaceID] = Tracked(previous: state, lastFrameChangeAt: lastFrameChangeAt) }
            guard let before = previous else { continue }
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
        tracked = tracked.filter { seen.contains($0.key) }
        return records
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
