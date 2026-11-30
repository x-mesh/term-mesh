import Foundation

enum RelayConnectionDiagnostics {
    static let id = "relay-connection"

    @MainActor
    static func makeProvider(center: DiagnosticCenter) -> SampledDiagnosticProvider {
        SampledDiagnosticProvider(
            id: id,
            title: "Relay Connection",
            symptom: "Remote pane stops updating",
            isImplemented: false,
            recorder: DiagnosticSessionRecorder(id: id),
            sampler: EmptyDiagnosticSampler()
        )
    }
}
