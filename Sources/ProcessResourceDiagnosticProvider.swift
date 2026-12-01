import Darwin
import Foundation

struct ProcessResourceSample: Equatable {
    var footprintBytes: UInt64?
    var cpuTimeNanos: UInt64?
    var threads: Int?
    var fds: Int?
}

struct ProcessResourceHostSample: Equatable {
    var key: String
    var load1: Double
    var memoryPercent: Double
}

enum ProcessResourceDiagnostics {
    static let id = "process-resource"

    @MainActor
    static func makeProvider(center: DiagnosticCenter) -> SampledDiagnosticProvider {
        SampledDiagnosticProvider(
            id: id,
            title: "Process & Resource",
            symptom: "Resource usage grows",
            isImplemented: true,
            recorder: DiagnosticSessionRecorder(id: id),
            sampler: ProcessResourceSampler(
                daemonPID: { center.daemonStatus?.pid.map { pid_t($0) } },
                // Read the panes directly: the center refreshes its snapshot
                // only while the Diagnostics window is visible, and recording
                // continues after the window closes.
                hosts: { hostSamples(from: PeerClientCoordinator.shared.diagnosticsPaneSnapshots()) }
            )
        )
    }

    /// Reuses the host stats the relay panes already carry, so a sample never
    /// sends an RPC. Panes on one host share one reading.
    @MainActor
    static func hostSamples(from panes: [RelayPaneSnapshot]) -> [ProcessResourceHostSample] {
        var seen = Set<String>()
        var result: [ProcessResourceHostSample] = []
        for pane in panes {
            guard let resources = pane.hostResources, seen.insert(pane.hostKey).inserted else { continue }
            result.append(
                ProcessResourceHostSample(
                    key: pane.hostKey,
                    load1: resources.load1M,
                    memoryPercent: resources.memoryPercent
                )
            )
        }
        return result
    }

    /// `ri_user_time` and `ri_system_time` are mach absolute time units on
    /// Apple silicon and nanoseconds on Intel; the timebase converts both.
    nonisolated static func machTicksToNanos(_ ticks: UInt64) -> UInt64 {
        var info = mach_timebase_info_data_t()
        guard mach_timebase_info(&info) == KERN_SUCCESS, info.denom != 0 else { return ticks }
        let (product, overflow) = ticks.multipliedReportingOverflow(by: UInt64(info.numer))
        if overflow { return ticks / UInt64(info.denom) &* UInt64(info.numer) }
        return product / UInt64(info.denom)
    }

    /// Nil when no field could be read, which is how a missing pid shows up.
    nonisolated static func measure(pid: pid_t) -> ProcessResourceSample? {
        guard pid > 0 else { return nil }
        var sample = ProcessResourceSample()

        var rusage = rusage_info_v4()
        let rusageResult = withUnsafeMutablePointer(to: &rusage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        if rusageResult == 0 {
            sample.footprintBytes = rusage.ri_phys_footprint
            sample.cpuTimeNanos = machTicksToNanos(rusage.ri_user_time &+ rusage.ri_system_time)
        }
        if pid == getpid() {
            var vm = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &vm) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            if kr == KERN_SUCCESS { sample.footprintBytes = vm.phys_footprint }
        }

        var taskInfo = proc_taskinfo()
        let taskSize = Int32(MemoryLayout<proc_taskinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, taskSize) == taskSize {
            sample.threads = Int(taskInfo.pti_threadnum)
        }

        // PROC_PIDLISTFDS returns 0 for a pid that does not exist, so it only
        // counts once another source has confirmed the process.
        let fdBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        if fdBytes >= 0, sample.footprintBytes != nil || sample.threads != nil {
            sample.fds = Int(fdBytes) / MemoryLayout<proc_fdinfo>.stride
        }

        if sample.footprintBytes == nil, sample.cpuTimeNanos == nil, sample.threads == nil, sample.fds == nil {
            return nil
        }
        return sample
    }
}

/// Measures the app and daemon processes (two pids) once per tick and reads
/// peer host numbers the diagnostics snapshot already holds.
final class ProcessResourceSampler: DiagnosticSampler {
    static let footprintJumpRatio = 1.25
    static let fdJumpCount = 64

    typealias Measure = (pid_t) -> ProcessResourceSample?

