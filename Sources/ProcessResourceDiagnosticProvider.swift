import Foundation

enum ProcessResourceDiagnostics {
    static let id = "process-resource"

    @MainActor
    static func makeProvider(center: DiagnosticCenter) -> SampledDiagnosticProvider {
        SampledDiagnosticProvider(
            id: id,
            title: "Process & Resource",
            symptom: "Resource usage grows",
            isImplemented: false,
            recorder: DiagnosticSessionRecorder(id: id),
            sampler: EmptyDiagnosticSampler()
        )
    }
}
