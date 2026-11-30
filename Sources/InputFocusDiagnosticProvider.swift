import Combine
import Foundation

@MainActor
final class InputFocusDiagnosticProvider: ObservableObject, DiagnosticTraceProvider {
    typealias Clock = () -> Date

    let id = "input-focus"
    let title = "Input & Focus"

    @Published private(set) var status: DiagnosticTraceStatus
    @Published private(set) var preview: String = ""

    private let duration: TimeInterval
    private let clock: Clock
    private var timerTask: Task<Void, Never>?

    init(duration: TimeInterval = 600, clock: @escaping Clock = Date.init) {
        self.duration = max(0, duration)
        self.clock = clock
        status = IMETrace.status()
    }

    deinit { timerTask?.cancel() }

    func start() {
        status = IMETrace.startUISession(now: clock())
        scheduleTimer()
    }

    func stop() {
        timerTask?.cancel()
        timerTask = nil
        status = IMETrace.stopUISession(now: clock())
    }

    func refresh() { status = IMETrace.status() }

    func previewTail(maxBytes: Int = 12 * 1024) -> String {
        preview = IMETrace.previewTail(maxBytes: min(maxBytes, 64 * 1024))
        status = IMETrace.status()
        return preview
    }

    func export(to url: URL) throws { try IMETrace.export(to: url) }

    @discardableResult
    func delete() -> DiagnosticTraceDeleteResult {
        timerTask?.cancel()
        timerTask = nil
        let result = IMETrace.delete()
        preview = ""
        status = IMETrace.status()
        return result
    }

    func tick() {
        guard status.enablement.uiSession, let startedAt = status.startedAt else { return }
        if clock().timeIntervalSince(startedAt) >= duration {
            timerTask?.cancel()
            timerTask = nil
            status = IMETrace.stopUISession(reason: .timer, now: clock())
        } else {
            status = IMETrace.status()
        }
    }

    private func scheduleTimer() {
        timerTask?.cancel()
        let interval = UInt64(max(0.01, min(1, duration / 10)) * 1_000_000_000)
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.tick() }
            }
        }
    }
}
