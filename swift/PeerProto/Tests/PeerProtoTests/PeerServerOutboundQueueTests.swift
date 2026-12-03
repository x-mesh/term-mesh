import XCTest
@testable import PeerProto

private actor OutboundQueueGate {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func waitUntilReleased() async {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class OutboundQueueDropRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var total = PeerServerOutboundQueueDrop()

    func record(_ drop: PeerServerOutboundQueueDrop) {
        lock.lock()
        defer { lock.unlock() }
        total.chunks += drop.chunks
        total.bytes += drop.bytes
    }

    func snapshot() -> PeerServerOutboundQueueDrop {
        lock.lock()
        defer { lock.unlock() }
        return total
    }
}

private final class OutboundQueueWatermarkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [(percent: Int, snapshot: PeerServerOutboundQueueSnapshot)] = []

    func record(percent: Int, snapshot: PeerServerOutboundQueueSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        records.append((percent, snapshot))
    }

    func snapshot() -> [(percent: Int, snapshot: PeerServerOutboundQueueSnapshot)] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }
}

private actor OutboundQueueSendCounter {
    private var count = 0

    func nextSucceeds() -> Bool {
        count += 1
        return count == 1
    }
}

final class PeerServerOutboundQueueTests: XCTestCase {
    func testReconnectCircuitBoundsAttemptsAndRecordsRecovery() {
        var circuit = PeerReconnectCircuit()

        XCTAssertEqual(circuit.nextAttempt()?.attempt, 1)
        XCTAssertEqual(circuit.nextAttempt()?.delaySeconds, 2)
        XCTAssertEqual(circuit.cooldowns, 1)
        for _ in 0..<(PeerReconnectCircuit.maxAttempts - 2) {
            XCTAssertNotNil(circuit.nextAttempt())
        }
        XCTAssertNil(circuit.nextAttempt())
        XCTAssertEqual(circuit.state, .open)
        XCTAssertEqual(circuit.attempts, PeerReconnectCircuit.maxAttempts)

        circuit.recordRecovery()
        XCTAssertEqual(circuit.state, .closed)
        XCTAssertEqual(circuit.attempts, 0)
        XCTAssertEqual(circuit.recoveries, 1)
    }

    func testOverflowEpisodeCountersDistinguishResyncAndAttachmentAbort() {
        var counters = PeerServerOutboundEpisodeCounters()

        counters.recordOverflow(canResync: true, snapshotInstalled: false)
        counters.recordOverflow(canResync: true, snapshotInstalled: true)
        counters.recordOverflow(canResync: false, snapshotInstalled: false)
        counters.recordAttachmentAbort()

        XCTAssertEqual(counters.overflowEpisodes, 3)
        XCTAssertEqual(counters.firstOverflow, 2)
        XCTAssertEqual(counters.secondOverflow, 1)
        XCTAssertEqual(counters.noResync, 1)
        XCTAssertEqual(counters.attachmentAborts, 1)
    }

    private func drain(_ queue: PeerServerOutboundQueue) async -> [PeerServerOutboundQueueEntry] {
        var entries: [PeerServerOutboundQueueEntry] = []
        while let entry = await queue.next() {
            entries.append(entry)
        }
        return entries
    }

    func testFIFOOrderAndOriginalSequencesDrainAfterFinish() async {
        let queue = PeerServerOutboundQueue()
        _ = await queue.enqueue(Data("one".utf8), startSeq: 17)
        _ = await queue.enqueue(Data("two".utf8), startSeq: 20)
        _ = await queue.enqueue(Data("three".utf8), startSeq: 23)
        await queue.finish()

        let entries = await drain(queue)
        XCTAssertEqual(entries.map(\.startSeq), [17, 20, 23])
        XCTAssertEqual(entries.map(\.bytes), [Data("one".utf8), Data("two".utf8), Data("three".utf8)])
    }

    func testOversizePayloadSplitsIntoSequenceContiguousEntries() async {
        let queue = PeerServerOutboundQueue()
        let payload = Data(repeating: 0xA5, count: PeerServerOutboundQueue.maxEntryBytes * 2 + 19)
        _ = await queue.enqueue(payload, startSeq: 91)
        await queue.finish()

        let entries = await drain(queue)
        XCTAssertEqual(entries.map(\.bytes.count), [
            PeerServerOutboundQueue.maxEntryBytes,
            PeerServerOutboundQueue.maxEntryBytes,
            19,
        ])
        XCTAssertEqual(entries.map(\.startSeq), [
            91,
            91 + UInt64(PeerServerOutboundQueue.maxEntryBytes),
            91 + UInt64(PeerServerOutboundQueue.maxEntryBytes * 2),
        ])
        XCTAssertEqual(entries.reduce(into: Data()) { $0.append($1.bytes) }, payload)
    }

