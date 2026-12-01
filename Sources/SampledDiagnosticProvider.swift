import Combine
import Foundation

struct DiagnosticSampleRecord: Equatable {
    let event: String
    let fields: [(key: String, value: String)]

    init(_ event: String, _ fields: [(key: String, value: String)]) {
        self.event = event
        self.fields = fields
    }

    static func == (lhs: DiagnosticSampleRecord, rhs: DiagnosticSampleRecord) -> Bool {
        lhs.event == rhs.event
            && lhs.fields.map(\.key) == rhs.fields.map(\.key)
            && lhs.fields.map(\.value) == rhs.fields.map(\.value)
    }
}

/// Reads existing counters once per tick. `sample` runs on the main actor, so
/// it must only collect numbers; formatting and file I/O happen off-main.
protocol DiagnosticSampler: AnyObject {
    @MainActor func reset()
    @MainActor func sample(now: Date) -> [DiagnosticSampleRecord]
}

/// A session provider that polls a sampler while recording and never touches
/// an input, output, or render hot path.
@MainActor
final class SampledDiagnosticProvider: ObservableObject, DiagnosticTraceProvider {
    typealias Clock = () -> Date

    let id: String
    let title: String
    let symptom: String
    let isImplemented: Bool
    let duration: TimeInterval

    @Published private(set) var status: DiagnosticTraceStatus
    @Published private(set) var preview: String = ""

    private let interval: TimeInterval
    private let recorder: DiagnosticSessionRecorder
    private let sampler: DiagnosticSampler
    private let clock: Clock
    private let writeQueue: DispatchQueue
    private var timerTask: Task<Void, Never>?

    init(
        id: String,
        title: String,
        symptom: String,
        isImplemented: Bool,
        interval: TimeInterval = 1,
        duration: TimeInterval = 600,
        recorder: DiagnosticSessionRecorder,
        sampler: DiagnosticSampler,
        clock: @escaping Clock = Date.init
    ) {
        self.id = id
        self.title = title
        self.symptom = symptom
        self.isImplemented = isImplemented
        self.interval = max(0.01, interval)
        self.duration = max(0, duration)
        self.recorder = recorder
        self.sampler = sampler
        self.clock = clock
        writeQueue = DispatchQueue(label: "term-mesh.diagnostics.\(id).write", qos: .utility)
        status = recorder.status()
    }

    deinit { timerTask?.cancel() }

    var isRecording: Bool { status.state == .recording }

    func start() {
        guard isImplemented, status.state != .recording else { return }
        sampler.reset()
        status = recorder.start(now: clock())
        guard status.state == .recording else { return }
        scheduleTimer()
    }

    func stop() {
        cancelTimer()
        // Let samples taken before Stop reach the log.
        writeQueue.sync {}
        status = recorder.stop(reason: .user, now: clock())
    }

    func refresh() { status = recorder.status() }

    func previewTail(maxBytes: Int = 12 * 1024) -> String {
        writeQueue.sync {}
        preview = recorder.previewTail(maxBytes: min(maxBytes, 64 * 1024))
        status = recorder.status()
        return preview
    }

    func export(to url: URL) throws {
        writeQueue.sync {}
        try recorder.export(to: url)
    }

    @discardableResult
    func delete() -> DiagnosticTraceDeleteResult {
        // Stop the timer before the file goes: a pending write then finds the
        // recorder stopped and cannot recreate the file.
        cancelTimer()
        writeQueue.sync {}
        let result = recorder.delete()
        preview = ""
        status = recorder.status()
        return result
    }

    /// One sampling step. Internal so tests can drive it without a timer.
    func tick() {
        let now = clock()
        status = recorder.status()
        guard status.state == .recording else {
            cancelTimer()
            return
        }
        if let startedAt = status.startedAt, now.timeIntervalSince(startedAt) >= duration {
            cancelTimer()
            status = recorder.stop(reason: .timer, now: now)
            return
        }
        let records = sampler.sample(now: now)
        guard !records.isEmpty else { return }
        let recorder = recorder
        let session = recorder.currentSession
        writeQueue.async {
            for record in records {
                guard recorder.record(record.event, fields: record.fields, session: session) else { return }
            }
        }
    }

    /// Waits for queued writes. Tests use it to read the file deterministically.
    func flushWrites() {
        writeQueue.sync {}
        status = recorder.status()
    }

    private func cancelTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    private func scheduleTimer() {
        cancelTimer()
        let nanos = UInt64(interval * 1_000_000_000)
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
    }
}

/// Sampler for a provider whose collection is not implemented yet.
final class EmptyDiagnosticSampler: DiagnosticSampler {
    func reset() {}
    func sample(now: Date) -> [DiagnosticSampleRecord] { [] }
}
