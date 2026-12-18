import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class RemoteAgentReplayBoundaryTests: XCTestCase {
    private let cap = RemoteAgentReplayBoundary.maxReplayBytes

    func testEqualSeqsMeanNoHistory() {
        XCTAssertEqual(
            RemoteAgentReplayBoundary.historyBytes(
                appliedHostSeq: 4_096, retiredInitialSeq: 1, newInitialSeq: 4_096
            ),
            0
        )
    }

    func testTheReplayedPrefixIsTheDistanceBackToTheAppliedSeq() {
        XCTAssertEqual(
            RemoteAgentReplayBoundary.historyBytes(
                appliedHostSeq: 70_000, retiredInitialSeq: 1_000, newInitialSeq: 20_000
            ),
            50_000
        )
    }

    func testAnAttachThatStartsPastTheAppliedSeqIsAGap() {
        XCTAssertNil(
            RemoteAgentReplayBoundary.historyBytes(
                appliedHostSeq: 1_000, retiredInitialSeq: 1, newInitialSeq: 1_001
            )
        )
    }

    /// A fresh tail never starts before an earlier one on the same host, so
    /// an attach that does is a different seq space.
    func testAnAttachThatStartsBeforeTheRetiredOneIsAHostRestart() {
        XCTAssertNil(
            RemoteAgentReplayBoundary.historyBytes(
                appliedHostSeq: 2_000, retiredInitialSeq: 1_500, newInitialSeq: 1_499
            )
        )
    }

    /// A restarted host whose surface began at the same seq as the retired
    /// attach: only the shipped replay cap tells the two apart.
    func testAHostSeqResetPastTheReplayCapIsAGap() {
        XCTAssertNil(
            RemoteAgentReplayBoundary.historyBytes(
                appliedHostSeq: 5_000_000, retiredInitialSeq: 0, newInitialSeq: 0
            )
        )
    }

    /// The daemon's fresh-attach tail is the most any rebuild can replay.
    func testTheFreshAttachTailIsTheLargestHistory() {
        XCTAssertEqual(cap, 64 * 1024)
        XCTAssertEqual(
            RemoteAgentReplayBoundary.historyBytes(
                appliedHostSeq: cap + 10, retiredInitialSeq: 0, newInitialSeq: 10
            ),
            cap
        )
        XCTAssertNil(
            RemoteAgentReplayBoundary.historyBytes(
                appliedHostSeq: cap + 11, retiredInitialSeq: 0, newInitialSeq: 10
            )
        )
    }

    /// A rebuilt pane that replays the whole ring reaches back past the fresh
    /// tail. On the same host instance that is still the retired stream.
    func testAWholeRingReplayOnTheSameHostKeepsItsLongHistory() throws {
        let host = Data([1, 2, 3])
        let limit = try XCTUnwrap(RemoteAgentReplayBoundary.replayLimit(
            newAttachReplaysWholeRing: true, retiredHostInstanceID: host, newHostInstanceID: host
        ))
        XCTAssertEqual(
            RemoteAgentReplayBoundary.historyBytes(
                appliedHostSeq: 407_707, retiredInitialSeq: 0, newInitialSeq: 0, replayLimit: limit
            ),
            407_707
        )
    }

    /// A restarted host starts the surface at seq 0 again; only the instance
    /// id tells it from a ring that never wrapped.
    func testAWholeRingReplayFromAnotherHostInstanceIsAGap() throws {
        let limit = try XCTUnwrap(RemoteAgentReplayBoundary.replayLimit(
            newAttachReplaysWholeRing: true,
            retiredHostInstanceID: Data([1]),
            newHostInstanceID: Data([2])
        ))
        XCTAssertEqual(limit, cap)
        XCTAssertNil(
            RemoteAgentReplayBoundary.historyBytes(
                appliedHostSeq: 407_707, retiredInitialSeq: 0, newInitialSeq: 0, replayLimit: limit
            )
        )
    }

    func testAHostWithoutAnInstanceIdKeepsTheFreshTailLimit() {
        XCTAssertEqual(
            RemoteAgentReplayBoundary.replayLimit(
                newAttachReplaysWholeRing: true, retiredHostInstanceID: Data(), newHostInstanceID: Data()
            ),
            cap
        )
    }

    func testATailAttachKeepsTheFreshTailLimit() {
        let host = Data([1])
        XCTAssertEqual(
            RemoteAgentReplayBoundary.replayLimit(
                newAttachReplaysWholeRing: false, retiredHostInstanceID: host, newHostInstanceID: host
            ),
            cap
        )
    }

    // A surface ensured again under the same surface id on the same host
    // restarts its seqs at 0 with a new process id: the whole ring it replays
    // is not the retired stream, however long.
    func testAnotherProcessOnTheSameHostIsAGap() {
        let host = Data([1])
        XCTAssertNil(
            RemoteAgentReplayBoundary.replayLimit(
                newAttachReplaysWholeRing: true,
                retiredHostInstanceID: host,
                newHostInstanceID: host,
                retiredProcessInstanceID: Data([7]),
                newProcessInstanceID: Data([8])
            )
        )
        XCTAssertNil(
            RemoteAgentReplayBoundary.replayLimit(
                newAttachReplaysWholeRing: false,
                retiredHostInstanceID: host,
                newHostInstanceID: host,
                retiredProcessInstanceID: Data([7]),
                newProcessInstanceID: Data([8])
            ),
            "a fresh tail from another process is no more the retired stream"
        )
    }

    func testTheSameProcessKeepsTheWholeRingLimit() {
        XCTAssertEqual(
            RemoteAgentReplayBoundary.replayLimit(
                newAttachReplaysWholeRing: true,
                retiredHostInstanceID: Data([1]),
                newHostInstanceID: Data([1]),
                retiredProcessInstanceID: Data([7]),
                newProcessInstanceID: Data([7])
            ),
            RemoteAgentReplayBoundary.wholeRingMaxReplayBytes
        )
        XCTAssertEqual(
            RemoteAgentReplayBoundary.replayLimit(
                newAttachReplaysWholeRing: false,
                retiredHostInstanceID: Data([1]),
                newHostInstanceID: Data([1]),
                retiredProcessInstanceID: Data([7]),
                newProcessInstanceID: Data([7])
            ),
            cap
        )
    }

    // A pane retired before its host reported process ids, or rebuilt against
    // a host that does not report them, falls back to the host instance rule.
    func testAMissingProcessIdFallsBackToTheHostInstance() {
        let host = Data([1])
        for (retired, new) in [(Data(), Data([8])), (Data([7]), Data())] {
            XCTAssertEqual(
                RemoteAgentReplayBoundary.replayLimit(
                    newAttachReplaysWholeRing: true,
                    retiredHostInstanceID: host,
                    newHostInstanceID: host,
                    retiredProcessInstanceID: retired,
                    newProcessInstanceID: new
                ),
                RemoteAgentReplayBoundary.wholeRingMaxReplayBytes
            )
            XCTAssertEqual(
                RemoteAgentReplayBoundary.replayLimit(
                    newAttachReplaysWholeRing: true,
                    retiredHostInstanceID: host,
                    newHostInstanceID: Data([2]),
                    retiredProcessInstanceID: retired,
                    newProcessInstanceID: new
                ),
                cap
            )
        }
    }
}
