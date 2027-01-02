import XCTest

#if canImport(term_mesh_DEV)
@testable import term_mesh_DEV
#elseif canImport(term_mesh)
@testable import term_mesh
#endif

final class RequestsDoneOnceTests: XCTestCase {
    private func describe(_ admission: RequestsDoneOnce.Admission) -> String {
        switch admission {
        case .new: return "new"
        case .inProgress: return "in progress"
        case .done(let result): return "done \(result["n"] ?? "")"
        }
    }

    func testARequestIsDoneOnceAndAnsweredFromTheRecord() {
        let requests = RequestsDoneOnce()
        XCTAssertEqual(describe(requests.admit("a")), "new")
        XCTAssertEqual(describe(requests.admit("a")), "in progress")
        XCTAssertEqual(describe(requests.admit("b")), "new")
        requests.finish("a", result: ["n": 1])
        XCTAssertEqual(describe(requests.admit("a")), "done 1")
    }

    func testARequestWithoutEffectCanBeTriedAgain() {
        let requests = RequestsDoneOnce()
        _ = requests.admit("a")
        requests.finish("a", result: nil)
        XCTAssertEqual(describe(requests.admit("a")), "new")
    }

    func testTheRecordIsBoundedInTimeAndNumber() {
        let requests = RequestsDoneOnce()
        let start = Date(timeIntervalSince1970: 0)
        for n in 0..<1001 {
            _ = requests.admit("\(n)", now: start.addingTimeInterval(Double(n)))
            requests.finish("\(n)", result: ["n": n])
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
