import Foundation

enum SurfaceRenderDiagnostics {
    static let id = "surface-render"

    @MainActor
    static func makeProvider(center: DiagnosticCenter) -> SampledDiagnosticProvider {
        SampledDiagnosticProvider(
            id: id,
            title: "Surface & Render",
            symptom: "Blank pane or render stall",
            isImplemented: false,
            recorder: DiagnosticSessionRecorder(id: id),
            sampler: EmptyDiagnosticSampler()
        )
    }
}
