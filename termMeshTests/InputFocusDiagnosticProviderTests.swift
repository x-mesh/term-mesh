import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

@MainActor
final class InputFocusDiagnosticProviderTests: XCTestCase {
    private var directory: URL!
    private var traceURL: URL!
    private var now = Date(timeIntervalSince1970: 100)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-ime-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        traceURL = directory.appendingPathComponent("trace.log")
        IMETrace.configureForTesting(path: traceURL.path, marker: false, environment: false) { [weak self] in
            self?.now ?? Date(timeIntervalSince1970: 100)
        }
    }

    override func tearDownWithError() throws {
        IMETrace.resetTestingConfiguration()
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    func testEnablementSourcesAreIndependentAndUIStopLeavesExternalRecording() {
        IMETrace.configureForTesting(path: traceURL.path, marker: true, environment: false) { [weak self] in
            self?.now ?? Date(timeIntervalSince1970: 100)
        }
        let provider = InputFocusDiagnosticProvider(duration: 600) { [weak self] in
            self?.now ?? Date(timeIntervalSince1970: 100)
        }

        provider.start()
        XCTAssertEqual(provider.status.enablement.activeSources, ["uiSession", "marker"])
        provider.stop()

        XCTAssertFalse(provider.status.enablement.uiSession)
        XCTAssertTrue(provider.status.enablement.marker)
        XCTAssertTrue(provider.status.externalRecording)
        XCTAssertEqual(provider.status.endReason, .uiStoppedExternalActive)
    }

    func testTimerStopsOnlyUISession() {
        let provider = InputFocusDiagnosticProvider(duration: 10) { [weak self] in
            self?.now ?? Date(timeIntervalSince1970: 100)
        }
        provider.start()
        XCTAssertEqual(provider.status.state, .recording)

        now = now.addingTimeInterval(11)
        provider.tick()

        XCTAssertEqual(provider.status.state, .stopped)
        XCTAssertEqual(provider.status.endReason, .timer)
        XCTAssertFalse(provider.status.enablement.uiSession)
        XCTAssertFalse(provider.status.enablement.effective)
    }

    func testFullStateStopsUIRecordingAtInjectedLimit() {
        IMETrace.configureForTesting(path: traceURL.path, maxBytes: 100, marker: false, environment: false) { [weak self] in
            self?.now ?? Date(timeIntervalSince1970: 100)
        }
        _ = IMETrace.startUISession(now: now)
        XCTAssertFalse(IMETrace.record("ime.insert", surface: nil, ["shape=\(IMETrace.shape("한"))"]))

        let status = IMETrace.status()
        XCTAssertEqual(status.state, .full)
        XCTAssertEqual(status.endReason, .full)
        XCTAssertFalse(status.enablement.uiSession)
    }

    func testWriteFailureIsReported() {
        let failurePath = directory.appendingPathComponent("directory-as-file")
        try? FileManager.default.createDirectory(at: failurePath, withIntermediateDirectories: true)
        IMETrace.configureForTesting(path: failurePath.path, marker: false, environment: false) { [weak self] in
            self?.now ?? Date(timeIntervalSince1970: 100)
        }
        _ = IMETrace.startUISession(now: now)

        XCTAssertFalse(IMETrace.record("ime.insert", surface: nil, ["shape=n=1,jamo=1"]))
        let status = IMETrace.status()
        XCTAssertEqual(status.state, .failed)
        XCTAssertEqual(status.endReason, .writeFailure)
        XCTAssertEqual(status.writeSucceeded, false)
        XCTAssertNotNil(status.writeFailure)
    }

    func testDeleteStopsUISessionAndReportsExternalSource() {
        IMETrace.configureForTesting(path: traceURL.path, marker: true, environment: false) { [weak self] in
            self?.now ?? Date(timeIntervalSince1970: 100)
        }
        _ = IMETrace.startUISession(now: now)
        XCTAssertTrue(IMETrace.record("ime.insert", surface: nil, ["shape=n=1,jamo=1"]))

        let result = IMETrace.delete()
        XCTAssertEqual(result, .deleted(externalRecordingRemains: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: traceURL.path))
        XCTAssertFalse(IMETrace.status().enablement.uiSession)
        XCTAssertTrue(IMETrace.status().enablement.marker)
    }

    func testPreviewIsTailBoundedAndPlaintextIsNotRecorded() {
        let provider = InputFocusDiagnosticProvider(duration: 600) { [weak self] in
            self?.now ?? Date(timeIntervalSince1970: 100)
        }
        provider.start()
        XCTAssertTrue(IMETrace.record(
            "ime.insert", surface: nil,
            ["shape=\(IMETrace.shape("hunter2"))", "text=hunter2", "clipboard=private text"]
        ))

        let preview = provider.previewTail(maxBytes: 32)
        XCTAssertLessThanOrEqual(preview.utf8.count, 32)
        XCTAssertFalse(preview.contains("hunter2"))
        XCTAssertFalse(preview.contains("private text"))
        XCTAssertTrue(preview.contains("shape=") || preview.isEmpty)
    }
}
