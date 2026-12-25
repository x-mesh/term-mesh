import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// `RelayManualIO` stands in for the relay helper: PtyData in, KeyInput,
/// Resize and Stall frames out. No Ghostty surface is created here; the
/// feed goes to a recording closure in place of
/// `ghostty_surface_process_output`.
final class RelayManualIOTests: XCTestCase {
    private let ptyData: UInt8 = 0x01
    private let keyInput: UInt8 = 0x02
    private let resize: UInt8 = 0x03
    private let stall: UInt8 = 0x04
    private let goodbye: UInt8 = 0xFF

    private let fakeSurface = UnsafeMutableRawPointer(bitPattern: 0x1000)!

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Data] = []
        var onProcess: ((Data) -> Void)?
        func record(_ data: Data) {
            onProcess?(data)
            lock.lock(); chunks.append(data); lock.unlock()
        }
        var all: [Data] { lock.lock(); defer { lock.unlock() }; return chunks }
    }

    /// Manual IO is the default; only an explicit `0` restores the helper.
    func test_manualIOIsOnUnlessTheEnvironmentTurnsItOff() {
        XCTAssertTrue(RelayManualIO.isEnabled(environmentValue: nil))
        XCTAssertTrue(RelayManualIO.isEnabled(environmentValue: "1"))
        XCTAssertFalse(RelayManualIO.isEnabled(environmentValue: "0"))
        // Any other value, empty or "false" included, keeps the default.
        XCTAssertTrue(RelayManualIO.isEnabled(environmentValue: ""))
        XCTAssertTrue(RelayManualIO.isEnabled(environmentValue: "false"))
    }

    /// Moving a pane between a 1x and a 2x display (a Mac whose displays wake
    /// one after another does it too) ends on the grid it had, so the host is
    /// told nothing and its program does not redraw.
    @MainActor
    func test_aScaleChangeThatKeepsTheGridKeepsTheScreen() async throws {
        let io = RelayManualIO()
        let surface = TerminalSurface(
            tabId: UUID(), context: GHOSTTY_SURFACE_CONTEXT_SPLIT, configTemplate: nil, manualIO: io
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 850), styleMask: [.titled],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        surface.hostedView.frame = NSRect(x: 0, y: 0, width: 720, height: 850)
        window.contentView?.addSubview(surface.hostedView)
        window.orderFront(nil)
        let deadline = Date().addingTimeInterval(5)
        while surface.surface == nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let ghostty = try XCTUnwrap(surface.surface)
        // Out of the window, so its layout does not put the real scale back.
        surface.hostedView.removeFromSuperview()

        func move(toScale scale: CGFloat) async throws -> ghostty_surface_size_s {
            let backing = CGSize(width: 720 * scale, height: 850 * scale)
            surface.updateSize(
                width: 720, height: 850, xScale: scale, yScale: scale, layerScale: scale, backingSize: backing
            )
            try await Task.sleep(nanoseconds: 500_000_000)
            let size = ghostty_surface_size(ghostty)
            XCTAssertEqual(size.width_px, UInt32(backing.width), "the scale change did not reach the surface")
            return size
        }

        var grid = try await move(toScale: 1)
        let rows = Int(grid.rows), cols = Int(grid.columns)
        let lines = (1...rows).map { "R\($0)".padding(toLength: cols - 4, withPad: "=", startingAt: 0) + "END" }
        let paint = "\u{1b}[?1049h\u{1b}[2J" + lines.enumerated().map { "\u{1b}[\($0 + 1);1H\($1)" }.joined()
        try io.writeFrame(type: ptyData, payload: Data(paint.utf8))

        for scale in [2, 1, 2] as [CGFloat] {
            grid = try await move(toScale: scale)
            XCTAssertEqual([Int(grid.columns), Int(grid.rows)], [cols, rows])
            let text = try XCTUnwrap(TerminalController.readViewportGridText(ghostty))
            XCTAssertEqual(text.components(separatedBy: "\n").filter { !$0.isEmpty }, lines, "at \(scale)x")
        }
    }

    private func makeIO(_ recorder: Recorder) -> RelayManualIO {
        RelayManualIO(process: { _, data in recorder.record(data) })
    }

    private final class FrameBox: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [(type: UInt8, payload: Data, readAtNs: UInt64)] = []
        func append(_ frame: (type: UInt8, payload: Data, readAtNs: UInt64)) {
            lock.lock(); frames.append(frame); lock.unlock()
        }
        var all: [(type: UInt8, payload: Data, readAtNs: UInt64)] {
            lock.lock(); defer { lock.unlock() }; return frames
        }
    }

    /// Reads until `count` frames arrived or `timeout` passed, and returns
    /// what arrived either way.
    private func collect(
        _ io: RelayManualIO,
        count: Int,
        timeout: TimeInterval = 2
    ) async throws -> [(type: UInt8, payload: Data, readAtNs: UInt64)] {
        let stream = io.frames(inputBacklog: RelayInputBacklogTracker())
        let box = FrameBox()
        let reader = Task {
            for try await frame in stream {
                box.append(frame)
                if box.all.count >= count { break }
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while box.all.count < count, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        reader.cancel()
        return box.all
    }

    // MARK: Output

    func testOutputBeforeAttachIsFedInOrderOnAttach() throws {
        let recorder = Recorder()
        let io = makeIO(recorder)
        try io.writeFrame(type: ptyData, payload: Data("a".utf8))
        try io.writeFrame(type: ptyData, payload: Data("b".utf8))
        XCTAssertTrue(recorder.all.isEmpty)
        io.attach(fakeSurface)
        try io.writeFrame(type: ptyData, payload: Data("c".utf8))
        XCTAssertEqual(recorder.all, [Data("a".utf8), Data("b".utf8), Data("c".utf8)])
    }

    func testGoodbyeIsNotFedToTheSurface() throws {
        let recorder = Recorder()
        let io = makeIO(recorder)
        io.attach(fakeSurface)
        try io.writeFrame(type: goodbye, payload: Data("host-goodbye".utf8))
        try io.writeFrame(type: ptyData, payload: Data("x".utf8))
        XCTAssertEqual(recorder.all, [Data("x".utf8)])
    }

    // MARK: Teardown order: close the feeder, drain it, then free

    /// `free` must not run while a feed is still inside Ghostty, nothing may
    /// be fed after `retire`, and `retire` itself must not wait for the
    /// in-flight feed: main waiting on the feeder can deadlock against a feed
    /// parked on the app mailbox (docs/ghostty-fork.md, section 5).
    @MainActor
    func testRetireFreesOnlyAfterTheInFlightFeedAndNeverWaitsForIt() async throws {
        let recorder = Recorder()
        let io = makeIO(recorder)
        io.attach(fakeSurface)

        let feedEntered = DispatchSemaphore(value: 0)
        let releaseFeed = DispatchSemaphore(value: 0)
        recorder.onProcess = { data in
            if data == Data("slow".utf8) {
                feedEntered.signal()
                releaseFeed.wait()
            }
        }
        let writerDone = expectation(description: "slow write returns")
        DispatchQueue.global().async {
            try? io.writeFrame(type: self.ptyData, payload: Data("slow".utf8))
            writerDone.fulfill()
        }
        XCTAssertEqual(feedEntered.wait(timeout: .now() + 2), .success)

        var freed = false
        let freedExpectation = expectation(description: "free runs")
        let retireStarted = DispatchTime.now().uptimeNanoseconds
        io.retire {
            freed = true
            freedExpectation.fulfill()
        }
        let retireTook = DispatchTime.now().uptimeNanoseconds - retireStarted
        XCTAssertLessThan(retireTook, 50_000_000, "retire waited for the feeder")

        // The feed is still inside Ghostty: free must not have run.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(freed)

        releaseFeed.signal()
        await fulfillment(of: [writerDone, freedExpectation], timeout: 2)
        XCTAssertTrue(freed)

        // After retire nothing reaches Ghostty, and the writer sees a failure
        // the way a write to an exited helper failed.
        XCTAssertThrowsError(try io.writeFrame(type: ptyData, payload: Data("late".utf8)))
        XCTAssertEqual(recorder.all, [Data("slow".utf8)])
    }

    func testRetireFreesOnlyAfterInputCloseEvenWhenInputCloseIsLate() async throws {
        let recorder = Recorder()
        let io = makeIO(recorder)
        io.attach(fakeSurface)

        // Hold the input queue so closing input finishes late, after the
        // feeder is long idle.
        let inputHeld = DispatchSemaphore(value: 0)
        let releaseInput = DispatchSemaphore(value: 0)
        io.runOnInputQueueForTesting {
            inputHeld.signal()
            releaseInput.wait()
        }
        XCTAssertEqual(inputHeld.wait(timeout: .now() + 2), .success)

        var inputClosedAtFree: Bool?
        let freedExpectation = expectation(description: "free runs")
        io.retire {
            inputClosedAtFree = io.isInputClosedForTesting
            freedExpectation.fulfill()
        }

        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(inputClosedAtFree, "free ran before input was closed")
        XCTAssertFalse(io.isRetiredForTesting, "feeding stopped before input was closed")

        releaseInput.signal()
        await fulfillment(of: [freedExpectation], timeout: 2)
        XCTAssertEqual(inputClosedAtFree, true)
        XCTAssertTrue(io.isRetiredForTesting)
    }

    func testRetireEndsTheInputStream() async throws {
        let io = makeIO(Recorder())
        let stream = io.frames(inputBacklog: RelayInputBacklogTracker())
        await MainActor.run { io.retire {} }
        var count = 0
        for try await _ in stream { count += 1 }
        XCTAssertEqual(count, 0)
    }

    // MARK: Input

    func testKeysPassAndTerminalResponsesAreDropped() async throws {
        let io = makeIO(Recorder())
        io.receiveInput(Data("ls\r".utf8))
        io.receiveInput(Data("\u{1B}[2;1R".utf8))
        io.receiveInput(Data("\u{1B}[99;5u".utf8))
        let frames = try await collect(io, count: 2)
        XCTAssertEqual(frames.map(\.type), [keyInput, keyInput])
        XCTAssertEqual(frames.map(\.payload), [Data("ls\r".utf8), Data([0x03])])
        XCTAssertTrue(frames.allSatisfy { $0.readAtNs > 0 })
    }

    func testResponseSplitAcrossWritesIsDropped() async throws {
        let io = makeIO(Recorder())
        io.receiveInput(Data("\u{1B}".utf8))
        io.receiveInput(Data("]11;rgb:f8f8/efef/e7e7\u{1B}\\".utf8))
        io.receiveInput(Data("x".utf8))
        let frames = try await collect(io, count: 1)
        XCTAssertEqual(frames.map(\.payload), [Data("x".utf8)])
    }

    func testLoneEscapeIsSentAfterTheFlushTimeout() async throws {
        let io = makeIO(Recorder())
        let sent = DispatchTime.now().uptimeNanoseconds
        io.receiveInput(Data([0x1B]))
        let frames = try await collect(io, count: 1)
        XCTAssertEqual(frames.map(\.payload), [Data([0x1B])])
        let waited = (frames.first?.readAtNs ?? sent) - sent
        XCTAssertGreaterThanOrEqual(waited, UInt64(RelayInputFilter.sequenceFlushTimeoutMs - 5) * 1_000_000)
    }

    func testHandedOverKeysComeBackInOrderAndLaterKeysGoToTheSink() async throws {
        let io = makeIO(Recorder())
        let sink = TypedSink()
        io.noteGrid(cols: 80, rows: 24)
        io.receiveInput(Data("ls".utf8))
        io.receiveInput(Data("\u{1B}[2;1R".utf8))
        io.receiveInput(Data("\r".utf8))
        // Sizes and terminal responses are not typing.
        XCTAssertEqual(io.handOverTypedInput(to: { sink.append($0) }), Data("ls\r".utf8))
        // A key still on the termio thread at the hand-over, and one that
        // arrives after closing the waiting pane ended its input.
        io.receiveInput(Data("x".utf8))
        io.closeInput()
        io.receiveInput(Data("y".utf8))
        let deadline = Date().addingTimeInterval(2)
        while sink.all != Data("xy".utf8), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(sink.all, Data("xy".utf8))
        let frames = try await collect(io, count: 1, timeout: 0.2)
        XCTAssertEqual(frames.count, 0, "a session cannot read keys handed to another pane")
    }

    func testASequenceHeldAtTheHandOverReachesTheSinkWhenItTimesOut() async throws {
        let io = makeIO(Recorder())
        let sink = TypedSink()
        io.receiveInput(Data([0x1B]))
        XCTAssertEqual(io.handOverTypedInput(to: { sink.append($0) }), Data())
        let deadline = Date().addingTimeInterval(2)
        while sink.all.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(sink.all, Data([0x1B]))
    }

    // MARK: Size

    func testGridChangesBecomeResizeFramesAndRepeatsAreDropped() async throws {
        let io = makeIO(Recorder())
        io.noteGrid(cols: 80, rows: 24)
        io.noteGrid(cols: 80, rows: 24)
        io.noteGrid(cols: 0, rows: 24)
        io.noteGrid(cols: 0x1234, rows: 0xABCD)
        let frames = try await collect(io, count: 2)
        XCTAssertEqual(frames.map(\.type), [resize, resize])
        // cols, rows as little-endian u16, like the helper's resize payload.
        XCTAssertEqual(frames.map(\.payload), [Data([80, 0, 24, 0]), Data([0x34, 0x12, 0xCD, 0xAB])])
    }

    func testAFailureNoticeTakesOnlyTheKeysTypedAfterIt() async throws {
        let recorder = Recorder()
        let io = makeIO(recorder)
        io.attach(fakeSurface)
        let answers = TypedSink()
        io.receiveInput(Data("ls\r".utf8))
        try await Task.sleep(nanoseconds: 50_000_000)
        io.showFailureNotice("gone\r\n") { answers.append($0) }
        io.receiveInput(Data("\r".utf8))
        let deadline = Date().addingTimeInterval(2)
        while answers.all.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(answers.all, Data("\r".utf8), "the command typed while waiting is not the answer")
        XCTAssertEqual(recorder.all, [Data("gone\r\n".utf8)])
        let frames = try await collect(io, count: 1, timeout: 0.2)
        XCTAssertEqual(frames.count, 0, "no session reads input while the notice shows")
    }

    func testAFailureNoticeEndsTheSessionAlreadyReadingInput() async throws {
        let io = makeIO(Recorder())
        let answers = TypedSink()
        let stream = io.frames(inputBacklog: RelayInputBacklogTracker())
        let box = FrameBox()
        let ended = DoneFlag()
        let reader = Task {
            for try await frame in stream { box.append(frame) }
            ended.set()
        }
        defer { reader.cancel() }
        io.receiveInput(Data("x".utf8))
        let started = Date().addingTimeInterval(2)
        while box.all.isEmpty, Date() < started {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(box.all.map(\.payload), [Data("x".utf8)], "the session was reading input")

        io.showFailureNotice("gone\r\n") { answers.append($0) }
        let endBy = Date().addingTimeInterval(2)
        while !ended.isSet, Date() < endBy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(ended.isSet, "the notice ends the stream the session was reading")
        io.receiveInput(Data("\r".utf8))
        let deadline = Date().addingTimeInterval(2)
        while answers.all.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(answers.all, Data("\r".utf8), "keys after the notice answer it")
        XCTAssertEqual(box.all.count, 1, "the ended session read nothing after the notice")
    }

    func testKeysAfterARetryGoToTheNextSessionWithThePaneSize() async throws {
        let io = makeIO(Recorder())
        let answers = TypedSink()
        io.noteGrid(cols: 80, rows: 24)
        io.receiveInput(Data("x".utf8))
        try await Task.sleep(nanoseconds: 50_000_000)
        io.showFailureNotice("gone\r\n") { answers.append($0) }
        io.resumeSessionInput()
        io.receiveInput(Data("y".utf8))
        try await Task.sleep(nanoseconds: 50_000_000)
        let frames = try await collect(io, count: 2)
        XCTAssertEqual(frames.map(\.type), [resize, keyInput])
        XCTAssertEqual(frames.last?.payload, Data("y".utf8))
        XCTAssertEqual(answers.all, Data())
    }

    func testFramesBeforeTheReaderStartsAreKeptInOrder() async throws {
        let io = makeIO(Recorder())
        io.noteGrid(cols: 100, rows: 30)
        io.receiveInput(Data("a".utf8))
        try await Task.sleep(nanoseconds: 50_000_000)
        let frames = try await collect(io, count: 2)
        XCTAssertEqual(frames.map(\.type), [resize, keyInput])
    }

    // MARK: Stall report

    func testSlowFeedIsReportedOnceAsAStallFrame() async throws {
        let recorder = Recorder()
        recorder.onProcess = { _ in Thread.sleep(forTimeInterval: 0.22) }
        let io = makeIO(recorder)
        io.attach(fakeSurface)
        try io.writeFrame(type: ptyData, payload: Data(repeating: 0x41, count: 10))
        try io.writeFrame(type: ptyData, payload: Data(repeating: 0x41, count: 10))
        let frames = try await collect(io, count: 2, timeout: 0.5)
        XCTAssertEqual(frames.map(\.type), [stall], "a second stall within 5s must not be reported")
        let payload = try XCTUnwrap(frames.first?.payload)
        XCTAssertEqual(payload.count, 16)
        let ms = payload.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self)) }
        let total = payload.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
        XCTAssertGreaterThanOrEqual(ms, 200)
        XCTAssertEqual(total, 10)
    }
}

private final class DoneFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var isSet: Bool { lock.withLock { done } }
    func set() { lock.withLock { done = true } }
}

private final class TypedSink: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    var all: Data { lock.withLock { data } }
    func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
}
