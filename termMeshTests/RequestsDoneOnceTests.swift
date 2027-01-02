import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

private struct NotAdmitted: Error { let key: String }

final class RequestsDoneOnceTests: XCTestCase {
    private func describe(_ admission: RequestsDoneOnce.Admission) -> String {
        switch admission {
        case .new: return "new"
        case .inProgress: return "in progress"
        case .full: return "full"
        case .done(let result): return "done \(result["n"] ?? "")"
        }
    }

    private func begin(
        _ requests: RequestsDoneOnce, _ key: String, now: Date = Date()
    ) throws -> UInt64 {
        guard case .new(let ticket) = requests.admit(key, now: now) else {
            throw NotAdmitted(key: key)
        }
        return ticket
    }

    func testARequestIsDoneOnceAndAnsweredFromTheRecord() throws {
        let requests = RequestsDoneOnce()
        let ticket = try begin(requests, "a")
        XCTAssertEqual(describe(requests.admit("a")), "in progress")
        XCTAssertEqual(describe(requests.admit("b")), "new")
        requests.finish("a", ticket: ticket, result: ["n": 1])
        XCTAssertEqual(describe(requests.admit("a")), "done 1")
    }

    func testARequestWithoutEffectCanBeTriedAgain() throws {
        let requests = RequestsDoneOnce()
        requests.finish("a", ticket: try begin(requests, "a"), result: nil)
        XCTAssertEqual(describe(requests.admit("a")), "new")
    }

    func testTheRecordIsBoundedInTimeAndNumber() throws {
        let requests = RequestsDoneOnce()
        let start = Date(timeIntervalSince1970: 0)
        for n in 0..<1001 {
            let ticket = try begin(requests, "\(n)", now: start.addingTimeInterval(Double(n)))
            requests.finish("\(n)", ticket: ticket, result: ["n": n])
        }
        let later = start.addingTimeInterval(2000)
        XCTAssertEqual(describe(requests.admit("1", now: later)), "done 1")
        XCTAssertEqual(describe(requests.admit("0", now: later)), "new", "the oldest made room")
        XCTAssertEqual(describe(requests.admit("1000", now: start.addingTimeInterval(90_000))), "new")
    }

    func testARequestThatNeverEndsStopsRefusingItsRetry() {
        let requests = RequestsDoneOnce()
        let start = Date(timeIntervalSince1970: 0)
        _ = requests.admit("a", now: start)
        XCTAssertEqual(describe(requests.admit("a", now: start.addingTimeInterval(599))), "in progress")
        XCTAssertEqual(describe(requests.admit("a", now: start.addingTimeInterval(601))), "new")
    }

    func testARequestThatOutlivedItsEntryLeavesItsRetryAlone() throws {
        for late in [nil, ["n": 1]] as [[String: Any]?] {
            let requests = RequestsDoneOnce()
            let start = Date(timeIntervalSince1970: 0)
            let first = try begin(requests, "a", now: start)
            let later = start.addingTimeInterval(601)
            let retry = try begin(requests, "a", now: later)
            requests.finish("a", ticket: first, result: late)
            XCTAssertEqual(describe(requests.admit("a", now: later)), "in progress")
            requests.finish("a", ticket: retry, result: ["n": 2])
            XCTAssertEqual(describe(requests.admit("a", now: later)), "done 2")
        }
    }

    func testRequestsInProgressAreBoundedToo() throws {
        let requests = RequestsDoneOnce()
        let first = try begin(requests, "0")
        for n in 1..<1000 { _ = try begin(requests, "\(n)") }
        XCTAssertEqual(describe(requests.admit("one more")), "full")
        XCTAssertEqual(describe(requests.admit("5")), "in progress")
        requests.finish("0", ticket: first, result: ["n": 0])
        XCTAssertEqual(describe(requests.admit("one more")), "new", "a finished one makes room")
    }

    func testOnlyAnAnswerThatSaysTheTextWentInIsKept() {
        for kept in [
            #"{"ok":true,"result":{"submitted":true,"queued":false}}"#,
            #"{"ok":true,"result":{"sent":true,"text_delivered":true,"delivery_scope":"transport_write"}}"#,
            #"{"ok":true,"result":{"state":"submitted","delivered":false}}"#,
        ] {
            XCTAssertNotNil(RequestsDoneOnce.resultToKeep(response: kept), kept)
        }
        for dropped in [
            #"{"ok":false,"error":{"code":"timeout","message":"Main thread busy"}}"#,
            #"{"ok":true,"result":{"sent":false,"text_delivered":true}}"#,
            #"{"ok":true,"result":{"sent":true,"text_delivered":false}}"#,
            #"{"ok":true,"result":{"sent":true,"delivery_scope":"peer_transport_failed"}}"#,
            "not json",
        ] {
            XCTAssertNil(RequestsDoneOnce.resultToKeep(response: dropped), dropped)
        }
    }

    func testOnlyARequestThatAsksIsRecorded() {
        let pane: [String: Any] = ["surface_id": "S", "text": "x", "once_id": "r"]
        let key = RequestsDoneOnce.key(method: "surface.send_turn", params: pane)
        XCTAssertNotNil(key)
        XCTAssertNotEqual(
            key, RequestsDoneOnce.key(method: "surface.send_turn", params: ["surface_id": "T", "once_id": "r"]))
        XCTAssertNil(RequestsDoneOnce.key(method: "surface.send_turn", params: ["surface_id": "S", "request_id": "r"]))
        XCTAssertNil(RequestsDoneOnce.key(method: "surface.send_turn", params: ["surface_id": "S", "once_id": ""]))
    }
}