    func testOverflowEvictsOldestPendingEntriesAndLeavesAnExactSequenceGap() async {
        let recorder = OutboundQueueDropRecorder()
        let queue = PeerServerOutboundQueue(onDrop: { drop in
            recorder.record(drop)
        })
        let width = 4 * 1024
        let entryCount = PeerServerOutboundQueue.maxPendingItems + 37
        for index in 0..<entryCount {
            _ = await queue.enqueue(Data(repeating: UInt8(index & 0xFF), count: width), startSeq: UInt64(index * width))
        }
        let snapshot = await queue.snapshot()
        XCTAssertEqual(snapshot.pendingItems, PeerServerOutboundQueue.maxPendingItems)
        XCTAssertEqual(snapshot.pendingBytes, PeerServerOutboundQueue.maxPendingItems * width)
        XCTAssertEqual(snapshot.dropped.chunks, 37)
        XCTAssertEqual(snapshot.dropped.bytes, 37 * width)
        let observedDrop = recorder.snapshot()
        XCTAssertEqual(observedDrop, snapshot.dropped)

        await queue.finish()
        let entries = await drain(queue)
        XCTAssertEqual(entries.first?.startSeq, UInt64(snapshot.dropped.bytes))
        XCTAssertEqual(entries.first?.bytes.first, 37)
        XCTAssertEqual(entries.count, PeerServerOutboundQueue.maxPendingItems)
    }

    func testInstallSnapshotDiscardsUnsentPayloadAndKeepsOnlyExactTail() async {
        let queue = PeerServerOutboundQueue()
        _ = await queue.enqueue(Data("obsolete".utf8), startSeq: 7)
        let snapshot = PeerSurfaceResync(ansi: Data("screen".utf8), hostByteSeq: 99)
        let installed = await queue.installSnapshot(snapshot)
        XCTAssertTrue(installed)
        _ = await queue.enqueue(Data("tail".utf8), startSeq: 0)
        await queue.finish()

        guard let first = await queue.next(), case .snapshot(let actual) = first.kind else {
            return XCTFail("expected replacement snapshot")
        }
        XCTAssertEqual(actual, snapshot)
        guard let second = await queue.next(), case .pty(let bytes, let startSeq) = second.kind else {
            return XCTFail("expected post-snapshot tail")
        }
        XCTAssertEqual(bytes, Data("tail".utf8))
        XCTAssertEqual(startSeq, 0)
        let terminalEntry = await queue.next()
        XCTAssertNil(terminalEntry)
    }

    func testProducerContinuesPastItemLimitWhileWriterIsBackpressured() async {
        let queue = PeerServerOutboundQueue()
        let gate = OutboundQueueGate()
        let writer = Task { () -> Int in
            var delivered = 0
            while let _ = await queue.next() {
                delivered += 1
                if delivered == 1 { await gate.waitUntilReleased() }
            }
            return delivered
        }

        let width = 4 * 1024
        let produced = 300
        _ = await queue.enqueue(Data(repeating: 0, count: width), startSeq: 0)
        await gate.waitUntilStarted()
        for index in 1..<produced {
            _ = await queue.enqueue(Data(repeating: UInt8(index & 0xFF), count: width), startSeq: UInt64(index * width))
        }
        let blockedSnapshot = await queue.snapshot()
        XCTAssertEqual(blockedSnapshot.pendingItems, PeerServerOutboundQueue.maxPendingItems)
        XCTAssertEqual(blockedSnapshot.pendingBytes, PeerServerOutboundQueue.maxPendingBytes)
        XCTAssertEqual(blockedSnapshot.highWaterItems, PeerServerOutboundQueue.maxPendingItems)
        XCTAssertEqual(blockedSnapshot.highWaterBytes, PeerServerOutboundQueue.maxPendingBytes)
        XCTAssertEqual(blockedSnapshot.dropped.chunks, produced - 1 - PeerServerOutboundQueue.maxPendingItems)

        await queue.finish()
        await gate.release()
        let delivered = await writer.value
        XCTAssertEqual(delivered, PeerServerOutboundQueue.maxPendingItems + 1)
    }

    func testQueueReportsQuarterCapacityWatermarksAndRetainsPeakAfterDrain() async {
        let recorder = OutboundQueueWatermarkRecorder()
        let queue = PeerServerOutboundQueue(onWatermark: { snapshot, percent in
            recorder.record(percent: percent, snapshot: snapshot)
        })
        let width = 1024
        for index in 0..<PeerServerOutboundQueue.maxPendingItems {
            _ = await queue.enqueue(
                Data(repeating: UInt8(index & 0xFF), count: width),
                startSeq: UInt64(index * width)
            )
        }

        let full = await queue.snapshot()
        XCTAssertEqual(full.highWaterItems, PeerServerOutboundQueue.maxPendingItems)
        XCTAssertEqual(full.highWaterBytes, PeerServerOutboundQueue.maxPendingItems * width)
        XCTAssertEqual(recorder.snapshot().map(\.percent), [25, 50, 75, 100])

        await queue.finish()
        _ = await drain(queue)
        let drained = await queue.snapshot()
        XCTAssertEqual(drained.pendingItems, 0)
        XCTAssertEqual(drained.pendingBytes, 0)
        XCTAssertEqual(drained.highWaterItems, full.highWaterItems)
        XCTAssertEqual(drained.highWaterBytes, full.highWaterBytes)
    }

