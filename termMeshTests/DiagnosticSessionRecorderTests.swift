import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class DiagnosticSessionRecorderTests: XCTestCase {
    private var directory: URL!
    private var now = Date(timeIntervalSince1970: 100)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("term-mesh-diag-recorder-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try super.tearDownWithError()
    }

    private func recorder(maxBytes: UInt64 = 1024 * 1024, directory: URL? = nil) -> DiagnosticSessionRecorder {
        DiagnosticSessionRecorder(id: "test", directory: directory ?? self.directory, maxBytes: maxBytes) { [weak self] in
            self?.now ?? Date(timeIntervalSince1970: 100)
        }
    }

    func testRecordWritesOnlyWhileRecording() throws {
        let recorder = recorder()
        XCTAssertFalse(recorder.record("before", fields: [("k", "1")]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorder.url.path))

        let started = recorder.start()
        XCTAssertEqual(started.state, .recording)
        XCTAssertTrue(started.enablement.uiSession)
        XCTAssertFalse(started.enablement.external)
        XCTAssertTrue(recorder.record("sample", fields: [("k", "1")]))

        let stopped = recorder.stop()
        XCTAssertEqual(stopped.state, .stopped)
        XCTAssertEqual(stopped.endReason, .user)
        XCTAssertEqual(stopped.eventCount, 1)
        XCTAssertFalse(recorder.record("after", fields: [("k", "2")]))

        let text = try String(contentsOf: recorder.url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("# diag provider=test v=1 "))
        XCTAssertTrue(text.contains(" sample k=1\n"))
        XCTAssertFalse(text.contains("before"))
        XCTAssertFalse(text.contains("after"))
    }

    func testFieldsAreReducedToTokenAlphabetAndTruncated() throws {
        let recorder = recorder()
        recorder.start()
        let long = String(repeating: "a", count: 100)
        XCTAssertTrue(recorder.record("ev ent", fields: [
            ("host name", "/Users/me/secret path"),
            ("long", long),
            ("korean", "한글"),
            ("", "dropped"),
        ]))
        let text = try String(contentsOf: recorder.url, encoding: .utf8)
        XCTAssertTrue(text.contains(" ev_ent host_name=_Users_me_secret_path long=\(String(repeating: "a", count: 64)) korean=__\n"))
        XCTAssertFalse(text.contains("/Users/me"))
        XCTAssertFalse(text.contains("한글"))
        XCTAssertFalse(text.contains("dropped"))
    }

    func testReachingByteLimitEndsAsFull() {
        let recorder = recorder(maxBytes: 200)
        recorder.start()
        var writes = 0
        while recorder.record("sample", fields: [("value", "0123456789")]) { writes += 1 }
        let status = recorder.status()
        XCTAssertGreaterThan(writes, 0)
        XCTAssertEqual(status.state, .full)
        XCTAssertEqual(status.endReason, .full)
        XCTAssertLessThanOrEqual(status.bytesWritten, 200)
        XCTAssertFalse(recorder.record("sample", fields: []))
        XCTAssertEqual(recorder.start().state, .full)

        recorder.delete()
        XCTAssertEqual(recorder.start().state, .recording)
    }

    func testWriteFailureEndsAsFailedAndStopsWriting() throws {
        let blocker = directory.appendingPathComponent("blocker")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: blocker.path, contents: Data("x".utf8)))
        // A regular file where the log directory should be makes every write fail.
        let recorder = recorder(directory: blocker)
        recorder.start()
        XCTAssertFalse(recorder.record("sample", fields: [("k", "1")]))
        let status = recorder.status()
        XCTAssertEqual(status.state, .failed)
        XCTAssertEqual(status.endReason, .writeFailure)
        XCTAssertEqual(status.writeSucceeded, false)
        XCTAssertNotNil(status.writeFailure)
        XCTAssertFalse(recorder.record("sample", fields: [("k", "2")]))
    }

    func testDeleteWhileRecordingStopsAndRemovesFile() {
        let recorder = recorder()
        recorder.start()
        XCTAssertTrue(recorder.record("sample", fields: [("k", "1")]))

        XCTAssertEqual(recorder.delete(), .deleted(externalRecordingRemains: false))
        let status = recorder.status()
        XCTAssertEqual(status.state, .stopped)
        XCTAssertEqual(status.eventCount, 0)
        XCTAssertEqual(status.bytesWritten, 0)
        XCTAssertFalse(recorder.record("late", fields: []))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorder.url.path))
    }

    func testWriteQueuedInEarlierSessionDoesNotLandInNextSession() throws {
        let recorder = recorder()
        recorder.start()
        let first = recorder.currentSession
        recorder.stop()
        recorder.start()
        XCTAssertFalse(recorder.record("stale", fields: [], session: first))
        XCTAssertTrue(recorder.record("fresh", fields: [], session: recorder.currentSession))
        let text = try String(contentsOf: recorder.url, encoding: .utf8)
        XCTAssertFalse(text.contains("stale"))
        XCTAssertTrue(text.contains("fresh"))
    }

    func testNewRecorderOverAFullLogStartsAsFull() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let first = recorder(maxBytes: 100)
        try Data(repeating: 0x61, count: 100).write(to: first.url)
        let second = recorder(maxBytes: 100)
        let status = second.start()
        XCTAssertEqual(status.state, .full)
        XCTAssertEqual(status.endReason, .full)
        XCTAssertFalse(second.record("sample", fields: []))
    }

    func testDeleteFailureReportsFailedState() throws {
        let recorder = recorder()
        recorder.start()
        XCTAssertTrue(recorder.record("sample", fields: [("k", "1")]))
        // A read-only directory refuses to unlink the log inside it.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        guard case .failed(_, let externalRemains) = recorder.delete() else {
            return XCTFail("delete should fail in a read-only directory")
        }
        XCTAssertFalse(externalRemains)
        let status = recorder.status()
        XCTAssertEqual(status.state, .failed)
        XCTAssertEqual(status.endReason, .writeFailure)
        XCTAssertNotNil(status.writeFailure)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.url.path))
    }

    func testFailedExportKeepsExistingDestination() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let recorder = recorder()
        let destination = directory.appendingPathComponent("export.log")
        try Data("old".utf8).write(to: destination)
        // No log exists yet, so the copy fails.
        XCTAssertThrowsError(try recorder.export(to: destination))
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "old")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".partial") }
        XCTAssertEqual(leftovers, [])
    }

    func testPreviewTailIsBoundedAndExportCopiesFile() throws {
        let recorder = recorder()
        recorder.start()
        for index in 0..<50 { recorder.record("sample", fields: [("i", String(index))]) }
        let tail = recorder.previewTail(maxBytes: 64)
        XCTAssertLessThanOrEqual(tail.utf8.count, 64)
        XCTAssertTrue(tail.hasSuffix("i=49\n"))

        let destination = directory.appendingPathComponent("export.log")
        try Data("old".utf8).write(to: destination)
        try recorder.export(to: destination)
        XCTAssertEqual(try Data(contentsOf: destination), try Data(contentsOf: recorder.url))
    }
}
