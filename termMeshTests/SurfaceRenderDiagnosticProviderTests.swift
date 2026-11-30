import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class SurfaceRenderDiagnosticProviderTests: XCTestCase {
    func testFactoryUsesProviderID() {
        let provider = SurfaceRenderDiagnostics.makeProvider(center: DiagnosticCenter(snapshotProvider: { _ in DiagnosticsSnapshot() }))
        XCTAssertEqual(provider.id, "surface-render")
    }

    private let surfaceA = UUID()
    private let surfaceB = UUID()
    private let workspace = UUID()

    private func state(
        _ id: UUID,
        drawables: Int = 1,
        realized: Bool = true,
        visible: Bool = true,
        paused: Bool = false,
        rebuilds: Int = 0,
        problem: String? = nil
    ) -> SurfaceRenderState {
        SurfaceRenderState(
            surfaceID: id, workspaceID: workspace, drawableCount: drawables,
            lastDrawableTime: drawables > 0 ? 9.5 : 0, nowMediaTime: 10,
            realized: realized, visibleRequested: visible, paused: paused,
            blankChecks: 0, blankRebuilds: rebuilds, blankPending: false, problem: problem
        )
    }

    private func makeSampler(_ steps: [[SurfaceRenderState]]) -> SurfaceRenderSampler {
        var index = 0
        return SurfaceRenderSampler(states: {
            defer { index = min(index + 1, steps.count - 1) }
            return steps[index]
        })
    }

    private func events(_ records: [DiagnosticSampleRecord], _ name: String) -> [DiagnosticSampleRecord] {
        records.filter { $0.event == name }
    }

    private func value(_ record: DiagnosticSampleRecord, _ key: String) -> String? {
        record.fields.first { $0.key == key }?.value
    }

    func testProviderIsImplemented() {
        let provider = SurfaceRenderDiagnostics.makeProvider(center: DiagnosticCenter(snapshotProvider: { _ in DiagnosticsSnapshot() }))
        XCTAssertTrue(provider.isImplemented)
    }

    func testSamplesUseAnonymousNumbersAndNoUUIDs() {
        let sampler = makeSampler([[state(surfaceA), state(surfaceB, drawables: 0)]])
        let records = sampler.sample(now: Date())
        XCTAssertEqual(events(records, "render.sample").count, 2)
        XCTAssertEqual(value(records[0], "surface"), "s1")
        XCTAssertEqual(value(records[1], "surface"), "s2")
        XCTAssertEqual(value(records[0], "workspace"), "w1")
        XCTAssertEqual(value(records[0], "last_drawable_age_ms"), "500")
        XCTAssertEqual(value(records[1], "last_drawable_age_ms"), "none")
        let text = records.flatMap { [$0.event] + $0.fields.map { $0.key + "=" + $0.value } }.joined(separator: " ")
        for id in [surfaceA, surfaceB, workspace] {
            XCTAssertFalse(text.contains(id.uuidString))
            XCTAssertFalse(text.contains(String(id.uuidString.prefix(8))))
        }
    }

    func testDrawableDeltaAfterBaseline() {
        let sampler = makeSampler([[state(surfaceA, drawables: 5)], [state(surfaceA, drawables: 9)]])
        _ = sampler.sample(now: Date())
        let records = sampler.sample(now: Date())
        XCTAssertEqual(value(records[0], "drawable_delta"), "4")
    }

    func testStallSuspectOnceThenStallEnd() {
        let flat = state(surfaceA, drawables: 5)
        let sampler = makeSampler([[flat], [flat], [flat], [flat], [flat], [state(surfaceA, drawables: 6)]])
        var all: [DiagnosticSampleRecord] = []
        for _ in 0..<3 { all += sampler.sample(now: Date()) }
        XCTAssertTrue(events(all, "render.stall_suspect").isEmpty)
        all += sampler.sample(now: Date())
        XCTAssertEqual(events(all, "render.stall_suspect").count, 1)
        all += sampler.sample(now: Date())
        XCTAssertEqual(events(all, "render.stall_suspect").count, 1)
        XCTAssertTrue(events(all, "render.stall_end").isEmpty)
        all += sampler.sample(now: Date())
        XCTAssertEqual(events(all, "render.stall_end").count, 1)
    }

    func testHiddenOrPausedSurfaceIsNeverJudged() {
        for hiddenState in [state(surfaceA, visible: false), state(surfaceA, paused: true), state(surfaceA, realized: false)] {
            let sampler = makeSampler([[hiddenState]])
            var all: [DiagnosticSampleRecord] = []
            for _ in 0..<8 { all += sampler.sample(now: Date()) }
            XCTAssertTrue(events(all, "render.stall_suspect").isEmpty)
        }
    }

    func testHidingResetsStreak() {
        let flat = state(surfaceA)
        let sampler = makeSampler([[flat], [flat], [flat], [state(surfaceA, visible: false)], [flat], [flat]])
        var all: [DiagnosticSampleRecord] = []
        for _ in 0..<6 { all += sampler.sample(now: Date()) }
        XCTAssertTrue(events(all, "render.stall_suspect").isEmpty)
    }

    func testTransitionsForStateChanges() {
        let sampler = makeSampler([
            [state(surfaceA)],
            [state(surfaceA, realized: false, visible: false, paused: true, rebuilds: 2, problem: "no_contents")],
        ])
        _ = sampler.sample(now: Date())
        let transitions = events(sampler.sample(now: Date()), "render.transition")
        XCTAssertEqual(
            transitions.compactMap { value($0, "field") },
            ["realized", "visible_requested", "paused", "problem", "blank_rebuilds"]
        )
        let rebuild = transitions.last!
        XCTAssertEqual(value(rebuild, "from"), "0")
        XCTAssertEqual(value(rebuild, "to"), "2")
    }

    func testNoTransitionWhenUnchanged() {
        let sampler = makeSampler([[state(surfaceA)]])
        _ = sampler.sample(now: Date())
        XCTAssertTrue(events(sampler.sample(now: Date()), "render.transition").isEmpty)
    }

    func testProblemAllowListAndOther() {
        XCTAssertEqual(SurfaceRenderSampler.sanitizedProblem(nil), "none")
        XCTAssertEqual(SurfaceRenderSampler.sanitizedProblem(TerminalSurface.RenderBackingProblem.noContents.rawValue), "no_contents")
        XCTAssertEqual(SurfaceRenderSampler.sanitizedProblem(TerminalSurface.RenderBackingProblem.staleSize.rawValue), "stale_size")
        XCTAssertEqual(SurfaceRenderSampler.sanitizedProblem("/Users/someone/secret"), "other")
        let sampler = makeSampler([[state(surfaceA, problem: "weird")]])
        XCTAssertEqual(value(sampler.sample(now: Date())[0], "problem"), "other")
    }

    func testResetRestartsNumbering() {
        let sampler = makeSampler([[state(surfaceA), state(surfaceB)], [state(surfaceB)]])
        _ = sampler.sample(now: Date())
        sampler.reset()
        XCTAssertEqual(value(sampler.sample(now: Date())[0], "surface"), "s1")
    }
}