    func testOverflowAdmissionRequiresTransportReconnectOnlyWithoutResync() async {
        let queue = PeerServerOutboundQueue()
        let payload = Data(repeating: 0x61, count: PeerServerOutboundQueue.maxEntryBytes)

        for index in 0...PeerServerOutboundQueue.maxPendingItems {
            let admission = await queue.enqueue(
                payload,
                startSeq: UInt64(index * PeerServerOutboundQueue.maxEntryBytes)
            )
            if PeerServerOutboundOverflowPolicy.requiresTransportReconnect(
                for: admission,
                attachmentCount: 1,
                canResync: false
            ) {
                XCTAssertTrue(PeerServerOutboundOverflowPolicy.requiresTransportReconnect(
                    for: admission,
                    attachmentCount: 1,
                    canResync: false
                ))
                XCTAssertFalse(PeerServerOutboundOverflowPolicy.requiresTransportReconnect(
                    for: admission,
                    attachmentCount: 1,
                    canResync: true
                ))
                XCTAssertFalse(PeerServerOutboundOverflowPolicy.requiresTransportReconnect(
                    for: admission,
                    attachmentCount: 2,
                    canResync: false
                ))
                return
            }
        }
        XCTFail("bounded outbound queue never reported an overflow")
    }

    func testRepeatedOverflowWaitsOutTheSnapshotFloorInsteadOfClosing() {
        XCTAssertEqual(PeerServerOutboundOverflowPolicy.snapshotWait(sinceLastSnapshot: nil, now: 10), 0)
        XCTAssertEqual(
            PeerServerOutboundOverflowPolicy.snapshotWait(sinceLastSnapshot: 10, now: 10.2),
            PeerServerOutboundOverflowPolicy.minSnapshotInterval - 0.2,
            accuracy: 1e-9
        )
        XCTAssertEqual(PeerServerOutboundOverflowPolicy.snapshotWait(sinceLastSnapshot: 10, now: 11), 0)
    }

    func testAbortWakesWriterAndRejectsLaterAdmission() async {
        let queue = PeerServerOutboundQueue()
        let writer = Task { await queue.next() }
        await queue.abort()
        let entry = await writer.value
        XCTAssertNil(entry)
        let admission = await queue.enqueue(Data([1]), startSeq: 0)
        XCTAssertEqual(admission, .aborted)
        await queue.abort()
    }

    func testWriterFailureAbortsPendingEntriesAndTerminates() async {
        let queue = PeerServerOutboundQueue()
        _ = await queue.enqueue(Data(repeating: 0x31, count: 16), startSeq: 0)
        _ = await queue.enqueue(Data(repeating: 0x32, count: 16), startSeq: 16)

        let coalescer = PtyDataCoalescer { _, _ in false }
        let writer = Task { () -> Bool in
            while let entry = await queue.next() {
                guard case .pty(let bytes, let startSeq) = entry.kind,
                      await coalescer.submit(bytes, startSeq: startSeq) else {
                    await queue.abort()
                    return false
                }
            }
            return await coalescer.flushRemaining()
        }

        let succeeded = await writer.value
        XCTAssertFalse(succeeded)
        let snapshot = await queue.snapshot()
        XCTAssertEqual(snapshot.pendingItems, 0)
        XCTAssertEqual(snapshot.pendingBytes, 0)
        let next = await queue.next()
        XCTAssertNil(next)
    }

    func testCoalescerSendsAnIsolatedFirstEntryWithoutWaitingForWindow() async {
        let sent = XCTestExpectation(description: "leading edge sent")
        let coalescer = PtyDataCoalescer(windowMs: 100, maxBytes: 64 * 1024) { payload, seq in
            XCTAssertEqual(payload, Data("echo".utf8))
            XCTAssertEqual(seq, 42)
            sent.fulfill()
            return true
        }
        let accepted = await coalescer.submit(Data("echo".utf8), startSeq: 42)
        XCTAssertTrue(accepted)
        await fulfillment(of: [sent], timeout: 0.02)
        let flushed = await coalescer.flushRemaining()
        XCTAssertTrue(flushed)
    }

