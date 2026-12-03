import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

/// `applicationShouldTerminate` answers `.terminateLater` and replies after a
/// grace period. `terminate(_:)` waits for that reply in a nested run loop, and
/// the brew updater calls it from a main-queue block. These tests run the
/// nested loop from inside a main-queue block the same way.
final class TerminateReplySchedulingTests: XCTestCase {
    private final class Flag {
        var value = false
    }

    func testReplyArrivesWhileTerminateWaitsInsideMainQueueBlock() {
        let replied = Flag()
        let finished = expectation(description: "main-queue block returned")

        DispatchQueue.main.async {
            AppDelegate.scheduleTerminateReply(after: 0.05) { replied.value = true }
            Self.spinNestedLoop(until: { replied.value }, timeout: 2)
            XCTAssertTrue(replied.value, "the reply did not arrive while terminate waited")
            finished.fulfill()
        }

        wait(for: [finished], timeout: 5)
    }

    /// The mechanism this replaced: a main-queue reply cannot run until the
    /// block that called `terminate(_:)` returns, so terminate waits forever.
    func testMainQueueReplyDoesNotArriveInsideMainQueueBlock() {
        let replied = Flag()
        let finished = expectation(description: "main-queue block returned")

        DispatchQueue.main.async {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { replied.value = true }
            Self.spinNestedLoop(until: { replied.value }, timeout: 0.5)
            XCTAssertFalse(replied.value)
            finished.fulfill()
        }

        wait(for: [finished], timeout: 5)
    }

    private static func spinNestedLoop(until done: () -> Bool, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done() && Date() < deadline {
            _ = RunLoop.main.run(mode: .modalPanel, before: min(deadline, Date().addingTimeInterval(0.05)))
        }
    }
}
