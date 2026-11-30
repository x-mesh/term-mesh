import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class ProcessResourceDiagnosticProviderTests: XCTestCase {
    private func fields(_ record: DiagnosticSampleRecord) -> [String: String] {
        Dictionary(uniqueKeysWithValues: record.fields.map { ($0.key, $0.value) })
    }

    private func makeSampler(
        values: [pid_t: [ProcessResourceSample?]],
        daemon: pid_t? = nil,
        hosts: @escaping @MainActor () -> [ProcessResourceHostSample] = { [] }
    ) -> ProcessResourceSampler {
        var queues = values
        return ProcessResourceSampler(
            measure: { pid in
                guard var queue = queues[pid], !queue.isEmpty else { return nil }
                let next = queue.removeFirst()
                queues[pid] = queue
                return next
            },
            appPID: 1,
            daemonPID: { daemon },
            hosts: hosts
        )
    }

    private func sample(kb: UInt64, cpuMs: UInt64, threads: Int = 4, fds: Int = 10) -> ProcessResourceSample {
        ProcessResourceSample(
            footprintBytes: kb * 1024, cpuTimeNanos: cpuMs * 1_000_000, threads: threads, fds: fds
        )
    }

    func testFactoryUsesProviderID() {
        let provider = ProcessResourceDiagnostics.makeProvider(center: DiagnosticCenter(snapshotProvider: { _ in DiagnosticsSnapshot() }))
        XCTAssertEqual(provider.id, "process-resource")
        XCTAssertTrue(provider.isImplemented)
    }

    func testMeasureSelfReportsPositiveCounts() throws {
        let measured = try XCTUnwrap(ProcessResourceDiagnostics.measure(pid: getpid()))
        XCTAssertGreaterThan(measured.footprintBytes ?? 0, 0)
        XCTAssertGreaterThan(measured.threads ?? 0, 0)
        XCTAssertGreaterThan(measured.fds ?? 0, 0)
        XCTAssertGreaterThan(measured.cpuTimeNanos ?? 0, 0)
    }

    func testMeasureMissingPidIsNil() {
        XCTAssertNil(ProcessResourceDiagnostics.measure(pid: 999_999))
    }

    func testCPUDeltaFirstSampleResetAndPidReplacement() {
        let sampler = makeSampler(values: [1: [
            sample(kb: 1000, cpuMs: 500), sample(kb: 1000, cpuMs: 650), sample(kb: 1000, cpuMs: 20),
        ]])
        let first = fields(sampler.sample(now: Date())[0])
        XCTAssertEqual(first["cpu_ms_delta"], "0")
        XCTAssertEqual(first["reset"], "1")
        let second = fields(sampler.sample(now: Date())[0])
        XCTAssertEqual(second["cpu_ms_delta"], "150")
        XCTAssertNil(second["reset"])
        let third = fields(sampler.sample(now: Date())[0])
        XCTAssertEqual(third["cpu_ms_delta"], "0")
        XCTAssertEqual(third["reset"], "1")
    }

    func testJumpOnFootprintGrowthAndFDGrowth() {
        let sampler = makeSampler(values: [1: [
            sample(kb: 1000, cpuMs: 0, fds: 10),
            sample(kb: 1200, cpuMs: 0, fds: 20),
            sample(kb: 1500, cpuMs: 0, fds: 84),
        ]])
        _ = sampler.sample(now: Date())
        XCTAssertEqual(sampler.sample(now: Date()).map(\.event), ["proc.sample"])
        let records = sampler.sample(now: Date())
        XCTAssertEqual(records.map(\.event), ["proc.sample", "proc.jump", "proc.jump"])
        XCTAssertEqual(fields(records[1])["field"], "footprint_kb")
        XCTAssertEqual(fields(records[1])["from"], "1200")
        XCTAssertEqual(fields(records[1])["to"], "1500")
        XCTAssertEqual(fields(records[2])["field"], "fds")
        XCTAssertEqual(fields(records[2])["to"], "84")
    }

    func testReplacedDaemonStartsOverWithoutAJump() {
        var daemonPID: pid_t = 7
        var queues: [pid_t: [ProcessResourceSample]] = [
            1: [sample(kb: 1, cpuMs: 0), sample(kb: 1, cpuMs: 0)],
            7: [sample(kb: 1000, cpuMs: 900, fds: 10)],
            8: [sample(kb: 5000, cpuMs: 950, fds: 200)],
        ]
        let sampler = ProcessResourceSampler(
            measure: { pid in
                guard var queue = queues[pid], !queue.isEmpty else { return nil }
                let next = queue.removeFirst()
                queues[pid] = queue
                return next
            },
            appPID: 1,
            daemonPID: { daemonPID },
            hosts: { [] }
        )
        _ = sampler.sample(now: Date())
        daemonPID = 8
        let records = sampler.sample(now: Date())
        XCTAssertEqual(records.map(\.event), ["proc.sample", "proc.sample"])
        let daemon = fields(records[1])
        XCTAssertEqual(daemon["proc"], "daemon")
        XCTAssertEqual(daemon["reset"], "1")
        XCTAssertEqual(daemon["cpu_ms_delta"], "0")
    }

    func testCPUResetSampleIsNotJudgedForJumps() {
        let sampler = makeSampler(values: [1: [
            sample(kb: 1000, cpuMs: 500, fds: 10),
            sample(kb: 5000, cpuMs: 20, fds: 200),
        ]])
        _ = sampler.sample(now: Date())
        let records = sampler.sample(now: Date())
        XCTAssertEqual(records.map(\.event), ["proc.sample"])
        XCTAssertEqual(fields(records[0])["reset"], "1")
    }

    func testDaemonLineOmittedWithoutPIDAndIncludedWithPID() {
        let without = makeSampler(values: [1: [sample(kb: 1, cpuMs: 0)]])
        XCTAssertEqual(without.sample(now: Date()).map { fields($0)["proc"] }, ["app"])
        let with = makeSampler(values: [1: [sample(kb: 1, cpuMs: 0)], 7: [sample(kb: 2, cpuMs: 0)]], daemon: 7)
        XCTAssertEqual(with.sample(now: Date()).map { fields($0)["proc"] }, ["app", "daemon"])
    }

    func testMissingFieldsRecordNone() {
        let partial = ProcessResourceSample(footprintBytes: 2048, cpuTimeNanos: nil, threads: nil, fds: nil)
        let record = makeSampler(values: [1: [partial]]).sample(now: Date())[0]
        XCTAssertEqual(fields(record)["footprint_kb"], "2")
        XCTAssertEqual(fields(record)["threads"], "none")
        XCTAssertEqual(fields(record)["fds"], "none")
    }

    func testHostsAreAnonymousAndNumberedByFirstSight() {
        var hosts = [
            ProcessResourceHostSample(key: "ssh://secret-host", load1: 1.23456, memoryPercent: 50),
        ]
        let sampler = makeSampler(values: [1: [sample(kb: 1, cpuMs: 0), sample(kb: 1, cpuMs: 0)]], hosts: { hosts })
        var records = sampler.sample(now: Date()).filter { $0.event == "host.sample" }
        XCTAssertEqual(fields(records[0])["host"], "h1")
        XCTAssertEqual(fields(records[0])["load1"], "1.23")
        XCTAssertEqual(fields(records[0])["mem_pct"], "50")
        hosts.append(ProcessResourceHostSample(key: "ssh://other", load1: 0.5, memoryPercent: 10.5))
        records = sampler.sample(now: Date()).filter { $0.event == "host.sample" }
        XCTAssertEqual(records.map { fields($0)["host"] }, ["h1", "h2"])
        let all = records.flatMap(\.fields).map(\.value).joined(separator: " ")
        XCTAssertFalse(all.contains("secret-host"))
        XCTAssertFalse(all.contains("other"))
    }
}