    func testQueueKeepsCallbackEventsOnTheFinalSplitEntry() async {
        let queue = PeerServerOutboundQueue()
        let callback = PtyTapCallback(boundary: 99, atNs: 123)
        let payload = Data(repeating: 0x61, count: PeerServerOutboundQueue.maxEntryBytes + 1)
        _ = await queue.enqueue(payload, startSeq: 0, callbackEvents: [callback])
        await queue.finish()

        let entries = await drain(queue)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries[0].callbackEvents.isEmpty)
        XCTAssertEqual(entries[1].callbackEvents, [callback])
    }

    func testCoalescerPreservesEveryCallbackEventInOneSend() async {
        let sent = XCTestExpectation(description: "coalesced callbacks sent")
        let first = PtyTapCallback(boundary: 10, atNs: 100)
        let second = PtyTapCallback(boundary: 20, atNs: 200)
        let recorder = CallbackEventRecorder()
        let coalescer = PtyDataCoalescer(windowMs: 100) { payload, _, callbacks in
            recorder.record(payload: payload, callbacks: callbacks)
            if callbacks == [first, second] {
                sent.fulfill()
            }
            return true
        }

        let firstAccepted = await coalescer.submit(Data([1]), startSeq: 0)
        let secondAccepted = await coalescer.submit(
            Data([2]),
            startSeq: 1,
            callbackEvents: [first]
        )
        let thirdAccepted = await coalescer.submit(
            Data([3]),
            startSeq: 2,
            callbackEvents: [second]
        )
        let flushed = await coalescer.flushRemaining()
        XCTAssertTrue(firstAccepted)
        XCTAssertTrue(secondAccepted)
        XCTAssertTrue(thirdAccepted)
        XCTAssertTrue(flushed)
        await fulfillment(of: [sent], timeout: 1)

        let records = recorder.snapshot()
        XCTAssertEqual(records.map { $0.callbacks }, [[], [first, second]])
        XCTAssertEqual(records.map { $0.payload }, [Data([1]), Data([2, 3])])
    }

    func testCancellingAfterProducerFinishAbortsAndJoinsBlockedWriter() async {
        let queue = PeerServerOutboundQueue()
        let gate = OutboundQueueGate()
        let writerBlocked = XCTestExpectation(description: "producer finished, writer blocked")
        _ = await queue.enqueue(Data([1]), startSeq: 0)

        let pump = Task { () -> Bool in
            await withTaskCancellationHandler(operation: {
                async let writer: Bool = {
                    while let _ = await queue.next() {
                        await gate.waitUntilReleased()
                        if Task.isCancelled { return false }
                    }
                    return true
                }()
                await queue.finish()
                await gate.waitUntilStarted()
                writerBlocked.fulfill()
                return await writer
            }, onCancel: {
                Task {
                    await queue.abort()
                    await gate.release()
                }
            })
        }

        // Cancel only once the writer waits at the gate: a cancel before it
        // got there would leave the pump waiting for it forever.
        await fulfillment(of: [writerBlocked], timeout: 5)
        pump.cancel()
        let completed = await pump.value
        XCTAssertFalse(completed)
        let snapshot = await queue.snapshot()
        XCTAssertEqual(snapshot.pendingItems, 0)
        let admission = await queue.enqueue(Data([2]), startSeq: 1)
        XCTAssertEqual(admission, .aborted)
        await queue.abort()
    }

    func testDeferredWindowFlushFailureAbortsIdleQueue() async {
        let queue = PeerServerOutboundQueue()
        let failed = XCTestExpectation(description: "deferred flush failed")
        let sends = OutboundQueueSendCounter()
        let coalescer = PtyDataCoalescer(windowMs: 10, maxBytes: 64 * 1024) { _, _ in
            await sends.nextSucceeds()
        } onFailure: {
            await queue.abort()
            failed.fulfill()
        }

        let firstAccepted = await coalescer.submit(Data([1]), startSeq: 0)
        let secondAccepted = await coalescer.submit(Data([2]), startSeq: 1)
        XCTAssertTrue(firstAccepted)
        XCTAssertTrue(secondAccepted)
        await fulfillment(of: [failed], timeout: 1)
        let terminalEntry = await queue.next()
        let flushed = await coalescer.flushRemaining()
        XCTAssertNil(terminalEntry)
        XCTAssertFalse(flushed)
        await queue.abort()
    }
}

private final class CallbackEventRecorder: @unchecked Sendable {
    struct Record: Sendable {
        let payload: Data
        let callbacks: [PtyTapCallback]
    }

    private let lock = NSLock()
    private var records: [Record] = []

    func record(payload: Data, callbacks: [PtyTapCallback]) {
        lock.lock()
        records.append(Record(payload: payload, callbacks: callbacks))
        lock.unlock()
    }

    func snapshot() -> [Record] {
        lock.lock()
        defer { lock.unlock() }
        return records
    }
}
