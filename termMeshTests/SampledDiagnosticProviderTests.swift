import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

private final class FakeSampler: DiagnosticSampler {
    var resets = 0
    var samples = 0
    var output: [DiagnosticSampleRecord] = [DiagnosticSampleRecord("fake.sample", [("n", "1")])]

    func reset() { resets += 1 }
    func sample(now: Date) -> [DiagnosticSampleRecord] {
        samples += 1
        return output
    }
}

@MainActor
final class SampledDiagnosticProviderTests: XCTestCase {
    private var directory: URL!
    private var now = Date(timeIntervalSince1970: 100)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-diag-sampled-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    private func provider(
        implemented: Bool = true,
        duration: TimeInterval = 600,
        sampler: FakeSampler,
        maxBytes: UInt64 = 1024 * 1024
    ) -> SampledDiagnosticProvider {
        let clock: () -> Date = { [weak self] in self?.now ?? Date(timeIntervalSince1970: 100) }
        return SampledDiagnosticProvider(
            id: "fake",
            title: "Fake",
            symptom: "Fake symptom",
            isImplemented: implemented,
            interval: 3600,
            duration: duration,
            recorder: DiagnosticSessionRecorder(id: "fake", directory: directory, maxBytes: maxBytes, clock: clock),
            sampler: sampler,
            clock: clock
        )
    }

    func testUnimplementedProviderDoesNotStart() {
        let sampler = FakeSampler()
        let provider = provider(implemented: false, sampler: sampler)
        provider.start()
        XCTAssertEqual(provider.status.state, .stopped)
        XCTAssertEqual(sampler.resets, 0)
    }

    func testTickWritesSamplerRecordsWhileRecording() throws {
        let sampler = FakeSampler()
        let provider = provider(sampler: sampler)
        provider.start()
        XCTAssertEqual(provider.status.state, .recording)
        XCTAssertEqual(sampler.resets, 1)

        provider.tick()
        provider.tick()
        provider.flushWrites()
        XCTAssertEqual(sampler.samples, 2)
        XCTAssertEqual(provider.status.eventCount, 2)
        XCTAssertTrue(provider.previewTail().contains("fake.sample n=1"))

        provider.stop()
        provider.tick()
        provider.flushWrites()
        XCTAssertEqual(sampler.samples, 2)
        XCTAssertEqual(provider.status.state, .stopped)
    }

    func testDurationEndsRecordingWithTimerReason() {
        let sampler = FakeSampler()
        let provider = provider(duration: 10, sampler: sampler)
        provider.start()
        now = now.addingTimeInterval(10)
        provider.tick()
        XCTAssertEqual(provider.status.state, .stopped)
        XCTAssertEqual(provider.status.endReason, .timer)
        XCTAssertEqual(sampler.samples, 0)
    }

    func testFullRecorderStopsSamplingOnNextTick() {
        let sampler = FakeSampler()
        sampler.output = [DiagnosticSampleRecord("fake.sample", [("v", String(repeating: "x", count: 60))])]
        let provider = provider(sampler: sampler, maxBytes: 200)
        provider.start()
        for _ in 0..<5 { provider.tick() }
        provider.flushWrites()
        XCTAssertEqual(provider.status.state, .full)
        let samplesWhenFull = sampler.samples
        provider.tick()
        XCTAssertEqual(sampler.samples, samplesWhenFull)
    }

    func testDeleteWhileRecordingLeavesNoFileAfterLaterTicks() {
        let sampler = FakeSampler()
        let provider = provider(sampler: sampler)
        provider.start()
        provider.tick()
        provider.flushWrites()

        XCTAssertEqual(provider.delete(), .deleted(externalRecordingRemains: false))
        provider.tick()
        provider.flushWrites()
        XCTAssertEqual(provider.status.state, .stopped)
        XCTAssertEqual(provider.status.eventCount, 0)
        XCTAssertEqual(provider.previewTail(), "")
    }
}
