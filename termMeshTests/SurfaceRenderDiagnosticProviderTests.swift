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
        seed: UInt32? = 1,
        realized: Bool = true,
        visible: Bool = true,
        paused: Bool = false,
        rebuilds: Int = 0,
        problem: String? = nil
    ) -> SurfaceRenderState {
        SurfaceRenderState(
            surfaceID: id, workspaceID: workspace, frameSeed: seed,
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
        let sampler = makeSampler([[state(surfaceA), state(surfaceB, seed: nil)]])
        let records = sampler.sample(now: Date())
        XCTAssertEqual(events(records, "render.sample").count, 2)
        XCTAssertEqual(value(records[0], "surface"), "s1")
        XCTAssertEqual(value(records[1], "surface"), "s2")
        XCTAssertEqual(value(records[0], "workspace"), "w1")
        XCTAssertEqual(value(records[0], "frame_changed"), "none")
        XCTAssertEqual(value(records[0], "last_frame_age_ms"), "none")
        let text = records.flatMap { [$0.event] + $0.fields.map { $0.key + "=" + $0.value } }.joined(separator: " ")
        for id in [surfaceA, surfaceB, workspace] {
            XCTAssertFalse(text.contains(id.uuidString))
            XCTAssertFalse(text.contains(String(id.uuidString.prefix(8))))
        }
    }

    func testFrameChangeAndAgeFollowTheIOSurfaceSeed() {
        let start = Date(timeIntervalSince1970: 1000)
        let sampler = makeSampler([
            [state(surfaceA, seed: 5)],
            [state(surfaceA, seed: 7)],
            [state(surfaceA, seed: 7)],
            [state(surfaceA, seed: nil)],
        ])
        _ = sampler.sample(now: start)
        let changed = sampler.sample(now: start.addingTimeInterval(1))[0]
        XCTAssertEqual(value(changed, "frame_changed"), "true")
        XCTAssertEqual(value(changed, "last_frame_age_ms"), "0")
        let idle = sampler.sample(now: start.addingTimeInterval(2.5))[0]
        XCTAssertEqual(value(idle, "frame_changed"), "false")
        XCTAssertEqual(value(idle, "last_frame_age_ms"), "1500")
        let noSurface = sampler.sample(now: start.addingTimeInterval(3))[0]
        XCTAssertEqual(value(noSurface, "frame_changed"), "none")
        XCTAssertEqual(value(noSurface, "last_frame_age_ms"), "2000")
    }

    func testAnIOSurfaceAppearingCountsAsANewFrame() {
        let start = Date(timeIntervalSince1970: 1000)
        let sampler = makeSampler([[state(surfaceA, seed: 4)], [state(surfaceA, seed: nil)], [state(surfaceA, seed: 4)]])
        _ = sampler.sample(now: start)
        _ = sampler.sample(now: start.addingTimeInterval(1))
        let back = sampler.sample(now: start.addingTimeInterval(2))[0]
        XCTAssertEqual(value(back, "frame_changed"), "true")
        XCTAssertEqual(value(back, "last_frame_age_ms"), "0")
    }

    func testBlankCountersThatGoBackwardsReportTheNewCount() {
        func blank(_ checks: Int, _ rebuilds: Int) -> SurfaceRenderState {
            SurfaceRenderState(
                surfaceID: surfaceA, workspaceID: workspace, frameSeed: 1,
                realized: true, visibleRequested: true, paused: false,
                blankChecks: checks, blankRebuilds: rebuilds, blankPending: false, problem: nil
            )
        }
        let sampler = makeSampler([[blank(9, 3)], [blank(2, 1)]])
        _ = sampler.sample(now: Date())
        let record = sampler.sample(now: Date())[0]
        XCTAssertEqual(value(record, "blank_checks_delta"), "2")
        XCTAssertEqual(value(record, "blank_rebuilds_delta"), "1")
    }

    func testAnIdleSurfaceIsNeverReportedAsAStall() {
        let sampler = makeSampler([[state(surfaceA, seed: 3)]])
        var all: [DiagnosticSampleRecord] = []
        for second in 0..<10 { all += sampler.sample(now: Date(timeIntervalSince1970: Double(second))) }
        XCTAssertEqual(Set(all.map(\.event)), ["render.sample"])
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
