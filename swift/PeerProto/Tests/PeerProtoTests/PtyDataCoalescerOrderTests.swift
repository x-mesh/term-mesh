import XCTest
@testable import PeerProto

/// A window flush that is still sending when the writer asks for
/// `flushRemaining()` (right before a GridSnapshot) must land before the
/// snapshot. The coalescer is an actor, so a send that suspends lets
/// `flushRemaining()` run in between.
final class PtyDataCoalescerOrderTests: XCTestCase {
    private actor Events {
        var items: [String] = []
        func add(_ item: String) { items.append(item) }
    }

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false

        func nextCall() -> Int {
            lock.lock(); defer { lock.unlock() }
            calls += 1
            return calls
        }

        var callCount: Int {
            lock.lock(); defer { lock.unlock() }
            return calls
        }

        func wait() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.lock()
                if released { lock.unlock(); cont.resume(); return }
                waiter = cont
                lock.unlock()
            }
        }

        func release() {
            lock.lock()
            released = true
            let cont = waiter
            waiter = nil
            lock.unlock()
            cont?.resume()
        }
    }

    func testFlushRemainingWaitsForAWindowFlushStillSending() async throws {
        let events = Events()
        let gate = Gate()
        let coalescer = PtyDataCoalescer(windowMs: 1, send: { _, seq in
            if gate.nextCall() == 2 {
                // The window flush: hold its send open, as a slow socket
                // write (or the E2E write delay) does.
                await gate.wait()
            }
            await events.add("pty \(seq)")
            return true
        })

        await coalescer.submit(Data("a".utf8), startSeq: 0)   // leading edge, sent now
        await coalescer.submit(Data("b".utf8), startSeq: 1)   // buffered for the window
        let deadline = Date().addingTimeInterval(2)
        while gate.callCount < 2 && Date() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(gate.callCount, 2, "the window flush never started")

        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            gate.release()
        }
        _ = await coalescer.flushRemaining()
        await events.add("snapshot")
        try await Task.sleep(nanoseconds: 200_000_000)

        let items = await events.items
        XCTAssertEqual(items, ["pty 0", "pty 1", "snapshot"],
                       "bytes buffered before the snapshot were sent after it")
    }

    func testACapFlushWaitsForAWindowFlushStillSending() async throws {
        let events = Events()
        let gate = Gate()
        let coalescer = PtyDataCoalescer(windowMs: 1, maxBytes: 4, send: { _, seq in
            if gate.nextCall() == 2 {
                await gate.wait()
            }
            await events.add("pty \(seq)")
            return true
        })

        await coalescer.submit(Data("a".utf8), startSeq: 0)   // leading edge
        await coalescer.submit(Data("b".utf8), startSeq: 1)   // window flush, held
        let deadline = Date().addingTimeInterval(2)
        while gate.callCount < 2 && Date() < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(gate.callCount, 2, "the window flush never started")

        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            gate.release()
        }
        // Reaches the byte cap while the window flush is still writing.
        await coalescer.submit(Data("cdef".utf8), startSeq: 2)
        _ = await coalescer.flushRemaining()

        let items = await events.items
        XCTAssertEqual(items, ["pty 0", "pty 1", "pty 2"],
                       "a later flush overtook one that was still writing")
    }
}
