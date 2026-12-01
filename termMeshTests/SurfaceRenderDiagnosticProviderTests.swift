import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
private final class FakeRenderProbe: RenderLivenessProbing {
    var answer: RenderProbeAnswer?
    var acceptsStart = true
    private(set) var started: [UUID] = []
    private(set) var cancelled: [UUID] = []
    private var pending = Set<UUID>()

    func start(surfaceID: UUID) -> Bool {
        guard acceptsStart, !pending.contains(surfaceID) else { return false }
        pending.insert(surfaceID)
        started.append(surfaceID)
        return true
    }

    func answer(surfaceID: UUID) -> RenderProbeAnswer? {
        guard pending.contains(surfaceID), let answer else { return nil }
        pending.remove(surfaceID)
        return answer
    }

    func cancel(surfaceID: UUID) {
        if pending.remove(surfaceID) != nil { cancelled.append(surfaceID) }
    }
}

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
        seed: UInt64? = 1,
        output: Int = 0,
        onScreen: Bool = true,
        realized: Bool = true,
        visible: Bool = true,
        paused: Bool = false,
        rebuilds: Int = 0,
        problem: String? = nil
    ) -> SurfaceRenderState {
        SurfaceRenderState(
            surfaceID: id, workspaceID: workspace, frameKey: seed,
            outputBytes: output, onScreen: onScreen,
            realized: realized, visibleRequested: visible, paused: paused,
            blankChecks: 0, blankRebuilds: rebuilds, blankPending: false, problem: problem
        )
    }

    private func makeSampler(_ steps: [[SurfaceRenderState]], probe: RenderLivenessProbing? = nil) -> SurfaceRenderSampler {
        var index = 0
        return SurfaceRenderSampler(states: {
            defer { index = min(index + 1, steps.count - 1) }
            return steps[index]
        }, probe: probe ?? FakeRenderProbe())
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
                surfaceID: surfaceA, workspaceID: workspace, frameKey: 1,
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

    private func run(_ steps: [[SurfaceRenderState]], probe: RenderLivenessProbing? = nil) -> [DiagnosticSampleRecord] {
        let sampler = makeSampler(steps, probe: probe)
        var all: [DiagnosticSampleRecord] = []
        for second in steps.indices {
            all += sampler.sample(now: Date(timeIntervalSince1970: 1000 + Double(second)))
        }
        return all
    }

    /// Output at t=1, then no frame: the probe starts at t=4 (stallAfter 3 s).
    private func unpaintedSteps(count: Int, thenFrame: Bool = false) -> [[SurfaceRenderState]] {
        var steps: [[SurfaceRenderState]] = [[state(surfaceA, seed: 1, output: 0)]]
        steps += (1..<count).map { _ in [state(surfaceA, seed: 1, output: 10)] }
        if thenFrame { steps.append([state(surfaceA, seed: 2, output: 10)]) }
        return steps
    }

    func testAnUnansweredProbeIsSuspectedOnceThenEndsOnAFrame() {
        let probe = FakeRenderProbe()
        let records = run(unpaintedSteps(count: 9, thenFrame: true), probe: probe)
        XCTAssertEqual(probe.started, [surfaceA])
        let suspects = events(records, "render.stall_suspect")
        XCTAssertEqual(suspects.count, 1)
        XCTAssertEqual(suspects.first.flatMap { value($0, "reason") }, "unanswered")
        XCTAssertEqual(suspects.first.flatMap { value($0, "unpainted_ms") }, "5000")
        XCTAssertEqual(events(records, "render.stall_end").count, 1)
    }

    func testAnAnsweredProbeIsNotAStall() {
        for answer in [RenderProbeAnswer.discarded, .presented, .rejected] {
            let probe = FakeRenderProbe()
            probe.answer = answer
            let records = run(unpaintedSteps(count: 9), probe: probe)
            XCTAssertTrue(events(records, "render.stall_suspect").isEmpty, "\(answer)")
            let answers = events(records, "render.probe").compactMap { value($0, "answer") }
            XCTAssertEqual(answers.first, answer.rawValue)
        }
    }

    func testABackendFailureIsSuspected() {
        let probe = FakeRenderProbe()
        probe.answer = .backendFailed
        let records = run(unpaintedSteps(count: 7), probe: probe)
        XCTAssertEqual(events(records, "render.stall_suspect").compactMap { value($0, "reason") }, ["backend_failed"])
    }

    func testNoProbeBeforeTheOutputHasWaitedLongEnough() {
        let probe = FakeRenderProbe()
        _ = run(unpaintedSteps(count: 4), probe: probe)
        XCTAssertTrue(probe.started.isEmpty)
    }

    func testOnlyOneSurfaceIsProbedAtATime() {
        let probe = FakeRenderProbe()
        let steps: [[SurfaceRenderState]] = [[state(surfaceA, seed: 1, output: 0), state(surfaceB, seed: 1, output: 0)]]
            + (1..<6).map { _ in [state(surfaceA, seed: 1, output: 10), state(surfaceB, seed: 1, output: 10)] }
        _ = run(steps, probe: probe)
        XCTAssertEqual(probe.started, [surfaceA])
    }

    func testAFrameCancelsAProbeInFlight() {
        let probe = FakeRenderProbe()
        _ = run(unpaintedSteps(count: 5, thenFrame: true), probe: probe)
        XCTAssertEqual(probe.started, [surfaceA])
        XCTAssertEqual(probe.cancelled, [surfaceA])
    }

    func testStreamingOutputThatKeepsPaintingIsNeverProbed() {
        let probe = FakeRenderProbe()
        let records = run((0..<8).map { [state(surfaceA, seed: UInt64($0 + 1), output: $0 * 100)] }, probe: probe)
        XCTAssertTrue(probe.started.isEmpty)
        XCTAssertTrue(events(records, "render.stall_suspect").isEmpty)
    }

    func testUnobservableFramesAreNeverProbed() {
        let blocked: [(UInt64?, Bool, Bool, Bool, Bool)] = [
            (nil, true, true, true, false),   // no IOSurface attached
            (1, false, true, true, false),    // window occluded or minimized
            (1, true, false, true, false),    // renderer not realized
            (1, true, true, false, false),    // not requested visible
            (1, true, true, true, true),      // paused
        ]
        for (seed, onScreen, realized, visible, paused) in blocked {
            let probe = FakeRenderProbe()
            let records = run((0..<9).map {
                [state(surfaceA, seed: seed, output: $0 * 10, onScreen: onScreen,
                       realized: realized, visible: visible, paused: paused)]
            }, probe: probe)
            XCTAssertTrue(probe.started.isEmpty)
            XCTAssertTrue(events(records, "render.stall_suspect").isEmpty)
        }
    }

    func testLeavingTheScreenCancelsTheProbeAndClearsTheWait() {
        let probe = FakeRenderProbe()
        var steps = unpaintedSteps(count: 5)
        steps.append([state(surfaceA, seed: 1, output: 10, onScreen: false)])
        steps += (0..<2).map { _ in [state(surfaceA, seed: 1, output: 10)] }
        let records = run(steps, probe: probe)
        XCTAssertEqual(probe.cancelled, [surfaceA])
        XCTAssertTrue(events(records, "render.stall_suspect").isEmpty)
    }

    func testAnotherSwapChainSurfaceWithTheSameSeedIsANewFrame() {
        let first: UInt64 = 7 << 32 | 5
        let second: UInt64 = 8 << 32 | 5
        let records = run([[state(surfaceA, seed: first)], [state(surfaceA, seed: second)]])
        XCTAssertEqual(events(records, "render.sample").last.flatMap { value($0, "frame_changed") }, "true")
    }
}
