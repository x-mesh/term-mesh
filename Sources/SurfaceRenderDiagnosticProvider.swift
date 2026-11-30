import Foundation
import QuartzCore

enum SurfaceRenderDiagnostics {
    static let id = "surface-render"

    /// `RenderBackingProblem` raw values; any other string is recorded as `other`.
    static let allowedProblems: Set<String> = ["no_contents", "stale_size"]
    static let stallThreshold = 3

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
        let now = CACurrentMediaTime()
        var states: [SurfaceRenderState] = []
        for context in AppDelegate.shared?.mainWindowContexts.values.map({ $0 }) ?? [] {
            for workspace in context.tabManager.tabs {
                for panel in workspace.panels.values {
                    guard let terminal = panel as? TerminalPanel else { continue }
                    let snapshot = terminal.surface.diagnosticRenderSnapshot()
                    states.append(SurfaceRenderState(
                        surfaceID: terminal.surface.id,
                        workspaceID: workspace.id,
                        drawableCount: snapshot.drawableCount,
                        lastDrawableTime: snapshot.lastDrawableTime,
                        nowMediaTime: now,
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
    let drawableCount: Int
    let lastDrawableTime: CFTimeInterval
    let nowMediaTime: CFTimeInterval
    let realized: Bool
    let visibleRequested: Bool
    let paused: Bool
    let blankChecks: Int
    let blankRebuilds: Int
    let blankPending: Bool
    let problem: String?
}

/// Records per-surface render counters. Surfaces and workspaces get anonymous
/// numbers in first-seen order; UUIDs never reach the record.
@MainActor
final class SurfaceRenderSampler: DiagnosticSampler {
    typealias StateProvider = @MainActor () -> [SurfaceRenderState]

    private struct Tracked {
        var previous: SurfaceRenderState
        var zeroStreak = 0
        var suspected = false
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
            let previous = tracked[state.surfaceID]?.previous
            let drawableDelta = previous.map { Self.delta(state.drawableCount, $0.drawableCount) } ?? 0
            let checksDelta = previous.map { Self.delta(state.blankChecks, $0.blankChecks) } ?? 0
            let rebuildsDelta = previous.map { Self.delta(state.blankRebuilds, $0.blankRebuilds) } ?? 0
            let age: String
            if state.drawableCount > 0, state.lastDrawableTime > 0 {
                age = String(max(0, Int(((state.nowMediaTime - state.lastDrawableTime) * 1000).rounded())))
            } else {
                age = "none"
            }
            records.append(DiagnosticSampleRecord("render.sample", [
                ("surface", surface),
                ("workspace", workspace),
                ("drawable_delta", String(drawableDelta)),
                ("last_drawable_age_ms", age),
                ("realized", String(state.realized)),
                ("visible_requested", String(state.visibleRequested)),
                ("paused", String(state.paused)),
                ("blank_checks_delta", String(checksDelta)),
                ("blank_rebuilds_delta", String(rebuildsDelta)),
                ("blank_pending", String(state.blankPending)),
                ("problem", problem),
            ]))

            guard var entry = tracked[state.surfaceID], let previous else {
                tracked[state.surfaceID] = Tracked(previous: state)
                continue
            }
            let before = previous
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

            let judged = state.visibleRequested && state.realized && !state.paused
            if !judged {
                entry.zeroStreak = 0
                entry.suspected = false
            } else if drawableDelta == 0 {
                entry.zeroStreak += 1
                if entry.zeroStreak >= SurfaceRenderDiagnostics.stallThreshold, !entry.suspected {
                    entry.suspected = true
                    records.append(DiagnosticSampleRecord("render.stall_suspect", [
                        ("surface", surface), ("workspace", workspace),
                        ("samples", String(entry.zeroStreak)), ("last_drawable_age_ms", age),
                    ]))
                }
            } else {
                if entry.suspected {
                    records.append(DiagnosticSampleRecord("render.stall_end", [
                        ("surface", surface), ("workspace", workspace),
                        ("drawable_delta", String(drawableDelta)),
                    ]))
                }
                entry.zeroStreak = 0
                entry.suspected = false
            }
            entry.previous = state
            tracked[state.surfaceID] = entry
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

    /// A counter that went backwards means a new layer or surface: its count is the delta.
    private static func delta(_ current: Int, _ previous: Int) -> Int {
        current >= previous ? current - previous : current
    }

    static func sanitizedProblem(_ raw: String?) -> String {
        guard let raw else { return "none" }
        return SurfaceRenderDiagnostics.allowedProblems.contains(raw) ? raw : "other"
    }
}