    private struct Previous {
        var pid: pid_t
        var cpuNanos: UInt64?
        var footprintKB: UInt64?
        var fds: Int?
    }

    private let measure: Measure
    private let appPID: pid_t
    private let daemonPID: @MainActor () -> pid_t?
    private let hosts: @MainActor () -> [ProcessResourceHostSample]
    private var previous: [String: Previous] = [:]
    private var hostNumbers: [String: Int] = [:]

    init(
        measure: @escaping Measure = { ProcessResourceDiagnostics.measure(pid: $0) },
        appPID: pid_t = getpid(),
        daemonPID: @escaping @MainActor () -> pid_t?,
        hosts: @escaping @MainActor () -> [ProcessResourceHostSample]
    ) {
        self.measure = measure
        self.appPID = appPID
        self.daemonPID = daemonPID
        self.hosts = hosts
    }

    @MainActor func reset() {
        previous = [:]
        hostNumbers = [:]
    }

    @MainActor func sample(now: Date) -> [DiagnosticSampleRecord] {
        var records: [DiagnosticSampleRecord] = []
        appendProcess("app", pid: appPID, to: &records)
        if let pid = daemonPID(), pid > 0 {
            appendProcess("daemon", pid: pid, to: &records)
        } else {
            previous["daemon"] = nil
        }
        appendHosts(to: &records)
        return records
    }

    @MainActor private func appendProcess(_ name: String, pid: pid_t, to records: inout [DiagnosticSampleRecord]) {
        guard let sample = measure(pid) else {
            previous[name] = nil
            return
        }
        // A new pid is a new process: nothing from the old one compares.
        let prior = previous[name].flatMap { $0.pid == pid ? $0 : nil }
        let footprintKB = sample.footprintBytes.map { $0 / 1024 }

        var cpuDelta: UInt64 = 0
        var didReset = false
        if let cpu = sample.cpuTimeNanos, let last = prior?.cpuNanos {
            if cpu >= last {
                cpuDelta = (cpu - last) / 1_000_000
            } else {
                didReset = true
            }
        } else if prior == nil {
            didReset = true
        }

        var fields: [(key: String, value: String)] = [
            ("proc", name),
            ("footprint_kb", footprintKB.map(String.init) ?? "none"),
            ("cpu_ms_delta", String(cpuDelta)),
            ("threads", sample.threads.map(String.init) ?? "none"),
            ("fds", sample.fds.map(String.init) ?? "none"),
        ]
        if didReset { fields.append(("reset", "1")) }
        records.append(DiagnosticSampleRecord("proc.sample", fields))

        if !didReset {
            if let from = prior?.footprintKB, let to = footprintKB,
               Double(to) >= Double(from) * Self.footprintJumpRatio, to > from {
                records.append(Self.jump(name, "footprint_kb", from: String(from), to: String(to)))
            }
            if let from = prior?.fds, let to = sample.fds, to - from >= Self.fdJumpCount {
                records.append(Self.jump(name, "fds", from: String(from), to: String(to)))
            }
        }

        previous[name] = Previous(
            pid: pid,
            cpuNanos: sample.cpuTimeNanos ?? prior?.cpuNanos,
            footprintKB: footprintKB,
            fds: sample.fds
        )
    }

    @MainActor private func appendHosts(to records: inout [DiagnosticSampleRecord]) {
        let samples = hosts()
        let unseen = samples.filter { hostNumbers[$0.key] == nil }.map(\.key).sorted()
        for key in unseen where hostNumbers[key] == nil {
            hostNumbers[key] = hostNumbers.count + 1
        }
        for host in samples {
            guard let number = hostNumbers[host.key] else { continue }
            records.append(
                DiagnosticSampleRecord("host.sample", [
                    ("host", "h\(number)"),
                    ("load1", Self.decimal(host.load1)),
                    ("mem_pct", Self.decimal(host.memoryPercent)),
                ])
            )
        }
    }

    private static func jump(_ proc: String, _ field: String, from: String, to: String) -> DiagnosticSampleRecord {
        DiagnosticSampleRecord("proc.jump", [("proc", proc), ("field", field), ("from", from), ("to", to)])
    }

    static func decimal(_ value: Double) -> String {
        guard value.isFinite else { return "none" }
        var text = String(format: "%.2f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text == "-0" ? "0" : text
    }
}
