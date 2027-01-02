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
        /// Carry it out, then call `finish` with this ticket.
        case new(ticket: UInt64)
        case inProgress
        /// Too many requests are being carried out to keep track of one more.
        case full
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
        let ticket: UInt64
        let since: Date
        /// Nil while the request is being carried out.
        var result: [String: Any]?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var lastTicket: UInt64 = 0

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
            if entries.count >= Self.capacity {
                guard let oldest = entries.filter({ $0.value.result != nil })
                    .min(by: { $0.value.since < $1.value.since }) else { return .full }
                entries[oldest.key] = nil
            }
            lastTicket += 1
            entries[key] = Entry(ticket: lastTicket, since: now)
            return .new(ticket: lastTicket)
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
    /// A request that outlived its entry leaves the one of its retry alone.
    func finish(_ key: String, ticket: UInt64, result: [String: Any]?) {
        lock.withLock {
            guard entries[key]?.ticket == ticket else { return }
            guard let result else {
                entries[key] = nil
                return
            }
            entries[key]?.result = result
        }
    }
}

extension TerminalController {
    private enum OnceStep {
        case carryOut(ticket: UInt64)
        case answer(String)
    }

    private func onceStep(_ key: String, id: Any?) -> OnceStep {
        switch RequestsDoneOnce.shared.admit(key) {
        case .new(let ticket):
            return .carryOut(ticket: ticket)
        case .inProgress:
            return .answer(v2Error(
                id: id, code: "request_in_flight",
                message: "a request with this id is still being submitted"
            ))
        case .full:
            return .answer(v2Error(id: id, code: "busy", message: "too many requests are being submitted"))
        case .done(let result):
            return .answer(v2Ok(id: id, result: result.merging(["already_done": true]) { $1 }))
        }
    }

    private func recordDoneOnce(_ key: String, ticket: UInt64, response: String) {
        RequestsDoneOnce.shared.finish(
            key, ticket: ticket, result: RequestsDoneOnce.resultToKeep(response: response)
        )
    }

    func v2Once(method: String, params: [String: Any], id: Any?, _ body: () -> V2CallResult) -> String {
        guard let key = RequestsDoneOnce.key(method: method, params: params) else {
            return v2Result(id: id, body())
        }
        switch onceStep(key, id: id) {
        case .answer(let answer):
            return answer
        case .carryOut(let ticket):
            let response = v2Result(id: id, body())
            recordDoneOnce(key, ticket: ticket, response: response)
            return response
        }
    }

    func v2OnceAsync(
        method: String, params: [String: Any], id: Any?, _ body: () async -> String
    ) async -> String {
        guard let key = RequestsDoneOnce.key(method: method, params: params) else { return await body() }
        switch onceStep(key, id: id) {
        case .answer(let answer):
            return answer
        case .carryOut(let ticket):
            let response = await body()
            recordDoneOnce(key, ticket: ticket, response: response)
            return response
        }
    }
}
