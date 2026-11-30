import Foundation

enum DiagnosticTraceState: String, Equatable {
    case recording
    case stopped
    case full
    case failed
}

enum DiagnosticTraceEndReason: String, Equatable {
    case user
    case timer
    case full
    case writeFailure
    case uiStoppedExternalActive
    case externalSourceStopped
    case unavailable
}

struct DiagnosticTraceEnablement: Equatable {
    let uiSession: Bool
    let marker: Bool
    let environment: Bool

    var effective: Bool { uiSession || marker || environment }
    var external: Bool { marker || environment }

    var activeSources: [String] {
        var result: [String] = []
        if uiSession { result.append("uiSession") }
        if marker { result.append("marker") }
        if environment { result.append("environment") }
        return result
    }
}

struct DiagnosticTraceStatus: Equatable {
    let state: DiagnosticTraceState
    let endReason: DiagnosticTraceEndReason?
    let enablement: DiagnosticTraceEnablement
    let bytesWritten: UInt64
    let eventCount: UInt64
    let writeSucceeded: Bool?
    let writeFailure: String?
    let startedAt: Date?
    let stoppedAt: Date?

    var externalRecording: Bool { state == .recording && enablement.external }
}

enum DiagnosticTraceDeleteResult: Equatable {
    case deleted(externalRecordingRemains: Bool)
    case failed(String, externalRecordingRemains: Bool)
}

@MainActor
protocol DiagnosticTraceProvider: AnyObject {
    var id: String { get }
    var title: String { get }
    var status: DiagnosticTraceStatus { get }
    func start()
    func stop()
    func previewTail(maxBytes: Int) -> String
    func export(to url: URL) throws
    @discardableResult
    func delete() -> DiagnosticTraceDeleteResult
}
