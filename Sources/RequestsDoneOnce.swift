import Foundation

/// Requests that must take effect once, however often they are sent.
///
/// The daemon's mobile listener passes `once_id` with a send from the phone. A
/// phone repeats a send it heard no answer to, and the daemon's own record of
/// the first one ends with a daemon replacement. This app did the work, so its
/// record is the one that decides.
final class RequestsDoneOnce: @unchecked Sendable {
    static let shared = RequestsDoneOnce()

    enum Admission {
        case new
        case inProgress
        case done([String: Any])
    }

    /// A page keeps the id of an unanswered send until it is answered, which
    /// can be long after the phone went into a pocket.
    private static let keepFor: TimeInterval = 24 * 60 * 60
    private static let capacity = 1000
    /// A send to another host waits for its connection, for which no single
    /// limit holds. Past this it no longer stands in the way of a retry.
    private static let inProgressFor: TimeInterval = 10 * 60

    private struct Entry {
        let since: Date
        /// Nil while the request is being carried out.
        var result: [String: Any]?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    /// Nil when the request does not ask for this.
    static func key(method: String, params: [String: Any]) -> String? {
        guard let id = params["once_id"] as? String, !id.isEmpty, id.utf8.count <= 128 else { return nil }
        let target = ["surface_id", "team_name", "agent_id", "agent_name", "host_key"].map {
            params[$0] as? String ?? ""
        }
        return ([method, id] + target).joined(separator: "\u{0}")
    }

    func admit(_ key: String, now: Date = Date()) -> Admission {
        lock.withLock {
            entries = entries.filter { _, entry in
                now.timeIntervalSince(entry.since) < (entry.result == nil ? Self.inProgressFor : Self.keepFor)
            }
            if let entry = entries[key] {
                return entry.result.map(Admission.done) ?? .inProgress
            }
            if entries.count >= Self.capacity,
               let oldest = entries.filter({ $0.value.result != nil }).min(by: { $0.value.since < $1.value.since }) {
                entries[oldest.key] = nil
            }
            entries[key] = Entry(since: now)
            return .new
        }
    }

    /// The answer to keep, or nil for one that says the request had no effect.
    /// The daemon reads the same fields as a failure (`agent_text_state`), and
    /// its retry must reach the agent.
    static func resultToKeep(response: String) -> [String: Any]? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(response.utf8))) as? [String: Any],
              object["ok"] as? Bool == true, let result = object["result"] as? [String: Any],
              result["delivery_scope"] as? String != "peer_transport_failed",
              result["text_delivered"] as? Bool != false, result["sent"] as? Bool != false
        else { return nil }
        return result
    }

    /// `result` is nil for a request that had no effect and can be tried again.
    func finish(_ key: String, result: [String: Any]?) {
        lock.withLock {
            guard let result else {
                entries[key] = nil
                return
            }
            entries[key]?.result = result
        }
    }
}

extension TerminalController {
    /// Answer a request that carries a `once_id` from the record, or nil when
    /// it is to be carried out now and `recordDoneOnce` called with its answer.
    private func answerFromRecord(_ key: String, id: Any?) -> String? {
        switch RequestsDoneOnce.shared.admit(key) {
        case .new:
            return nil
        case .inProgress:
            return v2Error(
                id: id, code: "request_in_flight",
                message: "a request with this id is still being submitted"
            )
        case .done(let result):
            return v2Ok(id: id, result: result.merging(["already_done": true]) { $1 })
        }
    }

    private func recordDoneOnce(_ key: String, response: String) {
        RequestsDoneOnce.shared.finish(key, result: RequestsDoneOnce.resultToKeep(response: response))
    }

    func v2Once(method: String, params: [String: Any], id: Any?, _ body: () -> V2CallResult) -> String {
        guard let key = RequestsDoneOnce.key(method: method, params: params) else {
            return v2Result(id: id, body())
        }
        if let answer = answerFromRecord(key, id: id) { return answer }
        let response = v2Result(id: id, body())
        recordDoneOnce(key, response: response)
        return response
    }

    func v2OnceAsync(
        method: String, params: [String: Any], id: Any?, _ body: () async -> String
    ) async -> String {
        guard let key = RequestsDoneOnce.key(method: method, params: params) else { return await body() }
        if let answer = answerFromRecord(key, id: id) { return answer }
        let response = await body()
        recordDoneOnce(key, response: response)
        return response
    }
}
