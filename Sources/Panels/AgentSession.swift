import Foundation
import PeerProto
import Combine
import Bonsplit

struct AgentEnvironmentSummary: Equatable, Sendable {
    static let visibleKeys = [
        "AI_MESH_API_KEY",
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_API_KEY",
        "OPENAI_BASE_URL",
        "OPENAI_API_KEY",
    ]

    let shell: String
    let profileFallback: String
    let agentEnv: String
    let presentKeys: Set<String>

    static func parse(_ object: [String: Any]) -> AgentEnvironmentSummary? {
        guard object["type"] as? String == "system",
              object["subtype"] as? String == "environment",
              let shell = object["shell"] as? String,
              let profileFallback = object["profile_fallback"] as? String,
              let agentEnv = object["agent_env"] as? String,
              let keys = object["present_keys"] as? [String]
        else { return nil }
        return AgentEnvironmentSummary(
            shell: shell,
            profileFallback: profileFallback,
            agentEnv: agentEnv,
            presentKeys: Set(keys).intersection(visibleKeys)
        )
    }

    static func parse(from output: String) -> AgentEnvironmentSummary? {
        for line in output.split(separator: "\n") {
            guard let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let summary = parse(object)
            else { continue }
            return summary
        }
        return nil
    }

    var liveActivityText: String {
        let present = Self.visibleKeys.filter(presentKeys.contains)
        let missing = Self.visibleKeys.filter { !presentKeys.contains($0) }
        return "shell=\(shell) login/non-interactive; ~/.profile=\(profileFallback); "
            + "agent-env=\(agentEnv); present=\(present.isEmpty ? "none" : present.joined(separator: ",")); "
            + "missing=\(missing.isEmpty ? "none" : missing.joined(separator: ","))"
    }
}

enum RemoteAgentEnvironmentShell {
    static func exportAssignments(_ environment: [String: String]) -> String {
        let assignments = PeerHostEnvironment.inlineAssignments(
            environment.filter { $0.key != "PATH" }
        )
        return assignments.isEmpty ? "" : "export \(assignments); "
    }

    static func presenceOverlay(_ environment: [String: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: AgentEnvironmentSummary.visibleKeys.compactMap { key in
            environment[key] == nil ? nil : (key, "present")
        })
    }

    static func loginPrelude(
        profileFailureAction: String,
        agentEnvFailureAction: String
    ) -> String {
        var script = "term_mesh_profile_fallback=skipped; term_mesh_agent_env=missing; "
        script += #"case "${SHELL##*/}" in "#
        script += "bash) if { [ -f \"$HOME/.bash_profile\" ] || [ -f \"$HOME/.bash_login\" ]; } "
            + "&& [ -f \"$HOME/.profile\" ]; then term_mesh_profile_fallback=loaded; "
            + ". \"$HOME/.profile\" >/dev/null 2>&1 || { \(profileFailureAction); }; fi ;; "
        script += "zsh) if [ -f \"$HOME/.profile\" ]; then term_mesh_profile_fallback=loaded; "
            + ". \"$HOME/.profile\" >/dev/null 2>&1 || { \(profileFailureAction); }; "
            + "else term_mesh_profile_fallback=missing; fi ;; esac; "
        script += "if [ -f \"$HOME/.config/term-mesh/agent-env\" ]; then set -a; "
            + "term_mesh_agent_env=loaded; . \"$HOME/.config/term-mesh/agent-env\" >/dev/null 2>&1 "
            + "|| { \(agentEnvFailureAction); }; set +a; fi; "
        return script
    }

    static var diagnosticEvent: String {
        var script = #"term_mesh_shell=${SHELL##*/}; case "$term_mesh_shell" in bash|zsh|sh|dash|fish) ;; *) term_mesh_shell=other;; esac; "#
        script += #"printf '%s' '{"type":"system","subtype":"environment","shell":"'; printf '%s' "$term_mesh_shell"; printf '%s' '","login":true,"interactive":false,"profile_fallback":"'; printf '%s' "$term_mesh_profile_fallback"; printf '%s' '","agent_env":"'; printf '%s' "$term_mesh_agent_env"; printf '%s' '","present_keys":['; term_mesh_sep=; "#
        for key in AgentEnvironmentSummary.visibleKeys {
            script += "if [ \"${\(key)+x}\" = x ]; then printf '%s\"%s\"' \"$term_mesh_sep\" \(key); term_mesh_sep=,; fi; "
        }
        script += #"printf '%s\n' ']}'; "#
        return script
    }

    static var terminalDiagnostic: String {
        var script = #"term_mesh_shell=${SHELL##*/}; printf '%s' '[term-mesh environment] shell='; printf '%s' "$term_mesh_shell"; printf '%s' ' login/non-interactive ~/.profile='; printf '%s' "$term_mesh_profile_fallback"; printf '%s' ' agent-env='; printf '%s' "$term_mesh_agent_env"; printf '%s' ' present='; term_mesh_sep=; "#
        for key in AgentEnvironmentSummary.visibleKeys {
            script += "if [ \"${\(key)+x}\" = x ]; then printf '%s%s' \"$term_mesh_sep\" \(key); term_mesh_sep=,; fi; "
        }
        script += #"if [ -z "$term_mesh_sep" ]; then printf '%s' none; fi; printf '\n'; "#
        return script
    }

    /// Resolve the account's login shell the way the directory service on the
    /// host defines it, then `exec` it as a non-interactive login shell.
    ///
    /// `getent` is a glibc tool and does not exist on macOS, so asking only it
    /// made every Darwin host fall through to `${SHELL:-/bin/sh}` — the shell
    /// of whatever launched the daemon, not the account's. That reads correct
    /// on a Mac whose account shell happens to match the launching one and
    /// silently loads the wrong profile set everywhere else, which is exactly
    /// the divergence `/etc/passwd is authoritative` was written to prevent.
    /// `dscl` is Darwin's answer to the same question; asking both keeps one
    /// helper for both platforms.
    static func accountLoginShellExec(_ command: String) -> String {
        let resolve = accountLoginShellResolve + #"export SHELL="$term_mesh_login_shell"; "#
        return resolve + "exec \"$term_mesh_login_shell\" -l -c \(shellQuoted(command))"
    }

    /// Leaves the resolved path in `term_mesh_login_shell`, never empty and
    /// always absolute. Shared with the host doctor so the probe cannot report
    /// a shell the launcher would not use.
    ///
    /// Single quotes are deliberately absent: this text ships inside
    /// `sh -c '…'` on some paths and would terminate the outer quoting.
    static let accountLoginShellResolve: String =
        #"term_mesh_login_user=$(id -un 2>/dev/null); "#
        + #"term_mesh_login_shell=$(getent passwd "$term_mesh_login_user" 2>/dev/null | cut -d: -f7); "#
        + #"[ -n "$term_mesh_login_shell" ] || term_mesh_login_shell=$(dscl . -read /Users/"$term_mesh_login_user" UserShell 2>/dev/null | tr -s " " | cut -d" " -f2); "#
        + #"case "$term_mesh_login_shell" in /*/nologin|*/false|"") term_mesh_login_shell=${SHELL:-/bin/sh};; esac; "#
        + #"case "$term_mesh_login_shell" in /*) ;; *) term_mesh_login_shell=/bin/sh;; esac; "#

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

@MainActor
enum AgentEnvironmentComparisonStore {
    private static var leaderByTeam: [String: AgentEnvironmentSummary] = [:]
    private typealias NativeObserver = (
        summary: AgentEnvironmentSummary,
        update: (String?) -> Void
    )
    private static var nativeByTeam: [String: [UUID: NativeObserver]] = [:]

    static func recordLeader(_ summary: AgentEnvironmentSummary, teamName: String) {
        leaderByTeam[teamName] = summary
        notifyNatives(teamName: teamName)
    }

    static func clearLeader(teamName: String) {
        leaderByTeam.removeValue(forKey: teamName)
        notifyNatives(teamName: teamName)
    }

    static func reset(teamName: String) {
        leaderByTeam.removeValue(forKey: teamName)
        nativeByTeam.removeValue(forKey: teamName)
    }

    static func recordNative(
        _ summary: AgentEnvironmentSummary,
        teamName: String,
        id: UUID,
        update: @escaping (String?) -> Void
    ) {
        nativeByTeam[teamName, default: [:]][id] = (summary, update)
        update(mismatchForNative(summary, teamName: teamName))
    }

    static func removeNative(teamName: String, id: UUID) {
        nativeByTeam[teamName]?.removeValue(forKey: id)
        if nativeByTeam[teamName]?.isEmpty == true {
            nativeByTeam.removeValue(forKey: teamName)
        }
    }

    private static func notifyNatives(teamName: String) {
        guard let observers = nativeByTeam[teamName] else { return }
        for observer in observers.values {
            observer.update(mismatchForNative(observer.summary, teamName: teamName))
        }
    }

    static func mismatchForNative(
        _ summary: AgentEnvironmentSummary,
        teamName: String
    ) -> String? {
        guard let leader = leaderByTeam[teamName] else { return nil }
        let different = AgentEnvironmentSummary.visibleKeys.filter {
            leader.presentKeys.contains($0) != summary.presentKeys.contains($0)
        }
        guard !different.isEmpty else { return nil }
        return "Leader/native environment mismatch: \(different.joined(separator: ", "))"
    }
}

/// Splits an NDJSON byte stream without copying the unread tail once per line.
/// Owned by the stream's serial queue; it is intentionally not thread-safe.
final class AgentStreamDecoder {
    static let defaultMaxLineBytes = 8 * 1024 * 1024
    static let maxPendingBatchBytes = 1 * 1024 * 1024
    /// 30Hz is the shipped rate. The override exists so the rate itself can be
    /// measured: every session schedules its own flush, so N streaming sessions
    /// put up to N×rate batches per second on the main thread, and SwiftUI
    /// answers each one with a graph walk (the updStack cost) even when no
    /// body re-runs — today's row-cap experiment showed the walk's width does
    /// not depend on transcript length, which leaves its *frequency*:
    ///
    ///   defaults write <bundle id> agentStreamBatchHz -int 10
    ///
    /// Read at each schedule, so a change applies from the next batch. Safe to
    /// vary live, unlike the row cap: nothing is sized by this value — barriers
    /// and the 1MB pending cap still flush immediately at any rate.
    static var batchInterval: TimeInterval {
        let hz = UserDefaults.standard.double(forKey: "agentStreamBatchHz")
        return hz > 0 ? 1.0 / hz : 1.0 / 30.0
    }
    enum Output: Equatable {
        case line(String)
        case oversized(Int)
    }

    private var bytes: [UInt8] = []
    private var scanOffset = 0
    /// Stream offset of `bytes[0]`.
    private var releasedBytes: UInt64 = 0
    private let maxLineBytes: Int

    init(maxLineBytes: Int) {
        self.maxLineBytes = maxLineBytes
    }

    func consume(_ data: Data) -> [Output] {
        consumeTracked(data).map(\.output)
    }

    /// `consume`, each output paired with the stream offset just past its line.
    func consumeTracked(_ data: Data) -> [(output: Output, end: UInt64)] {
        bytes.append(contentsOf: data)
        var output: [(output: Output, end: UInt64)] = []
        var lineStart = 0
        var index = scanOffset

        while index < bytes.count {
            guard bytes[index] == 0x0A else {
                index += 1
                continue
            }
            var end = index
            if end > lineStart, bytes[end - 1] == 0x0D { end -= 1 }
            if end > lineStart {
                let lineBytes = bytes[lineStart..<end]
                let lineEnd = releasedBytes + UInt64(index + 1)
                if lineBytes.count > maxLineBytes {
                    output.append((.oversized(lineBytes.count), lineEnd))
                } else if let line = String(bytes: lineBytes, encoding: .utf8), !line.isEmpty {
                    output.append((.line(line), lineEnd))
                }
            }
            lineStart = index + 1
            index += 1
        }

        if lineStart > 0 {
            bytes.removeFirst(lineStart)
            releasedBytes += UInt64(lineStart)
            index -= lineStart
        }
        scanOffset = index

        if bytes.count > maxLineBytes {
            releasedBytes += UInt64(bytes.count)
            output.append((.oversized(bytes.count), releasedBytes))
            bytes.removeAll(keepingCapacity: true)
            scanOffset = 0
        }
        return output
    }

    /// Treat the unread tail as the stream's final record. NDJSON producers
    /// normally terminate every record with `\n`, but an authoritative EOF
    /// must not silently discard a complete final JSON object merely because
    /// its trailing newline raced with process teardown.
    func finish() -> [Output] {
        guard !bytes.isEmpty else { return [] }
        defer {
            bytes.removeAll(keepingCapacity: true)
            scanOffset = 0
        }
        var end = bytes.count
        if bytes[end - 1] == 0x0D { end -= 1 }
        guard end > 0 else { return [] }
        let tail = bytes[..<end]
        guard tail.count <= maxLineBytes else { return [.oversized(tail.count)] }
        guard let line = String(bytes: tail, encoding: .utf8), !line.isEmpty else { return [] }
        return [.line(line)]
    }
}

/// JSON objects are created and then consumed on two serial queues. Foundation
/// exposes them as `Any`, so Swift cannot prove that they are immutable; this
/// wrapper owns the transfer and no caller mutates the object after parsing.
private struct AgentParsedLine: @unchecked Sendable {
    let raw: String
    let object: [String: Any]?
    let preparedChanges: [String: AgentDiff.Change]
    let preparedToolIDs: Set<String>
    let sourceLineCount: Int
    let sourceBytes: Int
    /// Remote stream offset just past this line's bytes.
    var streamEnd: UInt64?

    init(_ raw: String) {
        self.raw = raw
        sourceLineCount = 1
        sourceBytes = raw.utf8.count
        if let data = raw.data(using: .utf8) {
            object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        } else {
            object = nil
        }
        var changes: [String: AgentDiff.Change] = [:]
        var toolIDs: Set<String> = []
        if object?["type"] as? String == "assistant",
           let message = object?["message"] as? [String: Any] {
            for block in message["content"] as? [[String: Any]] ?? []
            where block["type"] as? String == "tool_use" {
                guard let id = block["id"] as? String else { continue }
                toolIDs.insert(id)
                let name = block["name"] as? String ?? "tool"
                let input = block["input"] as? [String: Any] ?? [:]
                changes[id] = AgentDiff.change(tool: name, input: input)
            }
        }
        preparedChanges = changes
        preparedToolIDs = toolIDs
    }

    private init(
        object: [String: Any],
        sourceLineCount: Int,
        sourceBytes: Int,
        streamEnd: UInt64?
    ) {
        raw = ""
        self.object = object
        preparedChanges = [:]
        preparedToolIDs = []
        self.sourceLineCount = sourceLineCount
        self.sourceBytes = sourceBytes
        self.streamEnd = streamEnd
    }

    private var deltaParts: (index: Int, field: String, text: String)? {
        guard object?["type"] as? String == "stream_event",
              let event = object?["event"] as? [String: Any],
              event["type"] as? String == "content_block_delta",
              let index = event["index"] as? Int,
              let delta = event["delta"] as? [String: Any],
              let type = delta["type"] as? String else { return nil }
        if type == "text_delta", let text = delta["text"] as? String {
            return (index, "text", text)
        }
        if type == "thinking_delta", let text = delta["thinking"] as? String {
            return (index, "thinking", text)
        }
        return nil
    }

    /// Adjacent deltas for the same content block are semantically one append.
    /// Merging them here avoids repeatedly copying the growing Swift `String`
    /// when a CLI emits one JSON frame per token.
    func merging(_ next: AgentParsedLine) -> AgentParsedLine? {
        guard let lhs = deltaParts, let rhs = next.deltaParts,
              lhs.index == rhs.index, lhs.field == rhs.field,
              var outer = object,
              var event = outer["event"] as? [String: Any],
              var delta = event["delta"] as? [String: Any]
        else { return nil }
        delta[lhs.field] = lhs.text + rhs.text
        event["delta"] = delta
        outer["event"] = event
        return AgentParsedLine(
            object: outer,
            sourceLineCount: sourceLineCount + next.sourceLineCount,
            sourceBytes: sourceBytes + next.sourceBytes,
            streamEnd: next.streamEnd ?? streamEnd
        )
    }

    var isBarrier: Bool {
        guard let type = object?["type"] as? String else { return true }
        if type == "result" || type == "system" || type == "user" || type == "assistant" {
            return true
        }
        guard type == "stream_event",
              let event = object?["event"] as? [String: Any],
              let eventType = event["type"] as? String else { return false }
        return eventType != "content_block_delta"
    }
}

/// A running agent, held directly rather than through a terminal.
///
/// Everything terminal-shaped in the pipe transport is there because the host
/// is a terminal, not because the agent needs one. Measured: `claude --print`
/// with plain pipes and no PTY, no shell and no FIFO takes turn after turn and
/// keeps its context. So the whole apparatus collapses —
///
///     FIFO + `exec 3<>`          → `stdin.write`
///     `$SHELL -c` wrapper        → `Process.arguments`
///     `/dev/tty` reader          → a text field
///     ANSI renderer + `tee`      → this model, and a view over it
///
/// — and what is left is a process, a list of events, and somewhere to draw
/// them. That is what this is.
///
/// **Why it is worth doing rather than keeping the pane.** A terminal can only
/// show what it was sent, once, as characters. The events say what each part
/// *is*: this is a tool call, this is its result, this failed, this turn cost
/// $0.31 and took 2.7s. A view over the model can fold a long tool result, show
/// a diff as a diff, keep the answer selectable, and let a person search it —
/// none of which is available to something that has already been flattened to
/// a grid of cells.
/// **Observation.** `@Observable` rather than `ObservableObject`, because
/// invalidation here is per-delta and multiplied by however many agents are
/// running. `ObservableObject` announces the *object*: every view watching the
/// session — and, through `AgentPanel`'s forwarding, every view watching the
/// panel — was dirtied by a change to any one property. With ten agents
/// streaming, `sample` put 1017 main-thread samples inside
/// `AG::Graph::UpdateStack::update` with no app symbols beneath it: not bodies
/// running, but the graph being walked. `@Observable` tracks the properties a
/// view actually read, so a delta wakes what draws the transcript and nothing
/// else.
///
/// The rule for what stays observable: **a stored property is observed only if
/// a view body reads it.** Bookkeeping, callbacks, process handles and the raw
/// `entries` are `@ObservationIgnored` — the same split vendor/bonsplit made.
@Observable @MainActor
final class AgentSession {

    // MARK: - Context occupancy

    /// The model this session reported at `init`, kept apart from `summary`
    /// so the context readout can look up a window without parsing prose.
    private(set) var modelName = ""

    /// How full the context window was at the end of the last turn that
    /// reported usage.
    ///
    /// `term-meshd` has its own path for this and the pane header prefers it,
    /// but a native pane never reached it — it has no PTY, so nothing gave the
    /// CLI process the panel id the daemon matches on, and even with that
    /// fixed the daemon reads Claude's JSONL session files, which a pane
    /// launched with `--print --input-format stream-json` does not write. The
    /// numbers were arriving here the whole time: every turn ends with a
    /// `usage` object.
    private(set) var usage: AgentUsageSnapshot?

    /// Occupancy is the whole prompt the model saw, not the uncached
    /// remainder. Claude reads most of a long conversation out of the cache,
    /// so `input_tokens` alone reports single digits for a nearly full window
    /// — which is why this adds the two cache figures back in.
    ///
    /// A turn that reports no input at all leaves the previous reading
    /// standing: a window does not empty because one turn failed before the
    /// model saw anything.
    private func recordUsage(
        _ usage: [String: Any], window: Int?, fraction: Double?, at completedAt: Date
    ) {
        func count(_ key: String) -> UInt64 {
            guard let value = usage[key] as? Int, value > 0 else { return 0 }
            return UInt64(value)
        }
        let input = count("input_tokens")
        let cacheRead = count("cache_read_input_tokens")
        let cacheCreation = count("cache_creation_input_tokens")
        let occupancy = input &+ cacheRead &+ cacheCreation
        // kiro states a fraction and no counts at all, so an empty usage
        // object is still a reading when one came with it.
        guard occupancy > 0 || fraction != nil else { return }
        self.usage = AgentUsageSnapshot(
            inputTokens: input,
            outputTokens: count("output_tokens"),
            cacheReadTokens: cacheRead,
            cacheCreationTokens: cacheCreation,
            updatedAt: completedAt,
            model: modelName,
            contextTokens: occupancy > 0 ? occupancy : nil,
            contextFraction: fraction,
            contextWindow: window
        )
    }

    // MARK: - What a session is made of

    /// Who spoke. A turn from the leader and a turn from the person watching
    /// are identical on the wire — deliberately, so the agent cannot treat
    /// them differently — so the distinction is kept here, where it is only a
    /// label.
    enum Speaker: Equatable, Codable, Sendable {
        case leader
        case person
        case mesh

        var displayLabel: String {
            switch self {
            case .leader: return "leader"
            case .person: return "you"
            case .mesh: return "mesh"
            }
        }
    }

    enum DiagnosticSeverity: Equatable {
        case warning
        case error
    }

    enum Entry: Identifiable, Equatable, Codable, Sendable {
        case said(id: UUID, Speaker, String)
        case answered(id: UUID, String)
        case thought(id: UUID, String?)
        case tool(id: UUID, ToolCall)
        case turnEnded(id: UUID, TurnEnd)
        case notice(id: UUID, String)

        var id: UUID {
            switch self {
            case .said(let id, _, _), .answered(let id, _), .thought(let id, _),
                 .tool(let id, _), .turnEnded(let id, _), .notice(let id, _):
                return id
            }
        }
    }

    struct ToolCall: Equatable, Codable, Sendable {
        let name: String
        let headline: String
        /// What this call did to a file, when it did something to a file.
        ///
        /// Held beside the headline rather than instead of it: a tool row is
        /// still a tool row — it spins, it fails, it is closed by the id its
        /// result carries — and a diff is one more thing it can say about
        /// itself.
        var change: AgentDiff.Change?
        var result: String?
        var failed: Bool = false
        var isRunning: Bool { result == nil }

        /// Whether there is anything under the fold. `result` is the empty
        /// string for a call whose turn ended without one, and testing that
        /// alone hid the control on rows that had a whole diff to show.
        var canExpand: Bool { change != nil || result?.isEmpty == false }
    }

    struct TurnEnd: Equatable, Codable, Sendable {
        let stop: String
        let failed: Bool
        let cost: Double?
        let duration: TimeInterval?
        let tokensIn: Int?
        let tokensOut: Int?
        /// Wall-clock time at which the authoritative result arrived.
        ///
        /// Duration answers "how long did it take"; this answers "when did it
        /// finish" when several native panes complete while nobody is looking.
        let completedAt: Date
        /// What the agent said about how it went, parsed rather than printed.
        var verdict: Verdict?

        init(
            stop: String,
            failed: Bool,
            cost: Double?,
            duration: TimeInterval?,
            tokensIn: Int?,
            tokensOut: Int?,
            completedAt: Date = Date(),
            verdict: Verdict? = nil
        ) {
            self.stop = stop
            self.failed = failed
            self.cost = cost
            self.duration = duration
            self.tokensIn = tokensIn
            self.tokensOut = tokensOut
            self.completedAt = completedAt
            self.verdict = verdict
        }
    }

    /// Compact, stable timing for a completed native turn.
    ///
    /// The status is already a coloured capsule in the footer, so the facts
    /// begin with the two values people compare across panes: completion time
    /// and elapsed time. A fixed 24-hour clock avoids AM/PM widening a narrow
    /// pane and makes adjacent workers scan as one timeline.
    static func turnFacts(
        _ end: TurnEnd,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.hour, .minute, .second], from: end.completedAt)
        let clock = String(
            format: "%02d:%02d:%02d",
            components.hour ?? 0,
            components.minute ?? 0,
            components.second ?? 0
        )
        let timing = end.duration.map { "\(clock) (\(elapsedText($0)))" } ?? clock
        var parts = [timing, end.stop]
        if let cost = end.cost { parts.append(String(format: "$%.4f", cost)) }
        if end.tokensIn != nil || end.tokensOut != nil {
            parts.append("\(end.tokensIn ?? 0)→\(end.tokensOut ?? 0) tok")
        }
        return parts.joined(separator: " · ")
    }

    static func elapsedText(_ duration: TimeInterval) -> String {
        let seconds = max(0, duration)
        if seconds < 10 { return String(format: "%.1fs", seconds) }
        if seconds < 60 { return "\(Int(seconds.rounded()))s" }
        if seconds < 3_600 {
            let total = Int(seconds.rounded())
            return "\(total / 60)m \(total % 60)s"
        }
        let totalMinutes = Int((seconds / 60).rounded())
        return "\(totalMinutes / 60)h \(totalMinutes % 60)m"
    }

    static func resolvedTurnDuration(
        reportedMilliseconds: Double?,
        startedAt: Date?,
        completedAt: Date
    ) -> TimeInterval? {
        if let reportedMilliseconds {
            return max(0, reportedMilliseconds / 1_000)
        }
        return startedAt.map { max(0, completedAt.timeIntervalSince($0)) }
    }

    /// The 5-field header, held as fields.
    ///
    /// Measured on a real transcript: an agent's answer was six lines, five of
    /// them this header — 83% of the most-read element on screen was protocol.
    /// And the app was already parsing it to close the task, so it was being
    /// shown raw *and* read structurally. Only one of those is necessary.
    struct Verdict: Equatable, Codable, Sendable {
        var status: String
        var files: String
        var verify: String
        var next: String
        var fullReport: String

        static let keys = ["STATUS", "FILES", "VERIFY", "NEXT", "FULL_REPORT"]

        var isDone: Bool { status.uppercased().hasPrefix("DONE") }
        var isBlocked: Bool { status.uppercased().hasPrefix("BLOCKED") }

        /// The fields worth a second look. `none` / `n/a` / `NONE` are the
        /// agent saying "nothing here", and showing five of those is worse
        /// than showing none.
        var details: [(String, String)] {
            [("FILES", files), ("VERIFY", verify), ("NEXT", next),
             ("FULL_REPORT", fullReport)]
                .filter { !["", "none", "n/a", "none.", "nothing"].contains($0.1.lowercased()) }
        }
    }

    /// Pull the header out of an answer, and hand back the answer without it.
    static func splitVerdict(from text: String) -> (body: String, verdict: Verdict?) {
        var fields: [String: String] = [:]
        var kept: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let key = Verdict.keys.first {
                line.hasPrefix($0 + ":") && fields[$0] == nil
            }
            if let key {
                fields[key] = String(line.dropFirst(key.count + 1))
                    .trimmingCharacters(in: .whitespaces)
            } else {
                kept.append(raw)
            }
        }
        guard fields["STATUS"] != nil else { return (text, nil) }
        let body = kept.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (body, Verdict(status: fields["STATUS"] ?? "",
                              files: fields["FILES"] ?? "",
                              verify: fields["VERIFY"] ?? "",
                              next: fields["NEXT"] ?? "",
                              fullReport: fields["FULL_REPORT"] ?? ""))
    }

    /// What an instruction actually asks for, separated from the protocol it
    /// travels in.
    ///
    /// Measured: sixteen lines, nine of them scaffold, the intent one line
    /// inside `[GOAL]`. The bubble was showing the envelope and burying the
    /// letter.
    struct Instruction: Equatable {
        var headline: String
        var taskId: String?
        var full: String
        var hasMore: Bool { headline.count < full.trimmingCharacters(in: .whitespacesAndNewlines).count }
    }

    static func read(instruction text: String) -> Instruction {
        let taskId = Self.taskId(in: text)
        let lines = text.components(separatedBy: "\n")

        // A capsule names its goal outright; nothing else needs guessing.
        if let open = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[GOAL]" }),
           let close = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[/GOAL]" }),
           close > open {
            let goal = lines[(open + 1)..<close].joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !goal.isEmpty {
                return Instruction(headline: goal, taskId: taskId, full: text)
            }
        }

        // Only a capsule gets folded. Everything else is shown whole.
        //
        // Filtering by line prefix alone ate two real lines out of a runbook
        // digest — its `VERIFY:` and `OUTPUT:` rows, which say what the role
        // must do — because those prefixes are also header keys. Hiding what
        // the leader actually said is worse than showing an envelope.
        let isCapsule = lines.contains {
            let l = $0.trimmingCharacters(in: .whitespaces)
            return l.hasPrefix("## Task Capsule") || l.hasPrefix("[FINAL LINE")
                || l.hasPrefix("[REQUIRED FINAL STEP")
        }
        guard isCapsule else {
            return Instruction(headline: text, taskId: taskId, full: text)
        }

        // Otherwise drop the lines that are unmistakably protocol and keep
        // what a person wrote.
        var fenced = false
        var kept: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { fenced.toggle(); continue }
            if fenced { continue }
            if line.hasPrefix("[FINAL LINE") || line.hasPrefix("[REQUIRED FINAL STEP")
                || line.hasPrefix("[REMINDER]") || line.hasPrefix("## Task Capsule")
                || line.hasPrefix("TASK_") || line.hasPrefix("PROTOCOL:")
                || line.hasPrefix("OUTPUT:") || AutoReplyDetector.isNoTaskLine(line)
                || Verdict.keys.contains(where: { line.hasPrefix($0 + ":") }) {
                continue
            }
            kept.append(raw)
        }
        let headline = kept.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Instruction(headline: headline.isEmpty ? text : headline,
                           taskId: taskId, full: text)
    }

    // MARK: - Live GUI presentation (never transfers process ownership)

    struct LiveState: Codable, Equatable, Sendable {
        var generation: UUID
        var entries: [Entry]
        var running: Bool
        var thinking: Bool
        var interruptible: Bool
        var streaming: Set<UUID>
        var summary: String?
        var model: String
        var usage: AgentUsageSnapshot?
    }

    @ObservationIgnored private var liveGeneration = UUID()
    @ObservationIgnored private var liveSubscribers: [UUID: AsyncStream<LiveState>.Continuation] = [:]
    @ObservationIgnored private var livePublishScheduled = false
    @ObservationIgnored private(set) var receivesLivePresentation = false
    @ObservationIgnored private var liveReceivedRevision: UInt64 = 0

    private func liveState() -> LiveState {
        LiveState(generation: liveGeneration, entries: entries,
                  running: isRunning, thinking: isThinking, interruptible: canInterrupt,
                  streaming: streamingIds, summary: summary, model: modelName, usage: usage)
    }

    private func publishLivePresentation() {
        guard !liveSubscribers.isEmpty, !livePublishScheduled else { return }
        livePublishScheduled = true
        // Coalesce model mutations, independent of visibility/SwiftUI rows.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.livePublishScheduled = false
            let state = self.liveState()
            for subscriber in self.liveSubscribers.values { subscriber.yield(state) }
        }
    }

    func subscribeLivePresentation() -> (UUID, AsyncStream<LiveState>) {
        let id = UUID()
        let pair = AsyncStream<LiveState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        liveSubscribers[id] = pair.continuation
        // Registration and the initial snapshot share the MainActor boundary.
        pair.continuation.yield(liveState())
        return (id, pair.stream)
    }

    func unsubscribeLivePresentation(_ id: UUID) {
        liveSubscribers.removeValue(forKey: id)?.finish()
    }

    func endLivePresentation() {
        var final = liveState()
        final.running = false
        final.thinking = false
        final.interruptible = false
        for subscriber in liveSubscribers.values {
            subscriber.yield(final)
            subscriber.finish()
        }
        liveSubscribers.removeAll()
    }

    @discardableResult
    func acceptLivePresentation(_ frame: AgentLiveFrame) -> Bool {
        guard receivesLivePresentation else { return false }
        if !frame.full {
            guard frame.state.generation == liveGeneration,
                  frame.baseRevision == liveReceivedRevision else { return false }
        }
        guard frame.full || frame.revision > liveReceivedRevision else { return false }
        var indexed = frame.full ? [:] : Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        // Patches are checked against a copy, so a bad one leaves the model untouched.
        if let appends = frame.appends, !appends.isEmpty {
            guard !frame.full, AgentLiveAppendLimits.accepts(appends) else { return false }
            for append in appends {
                switch (append.field, indexed[append.entryID]) {
                case (.answered, .answered(let id, let text)?):
                    guard UInt64(text.utf8.count) == append.baseUTF8Bytes else { return false }
                    indexed[id] = .answered(id: id, text + append.appendedText)
                case (.thought, .thought(let id, let text?)?):
                    guard UInt64(text.utf8.count) == append.baseUTF8Bytes else { return false }
                    indexed[id] = .thought(id: id, text + append.appendedText)
                default:
                    return false
                }
            }
        }
        for entry in frame.state.entries { indexed[entry.id] = entry }
        guard Set(frame.order).count == frame.order.count,
              frame.order.count <= Self.maxEntries,
              frame.order.allSatisfy({ indexed[$0] != nil }) else { return false }
        withEntryTransaction {
            liveGeneration = frame.state.generation
            entries = frame.order.compactMap { indexed[$0] }
            isRunning = frame.state.running
            isThinking = frame.state.thinking
            canInterrupt = frame.state.interruptible
            streamingIds = frame.state.streaming
            summary = frame.state.summary
            modelName = frame.state.model
            usage = frame.state.usage
            liveReceivedRevision = frame.revision
        }
        return true
    }

    func prepareLivePresentation() {
        receivesLivePresentation = true
        liveReceivedRevision = 0
        isRunning = false
        // A viewer must not independently time out or complete the owner's turn.
        cancelStartupWatchdog()
        cancelExtendedSilenceWatchdog()
    }

    func livePresentationDisconnected() {
        guard receivesLivePresentation else { return }
        isRunning = false
        canInterrupt = false
    }

    // MARK: - State

    /// The model's own history, deliberately outside observation.
    ///
    /// No view reads this — the panel draws `rows`, the bounded projection
    /// below. Observing it would mean every streamed character invalidated the
    /// transcript twice: once here and once when the projection it feeds is
    /// rebuilt. `withEntryTransaction` still collapses a whole pipe read into
    /// one `publishEntries()`, so N deltas remain one announcement.
    @ObservationIgnored private(set) var entries: [Entry] = [] {
        didSet {
            if oldValue.count != entries.count ||
                !zip(oldValue, entries).allSatisfy({ $0.0.id == $0.1.id }) {
                rowsStructureDirty = true
            } else {
                for (old, new) in zip(oldValue, entries) where old != new {
                    dirtyEntryIDs.insert(new.id)
                }
            }
            entriesDirty = true
            if mutationDepth == 0 { publishEntries() }
        }
    }

    /// A pipe read can contain hundreds of character deltas. Apply the whole
    /// read as one model transaction so row projection and SwiftUI invalidation
    /// happen once, not once per character.
    @ObservationIgnored private var mutationDepth = 0
    @ObservationIgnored private var entriesDirty = false
    @ObservationIgnored private var rowsStructureDirty = true
    @ObservationIgnored private var dirtyEntryIDs: Set<UUID> = []
    /// The bound `rows` was last built with. Only differs from
    /// `maxRenderedEntries` when the override moved between two publishes.
    @ObservationIgnored private var renderedBound = 0
    /// The text budget `rows` was last built with, and the index in `entries`
    /// of its first row. The budget makes the window's start depend on entry
    /// sizes, so the incremental branch reads it here instead of deriving it
    /// from the count.
    @ObservationIgnored private var renderedBudget = 0
    @ObservationIgnored private var renderedStart = 0
    /// Budget added by "Show earlier" in this pane.
    @ObservationIgnored private var extraTextBudget = 0

    private var currentTextBudget: Int {
        Self.renderedTextBudget + extraTextBudget
    }

    /// Whether the text budget, not the count bound, hides the oldest rows.
    var canShowEarlierEntries: Bool {
        omittedEntryCount > max(0, entries.count - Self.maxRenderedEntries)
    }

    /// Adds one more budget of history, and never less than the next older
    /// entry: an answer larger than one step would otherwise leave the button
    /// doing nothing.
    func showEarlierEntries() {
        guard renderedStart > 0, renderedStart <= entries.count else { return }
        let shown = entries[renderedStart...].reduce(0) { $0 + Self.renderedTextBytes($1) }
        let next = Self.renderedTextBytes(entries[renderedStart - 1])
        extraTextBudget = max(extraTextBudget + Self.renderedTextBudget,
                              shown + next - Self.renderedTextBudget)
        entriesDirty = true
        publishEntries()
    }

    /// Whether this transcript is on screen — the pane's tab is selected, its
    /// workspace is showing, and no sibling pane is zoomed over it.
    ///
    /// SwiftUI coalesces mutations per frame and then walks every subgraph that
    /// was dirtied, so ten streaming agents behind one visible pane are paid for
    /// ten times over. Two experiments ruled out the alternatives: a 30x smaller
    /// row window changed nothing, and dropping the flush rate from 30Hz to 10Hz
    /// changed nothing. What is left is the count of dirty sessions per frame,
    /// which is what this removes — a hidden transcript stops announcing until
    /// someone looks at it again.
    ///
    /// Only the transcript is deferred. `isThinking` carries a `didSet` that
    /// pushes `onBusyChanged` to the off-main status RPC, so gating it would
    /// make a busy agent report idle to `tm-agent status` — a headless reader
    /// with no pane at all. `isRunning`, `summary` and `streamingIds` are read
    /// only by this pane's own view, so deferring them would be safe; they
    /// change per turn and per content block rather than per delta, which is
    /// three orders of magnitude below the traffic this is aimed at.
    ///
    /// Defaults to `true`: a view that forgets to set this degrades to today's
    /// behaviour, never to a pane that silently stops updating.
    @ObservationIgnored var isVisible = true {
        didSet {
            if !isVisible, oldValue, extraTextBudget > 0 {
                // History opened with "Show earlier" would otherwise be laid
                // out again on every later mount of this pane. Shrink while
                // hidden, so the next mount starts from the default window.
                extraTextBudget = 0
                entriesDirty = true
                publishEntries(whileHidden: true)
            }
            guard isVisible, isVisible != oldValue, entriesDirty else { return }
            publishEntries()
        }
    }

    private func withEntryTransaction(_ body: () -> Void) {
        mutationDepth += 1
        body()
        mutationDepth -= 1
        if mutationDepth == 0 {
            publishEntries()
            publishLivePresentation()
        }
    }

    private func publishEntries(whileHidden: Bool = false) {
        guard entriesDirty else { return }
        // Leave `entriesDirty` standing so the work resumes on the way back in;
        // `rowsStructureDirty` and `dirtyEntryIDs` keep accumulating with it.
        guard isVisible || whileHidden else { return }
        entriesDirty = false
        // The incremental branch below maps `rows[relative]` onto
        // `entries[displayStart + relative]` and uses `rows.count` as the width
        // of the window. That substitution holds only while the bound is the
        // one `rows` was built with, so a change of bound has to rebuild in
        // full — otherwise `displayStart` moves under an array that did not,
        // and the branch reads past the end of `entries`.
        let bound = Self.maxRenderedEntries
        let budget = currentTextBudget
        if rowsStructureDirty || renderedBound != bound || renderedBudget != budget {
            let display = Self.displayRows(for: entries, textBudget: budget)
            rows = display.rows
            omittedEntryCount = display.omitted
            renderedBound = bound
            renderedBudget = budget
            renderedStart = display.omitted
        } else if !dirtyEntryIDs.isEmpty {
            let displayStart = renderedStart
            var relativeIndexes = Set<Int>()
            for id in dirtyEntryIDs {
                guard let absolute = entries.firstIndex(where: { $0.id == id }),
                      absolute >= displayStart else { continue }
                let relative = absolute - displayStart
                relativeIndexes.insert(relative)
                if relative + 1 < rows.count { relativeIndexes.insert(relative + 1) }
            }
            for relative in relativeIndexes.sorted() where relative < rows.count {
                let absolute = displayStart + relative
                let entry = entries[absolute]
                let previous = absolute > displayStart ? entries[absolute - 1] : nil
                rows[relative] = Row(
                    id: entry.id,
                    topGap: Self.topGap(before: entry, after: previous),
                    entry: entry
                )
            }
        }
        rowsStructureDirty = false
        dirtyEntryIDs.removeAll(keepingCapacity: true)
        revision &+= 1
    }

    /// One transcript row, with its identity and its spacing already decided.
    ///
    /// The view used to derive both per body evaluation, from
    /// `Array(entries.enumerated())` keyed on `\.element.id`. That made identity
    /// a read *through* the enum, so a layout pass copied every entry's payload
    /// once per item it placed; and the row's top padding read
    /// `entries[index - 1]`, which makes a row's geometry depend on its
    /// neighbour — inside a `LazyVStack`, a placement pass that can re-enter
    /// itself. Together they pinned the main thread at 100% with the view graph
    /// never converging (observed: a 25-minute hang whose every backtrace sat in
    /// `AG::Graph::UpdateStack::update`, under `LazyStack.place(subviews:)`).
    ///
    /// Deciding both here costs one pass per mutation instead of one per layout,
    /// and leaves `id` a stored property that nothing has to unwrap an enum to
    /// read.
    /// `Equatable` so the view layer can tell an unchanged row from a changed
    /// one: the transcript mounts this whole window in a non-lazy stack, and a
    /// streamed delta usually rewrites exactly one row.
    struct Row: Identifiable, Equatable {
        let id: UUID
        /// Presentation, in the model on purpose: it is a function of which
        /// *kinds* of entry sit next to each other, so it can only be settled
        /// where the neighbours are already in hand.
        let topGap: CGFloat
        let entry: Entry
    }

    /// What the transcript mounts after consecutive tool calls have been
    /// compressed into one disclosure row. The source `rows` stay unchanged:
    /// socket reads, completion parsing and incremental streaming still see
    /// every event, while the view pays for one header when a tool-heavy turn
    /// would otherwise become a wall of shell commands.
    enum TranscriptItem: Identifiable, Equatable {
        case row(Row)
        case toolGroup(ToolGroup)

        var id: UUID {
            switch self {
            case .row(let row): return row.id
            case .toolGroup(let group): return group.id
            }
        }
    }

    struct ToolGroup: Identifiable, Equatable {
        /// The first tool is stable while results stream into the run. Using it
        /// as the disclosure identity keeps a user's expanded/collapsed choice
        /// attached to the same work rather than to a transient array index —
        /// including when a `thought` folded ahead of it makes it not `rows.first`.
        let id: UUID
        let topGap: CGFloat
        let rows: [Row]

        var isRunning: Bool { calls.contains(where: \.isRunning) }
        var failureCount: Int { calls.lazy.filter(\.failed).count }
        /// `rows.count` also counts any `thought` folded into the run; the
        /// header says how many tools ran, not how many rows are stored.
        var toolCount: Int { calls.count }

        /// Compact enough for a narrow pane: `shell 7 · read 1`, retaining the
        /// first-seen order so the summary follows the work rather than sorting
        /// it into an unrelated alphabet.
        var kindSummary: String {
            var names: [String] = []
            var counts: [String: Int] = [:]
            for call in calls {
                let name = call.name.lowercased()
                if counts[name] == nil { names.append(name) }
                counts[name, default: 0] += 1
            }
            return names.map { name in
                let count = counts[name, default: 0]
                return count == 1 ? name : "\(name) \(count)"
            }.joined(separator: " · ")
        }

        private var calls: [ToolCall] {
            rows.compactMap { row in
                guard case .tool(_, let call) = row.entry else { return nil }
                return call
            }
        }
    }

    /// The recent transcript window as the view consumes it.
    ///
    /// The complete, capped transcript remains in `entries` for result parsing
    /// and diagnostics. Rendering every retained entry in a non-lazy stack
    /// would trade the `LazyVStack` placement spin for an increasingly heavy
    /// view tree, so the panel only keeps a bounded recent window mounted.
    private(set) var rows: [Row] = []
    private(set) var omittedEntryCount = 0

    /// Spacing is uniform no longer: a turn runs instruction → thinking → tools
    /// → answer → footer, and at one gap for everything those five read as five
    /// unrelated rows. Tight inside a turn, open between them.
    static func topGap(before entry: Entry, after previous: Entry?) -> CGFloat {
        guard let previous else { return 12 }
        if case .turnEnded = previous { return 20 }
        if case .said = entry { return 20 }
        if case .turnEnded = entry { return 6 }
        switch (previous, entry) {
        // Reasoning and the tools it drives are one train of thought.
        case (.thought, .tool), (.tool, .thought), (.tool, .tool): return 4
        default: return 8
        }
    }

    static func rows(for entries: [Entry]) -> [Row] {
        var previous: Entry?
        return entries.map { entry in
            defer { previous = entry }
            return Row(id: entry.id,
                       topGap: topGap(before: entry, after: previous),
                       entry: entry)
        }
    }

    /// Fold only runs large enough to be visual noise. One call remains inline
    /// because opening a disclosure to inspect a single short command costs
    /// more attention than it saves. Any prose or turn boundary closes the run,
    /// so tools never migrate across the explanation they belong to.
    ///
    /// Reasoning does not close a run by itself: a real turn interleaves
    /// `Bash / thinking / Edit / thinking / ...`, and treating each `thought`
    /// as a break meant no run ever reached the minimum. A `thought` is instead
    /// held in `pendingThoughts` until the next entry decides its fate — folded
    /// into the run if a tool follows, flushed as its own row otherwise — so
    /// only a thought actually sandwiched between tools joins a group, and a
    /// lone thought between prose stays a standalone row.
    static func transcriptItems(for rows: [Row], minimumToolCount: Int = 2) -> [TranscriptItem] {
        var items: [TranscriptItem] = []
        var toolRun: [Row] = []
        var pendingThoughts: [Row] = []

        // Grouping is decided by tool count alone: a `thought` folded into the
        // run must never help it reach the threshold, or a thought-only run
        // could pass as a tool group.
        func toolCount(in run: [Row]) -> Int {
            run.reduce(0) { count, row in
                if case .tool = row.entry { return count + 1 }
                return count
            }
        }

        func flushTools() {
            guard !toolRun.isEmpty else { return }
            // `first` decides where the group's spacing starts, which is the
            // true first row even when that row is a folded-in thought. `id`
            // stays pinned to the first *tool* so a leading thought never
            // changes the group's disclosure identity.
            if toolCount(in: toolRun) >= minimumToolCount,
               let first = toolRun.first,
               let firstTool = toolRun.first(where: { if case .tool = $0.entry { return true }; return false }) {
                items.append(.toolGroup(ToolGroup(
                    id: firstTool.id,
                    topGap: first.topGap,
                    rows: toolRun
                )))
            } else {
                items.append(contentsOf: toolRun.map(TranscriptItem.row))
            }
            toolRun.removeAll(keepingCapacity: true)
        }

        func flushPendingThoughts() {
            guard !pendingThoughts.isEmpty else { return }
            items.append(contentsOf: pendingThoughts.map(TranscriptItem.row))
            pendingThoughts.removeAll(keepingCapacity: true)
        }

        for row in rows {
            switch row.entry {
            case .tool:
                toolRun.append(contentsOf: pendingThoughts)
                pendingThoughts.removeAll(keepingCapacity: true)
                toolRun.append(row)
            case .thought:
                pendingThoughts.append(row)
            default:
                flushTools()
                flushPendingThoughts()
                items.append(.row(row))
            }
        }
        flushTools()
        flushPendingThoughts()
        return items
    }

    /// Keep SwiftUI's mounted transcript bounded while retaining the longer
    /// model history above. A native agent can emit hundreds of tool events in
    /// one task; mounting all 2,000 rich rows makes every streamed delta more
    /// expensive even after lazy placement is removed.
    ///
    /// The count alone does not bound the work: an answer of a few hundred
    /// lines costs as much as hundreds of short rows. Every mount and unmount
    /// of the pane lays the whole window out again, so the window also stops
    /// at `textBudget` bytes of entry text, counted from the newest entry. The
    /// newest entry is always kept, whatever its size.
    static func displayRows(
        for entries: [Entry],
        textBudget: Int? = nil
    ) -> (omitted: Int, rows: [Row]) {
        let textBudget = textBudget ?? renderedTextBudget
        let countStart = max(0, entries.count - maxRenderedEntries)
        var start = entries.count
        var spent = 0
        while start > countStart {
            let cost = renderedTextBytes(entries[start - 1])
            if start < entries.count, spent + cost > textBudget { break }
            spent += cost
            start -= 1
        }
        return (start, rows(for: Array(entries[start...])))
    }

    static func renderedTextBytes(_ entry: Entry) -> Int {
        switch entry {
        case .said(_, _, let text), .answered(_, let text), .notice(_, let text):
            return text.utf8.count
        case .thought(_, let text):
            return text?.utf8.count ?? 0
        case .tool(_, let call):
            // A result sits under a fold that is closed by default.
            return call.headline.utf8.count
        case .turnEnded:
            return 0
        }
    }

    /// One shared projection for the collapsed tool row and socket reads.
    /// Tool inputs often contain an entire shell command, so this is a data
    /// boundary as well as presentation: one line, credential-shaped values
    /// redacted, and a fixed UTF-8 budget before either consumer sees it.
    static func projectedToolHeadline(_ raw: String) -> String {
        let flattened = raw
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return middleBounded(redactingCredentials(flattened), maxUTF8Bytes: 160)
    }

    /// Redaction on its own, without the tool row's flattening or byte budget.
    ///
    /// A credential is no less exposed for having been written into an answer
    /// than into a shell command: an agent that reads a secret and repeats it
    /// in prose leaves it in `.answered`, and every transcript row exits the
    /// process through the same socket read. Rows that must keep their own
    /// shape — answers, instructions, notices — take this alone.
    ///
    /// A PEM key is the one credential that spans lines, and it is handled
    /// before the single-line patterns so that its body never reaches them.
    static func redactingCredentials(_ text: String) -> String {
        var redacted = redactingPrivateKeyBlocks(text)
        redacted = redactingSensitiveEnvironmentAssignments(redacted)
        for (regex, template) in credentialRedactions {
            let range = NSRange(redacted.startIndex..<redacted.endIndex, in: redacted)
            redacted = regex.stringByReplacingMatches(
                in: redacted,
                range: range,
                withTemplate: template
            )
        }
        return redacted
    }

    /// Remove a private key including its body.
    ///
    /// A line-bounded pattern takes the `-----BEGIN-----` header and leaves
    /// the base64 behind, which is the part worth having: the header is a
    /// constant an attacker types back in. So this matches across lines to the
    /// closing `-----END-----`, and when there is no closing marker it removes
    /// the rest of the text instead — a key that was cut off mid-transcript is
    /// still a key.
    ///
    /// Deleting to the end is bounded by the caller: every consumer applies
    /// this to one transcript row (an answer, an instruction, a notice), and
    /// the rows are joined afterwards. A truncated key therefore costs the
    /// remainder of its own row, never anything that follows it.
    private static func redactingPrivateKeyBlocks(_ text: String) -> String {
        var result = text
        for regex in [privateKeyBlockPattern, privateKeyOpenPattern].compactMap({ $0 }) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(
                in: result,
                range: range,
                withTemplate: "[redacted private key]"
            )
        }
        return result
    }

    /// Non-greedy so two keys in one row do not merge into one match, taking
    /// everything between them with it.
    private static let privateKeyBlockPattern = try? NSRegularExpression(
        pattern: #"(?is)-----BEGIN(?: [A-Z0-9]+)* PRIVATE KEY-----.*?-----END(?: [A-Z0-9]+)* PRIVATE KEY-----"#
    )

    /// Whatever the block pattern left: an opening marker with no close.
    private static let privateKeyOpenPattern = try? NSRegularExpression(
        pattern: #"(?is)-----BEGIN(?: [A-Z0-9]+)* PRIVATE KEY-----.*"#
    )

    /// Compiled once. Every row of a read now runs the whole set, and a
    /// transcript is bounded at 500 rows, so rebuilding these per row would
    /// make `NSRegularExpression` compilation the dominant cost of a read.
    private static let credentialRedactions: [(NSRegularExpression, String)] = {
        let patterns = [
            (#"(?i)(bearer\s+)(?:\"[^\"]*\"|'[^']*'|[^\s]+)"#, "$1[redacted]"),
            (#"(?i)((?:--)?(?:api[-_]?key|access[-_]?token|auth[-_]?token|token|password|passwd|secret)\s*(?:=|:)\s*)(?:\"[^\"]*\"|'[^']*'|[^\s]+)"#, "$1[redacted]"),
            (#"(?i)((?:--)(?:api[-_]?key|token|password|passwd|secret)\s+)(?:\"[^\"]*\"|'[^']*'|[^\s]+)"#, "$1[redacted]"),
            (#"(?i)([a-z][a-z0-9+.-]*://[^\s/:@]+:)[^\s@]+@"#, "$1[redacted]@"),
            (#"[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}"#, "[redacted]"),
            (#"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-(?:proj-)?[A-Za-z0-9_-]{16,})\b"#, "[redacted]"),
        ]
        return patterns.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    /// Parse portable shell environment assignments before applying the
    /// presentation bound. Values whose key has a credential-bearing component
    /// must disappear in full, including quoted values and URI userinfo.
    private static let environmentAssignmentPattern = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_])([A-Za-z_][A-Za-z0-9_]*)(\s*=\s*)(\"[^\"]*\"|'[^']*'|[^\s]+)"#
    )

    private static func redactingSensitiveEnvironmentAssignments(_ text: String) -> String {
        guard let regex = environmentAssignmentPattern else { return text }
        let mutable = NSMutableString(string: text)
        let matches = regex.matches(
            in: text,
            range: NSRange(text.startIndex..<text.endIndex, in: text)
        )
        for match in matches.reversed() {
            guard match.numberOfRanges == 4,
                  let keyRange = Range(match.range(at: 1), in: text),
                  match.range(at: 3).location != NSNotFound
            else { continue }
            let components = text[keyRange].uppercased().split(separator: "_")
            guard components.contains(where: {
                $0 == "SECRET" || $0 == "TOKEN" || $0 == "PASSWORD"
                    || $0 == "PASSWD" || $0 == "KEY" || $0 == "URL"
            }) else { continue }
            mutable.replaceCharacters(in: match.range(at: 3), with: "[redacted]")
        }
        return mutable as String
    }

    private static func prefix(_ text: String, withinUTF8Bytes budget: Int) -> String {
        var used = 0
        var result = ""
        for character in text {
            let width = String(character).utf8.count
            guard used + width <= budget else { break }
            result.append(character)
            used += width
        }
        return result
    }

    private static func suffix(_ text: String, withinUTF8Bytes budget: Int) -> String {
        String(prefix(String(text.reversed()), withinUTF8Bytes: budget).reversed())
    }

    private static func middleBounded(_ text: String, maxUTF8Bytes: Int) -> String {
        guard text.utf8.count > maxUTF8Bytes else { return text }
        let marker = "…"
        let available = max(0, maxUTF8Bytes - marker.utf8.count)
        let headBudget = (available * 2) / 3
        let tailBudget = available - headBudget
        return prefix(text, withinUTF8Bytes: headBudget)
            + marker
            + suffix(text, withinUTF8Bytes: tailBudget)
    }

    private static func tailBoundedTranscript(_ text: String, lineLimit: Int?) -> String {
        let absoluteLineLimit = 500
        let requested = lineLimit.map { max(0, min($0, absoluteLineLimit)) }
            ?? absoluteLineLimit
        guard requested > 0 else { return "" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let lineBounded = lines.count > requested
            ? lines.suffix(requested).joined(separator: "\n")
            : text
        let absoluteByteLimit = 64 * 1024
        guard lineBounded.utf8.count > absoluteByteLimit else { return lineBounded }
        return suffix(lineBounded, withinUTF8Bytes: absoluteByteLimit)
    }

    /// Flatten exactly the bounded transcript projection the native panel is
    /// drawing (or would draw when a hidden pane becomes visible). Rebuilding
    /// the bounded rows from `entries` matters for hidden panes: their observed
    /// `rows` intentionally stay stale during streaming to avoid SwiftUI work.
    /// Taking the projection on the main actor makes a streaming answer one
    /// coherent snapshot rather than a mix of two deltas.
    ///
    /// The text budget is left out: it bounds layout work in the pane, and
    /// `tm-agent read` callers cannot press "Show earlier".
    func visibleTranscriptText(lineLimit: Int? = nil) -> String {
        Self.visibleTranscriptText(
            rows: Self.displayRows(for: entries, textBudget: .max).rows,
            lineLimit: lineLimit,
            footer: toolFailureWarning
        )
    }

    static func visibleTranscriptText(
        rows: [Row],
        lineLimit: Int? = nil,
        footer: String? = nil
    ) -> String {
        let text = rows.compactMap { row -> String? in
            switch row.entry {
            case .said(_, let speaker, let text):
                let instruction = read(instruction: text)
                return "\(speaker.displayLabel): "
                    + redactingCredentials(instruction.headline)
            case .answered(_, let text):
                return redactingCredentials(text)
            case .thought:
                // Reasoning is visually clamped to two layout-dependent lines.
                // A socket has no pane width with which to reproduce that
                // projection, so omission is the conservative equivalent.
                return nil
            case .tool(_, let call):
                var line = "\(projectedToolHeadline(call.name)) \(projectedToolHeadline(call.headline))"
                if call.failed {
                    line += " — failed: " + usefulErrorLine(in: call.result ?? "")
                }
                return line.trimmingCharacters(in: .whitespacesAndNewlines)
            case .turnEnded(_, let end):
                var parts: [String] = []
                if let status = end.verdict?.status, !status.isEmpty { parts.append(status) }
                parts.append(turnFacts(end))
                return parts.joined(separator: " · ")
            case .notice(_, let text):
                return "! " + redactingCredentials(text)
            }
        } + (footer.map { [$0] } ?? [])

        return tailBoundedTranscript(text.joined(separator: "\n"), lineLimit: lineLimit)
    }

    /// 300 is the shipped bound. The override exists so the bound itself can be
    /// measured: the transcript stack is not lazy, so `ScrollView` sizes every
    /// mounted row on each streamed delta, and that cost scales with this number
    /// even for rows `TranscriptRow`'s `Equatable` already spared a body pass.
    /// Whether that sizing is a large share of the streaming cost or a rounding
    /// error is unmeasured — and two builds cannot answer it, because the
    /// workload cannot be reproduced across them. Reading it live lets one app
    /// carry one workload through both settings:
    ///
    ///   defaults write <bundle id> agentMaxRenderedEntries -int 50
    ///
    /// `publishEntries` must rebuild in full when this changes; see the note
    /// there. Delete the key to return to 300.
    static var maxRenderedEntries: Int {
        let override = UserDefaults.standard.integer(forKey: "agentMaxRenderedEntries")
        return override > 0 ? override : 300
    }

    /// UTF-8 bytes of entry text the window mounts by default. On a Release
    /// build, four panes holding nine answers of about 22 KB each took 15-32 s
    /// of main thread to mount when their workspace was selected and 7-17 s to
    /// unmount. With this budget the same switch took 3.5 s to mount and
    /// 1.4-2.7 s to unmount. Read live like the count above:
    ///
    ///   defaults write <bundle id> agentRenderedTextBudget -int 65536
    static var renderedTextBudget: Int {
        let override = UserDefaults.standard.integer(forKey: "agentRenderedTextBudget")
        return override > 0 ? override : 32 * 1024
    }

    /// Changes on every mutation, not just every append.
    ///
    /// A view following the bottom cannot key on `entries.count`: a streamed
    /// answer grows an entry that is already there, so the count sits still
    /// while the text runs off the bottom of the pane. Observed, because
    /// `AgentPanelView` keys its auto-scroll on it; also a monotonic mutation
    /// counter, which is what the transaction tests assert on.
    private(set) var revision = 0
    #if DEBUG
    @ObservationIgnored private var debugAppliedBatches = 0
    @ObservationIgnored private var debugAppliedLines = 0
    @ObservationIgnored private var debugAppliedBytes = 0
    @ObservationIgnored private var debugAutoScrolls = 0
    @ObservationIgnored private var debugApplyTotalMs = 0.0
    @ObservationIgnored private var debugApplyMaxMs = 0.0
    #endif
    private(set) var isThinking = false {
        didSet {
            guard oldValue != isThinking else { return }
            onBusyChanged?(isThinking)
        }
    }

    /// Fired when a turn starts or ends.
    ///
    /// `isThinking` is the truth and it lives on the main actor, while the
    /// status RPC is served off it — so the fact has to be pushed somewhere an
    /// off-main reader can see, rather than pulled.
    @ObservationIgnored var onBusyChanged: ((Bool) -> Void)?
    private(set) var isRunning = false
    /// What the CLI announced about itself, shown once rather than per turn.
    private(set) var summary: String?
    /// Value-free facts reported by the exact shell that launched the agent.
    private(set) var environmentSummary: AgentEnvironmentSummary?
    private(set) var environmentMismatch: String?

    /// Whether this agent's turn can be stopped. See `Launch.interruptible`.
    private(set) var canInterrupt = false

    /// The turn has produced no protocol event for the extended-silence window.
    /// This is a warning only: silence cannot distinguish a hung provider from
    /// a legitimate long-running tool, so it never completes or stops a turn.
    private(set) var hasExtendedSilence = false

    /// Rows still being written, so the view can show a caret on them.
    ///
    /// Nothing else can say this. A terminal shows characters arriving and
    /// leaves "is it still coming, or did it stop there?" to be inferred from
    /// whether more shows up — which is the same inference the completion
    /// detector had to make, one layer down.
    private(set) var streamingIds: Set<UUID> = []

    /// Called when a turn ends, with the agent's final text. The task-board
    /// side reads its own header out of this; the session only checks whether
    /// a STATUS was stated, which ends the task correlation.
    @ObservationIgnored var onTurnEnd: ((String, TurnEnd, String?) -> Void)?
    /// A leader's TASK_ID turn reached the agent, with the attempt its capsule
    /// named. Not for an instruction still queued behind another turn, a write
    /// that failed, or a turn read back from replayed history. A remote write
    /// is confirmed after it is made, so this can follow the turn's own result;
    /// the date is when the instruction was written.
    @ObservationIgnored var onTaskTurnStarted: ((String, Int?, Date) -> Void)?

    /// Why a task this session was carrying can no longer be settled by its
    /// worker's own STATUS. `reason` is written to the task as it stands.
    enum TaskCorrelationLoss: Equatable {
        case superseded(by: String)
        case noStatusDeadline(TimeInterval, statedOutsideTask: Bool = false)
        case noStatusWithBackgroundWork(TimeInterval, statedOutsideTask: Bool = false)
        case sessionEnded(String)
        /// The turn ended in an error before stating a verdict: the worker
        /// may never have started, and no later turn is coming to settle it.
        case turnFailed(String)

        var reason: String {
            switch self {
            case .superseded(let next):
                return "superseded by dispatch of \(next) before an explicit STATUS"
            case .noStatusDeadline(let interval, let statedOutsideTask):
                return "No explicit STATUS after \(Self.span(interval)) without activity"
                    + Self.outsideTaskNote(statedOutsideTask)
            case .noStatusWithBackgroundWork(let interval, let statedOutsideTask):
                return "No explicit STATUS after \(Self.span(interval)) while background work was still running"
                    + Self.outsideTaskNote(statedOutsideTask)
            case .sessionEnded(let why):
                return why
            case .turnFailed(let detail):
                return "The turn failed before an explicit STATUS: \(detail)"
            }
        }

        /// The worker's text did state a verdict, so the leader must not read
        /// the block as the worker having said nothing.
        private static func outsideTaskNote(_ stated: Bool) -> String {
            stated
                ? "; a STATUS was stated in a turn not tied to this task (leader message without TASK_ID or person input)"
                : ""
        }

        private static func span(_ interval: TimeInterval) -> String {
            interval >= 60 ? "\(Int(interval / 60)) min" : "\(Int(interval.rounded()))s"
        }
    }

    /// Called when the pending task can no longer be closed by a STATUS from
    /// this session: a different task was dispatched, the inactivity deadline
    /// ran out, or the session ended.
    @ObservationIgnored var onTaskCorrelationLost: ((String, TaskCorrelationLoss) -> Void)?

    /// Called for a launch, transport, process, or turn diagnostic.
    ///
    /// Every native provider uses this same session boundary, so callers do
    /// not need a separate error path for Claude versus a bridged CLI.
    @ObservationIgnored var onDiagnostic: ((DiagnosticSeverity, String) -> Void)?
    @ObservationIgnored var onEnvironmentSummary: ((AgentEnvironmentSummary) -> Void)?
    /// Called with the CLI's session id from each `init` event. A resumed CLI
    /// can start under a new id, so a caller keeps the latest one.
    @ObservationIgnored var onSessionId: ((String) -> Void)?

    func setEnvironmentMismatch(_ value: String?) {
        guard environmentMismatch != value else { return }
        environmentMismatch = value
    }

    // MARK: - Turn-state writes
    //
    // `@Observable` invalidates on *assignment*, not on change. The turn
    // boundaries below assign unconditionally — `isThinking = false` runs on
    // every result event whether or not a turn was in flight — and each of
    // those woke every view reading the property for no visible difference.
    // `isThinking`'s `didSet` already guarded the *callback*; these guard the
    // write itself, which is what observation keys on. Same shape as
    // bonsplit's `focusPane` redundant-write guard.

    private func setThinking(_ value: Bool) {
        guard isThinking != value else { return }
        isThinking = value
        publishLivePresentation()
    }

    private func setRunning(_ value: Bool) {
        guard isRunning != value else { return }
        isRunning = value
        publishLivePresentation()
    }

    private func setCanInterrupt(_ value: Bool) {
        guard canInterrupt != value else { return }
        canInterrupt = value
        publishLivePresentation()
    }

    private func setExtendedSilence(_ value: Bool) {
        guard hasExtendedSilence != value else { return }
        hasExtendedSilence = value
    }

    private func clearStreamingIds() {
        guard !streamingIds.isEmpty else { return }
        streamingIds.removeAll()
    }

    /// NDJSON line batching shared by the local pipe path and the remote
    /// peer-wire path — one owner for the coalescing contract: merge
    /// adjacent deltas, flush at `maxPendingBatchBytes`, immediately on a
    /// barrier, otherwise at `batchInterval`. Confined to the owner's
    /// serial stream `queue`; it is intentionally not thread-safe.
    // @unchecked: every access runs on `queue`, the owner's serial stream queue.
    private final class AgentLineBatcher: @unchecked Sendable {
        /// The owner's serial stream queue — used only to schedule the
        /// deferred flush, so the timer serializes with every other event
        /// on that stream.
        private let queue: DispatchQueue
        private var pending: [AgentParsedLine] = []
        private var pendingBytes = 0
        private var flushScheduled = false

        init(queue: DispatchQueue) {
            self.queue = queue
        }

        /// Called only on `queue`. At most one timer is outstanding.
        func enqueue(_ parsed: [AgentParsedLine], flush: @escaping @Sendable ([AgentParsedLine]) -> Void) {
            guard !parsed.isEmpty else { return }
            for item in parsed {
                if let last = pending.last, let merged = last.merging(item) {
                    pending[pending.count - 1] = merged
                } else {
                    pending.append(item)
                }
                pendingBytes += item.sourceBytes
                if pendingBytes >= AgentStreamDecoder.maxPendingBatchBytes {
                    flushPending(flush)
                }
            }
            if parsed.contains(where: \.isBarrier) {
                flushPending(flush)
                return
            }
            guard !flushScheduled else { return }
            flushScheduled = true
            queue.asyncAfter(deadline: .now() + AgentStreamDecoder.batchInterval) { [weak self] in
                self?.flushPending(flush)
            }
        }

        func flushPending(_ flush: @escaping @Sendable ([AgentParsedLine]) -> Void) {
            flushScheduled = false
            guard !pending.isEmpty else { return }
            let batch = pending
            pending.removeAll(keepingCapacity: true)
            pendingBytes = 0
            flush(batch)
        }
    }

    /// Lifecycle state is confined to `queue`. `ioLock` protects FileHandle reads
    /// against asynchronous close; MainActor never waits on either synchronization
    /// primitive.
    private final class StreamResources: @unchecked Sendable {
        let output: FileHandle
        let error: FileHandle
        let queue = DispatchQueue(label: "com.termmesh.agent-session.stream")

        /// Read and written only on `queue`.
        var closed = false
        var stdoutEOF = false
        var terminationStatus: Int32?
        var finishScheduled = false
        let decoder = AgentStreamDecoder(maxLineBytes: AgentStreamDecoder.defaultMaxLineBytes)
        let batcher: AgentLineBatcher

        /// Protects FileHandle read/notification/close operations only.
        private let ioLock = NSLock()
        private var handlesClosed = false

        init(output: FileHandle, error: FileHandle) {
            self.output = output
            self.error = error
            self.batcher = AgentLineBatcher(queue: queue)
        }

        /// Called by a Foundation readability callback, never by `queue`.
        /// The callback must enqueue its event before this method releases the
        /// lock, so a later EOF callback cannot overtake an earlier data callback.
        func withAvailableData(
            _ handle: FileHandle,
            enqueue: (Data) -> Void
        ) {
            ioLock.lock()
            defer { ioLock.unlock() }
            guard !handlesClosed else { return }
            enqueue(handle.availableData)
        }

        func stopOutputNotifications() {
            ioLock.lock()
            output.readabilityHandler = nil
            ioLock.unlock()
        }

        func stopErrorNotifications() {
            ioLock.lock()
            error.readabilityHandler = nil
            ioLock.unlock()
        }

        /// Called asynchronously from `queue`, never synchronously by MainActor.
        func closeHandles() {
            ioLock.lock()
            defer { ioLock.unlock() }
            guard !handlesClosed else { return }
            handlesClosed = true
            output.readabilityHandler = nil
            error.readabilityHandler = nil
            try? output.close()
            try? error.close()
        }

        /// Called only on `queue`. Whichever signal arrives second claims the one
        /// permitted natural-finish dispatch.
        func takeFinishCodeIfReady() -> Int32? {
            guard !closed, stdoutEOF, !finishScheduled,
                  let terminationStatus else { return nil }
            finishScheduled = true
            return terminationStatus
        }

        /// Called only on `queue`; forwards to the shared batcher so both
        /// stream paths keep one coalescing contract.
        func enqueue(_ parsed: [AgentParsedLine], flush: @escaping @Sendable ([AgentParsedLine]) -> Void) {
            batcher.enqueue(parsed, flush: flush)
        }

        func flushPending(_ flush: @escaping @Sendable ([AgentParsedLine]) -> Void) {
            batcher.flushPending(flush)
        }
    }

    /// Off-main pipeline for a remote transport's bytes: the peer-wire twin
    /// of `StreamResources` — same serial-queue decode, same coalescing
    /// contract (via the shared `AgentLineBatcher`) — minus everything that
    /// is pipe lifecycle (EOF, termination, handle closing): the peer
    /// daemon owns the process, so none of that has a remote counterpart.
    ///
    /// `@unchecked Sendable`: `closed`, the decoder and the batcher are
    /// confined to `queue`; other threads only pass the instance around
    /// (through `RemoteStreamsBox`) and dispatch onto it.
    private final class RemoteStreamResources: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.termmesh.agent-session.remote-stream")
        /// Read and written only on `queue`.
        var closed = false
        /// Replayed bytes still to come before the stream reaches what the
        /// retired pane never applied. Read and written only on `queue`.
        var historyBytesRemaining: UInt64?
        let decoder = AgentStreamDecoder(maxLineBytes: AgentStreamDecoder.defaultMaxLineBytes)
        let batcher: AgentLineBatcher

        init() {
            self.batcher = AgentLineBatcher(queue: queue)
        }
    }

    /// Home of the live remote pipeline pointer, shared between `consume`
    /// (called from the relay pump's detached task) and the MainActor
    /// lifecycle (`startRemote`/`teardownRemote`) that swaps it. Same
    /// NSLock-box shape as `PeerRelaySession`'s pump-facing state, for the
    /// same reason: the hot path must not pay a MainActor hop per chunk.
    private final class RemoteStreamsBox: @unchecked Sendable {
        private let lock = NSLock()
        private var streams: RemoteStreamResources?

        func current() -> RemoteStreamResources? {
            lock.lock()
            defer { lock.unlock() }
            return streams
        }

        func set(_ new: RemoteStreamResources?) {
            lock.lock()
            streams = new
            lock.unlock()
        }
    }

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var stdin: FileHandle?
    /// The remote replacement for `stdin`, installed by `startRemote`: one
    /// call per NDJSON line, newline included. The peer plumbing points this
    /// at `PeerRelaySession.sendRemoteKeys`, which carries the line to the
    /// peer as `Input.keys` bytes.
    @ObservationIgnored private var remoteSink: (@Sendable (Data) async throws -> Void)?
    /// Remote sends leave in the order they were written: each awaits the one
    /// before it. The generation stamp keeps a send scheduled before a stop
    /// from landing on a later session's transport.
    @ObservationIgnored private var remoteSendTail: Task<Void, Never>?
    @ObservationIgnored private var remoteGeneration = 0
    /// The remote receive pipeline (`startRemote` installs one, teardown
    /// removes it). Boxed rather than stored directly because `consume`
    /// reads it from the relay pump's thread.
    @ObservationIgnored private let remoteStreamsBox = RemoteStreamsBox()
    @ObservationIgnored private var streamResources: StreamResources?
    /// Recent stderr, retained so a process that exits without a result
    /// frame still reports the provider's reason rather than only an exit code.
    @ObservationIgnored private var stderrDiagnostic: String?
    /// Recent non-protocol output. Remote bridges send startup/provider
    /// diagnostics on this same byte stream rather than a separate stderr.
    @ObservationIgnored private var streamDiagnostic: String?
    @ObservationIgnored private var extendedSilenceWatchdog: DispatchWorkItem?
    @ObservationIgnored private var extendedSilenceGeneration: UInt64 = 0
    @ObservationIgnored private let extendedSilenceThreshold: TimeInterval
    /// When the turn last produced a protocol event. The pending watchdog
    /// reads this instead of being rescheduled per event.
    @ObservationIgnored private var lastProtocolActivity = Date.distantPast
    #if DEBUG
    /// Synchronous decoder behind `consumeForTesting` only — production
    /// bytes (local pipe and remote pipeline alike) decode off-main on
    /// their own serial queues. Kept so decoder-contract tests can feed
    /// split chunks and assert without waiting.
    ///
    /// Bytes, not a string: a read ends wherever the transport handed the
    /// buffer over, which can be the middle of a multi-byte character.
    /// Split on newlines in the bytes; decode only what is whole.
    @ObservationIgnored private var directDecoder = AgentStreamDecoder(maxLineBytes: AgentSession.maxLineBytes)
    #endif

    init(extendedSilenceThreshold: TimeInterval = 30 * 60,
         pendingTaskStatusDeadline: TimeInterval = 10 * 60,
         pendingTaskStatusCap: TimeInterval = 60 * 60) {
        self.extendedSilenceThreshold = extendedSilenceThreshold
        self.pendingTaskStatusDeadline = pendingTaskStatusDeadline
        self.pendingTaskStatusCap = pendingTaskStatusCap
    }

    /// A line that never arrives must not grow forever. Far above any real
    /// event: a long tool result is tens of kilobytes.
    private static let maxLineBytes = AgentStreamDecoder.defaultMaxLineBytes

    /// How long stdout may stay open after the agent itself has gone.
    ///
    /// EOF is the right signal and it is not a guaranteed one: a descendant
    /// that inherited the write end — a server a Bash tool left running, a
    /// stalled `ssh` — holds the pipe open after the process it belonged to
    /// exited. Waiting for EOF unconditionally then means the turn never ends,
    /// the task sits `in_progress`, and every instruction behind it waits on a
    /// queue nothing will drain. Long enough that a normal exit is never cut
    /// short (EOF arrives with the exit, not seconds after it), short enough
    /// that nobody is left watching a pane that has already finished.
    nonisolated static let drainGrace: TimeInterval = 2

    /// Tool calls waiting for their result, keyed by the id the events use.
    @ObservationIgnored private var openTools: [String: Int] = [:]
    /// Assistant text for the turn in flight, so `result` can be trusted to
    /// carry the final answer without the model having to be reassembled.
    @ObservationIgnored private var saidThisTurn: [String] = []

    /// Content blocks being streamed, keyed by the index the events use, held
    /// as positions in `entries` so a delta lands on the row it belongs to.
    ///
    /// A message arrives twice under `--include-partial-messages`: once as
    /// deltas, then again whole. Both would draw it, so the second is skipped
    /// for whatever the first already built — but only for that, since tool
    /// calls only ever arrive complete.
    @ObservationIgnored private var streamOpen: [Int: Int] = [:]
    @ObservationIgnored private var streamedThisMessage = false

    // MARK: - Running

    struct Launch {
        let executable: String
        let arguments: [String]
        let workingDirectory: String
        let environment: [String: String]
        /// Local native panes do not have a terminal shell to load the account
        /// environment for them. Run these launches through the same login /
        /// `agent-env` prelude as leaders and remote native agents.
        var loadsAccountEnvironment = false
        /// App-owned routing and explicit CLI-profile values win after the
        /// account environment is loaded. Only names travel in argv; values
        /// stay in the child process environment.
        var protectedEnvironmentKeys: Set<String> = []
        /// Whether a turn can be cancelled without killing the session.
        ///
        /// Claude takes `control_request` / `interrupt` on the same stdin as
        /// its turns — measured: the turn ends in half a second, the process
        /// lives, and the next turn still answers with its context intact. The
        /// bridged CLIs have their own cancel verbs and none of them have been
        /// measured, so their panes do not offer a button that might do
        /// something else.
        var interruptible = false
        var bridgeCLI: String?
    }

    /// Every worker session term-mesh launches turns these plugins off.
    /// mgrep's SessionStart hook starts a detached `mgrep watch` over the
    /// working tree for each session, so a six-agent team ran six over one
    /// repository and each grew past 60 GB. The leader is the user's own
    /// session and keeps its plugins. `--settings` outranks the user's
    /// settings for `enabledPlugins`, so this holds on every host.
    nonisolated static let workerSettingsJSON = "{\"enabledPlugins\":{\"mgrep@Mixedbread-Grep\":false}}"

    /// The arguments that make claude take turns on a pipe.
    ///
    /// `--print` is the non-interactive mode and `--verbose` is required
    /// alongside it for stream-json. `--replay-user-messages` is what makes a
    /// delivery verifiable: the message comes back, so "the agent has it" stops
    /// being an inference drawn from a paste queue.
    static func claudeLaunch(
        claudePath: String,
        model: String,
        effort: String = "",
        instructions: String,
        extraArgs: [String],
        workingDirectory: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        loadsAccountEnvironment: Bool = false,
        protectedEnvironmentKeys: Set<String> = []
    ) -> Launch {
        var args = [
            "--print",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--replay-user-messages",
            // Without this a turn appears all at once when it is already over.
            // The events are the Anthropic block/delta shape wrapped in
            // `stream_event`, which is also what the bridge emits for the CLIs
            // that stream differently — so this side learns one vocabulary.
            "--include-partial-messages",
            "--dangerously-skip-permissions",
        ]
        if !model.isEmpty { args += ["--model", model] }
        if !effort.isEmpty { args += ["--effort", effort] }
        if !instructions.isEmpty { args += ["--append-system-prompt", instructions] }
        args += ["--settings", workerSettingsJSON]
        args += extraArgs
        return Launch(executable: claudePath, arguments: args,
                      workingDirectory: workingDirectory, environment: environment,
                      loadsAccountEnvironment: loadsAccountEnvironment,
                      protectedEnvironmentKeys: protectedEnvironmentKeys,
                      interruptible: true)
    }

    /// The launch line for a CLI the bridge has to run on our behalf.
    ///
    /// The bridge already emits claude's events; making its *input* symmetric —
    /// turns on stdin rather than a FIFO — is what makes it a drop-in here.
    /// Same `Process`, same NDJSON written to stdin, same events parsed back:
    /// this side does not learn that codex speaks JSON-RPC or that kiro speaks
    /// ACP, and it does not learn that a turn is a process for cursor and agy.
    ///
    /// No `--events` and no `--fifo`: both exist for a terminal host, where
    /// something else has to write the turns and read the results out of a
    /// file. Here the process is right here.
    static func bridgeLaunch(
        cli: String,
        bridgePath: String,
        model: String,
        effort: String = "",
        cliPath: String = "",
        workingDirectory: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        loadsAccountEnvironment: Bool = false,
        protectedEnvironmentKeys: Set<String> = []
    ) -> Launch {
        var args = [bridgePath, "--cli", cli, "--cwd", workingDirectory]
        if !model.isEmpty { args += ["--model", model] }
        // Only codex and kiro take an effort level today; the bridge itself
        // decides how each spells it (codex's `-c model_reasoning_effort=`,
        // kiro's ACP arg after probing `--help` for support). gemini/cursor/agy
        // have no such knob, so the flag is withheld rather than sent unused.
        if !effort.isEmpty && (cli == "codex" || cli == "kiro") {
            args += ["--effort", effort]
        }
        // The path Settings resolved, so the bridge runs the binary the user
        // chose rather than whichever one PATH happens to find.
        if !cliPath.isEmpty { args += ["--exe", cliPath] }
        return Launch(executable: "/usr/bin/env",
                      arguments: AgentPipeTransport.bridgeInterpreter(for: bridgePath) + args,
                      workingDirectory: workingDirectory,
                      environment: environment,
                      loadsAccountEnvironment: loadsAccountEnvironment,
                      protectedEnvironmentKeys: protectedEnvironmentKeys,
                      bridgeCLI: cli)
    }

    /// Command run by a local native pane's login shell. The shell supplies
    /// the same account environment as a Project leader; the explicit launch
    /// overlay is restored afterward from temporary environment slots so API
    /// key values never appear in the process argument list.
    static func localAccountEnvironmentCommand(
        executable: String,
        arguments: [String],
        protectedEnvironmentKeys: [String]
    ) -> String {
        let failure = "printf '%s\\n' '{\"type\":\"system\",\"subtype\":\"environment_error\"}'; exit 79"
        var command = RemoteAgentEnvironmentShell.loginPrelude(
            profileFailureAction: failure,
            agentEnvFailureAction: failure
        )
        for (index, key) in protectedEnvironmentKeys.enumerated()
            where isSafeEnvironmentKey(key) {
            let slot = "TERMMESH_LAUNCH_ENV_\(index)"
            command += "export \(key)=\"$\(slot)\"; unset \(slot); "
        }
        let launch = ([executable] + arguments).map(shellQuoted).joined(separator: " " )
        return command + RemoteAgentEnvironmentShell.diagnosticEvent + "exec \(launch)"
    }

    /// Hold a Claude process on an SSH peer in this app's native pane.
    ///
    /// SSH carries the same stdin/stdout stream that a local native pane uses.
    /// The remote shell exists only to load the peer's login PATH and replace
    /// itself with Claude; no terminal surface is created or attached.
    static func remoteClaudeLaunch(
        sshTarget: String,
        port: Int?,
        identityFile: String?,
        model: String,
        effort: String = "",
        instructions: String,
        extraArgs: [String] = [],
        workingDirectory: String,
        remoteEnvironment: [String: String] = [:],
        remoteEnvironmentFile: String? = nil,
        reverseUnixForward: (remote: String, local: String)? = nil
    ) -> Launch {
        let claude = claudeLaunch(
            claudePath: "claude",
            model: model,
            effort: effort,
            instructions: instructions,
            extraArgs: extraArgs,
            workingDirectory: workingDirectory,
            environment: [:]
        )
        let command = remoteCommand(
            executable: claude.executable,
            arguments: claude.arguments,
            workingDirectory: workingDirectory,
            environment: remoteEnvironment,
            environmentFile: remoteEnvironmentFile
        )
        return Launch(
            executable: "/usr/bin/ssh",
            arguments: sshArguments(
                target: sshTarget,
                port: port,
                identityFile: identityFile,
                reverseUnixForward: reverseUnixForward
            ) + [command],
            // `Process` needs a local directory. The requested directory lives
            // on the peer and is created by `remoteCommand`.
            workingDirectory: FileManager.default.temporaryDirectory.path,
            environment: ProcessInfo.processInfo.environment,
            interruptible: true
        )
    }

    /// Run the normal local protocol bridge while its child CLI lives on the
    /// peer. This keeps Codex/Kiro/Cursor normalization local and sends only
    /// the child process across SSH.
    static func remoteBridgeLaunch(
        cli: String,
        bridgePath: String,
        model: String,
        effort: String = "",
        sshTarget: String,
        port: Int?,
        identityFile: String?,
        workingDirectory: String,
        remoteEnvironment: [String: String] = [:],
        remoteEnvironmentFile: String? = nil,
        reverseUnixForward: (remote: String, local: String)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Launch {
        var env = environment
        let ssh = ["/usr/bin/ssh"] + sshArguments(
            target: sshTarget,
            port: port,
            identityFile: identityFile,
            reverseUnixForward: reverseUnixForward
        )
        if let encoded = try? JSONSerialization.data(withJSONObject: ssh),
           let value = String(data: encoded, encoding: .utf8) {
            env["TERMMESH_REMOTE_NATIVE_SSH_ARGS"] = value
        }
        env["TERMMESH_REMOTE_NATIVE_CWD"] = workingDirectory
        if let remoteEnvironmentFile, !remoteEnvironmentFile.isEmpty {
            env["TERMMESH_REMOTE_NATIVE_ENV_FILE"] = remoteEnvironmentFile
        } else if let encoded = try? JSONSerialization.data(withJSONObject: remoteEnvironment),
                  let value = String(data: encoded, encoding: .utf8) {
            env["TERMMESH_REMOTE_NATIVE_ENV"] = value
        }

        var args = [bridgePath, "--cli", cli, "--cwd", workingDirectory]
        if !model.isEmpty { args += ["--model", model] }
        // Only codex and kiro take an effort level; the bridge itself decides
        // how each spells it. gemini/cursor/agy have no such knob.
        if !effort.isEmpty && (cli == "codex" || cli == "kiro") {
            args += ["--effort", effort]
        }
        return Launch(
            executable: "/usr/bin/env",
            arguments: AgentPipeTransport.bridgeInterpreter(for: bridgePath) + args,
            workingDirectory: FileManager.default.temporaryDirectory.path,
            environment: env,
            bridgeCLI: cli
        )
    }

    static func sshArguments(
        target: String,
        port: Int?,
        identityFile: String?,
        reverseUnixForward: (remote: String, local: String)? = nil
    ) -> [String] {
        var args = ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]
        if let reverseUnixForward,
           !reverseUnixForward.remote.isEmpty,
           !reverseUnixForward.local.isEmpty {
            // One private remote socket per SSH-owned agent. OpenSSH removes
            // the listener when the session ends; unlinking first also makes a
            // crashed predecessor recoverable without exposing the app's real
            // local control-socket path to the remote process.
            args += [
                "-o", "ExitOnForwardFailure=yes",
                "-o", "StreamLocalBindUnlink=yes",
                "-R", "\(reverseUnixForward.remote):\(reverseUnixForward.local)",
            ]
        }
        if let port { args += ["-p", String(port)] }
        if let identityFile, !identityFile.isEmpty { args += ["-i", identityFile] }
        args.append(target)
        return args
    }

    /// Internal rather than private so a test can pin the one thing that was
    /// wrong here: the order of the diagnostic relative to the launch.
    static func remoteCommand(
        executable: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String],
        environmentFile: String? = nil
    ) -> String {
        let directory = shellQuoted(workingDirectory)
        // Peer terminal surfaces receive this from term-meshd. Keep native SSH
        // equivalent: Claude otherwise rejects explicit bypass mode for a root
        // peer even though the same agent works in the relay terminal path.
        let commandEnvironment = environmentFile == nil
            ? environment
            : environment.filter { $0.key == "PATH" }
        let assignmentPairs = commandEnvironment
            .filter { $0.key != "PATH" }
            .filter { isSafeEnvironmentKey($0.key) }
            .sorted { $0.key < $1.key }
        let assignments = assignmentPairs.map { "\($0.key)=\($0.value)" }
        let launch = (["env", "IS_SANDBOX=1"] + assignments + [executable] + arguments)
            .map(shellQuoted)
            .joined(separator: " ")
        // The same variables, exported into the shell that runs the diagnostic.
        //
        // `env K=V … exec`-style assignments are arguments to `env`, so they do
        // not exist in this shell — and `diagnosticEvent` reads this shell.
        // Reporting from it alone showed every inline-env gateway key as absent
        // on a pane that was in fact receiving them, which is worse than no
        // indicator: it accuses the environment loader of losing a value that
        // the child has. The `env` prefix below stays as the authority on what
        // the child gets; this only lets the report see the same set.
        //
        // After `loginPrelude`, so an explicit value keeps winning over the
        // profile and `agent-env` — the priority the loader documents.
        let exportedForDiagnostic = assignmentPairs.isEmpty
            ? ""
            : "export " + assignmentPairs
                .map { "\($0.key)=\(shellQuoted($0.value))" }
                .joined(separator: " ") + "; "
        let remotePath = "$HOME/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:"
            + "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let stagedEnvironment: String
        if let environmentFile, !environmentFile.isEmpty {
            let file = shellQuoted(environmentFile)
            stagedEnvironment = "[ -f \(file) ] || exit 79; "
                + "set -a; . \(file) >/dev/null 2>&1 || exit 79; "
                + "rm -f -- \(file); set +a; "
        } else {
            stagedEnvironment = ""
        }
        let failure = "printf '%s\\n' '{\"type\":\"system\",\"subtype\":\"environment_error\"}'; exit 79"
        let inner = RemoteAgentEnvironmentShell.loginPrelude(
            profileFailureAction: failure,
            agentEnvFailureAction: failure
        ) + stagedEnvironment
            + exportedForDiagnostic
            + RemoteAgentEnvironmentShell.diagnosticEvent
            + "export PATH=\"\(remotePath)\"; exec \(launch)"
        return "mkdir -p \(directory) && cd \(directory) && "
            + RemoteAgentEnvironmentShell.accountLoginShellExec(inner)
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func isSafeEnvironmentKey(_ value: String) -> Bool {
        guard let first = value.first,
              first == "_" || first.isLetter else { return false }
        return value.dropFirst().allSatisfy {
            $0 == "_" || $0.isLetter || $0.isNumber
        }
    }

    /// What the launch actually carried of the pane's team identity, recorded
    /// as the process is built rather than read back off it.
    ///
    /// The wiring, not the CLI, is what broke: workers were launched with the
    /// app's own environment, which has no `TERMMESH_*` in it, so `tm-agent`
    /// inside the pane resolved no team and fell through to `live-team` — a
    /// team that exists nowhere — and every agent-to-agent call failed. Both
    /// ends of that path had tests; the wiring between them had none, because
    /// nothing outside the process could see what it was handed. A pane whose
    /// CLI is missing from the machine still answers this.
    private(set) var launchedTeamIdentity: [String: String] = [:]

    /// `PATH` left with the same omission, so `tm-agent` was not even on it.
    /// The value is not worth exposing; whether it was passed at all is.
    private(set) var launchCarriedPath = false

    private static let teamIdentityKeys: Set<String> = [
        "TERMMESH_TEAM",
        "TERMMESH_TEAM_NAME",
        "TERMMESH_TEAM_AGENT",
        "TERMMESH_AGENT_NAME",
        "TERMMESH_AGENT_INSTANCE_ID",
        "TERMMESH_WORKSPACE_ID",
        "TERMMESH_PANEL_ID",
    ]

    func start(_ launch: Launch) {
        guard process == nil, remoteSink == nil else { return }
        hostedCLI = launch.bridgeCLI
        liveGeneration = UUID()
        stderrDiagnostic = nil
        streamDiagnostic = nil
        launchedTeamIdentity = launch.environment.filter {
            Self.teamIdentityKeys.contains($0.key)
        }
        launchCarriedPath = launch.environment["PATH"] != nil
        armStartupWatchdog(
            "no output from \(launch.executable) in \(Int(Self.startupSilenceGrace))s. "
                + "If it never starts, it is usually missing from that path, or waiting on "
                + "something that will not arrive — a credential, a login prompt."
        )
        var env = launch.environment
        // A nested agent CLI refuses to start when it thinks it is inside one.
        env.removeValue(forKey: "CLAUDECODE")
        env.removeValue(forKey: "CLAUDE_CODE_ENTRYPOINT")

        let p = Process()
        if launch.loadsAccountEnvironment {
            let protectedKeys = launch.protectedEnvironmentKeys
                .filter { env[$0] != nil && Self.isSafeEnvironmentKey($0) }
                .sorted()
            for (index, key) in protectedKeys.enumerated() {
                env["TERMMESH_LAUNCH_ENV_\(index)"] = env[key]
            }
            let requestedShell = env["SHELL"] ?? "/bin/zsh"
            let shell = requestedShell.hasPrefix("/") ? requestedShell : "/bin/zsh"
            p.executableURL = URL(fileURLWithPath: shell)
            p.arguments = [
                "-l", "-c",
                Self.localAccountEnvironmentCommand(
                    executable: launch.executable,
                    arguments: launch.arguments,
                    protectedEnvironmentKeys: protectedKeys
                ),
            ]
        } else {
            p.executableURL = URL(fileURLWithPath: launch.executable)
            p.arguments = launch.arguments
        }
        p.currentDirectoryURL = URL(fileURLWithPath: launch.workingDirectory)
        p.environment = env

        let out = Pipe(), input = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardInput = input
        p.standardError = err
        let streams = StreamResources(
            output: out.fileHandleForReading,
            error: err.fileHandleForReading
        )

        streams.output.readabilityHandler = { [weak self, weak p, streams] handle in
            // The callback is invoked for readable data or EOF. Do not move this read
            // onto `streams.queue`: only completed read events belong on that queue.
            streams.withAvailableData(handle) { data in
                streams.queue.async {
                    guard !streams.closed else { return }
                    if !data.isEmpty {
                        let parsed = streams.decoder.consume(data).map { output -> AgentParsedLine in
                            switch output {
                            case .line(let line):
                                return AgentParsedLine(line)
                            case .oversized(let count):
                                return AgentParsedLine(
                                    "dropped an unterminated line of \(count) bytes"
                                )
                            }
                        }
                        streams.enqueue(parsed) { [weak self, weak p] batch in
                            DispatchQueue.main.async { [weak self, weak p] in
                                guard let self, let p, self.process === p else { return }
                                self.apply(batch)
                            }
                        }
                        return
                    }

                    // Empty availableData is FileHandle's EOF signal. All earlier
                    // stdout events were enqueued under ioLock before this event.
                    streams.stopOutputNotifications()
                    streams.stdoutEOF = true
                    streams.flushPending { [weak self, weak p] batch in
                        DispatchQueue.main.async { [weak self, weak p] in
                            guard let self, let p, self.process === p else { return }
                            self.apply(batch)
                        }
                    }
                    guard let code = streams.takeFinishCodeIfReady() else { return }
                    DispatchQueue.main.async { [weak self, weak p] in
                        guard let self, let p, self.process === p else { return }
                        self.finish(process: p, code: code)
                    }
                }
            }
        }
        // Kept separate rather than merged into stdout: a warning is not an
        // event, and folding it in would make the stream unparseable exactly
        // when something has gone wrong.
        streams.error.readabilityHandler = { [weak self, weak p, streams] handle in
            streams.withAvailableData(handle) { data in
                streams.queue.async {
                    guard !streams.closed else { return }
                    guard !data.isEmpty else {
                        streams.stopErrorNotifications()
                        return
                    }
                    guard let text = String(data: data, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty else { return }
                    DispatchQueue.main.async { [weak self, weak p] in
                        guard let self, let p, self.process === p else { return }
                        let diagnostic = AgentSession.withoutAnsi(text)
                        let joined = [self.stderrDiagnostic, diagnostic]
                            .compactMap { $0 }
                            .joined(separator: "\n")
                        self.stderrDiagnostic = AgentSession.middleBounded(
                            joined,
                            maxUTF8Bytes: 2_000
                        )
                        self.append(.notice(id: UUID(), diagnostic))
                    }
                }
            }
        }
        p.terminationHandler = { [weak self, streams] proc in
            let code = proc.terminationStatus
            streams.queue.async {
                guard !streams.closed else { return }
                streams.terminationStatus = code
                // Do not remove the stdout handler here. It remains responsible for
                // draining all data and observing EOF, even after the parent exits.
                if let code = streams.takeFinishCodeIfReady() {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.process === proc else { return }
                        self.finish(process: proc, code: code)
                    }
                    return
                }
                // EOF has not arrived, and it may never: see `drainGrace`. The
                // fallback runs on the same serial queue as every other stream
                // event, so it cannot race the EOF it is covering for —
                // whichever gets there first takes the one permitted finish.
                streams.queue.asyncAfter(deadline: .now() + AgentSession.drainGrace) {
                    guard !streams.closed, !streams.stdoutEOF else { return }
                    streams.stopOutputNotifications()
                    streams.stdoutEOF = true
                    guard let code = streams.takeFinishCodeIfReady() else { return }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.process === proc else { return }
                        self.finish(process: proc, code: code, drainedFully: false)
                    }
                }
            }
        }

        // Publish ownership before run: a process can print and exit before
        // `run()` returns, and its callbacks must already have an identity to
        // compare against.
        process = p
        stdin = input.fileHandleForWriting
        streamResources = streams
        do {
            try p.run()
        } catch {
            _ = teardown(process: p, terminate: false)
            reportDiagnostic(.error, "could not start the agent: \(error.localizedDescription)")
            return
        }
        setRunning(true)
        setCanInterrupt(launch.interruptible)
    }

    /// Run the session over a transport somebody else owns.
    ///
    /// A remote agent surface has no local `Process`: the peer daemon owns
    /// the bridge, and this side only sees bytes. Input arrives from outside
    /// through `consume(_:)`; outgoing turns leave through `sink`, one NDJSON
    /// line per call with its newline attached. `isRunning` therefore means
    /// "there is a session", not "there is a process" — on here, off at
    /// `stop()`.
    ///
    /// `interruptible` is the same promise `Launch.interruptible` makes: only
    /// a CLI measured to take `control_request`/`interrupt` on its stdin
    /// stream should offer the button.
    /// A session whose CLI is unknown still gets the startup backstop.
    func startRemote(interruptible: Bool = false,
                     cli: String? = nil,
                     sink: @escaping @Sendable (Data) async throws -> Void) {
        guard process == nil, remoteSink == nil else { return }
        hostedCLI = cli
        streamDiagnostic = nil
        remoteSink = sink
        isRemoteSession = true
        let named = cli.map { "`\($0)`" } ?? "the agent CLI"
        armStartupWatchdog(
            "no output from the remote agent in \(Int(Self.startupSilenceGrace))s. "
                + "If it never starts, the usual cause is that this host does not have "
                + "\(named) on the PATH its agents launch with — a narrower search than "
                + "Test Relay uses, so a CLI that probe finds can still be out of reach. "
                + "Edit Peer Host → Test Relay reports where it is, and PATH there adds "
                + "directories to search."
        )
        // A fresh pipeline per session: the decoder must start at a clean
        // line boundary, and batches from any earlier pipeline must keep
        // failing `apply`'s identity guard.
        remoteStreamsBox.set(RemoteStreamResources())
        appliedRemoteBytes = 0
        setRunning(true)
        setCanInterrupt(interruptible)
    }

    func stop() {
        stop(lossReason: "the session was stopped before an explicit STATUS")
    }

    /// The task this session was waiting on, handed to the session that
    /// replaces it. `replayBoundarySeq` is set only when the correlation had
    /// not reached its own session yet, so a second rebuild keeps the first
    /// boundary instead of measuring from bytes that were themselves replay.
    struct CarriedTaskCorrelation: Equatable {
        let taskId: String
        let turnWasInFlight: Bool
        var replayBoundarySeq: UInt64?
        /// The `TASK_ATTEMPT` of the delivery being carried, so the rebuilt
        /// pane's turn is still checked against the attempt it answers.
        var attempt: Int? = nil
    }

    nonisolated static func paneRebuildLossReason(cause: String, acrossGap: Bool = false) -> String {
        let rebuilt = acrossGap
            ? "the pane was rebuilt (\(cause)) across a stream gap"
            : "the pane was rebuilt (\(cause))"
        return rebuilt + "; a STATUS from the rebuilt pane "
            + "will not close this task — check the agent's reply and re-dispatch if needed"
    }

    /// Stop a session whose pane is being torn down and rebuilt. Without
    /// `carry` the rebuilt pane starts with no correlation, so the leader is
    /// told the pending task was lost to the rebuild rather than to a plain
    /// stop. With `carry` the correlation is returned instead of lost, for the
    /// rebuilt session's `expectReplayHistory`.
    @discardableResult
    func stopForPaneRebuild(after cause: String, carry: Bool = false) -> CarriedTaskCorrelation? {
        var carried: CarriedTaskCorrelation?
        if carry {
            if let task = pendingTask {
                carried = CarriedTaskCorrelation(
                    taskId: task.taskId,
                    turnWasInFlight: turnInFlight && correlatedTask != nil,
                    attempt: task.attempt
                )
                pendingTask = nil
            } else if let waiting = uninstalledCarry {
                carried = waiting.carry
                uninstalledCarry = nil
            }
        }
        stop(lossReason: Self.paneRebuildLossReason(cause: cause))
        return carried
    }

    /// Before any byte is consumed: the first `bytes` of the stream repeat
    /// what the retired pane already applied. They render, but no turn they
    /// end settles a task or reaches `onTurnEnd`, and `carried` becomes this
    /// session's pending task only once the stream has passed them. At
    /// `deadline` the window closes and an uninstalled carry is lost with
    /// `lossReason`. Returns false, taking nothing, when no remote stream is
    /// installed to measure.
    ///
    /// `carried` is nil for a pane attaching to an agent that ran before the
    /// pane existed (an app relaunch): its replayed turns were answered, or
    /// reported, by the app that was running then.
    @discardableResult
    func expectReplayHistory(
        bytes: UInt64,
        carried: CarriedTaskCorrelation?,
        lossReason: String,
        deadline: TimeInterval
    ) -> Bool {
        guard let streams = remoteStreamsBox.current() else { return false }
        // Not `abandonCarriedCorrelation`: a window about to reopen must not
        // deliver a queued instruction into it.
        parkedTask = nil
        let closedOpenWindow = endReplayWindow()
        if let displaced = uninstalledCarry {
            uninstalledCarry = nil
            loseCarriedCorrelation(displaced.carry, .sessionEnded(displaced.lossReason))
        }
        uninstalledCarry = carried.map { UninstalledCarry(carry: $0, lossReason: lossReason) }
        guard bytes > 0 else {
            installCarriedCorrelation()
            if closedOpenWindow { deliverQueuedInstructionAfterReplay() }
            return true
        }
        replayingHistory = true
        streams.queue.async { streams.historyBytesRemaining = bytes }
        let item = DispatchWorkItem { [weak self] in
            self?.replayDeadlinePassed(lossReason: lossReason)
        }
        replayDeadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline), execute: item)
        return true
    }

    /// Lines the stream queue already counted as history may still be in the
    /// batcher or on their way to main. Closing the window from the queue,
    /// as the boundary does, applies them as history first.
    private func replayDeadlinePassed(lossReason: String) {
        guard let streams = remoteStreamsBox.current() else {
            abandonCarriedCorrelation(reason: lossReason)
            return
        }
        // Identity only: a deadline that was replaced has been released.
        let deadlineRef = WeakRef(replayDeadline)
        let flush = remoteApplyFlush(streams)
        streams.queue.async { [weak self] in
            guard !streams.closed else { return }
            streams.historyBytesRemaining = nil
            streams.batcher.flushPending(flush)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.remoteStreamsBox.current() === streams,
                      let deadline = deadlineRef.value, self.replayDeadline === deadline else { return }
                self.abandonCarriedCorrelation(reason: lossReason)
            }
        }
    }

    /// Close the replay window and give up on a carried correlation that has
    /// not reached this session.
    func abandonCarriedCorrelation(reason: String) {
        let closed = endReplayWindow()
        if let waiting = uninstalledCarry {
            uninstalledCarry = nil
            loseCarriedCorrelation(waiting.carry, .sessionEnded(reason))
        }
        if closed { deliverQueuedInstructionAfterReplay() }
    }

    @discardableResult
    private func endReplayWindow() -> Bool {
        replayDeadline?.cancel()
        replayDeadline = nil
        guard replayingHistory else { return false }
        replayingHistory = false
        if let streams = remoteStreamsBox.current() {
            streams.queue.async { streams.historyBytesRemaining = nil }
        }
        return true
    }

    private func installCarriedCorrelation() {
        let closed = endReplayWindow()
        if let carry = uninstalledCarry?.carry {
            uninstalledCarry = nil
            taskCorrelationGeneration &+= 1
            pendingTask = PendingTask(
                taskId: carry.taskId, generation: taskCorrelationGeneration, attempt: carry.attempt)
            noteTaskActivity()
            if carry.turnWasInFlight {
                if turnInFlight {
                    turnOrigin = .dispatch
                } else {
                    openTurn(.dispatch)
                }
            } else if !turnInFlight {
                armTaskStatusDeadline()
            }
        }
        if closed { deliverQueuedInstructionAfterReplay() }
    }

    /// A replayed result does not start the next queued instruction, so the
    /// window's close does, unless a live turn will end and start it.
    private func deliverQueuedInstructionAfterReplay() {
        guard !turnInFlight else { return }
        deliverNextQueuedInstruction()
    }

    private func loseCarriedCorrelation(_ carry: CarriedTaskCorrelation, _ loss: TaskCorrelationLoss) {
        #if DEBUG
        dlog("agent.task.correlation.lost task=\(carry.taskId) reason=\(loss.reason)")
        #endif
        onTaskCorrelationLost?(carry.taskId, loss)
    }

    private func stop(lossReason: String) {
        if process == nil, remoteSink != nil {
            teardownRemote()
            finishAfterDrain(code: 0, stoppedLossReason: lossReason)
            return
        }
        guard let process else { return }
        _ = teardown(process: process, terminate: true)
        // A deliberate stop is still the end of whatever turn was running, and
        // the same thing `finishAfterDrain` was written for is true of it: the
        // turn is not going to end on its own, so its task would sit
        // `in_progress` for a pane that has gone while every instruction behind
        // it waited on a queue nothing will drain. Closing a pane mid-turn was
        // measured leaving exactly that.
        finishAfterDrain(code: 0, stoppedLossReason: lossReason)
    }

    /// Finish a transport-owned agent from the host's authoritative process
    /// status. Unlike `stop()`, this is a failure completion: a turn in flight
    /// did not finish, and queued work will never be delivered. Idempotence is
    /// provided by the remote sink guard so a later socket disconnect cannot
    /// complete the same session twice.
    func finishRemoteSurfaceExited(exitCode: Int32, signal: Int32, reason: String) async {
        guard process == nil, remoteSink != nil,
              let streams = remoteStreamsBox.current() else { return }
        // SurfaceExited is ordered after the final PtyData on the wire, but
        // consume(_:) decodes on `streams.queue` and batches onto MainActor.
        // Put this barrier on that same queue: every earlier chunk is decoded,
        // its pending batch is flushed, and the final MainActor block is queued
        // strictly after the corresponding apply block. Only then revoke the
        // pipeline identity; otherwise the identity guard drops the last result.
        await withCheckedContinuation { continuation in
            streams.queue.async { [weak self, streams] in
                guard !streams.closed else {
                    continuation.resume()
                    return
                }
                streams.closed = true
                let flush: @Sendable ([AgentParsedLine]) -> Void = { [weak self] batch in
                    DispatchQueue.main.async { [weak self] in
                        guard let self,
                              self.remoteStreamsBox.current() === streams else { return }
                        self.apply(batch)
                    }
                }
                let finalParsed = streams.decoder.finish().map { output -> AgentParsedLine in
                    switch output {
                    case .line(let line):
                        return AgentParsedLine(line)
                    case .oversized(let count):
                        return AgentParsedLine(
                            "dropped an unterminated line of \(count) bytes"
                        )
                    }
                }
                streams.batcher.enqueue(finalParsed, flush: flush)
                streams.batcher.flushPending(flush)
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.remoteStreamsBox.current() === streams else {
                        continuation.resume()
                        return
                    }
                    self.finishRemoteSurfaceExitedAfterDrain(
                        exitCode: exitCode,
                        signal: signal,
                        reason: reason
                    )
                    continuation.resume()
                }
            }
        }
    }

    private func finishRemoteSurfaceExitedAfterDrain(
        exitCode: Int32,
        signal: Int32,
        reason: String
    ) {
        let summary: String
        if signal != 0 {
            summary = "the remote agent was terminated by signal \(signal)"
        } else if exitCode != 0 {
            summary = "the remote agent exited (\(exitCode))"
        } else {
            let safeReason = reason.isEmpty ? "exited" : reason
            summary = "the remote agent surface ended (\(safeReason))"
        }
        let failureReported = signal != 0 || exitCode != 0 || turnInFlight
        if failureReported {
            let detail = streamDiagnostic.map { "\(summary): \($0)" } ?? summary
            reportDiagnostic(.error, detail)
        } else {
            append(.notice(id: UUID(), summary))
        }
        teardownRemote()
        finishAfterDrain(code: 0, failureAlreadyReported: failureReported)
    }

    /// The sole natural-exit entry point. The stream queue has already drained
    /// stdout through EOF; its dispatches to the main queue are FIFO, so this
    /// block runs after every preceding `consume` from that process.
    ///
    /// `drainedFully` is false when the grace above ended the wait rather than
    /// EOF: the agent's last words may be missing, and a pane that quietly
    /// dropped them would be indistinguishable from one that had nothing more
    /// to say.
    private func finish(process expected: Process, code: Int32,
                        drainedFully: Bool = true) {
        guard process === expected else { return }
        // A result frame normally starts the next queued turn. This process has
        // exited, so keep that queue intact for finishAfterDrain to report.
        setRunning(false)
        guard teardown(process: expected, terminate: false) else { return }
        if !drainedFully {
            append(.notice(id: UUID(),
                           "the agent exited but something still holds its output open; "
                               + "finished after \(Int(Self.drainGrace))s without the rest of it"))
        }
        finishAfterDrain(code: code)
    }

    /// Release process resources exactly once. The identity check makes a late
    /// callback from an old process unable to tear down a restarted session;
    /// clearing `process` makes repeated calls for one process harmless.
    @discardableResult
    private func teardown(process expected: Process, terminate: Bool) -> Bool {
        guard process === expected else { return false }

        // Same reasoning as `teardownRemote`: an ended session reports itself,
        // so a pending silence alarm has nothing left to add.
        cancelStartupWatchdog()
        cancelExtendedSilenceWatchdog()

        // A deliberate stop owns completion and must not later become a second
        // process-exited finish when Foundation reports the signal.
        expected.terminationHandler = nil
        if terminate, expected.isRunning { expected.terminate() }

        let streams = streamResources
        let input = stdin

        // Revoke actor-owned identity first. Any already-dispatched data or finish from
        // this process fails its `self.process === expected` guard after this point.
        stdin = nil
        streamResources = nil
        process = nil
        #if DEBUG
        directDecoder = AgentStreamDecoder(maxLineBytes: Self.maxLineBytes)
        #endif
        setRunning(false)
        setCanInterrupt(false)

        // Closing our stdin descriptor is a local close, not a drain or wait.
        try? input?.close()

        // Never synchronously wait from MainActor for stream cleanup. This queue only
        // processes completed Data/EOF events, so cleanup always makes progress.
        streams?.queue.async {
            guard let streams, !streams.closed else { return }
            streams.closed = true
            streams.closeHandles()
        }
        return true
    }

    /// The remote counterpart of `teardown`. Releasing the sink is what ends
    /// the session; bumping the generation strands any delivery still queued
    /// behind a slow transport so it cannot land on a later session. The
    /// receive pipeline is retired with it — its decoder dies too, because
    /// `consume` is not idempotent: a restart must begin at a clean line
    /// boundary (a fresh pipeline), and a replay from the beginning belongs
    /// to a brand-new `AgentSession`, not this one. Batches the retired
    /// pipeline already dispatched to the main queue fail `apply`'s
    /// identity guard, mirroring `teardown`'s `process === p` revocation.
    private func teardownRemote() {
        guard remoteSink != nil else { return }
        // A session that ended has already said why, or is about to through
        // the exit notice. Either way the silence question is settled.
        cancelStartupWatchdog()
        cancelExtendedSilenceWatchdog()
        remoteSink = nil
        remoteGeneration &+= 1
        remoteSendTail = nil
        if let streams = remoteStreamsBox.current() {
            remoteStreamsBox.set(nil)
            streams.queue.async { streams.closed = true }
        }
        #if DEBUG
        directDecoder = AgentStreamDecoder(maxLineBytes: Self.maxLineBytes)
        #endif
        setRunning(false)
        setCanInterrupt(false)
    }

    private func finishAfterDrain(
        code: Int32,
        stoppedLossReason: String? = nil,
        failureAlreadyReported: Bool = false
    ) {
        let stopped = stoppedLossReason != nil
        cancelExtendedSilenceWatchdog()
        cancelTaskStatusDeadline()
        backgroundTaskCount = 0
        backgroundLedger.agentExited(now: Date())
        publishBackgroundTasks()
        setThinking(false)
        streamOpen.removeAll()
        clearStreamingIds()
        if code != 0 {
            let detail = stderrDiagnostic ?? streamDiagnostic
            let suffix = detail.map { ": \($0)" } ?? ""
            reportDiagnostic(.error, "the agent exited (\(code))\(suffix)")
        } else if turnInFlight, !stopped, !failureAlreadyReported {
            reportDiagnostic(.error, "the agent exited before finishing this turn")
        }
        // A turn that was running when the process went is not going to end on
        // its own, and its task would sit `in_progress` forever while every
        // instruction behind it waited on a queue that will never drain.
        if turnInFlight {
            let completedAt = Date()
            let end = TurnEnd(stop: stopped ? "session_stopped" : "process_exited",
                              failed: true, cost: nil,
                              duration: Self.resolvedTurnDuration(
                                reportedMilliseconds: nil,
                                startedAt: turnStartedAt,
                                completedAt: completedAt
                              ),
                              tokensIn: nil, tokensOut: nil,
                              completedAt: completedAt)
            append(.turnEnded(id: UUID(), end))
            let answered = correlatedTask
            turnInFlight = false
            turnOrigin = nil
            turnStartedAt = nil
            lastTurnAttempt = answered == parkedTask ? nil : answered?.attempt
            if !replayingHistory {
                onTurnEnd?(stopped ? "the session was stopped before this turn finished"
                                   : "the agent exited before finishing this turn",
                           end, answered == parkedTask ? nil : answered?.taskId)
            }
        }
        parkedTask = nil
        // Nothing can reach this session's correlation any more — no stdin, no
        // stream — so waiting for a STATUS would only delay the leader.
        if let task = pendingTask {
            pendingTask = nil
            loseTaskCorrelation(task, .sessionEnded(
                stoppedLossReason ?? "the agent exited before an explicit STATUS"))
        }
        endReplayWindow()
        if let waiting = uninstalledCarry {
            uninstalledCarry = nil
            loseCarriedCorrelation(waiting.carry, .sessionEnded(
                stoppedLossReason ?? "the agent exited before an explicit STATUS"))
        }
        if !queued.isEmpty {
            append(.notice(id: UUID(),
                           "\(queued.count) queued instruction(s) were never delivered"))
            queued.removeAll()
        }
    }

    // MARK: - Sending a turn

    enum SendError: Error, CustomStringConvertible {
        case notRunning
        var description: String { "the agent is not running" }
    }

    /// Where a sent turn actually got to when its receipt fired.
    ///
    /// For a peer-owned agent, acknowledging at enqueue time claimed more than
    /// was known: `remoteSendTail` is a local queue, not the peer. The receipt
    /// names the scope honestly so callers can report `delivery_scope` as what
    /// actually happened.
    enum SendDisposition: Sendable {
        /// Written synchronously onto the local process's stdin.
        case writtenLocal
        /// Parked behind the running turn. The write happens after that
        /// turn's result event — unbounded — so this is reported immediately,
        /// keeping the acknowledgement bounded and today's success meaning.
        /// `position` 1 is the next instruction to be written.
        case queuedBehindTurn(position: Int)
        /// The peer sink accepted the write: the input frame reached the
        /// relay session, not merely the local tail queue.
        case remoteWritten
        /// The peer write did not settle inside the RPC acknowledgement
        /// window, but the ordered remote tail owns the payload and will make
        /// exactly one attempt. Reporting queue acceptance prevents both an
        /// unbounded RPC and a caller retry that would enqueue a duplicate.
        case remoteQueued
        /// The write never reached the peer — the sink threw, or the session
        /// ended before its turn in the tail queue came up.
        case remoteFailed(String)
    }

    /// One user turn onto the agent's stdin.
    ///
    /// The text goes as-is. Nothing is flattened — an instruction carrying
    /// newlines arrives with them, because there is no composer on the far side
    /// to submit early on one. That flattening is the clearest thing the
    /// terminal path costs: an instruction reshaped to survive its own delivery.
    @discardableResult
    func send(
        _ text: String,
        from speaker: Speaker,
        receipt: (@MainActor (SendDisposition) -> Void)? = nil
    ) throws -> Int {
        guard isRunning else { throw SendError.notRunning }
        if receivesLivePresentation {
            let payload = try Self.encode(text: text)
            try writeToTransport(payload)
            return payload.count
        }
        // Native turns report completion from their result event. Peer-proxied
        // worktree delegates can bypass deliverNatively(), so strip terminal
        // completion instructions again at the final stdin boundary.
        let deliveredText = speaker == .leader
            ? TeamOrchestrator.withoutTerminalProtocol(text)
            : text
        if speaker == .leader, turnInFlight {
            queued.append((deliveredText, Self.taskId(in: deliveredText)))
            receipt?(.queuedBehindTurn(position: queued.count))
            return 0
        }
        return try write(
            deliveredText,
            from: speaker,
            taskId: Self.taskId(in: deliveredText),
            receipt: receipt
        )
    }

    /// Whether a turn is running, whoever started it.
    ///
    /// This used to be set only for leader writes, so a person typing in the
    /// composer left it false — and a task arriving during that turn was
    /// written straight into the same stdin, taking the task correlation with
    /// it. The person's `result` would then close the leader's task, or the
    /// CLI would merge the two and one completion would simply never arrive.
    /// A turn the CLI starts on its own counts too, for the same reason.
    @ObservationIgnored private var turnInFlight = false
    /// Local fallback for providers that do not include `duration_ms` in their
    /// result event. Kept off the observation graph: no view needs live time.
    @ObservationIgnored private var turnStartedAt: Date?

    @discardableResult
    private func write(
        _ text: String,
        from speaker: Speaker,
        taskId: String?,
        receipt: (@MainActor (SendDisposition) -> Void)? = nil
    ) throws -> Int {
        guard isRunning else { throw SendError.notRunning }
        let cwd = turnCwd(for: text, from: speaker)
        let payload = try Self.encode(
            text: text, cwd: cwd,
            resetCwd: hostedCLI == "codex" && cwd == nil
        )
        let attempt = Self.taskAttempt(in: text)
        let writtenAt = Date()
        try writeToTransport(payload) { [weak self] disposition in
            if speaker == .leader, let taskId {
                switch disposition {
                case .writtenLocal, .remoteWritten: self?.onTaskTurnStarted?(taskId, attempt, writtenAt)
                case .queuedBehindTurn, .remoteQueued, .remoteFailed: break
                }
            }
            receipt?(disposition)
        }
        // Shown from the receipt (`isReplay`) rather than from here, so what is
        // drawn is what the agent confirmed receiving — not what was hoped for.
        pendingSpeaker = speaker
        beginWrittenTurn(from: speaker, taskId: taskId, attempt: attempt)
        return payload.count
    }

    /// Any write opens a turn or joins the running one. Only a leader's
    /// TASK_ID moves the task correlation.
    private func beginWrittenTurn(from speaker: Speaker, taskId: String?, attempt: Int? = nil) {
        noteTaskActivity()
        if speaker == .leader, let taskId {
            correlate(taskId, attempt: attempt)
        } else {
            parkedTask = nil
        }
        // A person joining a turn the CLI started itself makes it theirs: the
        // result may now answer them, so it must not close the pending task.
        if turnInFlight, speaker != .leader, turnOrigin == .selfStarted {
            turnOrigin = .person
        }
        if speaker != .leader {
            openTurn(.person)
        } else {
            openTurn(taskId == nil ? .leaderPlain : .dispatch)
        }
    }

    private func openTurn(_ origin: TurnOrigin) {
        if !turnInFlight {
            turnStartedAt = Date()
            turnOrigin = origin
            toolFailures.beginTurn()
        }
        turnInFlight = true
        cancelTaskStatusDeadline()
        setThinking(true)
        armExtendedSilenceWatchdog()
    }

    private func correlate(_ taskId: String, attempt: Int?) {
        if let previous = pendingTask, previous.taskId != taskId {
            pendingTask = nil
            loseTaskCorrelation(previous, .superseded(by: taskId))
        }
        if let carry = uninstalledCarry?.carry {
            uninstalledCarry = nil
            if carry.taskId != taskId {
                loseCarriedCorrelation(carry, .superseded(by: taskId))
            } else {
                // The leader re-sent the carried task; this dispatch carries
                // its correlation now, and a loss would block the task it renews.
            }
        }
        parkedTask = nil
        taskCorrelationGeneration &+= 1
        pendingTask = PendingTask(taskId: taskId, generation: taskCorrelationGeneration, attempt: attempt)
        uncorrelatedStatusGeneration = nil
    }

    private func loseTaskCorrelation(_ task: PendingTask, _ loss: TaskCorrelationLoss) {
        #if DEBUG
        dlog("agent.task.correlation.lost task=\(task.taskId) reason=\(loss.reason)")
        #endif
        onTaskCorrelationLost?(task.taskId, loss)
    }

    /// One NDJSON line onto whatever carries this session's input — the local
    /// process's stdin, or the sink `startRemote` installed. Every writer
    /// (turns, queued turns, interrupts) passes through here, so a transport
    /// cannot be missed by one of them.
    private func writeToTransport(
        _ payload: Data,
        receipt: (@MainActor (SendDisposition) -> Void)? = nil
    ) throws {
        if let stdin {
            try stdin.write(contentsOf: payload)
            receipt?(.writtenLocal)
            return
        }
        guard let remoteSink else { throw SendError.notRunning }
        deliverRemote(payload, via: remoteSink, receipt: receipt)
    }

    private var hasInputTransport: Bool { stdin != nil || remoteSink != nil }

    /// Chained rather than fired: an unstructured `Task` per line makes no
    /// ordering promise, and two turns swapping on the wire is exactly the
    /// bug the leader queue exists to prevent.
    private func deliverRemote(
        _ payload: Data,
        via sink: @escaping @Sendable (Data) async throws -> Void,
        receipt: (@MainActor (SendDisposition) -> Void)? = nil
    ) {
        let generation = remoteGeneration
        let previous = remoteSendTail
        // The receipt must fire on every exit of this task — a path that
        // returns without answering leaves the caller waiting on its
        // dead-man timeout instead of hearing the write's real fate.
        remoteSendTail = Task { [weak self] in
            await previous?.value
            guard let self, self.remoteGeneration == generation else {
                receipt?(.remoteFailed("the session ended before the write"))
                return
            }
            do {
                try await sink(payload)
                receipt?(.remoteWritten)
            } catch {
                // The turn already opened optimistically; the transport's
                // owner sees the same failure and decides the session's
                // fate. Here it is only worth saying out loud.
                self.reportDiagnostic(
                    .error,
                    "could not deliver to the remote agent: \(error.localizedDescription)"
                )
                receipt?(.remoteFailed(error.localizedDescription))
            }
        }
    }

    /// The task the leader's last TASK_ID dispatch named, held until a turn
    /// correlated with it states an explicit STATUS.
    ///
    /// The screen path could never make this correlation — an answer on a
    /// screen has nothing tying it to a request — so it guessed, and a reply
    /// was measured closing an unrelated blocked task. Here the instruction
    /// says which task it is, and this side is the one that wrote it.
    ///
    /// It outlives a turn that ends without a verdict: the worker can hand a
    /// long job to the background, end the turn, and finish the task in a
    /// turn the CLI starts on its own with no write from this side.
    private struct PendingTask: Equatable {
        let taskId: String
        let generation: UInt64
        /// The `TASK_ATTEMPT` the delivering capsule named. Recorded here, at
        /// dispatch, because this side wrote it: a turn that began before the
        /// task was sent again answers the older number whatever its header says.
        var attempt: Int? = nil
    }

    /// The attempt the turn just reported to `onTurnEnd` was answering, when
    /// its capsule named one. Read from inside `onTurnEnd`.
    @ObservationIgnored private(set) var lastTurnAttempt: Int?

    @ObservationIgnored private var pendingTask: PendingTask?
    /// A task the worker itself parked with an explicit BLOCKED or
    /// NEEDS_REVIEW. It has no deadline, so nothing re-blocks it, and only a
    /// turn the CLI starts on its own may continue it: the worker's own later
    /// DONE closes it. Any input written to the session afterwards — a leader
    /// or person turn without TASK_ID, a new TASK_ID dispatch — or a replay or
    /// stop drops it, because a later selfStarted turn could be answering that
    /// input instead of the parked task.
    @ObservationIgnored private var parkedTask: PendingTask?

    struct ToolFailureHealth {
        static let attentionThreshold = 3
        private static let countedLimit = 1_024

        private(set) var total = 0
        private(set) var turnFailures = 0
        private(set) var consecutive = 0
        private(set) var lastError: String?
        private(set) var lastTool: String?
        private var turnSerial = 0
        private var counted: Set<String> = []
        private var countedOrder: [String] = []

        var needsAttention: Bool { consecutive >= Self.attentionThreshold }

        mutating func beginTurn() {
            turnSerial += 1
            turnFailures = 0
            consecutive = 0
        }

        mutating func record(id: String, tool: String, failed: Bool, error: @autoclosure () -> String) {
            let key = "\(turnSerial)/\(id)"
            guard counted.insert(key).inserted else { return }
            countedOrder.append(key)
            if countedOrder.count > Self.countedLimit {
                counted.remove(countedOrder.removeFirst())
            }
            guard failed else {
                consecutive = 0
                return
            }
            total += 1
            turnFailures += 1
            consecutive += 1
            lastTool = tool
            lastError = error()
        }
    }

    @ObservationIgnored private var toolFailures = ToolFailureHealth()

    /// `lastTool` and `lastError` outlive the turn that set them, so a clean
    /// turn reports neither instead of an earlier turn's failure.
    var turnToolFailures: TaskToolFailures {
        let failed = toolFailures.turnFailures > 0
        return TaskToolFailures(
            turnFailures: toolFailures.turnFailures,
            consecutive: toolFailures.consecutive,
            lastTool: failed ? toolFailures.lastTool : nil,
            lastError: failed ? toolFailures.lastError : nil)
    }

    var toolFailureSummary: [String: Any] {
        var summary: [String: Any] = [
            "total": toolFailures.total,
            "turn_failures": toolFailures.turnFailures,
            "consecutive": toolFailures.consecutive,
            "needs_attention": toolFailures.needsAttention,
        ]
        if let lastError = toolFailures.lastError { summary["last_error"] = lastError }
        if let lastTool = toolFailures.lastTool { summary["last_tool"] = lastTool }
        return summary
    }

    private var toolFailureWarning: String? {
        guard toolFailures.needsAttention else { return nil }
        let last = [toolFailures.lastTool, toolFailures.lastError].compactMap { $0 }
            .joined(separator: ": ")
        return "! \(toolFailures.consecutive) consecutive tool failures this turn"
            + (last.isEmpty ? "" : " (last \(last))")
            + ". Interrupt it and re-send a simpler instruction, or restart the session if it keeps failing."
    }

    private func noteToolOutcome(id: String, call: ToolCall, isError: Bool) {
        guard !replayingHistory else { return }
        if isError, stopRequested { return }
        toolFailures.record(
            id: id, tool: Self.projectedToolHeadline(call.name), failed: isError,
            error: Self.usefulErrorLine(in: call.result ?? ""))
    }

    static func usefulErrorLine(in body: String) -> String {
        let noisePrefixes = ["script failed", "script error", "wall time", "exit code"]
        let lines = body.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let hasWords = { (line: String) in line.contains(where: \.isLetter) }
        let output = lines.filter { candidate in
            let lowered = candidate.lowercased()
            return lowered != "output:" && !noisePrefixes.contains { lowered.hasPrefix($0) }
        }
        // Pretty-printed JSON opens with a bare bracket, and its first field is
        // rarely the reason: the exit line says more than `"schema": 1`.
        let isJSON = output.first.map { $0 == "{" || $0 == "[" } ?? false
        let line = isJSON
            ? jsonErrorLine(in: output) ?? lines.first(where: hasWords)
            : output.first(where: hasWords) ?? lines.first(where: hasWords)
        return projectedToolHeadline(line ?? "no error output")
    }

    private static func jsonErrorLine(in lines: [String]) -> String? {
        let empty: Set<String> = ["null", "\"\"", "{}", "[]", "false"]
        for (index, line) in lines.enumerated() where line.hasPrefix("\"error\"") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: CharacterSet(charactersIn: ", "))
            if empty.contains(value) { continue }
            guard value == "{" else { return line }
            return lines[(index + 1)...].first { $0.hasPrefix("\"message\"") }
        }
        return nil
    }
    @ObservationIgnored private var taskCorrelationGeneration: UInt64 = 0
    /// The pending correlation a turn not tied to it stated a STATUS during.
    /// That turn may be answering something else, so it cannot settle the
    /// task, but a later block must not claim the worker stated nothing.
    @ObservationIgnored private var uncorrelatedStatusGeneration: UInt64?
    private struct UninstalledCarry {
        let carry: CarriedTaskCorrelation
        let lossReason: String
    }

    /// A rebuilt pane's carried task, waiting for the replay to end.
    @ObservationIgnored private var uninstalledCarry: UninstalledCarry?
    /// The stream is still repeating what the retired pane applied.
    @ObservationIgnored private var replayingHistory = false
    @ObservationIgnored private var replayDeadline: DispatchWorkItem?
    /// Remote stream bytes up to the end of the last applied line.
    @ObservationIgnored private(set) var appliedRemoteBytes: UInt64 = 0

    /// Who opened the running turn. Only a TASK_ID dispatch and a turn the
    /// CLI started itself may answer the pending task; a person's turn or a
    /// leader message without TASK_ID is about something else.
    private enum TurnOrigin {
        case dispatch
        case leaderPlain
        case person
        case selfStarted
    }

    @ObservationIgnored private var turnOrigin: TurnOrigin?

    private var correlatedTask: PendingTask? {
        switch turnOrigin {
        case .dispatch: return pendingTask
        case .selfStarted: return pendingTask ?? parkedTask
        case .leaderPlain, .person, nil: return nil
        }
    }

    @ObservationIgnored private let pendingTaskStatusDeadline: TimeInterval
    /// App writes, receipts, results, and the CLI's background work running
    /// out. Not other system events: hooks and token estimates also arrive
    /// between turns and would keep pushing the deadline back.
    @ObservationIgnored private var lastTaskActivity = Date.distantPast
    @ObservationIgnored private var taskStatusDeadline: DispatchWorkItem?
    @ObservationIgnored private var taskStatusDeadlineGeneration: UInt64 = 0
    /// Background work keeps an unsettled task waiting past the deadline, but
    /// only up to this long: a server started in the background never ends.
    @ObservationIgnored private let pendingTaskStatusCap: TimeInterval
    /// When the current correlation started waiting after its latest
    /// verdict-less turn on that task.
    @ObservationIgnored private var taskStatusWaitStart: (generation: UInt64, at: Date)?
    /// Size of the CLI's own background task list, as its last
    /// `background_tasks_changed` stated it. Only Claude reports this.
    @ObservationIgnored private var backgroundTaskCount = 0
    @ObservationIgnored private var backgroundLedger = AgentBackgroundTaskLedger()
    /// The agent's own background jobs, folded from its task events.
    private(set) var backgroundTasks: [AgentBackgroundTask] = []
    /// True once `startRemote` ran; stays true after the remote ends.
    private(set) var isRemoteSession = false

    static func taskId(in text: String) -> String? {
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("TASK_ID:") else { continue }
            let id = String(line.dropFirst("TASK_ID:".count))
                .trimmingCharacters(in: .whitespaces)
            return id.isEmpty ? nil : id
        }
        return nil
    }

    static func taskAttempt(in text: String) -> Int? {
        AgentPipeCompletion.taskAttempt(in: text)
    }

    @ObservationIgnored private var pendingSpeaker: Speaker = .leader

    /// Leader turns waiting for the one in flight to finish.
    ///
    /// Measured: five messages sent back to back arrived byte for byte — zero
    /// lost — but came out as three turns, because claude queues whatever
    /// arrives mid-turn and joins it into the next one. For a person typing a
    /// follow-up that is the right behaviour and the same thing Claude Code
    /// does. For the leader it is not: two delegated tasks merged into one turn
    /// produce one `result`, so the second task never gets its completion and
    /// the board waits forever.
    ///
    /// So leader turns are serialised — one instruction, one turn, one result —
    /// and a person's message still goes straight in, joining the turn already
    /// running, which is what makes interrupting useful.
    @ObservationIgnored private var queued: [(text: String, taskId: String?)] = []

    static func encode(text: String, cwd: String? = nil, resetCwd: Bool = false) throws -> Data {
        var frame: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": text],
        ]
        if let cwd {
            frame["cwd"] = cwd
        } else if resetCwd {
            frame["cwd"] = NSNull()
        }
        var data = try JSONSerialization.data(withJSONObject: frame)
        data.append(0x0A)
        return data
    }

    nonisolated static let cwdEnvelopeCLIs: Set<String> = ["codex"]

    @ObservationIgnored private var hostedCLI: String?
    @ObservationIgnored var workingDirectoryForTask: ((String) -> String?)?

    private func turnCwd(for text: String, from speaker: Speaker) -> String? {
        guard let hostedCLI, Self.cwdEnvelopeCLIs.contains(hostedCLI),
              speaker == .leader, let taskId = Self.taskId(in: text) else { return nil }
        return workingDirectoryForTask?(taskId)
    }

    /// Appends a notice row the app produced itself — e.g. a slash command's
    /// output — rather than something read off the CLI's stdout. Goes through
    /// the same `Entry.notice` case the transport uses for its own
    /// diagnostics, so it renders identically and needs no dedicated view.
    func appendLocalNotice(_ text: String) {
        append(.notice(id: UUID(), text))
        publishLivePresentation()
    }

    /// Stop the turn in flight, keeping the session.
    ///
    /// Not a signal and not a restart: claude reads this on the same stdin its
    /// turns arrive on, ends the turn, and carries on. Measured — half a
    /// second to `result`, process alive, next turn answered normally.
    func interrupt() {
        guard canInterrupt, turnInFlight || isThinking, hasInputTransport else { return }
        let control: [String: Any] = [
            "type": "control_request",
            "request_id": UUID().uuidString,
            "request": ["subtype": "interrupt"],
        ]
        guard var data = try? JSONSerialization.data(withJSONObject: control) else { return }
        data.append(0x0A)
        try? writeToTransport(data)
        stopRequested = true
    }

    /// One `{"type":"control"}` line, the frame `tm-agent-bridge` reads to
    /// override codex `TurnStartParams` fields (`model`, `effort`) on the
    /// next turn and the ones after it. No restart, so the conversation keeps
    /// its context.
    ///
    /// Written the same way `interrupt()` writes its control line — through
    /// `writeToTransport`, so a local stdin and a remote sink cannot diverge.
    /// A field the caller omits keeps whatever the bridge already stored; the
    /// bridge reserves an explicit JSON null for clearing one, which nothing
    /// here sends yet.
    ///
    /// `false` when there is no transport to write to, so a caller can say the
    /// value did not take rather than report a change that never left the app.
    @discardableResult
    func sendControlOverride(_ fields: [String: String]) -> Bool {
        guard !fields.isEmpty, hasInputTransport else { return false }
        var control: [String: Any] = ["type": "control"]
        for (key, value) in fields { control[key] = value }
        guard var data = try? JSONSerialization.data(withJSONObject: control) else { return false }
        data.append(0x0A)
        do {
            try writeToTransport(data)
            return true
        } catch {
            return false
        }
    }

    /// Set when the stop came from here, so the turn that ends a moment later
    /// can say "stopped" rather than `error_during_execution` — which is what
    /// claude calls it, and which reads like something went wrong.
    @ObservationIgnored private var stopRequested = false

    // MARK: - Reading the stream

    /// Bytes from a transport somebody else read — for a remote agent
    /// surface, each `PtyData` payload the relay hands over, exactly as it
    /// arrived. Callable from any thread; the relay pump calls it straight
    /// from its detached task.
    ///
    /// Decode and parse run on the pipeline's serial queue, and only
    /// coalesced batches hop to the main actor — the same contract the
    /// local pipe path has, so a streaming flood costs the main thread one
    /// `apply` per BATCH (bounded by `AgentStreamDecoder`'s
    /// `maxPendingBatchBytes` / `batchInterval` / barrier flushes), never
    /// one parse per chunk. Ordering is one serial queue end to end —
    /// deliberately not a Task per chunk, which would make no ordering
    /// promise and could tear an NDJSON line that crossed a chunk boundary
    /// (legal beyond the wire's 64KiB line-boundary guarantee).
    ///
    /// Chunk boundaries may fall anywhere: mid-character, mid-line. The
    /// decoder reassembles across calls; non-JSON lines (the bridge's
    /// `[bridge] …` diagnostics) surface as notices, and bytes that are not
    /// UTF-8 are dropped without derailing the events around them.
    ///
    /// Dropped unless `startRemote` installed a pipeline. Not idempotent: a
    /// stream replayed from the beginning must be fed to a fresh
    /// `AgentSession`, never re-fed to this one.
    nonisolated func consume(_ data: Data) {
        guard let streams = remoteStreamsBox.current() else { return }
        let flush = remoteApplyFlush(streams)
        streams.queue.async { [weak self] in
            guard !streams.closed else { return }
            func feed(_ bytes: Data) {
                let parsed = streams.decoder.consumeTracked(bytes).map { output, end -> AgentParsedLine in
                    var parsed: AgentParsedLine
                    switch output {
                    case .line(let line):
                        parsed = AgentParsedLine(line)
                    case .oversized(let count):
                        // A raw (non-JSON) line renders as a notice in `handle`.
                        parsed = AgentParsedLine(
                            "dropped an unterminated line of \(count) bytes"
                        )
                    }
                    parsed.streamEnd = end
                    return parsed
                }
                streams.batcher.enqueue(parsed, flush: flush)
            }
            guard let remaining = streams.historyBytesRemaining else {
                feed(data)
                return
            }
            guard UInt64(data.count) >= remaining else {
                streams.historyBytesRemaining = remaining - UInt64(data.count)
                feed(data)
                return
            }
            // A line that ends at the boundary was applied by the retired
            // pane; one that straddles it completes in the new bytes.
            let cut = data.startIndex + Int(remaining)
            feed(data[data.startIndex..<cut])
            streams.historyBytesRemaining = nil
            streams.batcher.flushPending(flush)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.remoteStreamsBox.current() === streams else { return }
                self.installCarriedCorrelation()
            }
            if cut < data.endIndex { feed(data[cut...]) }
        }
    }

    private nonisolated func remoteApplyFlush(
        _ streams: RemoteStreamResources
    ) -> @Sendable ([AgentParsedLine]) -> Void {
        { [weak self] batch in
            DispatchQueue.main.async { [weak self] in
                // The identity guard is the remote twin of the local
                // path's `self.process === p`: a batch from a retired
                // pipeline (stop, restart) must not land on the
                // session that replaced it.
                guard let self, self.remoteStreamsBox.current() === streams else { return }
                self.apply(batch)
                if let applied = batch.last?.streamEnd {
                    self.appliedRemoteBytes = applied
                }
            }
        }
    }

    /// Production input is parsed off-main and arrives in coalesced batches.
    /// Tests still feed individual strings through `handle(_:)`, which keeps
    /// their synchronous contract while exercising the same event handlers.
    private func apply(_ batch: [AgentParsedLine]) {
        #if DEBUG
        let applyStarted = CFAbsoluteTimeGetCurrent()
        defer {
            let elapsed = (CFAbsoluteTimeGetCurrent() - applyStarted) * 1_000
            debugApplyTotalMs += elapsed
            debugApplyMaxMs = max(debugApplyMaxMs, elapsed)
        }
        debugAppliedBatches += 1
        debugAppliedLines += batch.reduce(0) { $0 + $1.sourceLineCount }
        debugAppliedBytes += batch.reduce(0) { $0 + $1.sourceBytes }
        #endif
        withEntryTransaction {
            for parsed in batch { handle(parsed) }
        }
    }

    private func handle(_ parsed: AgentParsedLine) {
        // A protocol event is output even when it is metadata that draws no row.
        // Remote launches report their environment before Claude's visible init;
        // leaving the watchdog armed here produced a false "no output" warning
        // 30 seconds after that environment had already been logged.
        cancelStartupWatchdog()
        guard let object = parsed.object else {
            let diagnostic = Self.withoutAnsi(parsed.raw)
            let joined = [streamDiagnostic, diagnostic]
                .compactMap { $0 }
                .joined(separator: "\n")
            streamDiagnostic = Self.middleBounded(joined, maxUTF8Bytes: 2_000)
            append(.notice(id: UUID(), diagnostic))
            return
        }
        noteProtocolActivity()
        handle(object, preparedChanges: parsed.preparedChanges,
               preparedToolIDs: parsed.preparedToolIDs)
    }

    private func handle(_ line: String) {
        withEntryTransaction { handle(AgentParsedLine(line)) }
    }

    private func handle(_ obj: [String: Any],
                        preparedChanges: [String: AgentDiff.Change] = [:],
                        preparedToolIDs: Set<String> = []) {
        let type = obj["type"] as? String
        if !turnInFlight, isRunning, type == "assistant" || type == "stream_event" {
            #if DEBUG
            dlog("agent.turn.selfStarted event=\(type ?? "?") task=\(pendingTask?.taskId ?? "-")")
            #endif
            openTurn(.selfStarted)
        }
        switch type {
        case "system":  system(obj)
        case "user":    user(obj)
        case "assistant": assistant(obj, preparedChanges: preparedChanges,
                                      preparedToolIDs: preparedToolIDs)
        case "stream_event": streamEvent(obj["event"] as? [String: Any] ?? [:])
        case "result":  result(obj)
        default:        break
        }
    }

    private func publishBackgroundTasks() {
        if backgroundTasks != backgroundLedger.tasks { backgroundTasks = backgroundLedger.tasks }
    }

    private func system(_ o: [String: Any]) {
        backgroundLedger.apply(system: o, now: Date())
        publishBackgroundTasks()
        if o["subtype"] as? String == "background_tasks_changed",
           let tasks = o["tasks"] as? [Any] {
            noteBackgroundTasks(count: tasks.count)
            return
        }
        if let environment = AgentEnvironmentSummary.parse(o) {
            guard environmentSummary != environment else { return }
            environmentSummary = environment
            onEnvironmentSummary?(environment)
            return
        }
        if o["subtype"] as? String == "environment_error" {
            reportDiagnostic(
                .error,
                "Failed to load ~/.profile or ~/.config/term-mesh/agent-env; no values were logged"
            )
            return
        }
        // Hooks fire a dozen times before an agent does anything, and a running
        // token estimate arrives throughout. Neither is an event a person is
        // watching for; the totals come with the turn.
        guard o["subtype"] as? String == "init" else { return }
        if let sid = o["session_id"] as? String, !sid.isEmpty { onSessionId?(sid) }
        guard summary == nil else { return }
        let model = o["model"] as? String ?? ""
        modelName = model
        let tools = (o["tools"] as? [Any])?.count ?? 0
        let mcp = (o["mcp_servers"] as? [Any])?.count ?? 0
        summary = [model, tools > 0 ? "\(tools) tools" : "", mcp > 0 ? "\(mcp) mcp" : ""]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private func user(_ o: [String: Any]) {
        if let result = o["tool_use_result"] as? [String: Any] {
            backgroundLedger.apply(toolUseResult: result)
            publishBackgroundTasks()
        }
        let message = o["message"] as? [String: Any] ?? [:]
        if let text = message["content"] as? String {
            noteTaskActivity()
            // The receipt. This is the only place a sent turn is drawn from,
            // so what appears is what the agent confirmed it received.
            append(.said(id: UUID(), pendingSpeaker, text))
            return
        }
        for block in message["content"] as? [[String: Any]] ?? []
        where block["type"] as? String == "tool_result" {
            closeTool(block)
        }
    }

    private func assistant(_ o: [String: Any],
                           preparedChanges: [String: AgentDiff.Change],
                           preparedToolIDs: Set<String>) {
        let message = o["message"] as? [String: Any] ?? [:]
        for block in message["content"] as? [[String: Any]] ?? [] {
            switch block["type"] as? String {
            case "text":
                // Already drawn as it was written; the whole message is the
                // same content arriving a second time.
                if streamedThisMessage { continue }
                let text = block["text"] as? String ?? ""
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    saidThisTurn.append(text)
                    append(.answered(id: UUID(), text))
                }
            case "thinking":
                if streamedThisMessage { continue }
                // Extended thinking arrives redacted — a signature and an empty
                // string. Saying "it thought here" is honest; saying nothing
                // hides that time passed.
                let body = (block["thinking"] as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                append(.thought(id: UUID(), body.isEmpty ? nil : body))
            case "tool_use":
                let toolId = block["id"] as? String
                openTool(block,
                         preparedChange: toolId.flatMap { preparedChanges[$0] },
                         changeWasPrepared: toolId.map(preparedToolIDs.contains) ?? false)
            default:
                break
            }
        }
    }

    // MARK: - Streaming

    /// A message as it is written, rather than once it is finished.
    ///
    /// `content_block_start` opens a row, `content_block_delta` extends it,
    /// `content_block_stop` closes it. Blocks are addressed by `index` — one
    /// message interleaves thinking and text — so a delta has to find its own
    /// row rather than append to whatever is last.
    private func streamEvent(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "message_start":
            streamOpen.removeAll()
            streamedThisMessage = false

        case "content_block_start":
            guard let index = event["index"] as? Int,
                  let block = event["content_block"] as? [String: Any]
            else { return }
            switch block["type"] as? String {
            case "text":
                append(.answered(id: UUID(), ""))
            case "thinking":
                append(.thought(id: UUID(), ""))
            default:
                // Tool calls arrive complete, with their arguments already
                // parsed. Assembling them from `input_json_delta` would mean
                // parsing half a JSON document to show a headline sooner.
                return
            }
            streamOpen[index] = entries.count - 1
            streamedThisMessage = true
            streamingIds.insert(entries[entries.count - 1].id)

        case "content_block_delta":
            guard let index = event["index"] as? Int,
                  let position = streamOpen[index], position < entries.count,
                  let delta = event["delta"] as? [String: Any]
            else { return }
            switch delta["type"] as? String {
            case "text_delta":
                guard case .answered(let id, let text) = entries[position],
                      let more = delta["text"] as? String else { return }
                entries[position] = .answered(id: id, text + more)
            case "thinking_delta":
                guard case .thought(let id, let text) = entries[position],
                      let more = delta["thinking"] as? String else { return }
                entries[position] = .thought(id: id, (text ?? "") + more)
            default:
                return  // signature deltas carry no text to show
            }

        case "content_block_stop":
            guard let index = event["index"] as? Int,
                  let position = streamOpen.removeValue(forKey: index),
                  position < entries.count
            else { return }
            streamingIds.remove(entries[position].id)
            if case .answered(_, let text) = entries[position] {
                saidThisTurn.append(text)
            }

        default:
            return
        }
    }

    private func openTool(_ block: [String: Any], preparedChange: AgentDiff.Change?,
                          changeWasPrepared: Bool) {
        let name = block["name"] as? String ?? "tool"
        let args = block["input"] as? [String: Any] ?? [:]
        // The one field that says what a call will do, per tool. A generic dump
        // buries it in schema.
        let headline = (args["command"] ?? args["file_path"] ?? args["pattern"]
                        ?? args["path"] ?? args["description"]) as? String ?? ""
        // The input already carries everything a diff needs; this was pulling
        // one string out of it and dropping the rest on the floor. Worked out
        // here, once, because a view's body is the one place it must never be.
        let change = changeWasPrepared
            ? preparedChange
            : AgentDiff.change(tool: name, input: args)
        append(.tool(id: UUID(),
                     ToolCall(name: name, headline: Self.projectedToolHeadline(headline), change: change)))
        if let id = block["id"] as? String { openTools[id] = entries.count - 1 }
    }

    private func closeTool(_ block: [String: Any]) {
        guard let id = block["tool_use_id"] as? String,
              let index = openTools.removeValue(forKey: id),
              index < entries.count,
              case .tool(let entryId, var call) = entries[index]
        else { return }
        defer { noteToolOutcome(id: id, call: call, isError: block["is_error"] as? Bool ?? false) }
        var body = block["content"]
        if let blocks = body as? [[String: Any]] {
            body = blocks.compactMap { $0["text"] as? String }.joined()
        }
        call.result = body as? String ?? ""
        call.failed = block["is_error"] as? Bool ?? false
        if let change = call.change {
            call.change = AgentDiff.refined(change, result: call.result ?? "",
                                            failed: call.failed)
        }
        entries[index] = .tool(id: entryId, call)
    }

    private func result(_ o: [String: Any]) {
        cancelExtendedSilenceWatchdog()
        if !turnInFlight {
            #if DEBUG
            dlog("agent.turn.selfStarted event=result task=\(pendingTask?.taskId ?? "-")")
            #endif
            turnOrigin = .selfStarted
            toolFailures.beginTurn()
        }
        let answered = correlatedTask
        let usage = o["usage"] as? [String: Any] ?? [:]
        let completedAt = Date()
        // A turn we stopped on purpose is not a failure.
        let failed = stopRequested ? false : (o["is_error"] as? Bool ?? false)
        let reason = o["stop_reason"] as? String ?? o["subtype"] as? String ?? "?"
        var end = TurnEnd(
            stop: stopRequested ? "stopped" : reason,
            failed: failed,
            cost: o["total_cost_usd"] as? Double,
            duration: Self.resolvedTurnDuration(
                reportedMilliseconds: o["duration_ms"] as? Double,
                startedAt: turnStartedAt,
                completedAt: completedAt
            ),
            tokensIn: usage["input_tokens"] as? Int,
            tokensOut: usage["output_tokens"] as? Int,
            completedAt: completedAt
        )
        // A bridged CLI states its own window; claude does not, and falls back
        // to the model table.
        recordUsage(
            usage,
            window: o["context_window"] as? Int,
            fraction: o["context_fraction"] as? Double,
            at: completedAt
        )
        // The header moves out of the prose and into the turn, where it is a
        // value the footer can render as a verdict. Shown raw *and* parsed was
        // paying for the same five lines twice.
        end.verdict = stripVerdictFromThisTurn()
        // A turn can end with blocks still open — an error, a stop, a killed
        // process. Leaving their carets on would say "still writing" forever.
        streamOpen.removeAll()
        clearStreamingIds()
        // Same for a tool whose result never came. Measured on kiro: five rows
        // left spinning because the bridge dropped the id its results carried,
        // and a row with no id can never be closed by one. The id is carried
        // now, but a CLI that simply never reports is still possible, and the
        // turn being over is proof that nothing is still running.
        for position in openTools.values where position < entries.count {
            guard case .tool(let id, var call) = entries[position], call.isRunning
            else { continue }
            call.result = ""
            entries[position] = .tool(id: id, call)
        }
        openTools.removeAll()
        let spoken = saidThisTurn.joined(separator: "\n")
        // claude's `result` is the turn's last message only. A header written
        // before a final tool call left the task open while the footer, which
        // reads every message, showed it as the verdict.
        let final: String
        if let reported = o["result"] as? String,
           AgentPipeCompletion.explicitStatus(in: reported) != nil
            || AgentPipeCompletion.explicitStatus(in: spoken) == nil {
            final = reported
        } else {
            final = spoken
        }
        var failureText: String?
        if failed {
            let activityDetail = final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (reason.isEmpty ? "the agent reported a failed turn" : "the agent reported: \(reason)")
                : final
            failureText = activityDetail
            if let detail = Self.failureDetail(
                final: final,
                alreadyShown: spoken,
                stop: reason
            ) {
                reportDiagnostic(.error, detail)
            } else {
                reportDiagnostic(.error, activityDetail, appendToTranscript: false)
            }
        }
        append(.turnEnded(id: UUID(), end))
        setThinking(false)
        turnInFlight = false
        turnOrigin = nil
        turnStartedAt = nil
        stopRequested = false
        // `result` carries the final answer as a clean string — the boundary is
        // stated rather than inferred from a screen going quiet.
        saidThisTurn.removeAll()
        noteTaskActivity()
        let verdict = AgentPipeCompletion.explicitStatus(in: final)
        let stated = verdict != nil
        var reportedTaskId = answered?.taskId
        if replayingHistory {
            // A replayed result answered the retired pane, never this one.
        } else if let answered, pendingTask == answered, !stated, let failureText {
            // No later turn is coming to settle it: the next dispatch would
            // find it still open and make that task's own reply ambiguous.
            pendingTask = nil
            loseTaskCorrelation(answered, .turnFailed(Self.failureSummary(failureText)))
        } else if let answered, pendingTask == answered, stated {
            pendingTask = nil
            parkedTask = verdict == "DONE" ? nil : answered
        } else if let answered, parkedTask == answered {
            if verdict == "DONE" {
                parkedTask = nil
            } else if !stated {
                reportedTaskId = nil
            }
        } else if answered == nil, stated, let pendingTask {
            uncorrelatedStatusGeneration = pendingTask.generation
        } else if answered != nil {
            // The worker just took a turn on this task, so it is still there:
            // the cap is for a worker that went away, not one whose job runs
            // in several long background steps.
            taskStatusWaitStart = nil
        }
        lastTurnAttempt = reportedTaskId == nil ? nil : answered?.attempt
        if !replayingHistory {
            onTurnEnd?(final, end, reportedTaskId)
        }

        // The next leader turn only now, so it gets a turn of its own. A
        // remote session has no local process to ask; the sink still being
        // installed is what "still deliverable" means there.
        if !replayingHistory {
            deliverNextQueuedInstruction()
        }
        if pendingTask != nil, !turnInFlight { armTaskStatusDeadline() }
    }

    private func deliverNextQueuedInstruction() {
        guard isRunning, process?.isRunning == true || remoteSink != nil, !queued.isEmpty else { return }
        let next = queued.removeFirst()
        _ = try? write(next.text, from: .leader, taskId: next.taskId)
    }

    /// Return only the failed turn detail that the transcript has not already
    /// drawn from assistant events. Bridges put provider errors in
    /// `result.result`; treating that field as callback-only left a red
    /// `failed` footer with the actual cause invisible.
    /// The failure as it goes into a task's blocked reason: its first line,
    /// short enough for a board row.
    nonisolated static func failureSummary(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? text
        return line.count > 300 ? String(line.prefix(300)) + "…" : line
    }

    nonisolated static func failureDetail(
        final: String,
        alreadyShown: String,
        stop: String
    ) -> String? {
        let final = final.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = alreadyShown.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail: String?
        guard !final.isEmpty else {
            return stop.isEmpty ? "the agent reported a failed turn" : "the agent reported: \(stop)"
        }
        if shown.isEmpty {
            detail = final
        } else if final == shown {
            detail = nil
        } else if final.hasPrefix(shown) {
            let remainder = final.dropFirst(shown.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            detail = remainder.isEmpty ? nil : remainder
        } else {
            detail = final
        }
        return detail.map(environmentFailureGuidance)
    }

    /// Provider errors name the missing variable but normally stop before
    /// saying which shell a remote native agent reads. Add the one safe,
    /// shell-independent recovery path without exposing any credential value.
    nonisolated static func environmentFailureGuidance(_ detail: String) -> String {
        let lower = detail.lowercased()
        let saysMissing = ["missing", "not set", "unset", "not found", "required"]
            .contains { lower.contains($0) }
        let mentionsAPIKey = detail.uppercased().contains("_API_KEY")
        guard saysMissing, mentionsAPIKey else { return detail }
        return detail
            + "\nSet it in ~/.config/term-mesh/agent-env on the agent host, then restart this agent."
    }

    /// Take the header out of the answers this turn produced, and return it.
    ///
    /// Walks back only as far as the previous turn's end, so an earlier
    /// answer's header is never re-read.
    private func stripVerdictFromThisTurn() -> Verdict? {
        var found: Verdict?
        var index = entries.count - 1
        while index >= 0 {
            if case .turnEnded = entries[index] { break }
            if case .answered(let id, let text) = entries[index] {
                let (body, verdict) = Self.splitVerdict(from: text)
                if let verdict {
                    found = found ?? verdict
                    // An answer that was *only* a header leaves an empty row;
                    // drop it rather than show a blank one.
                    if body.isEmpty { entries.remove(at: index) }
                    else { entries[index] = .answered(id: id, body) }
                }
            }
            index -= 1
        }
        return found
    }

    private func append(_ entry: Entry) {
        // stderr diagnostics do not pass through the stdout parser, so visible
        // transcript output remains a second way to prove startup succeeded.
        cancelStartupWatchdog()
        entries.append(entry)
        trimToCap()
    }

    private func reportDiagnostic(
        _ severity: DiagnosticSeverity,
        _ detail: String,
        appendToTranscript: Bool = true
    ) {
        let diagnostic = Self.middleBounded(
            Self.redactingCredentials(Self.withoutAnsi(detail)),
            maxUTF8Bytes: 2_000
        )
        guard !diagnostic.isEmpty else { return }
        if appendToTranscript {
            append(.notice(id: UUID(), diagnostic))
        }
        onDiagnostic?(severity, diagnostic)
    }

    /// How long a pane may stay completely silent before it says why it might
    /// be.
    ///
    /// Long enough to cover an SSH round trip, a login profile and a CLI's own
    /// startup; short enough that nobody sits looking at an empty pane
    /// wondering whether it is working.
    ///
    /// Erring long on purpose. A notice cannot be taken back once it is in the
    /// transcript, so a pane that was merely slow keeps a wrong explanation
    /// permanently — and sending someone after a PATH problem they do not have
    /// costs more than the extra seconds of waiting. The message is written
    /// the same way: it states the silence as fact and the cause as the usual
    /// one, not as a diagnosis.
    private static let startupSilenceGrace: TimeInterval = 30

    @ObservationIgnored private var startupWatchdog: DispatchWorkItem?

    /// Say something when a launch produces nothing at all.
    ///
    /// Every failure that *ends* the process is already reported: a non-zero
    /// exit, a signal, a closed transport. What had no reporter was the launch
    /// that neither fails nor starts — measured with a peer agent whose CLI
    /// was absent from the launch PATH but present to the readiness probe. The
    /// pane opened, the process sat there, and the UI waited forever with
    /// nothing to show. This is the backstop for that shape of failure, and
    /// for the ones nobody has hit yet: no matter the cause, the pane
    /// eventually explains itself instead of staying blank.
    private func armStartupWatchdog(_ diagnosis: String) {
        cancelStartupWatchdog()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.startupWatchdog != nil else { return }
            // Cleared first: `append` cancels the watchdog, and this *is* the
            // watchdog firing.
            self.startupWatchdog = nil
            self.reportDiagnostic(.warning, diagnosis)
        }
        startupWatchdog = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.startupSilenceGrace, execute: item
        )
    }

    private func cancelStartupWatchdog() {
        startupWatchdog?.cancel()
        startupWatchdog = nil
    }

    /// Restart the warning clock after a real protocol event. Raw stderr and
    /// malformed lines are diagnostics, not evidence that the turn progressed.
    ///
    /// Only the timestamp moves. Scheduling a fresh 30-minute timer per event
    /// left one live GCD timer behind for every streamed delta — thousands in
    /// a long turn, each outliving its cancelled work item by the whole
    /// window. The pending watchdog re-reads the clock when it fires instead.
    private func noteProtocolActivity() {
        guard turnInFlight else { return }
        lastProtocolActivity = Date()
        setExtendedSilence(false)
        guard extendedSilenceWatchdog == nil else { return }
        scheduleExtendedSilenceWatchdog(after: extendedSilenceThreshold)
    }

    private func armExtendedSilenceWatchdog() {
        extendedSilenceWatchdog?.cancel()
        extendedSilenceGeneration &+= 1
        setExtendedSilence(false)
        lastProtocolActivity = Date()
        guard turnInFlight else {
            extendedSilenceWatchdog = nil
            return
        }
        scheduleExtendedSilenceWatchdog(after: extendedSilenceThreshold)
    }

    /// A timer that wakes before the window has actually run out re-arms for
    /// what is left, so activity costs a timestamp write rather than a timer.
    private func scheduleExtendedSilenceWatchdog(after delay: TimeInterval) {
        let generation = extendedSilenceGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.extendedSilenceGeneration == generation,
                  self.extendedSilenceWatchdog != nil,
                  self.turnInFlight else { return }
            let remaining = self.extendedSilenceThreshold
                - Date().timeIntervalSince(self.lastProtocolActivity)
            guard remaining <= Self.extendedSilenceTolerance else {
                self.scheduleExtendedSilenceWatchdog(after: remaining)
                return
            }
            self.extendedSilenceWatchdog = nil
            self.setExtendedSilence(true)
        }
        extendedSilenceWatchdog = item
        #if DEBUG
        extendedSilenceArmsForTesting += 1
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Below this, re-arming would only schedule another immediate wake.
    private static let extendedSilenceTolerance: TimeInterval = 0.005

    private func cancelExtendedSilenceWatchdog() {
        extendedSilenceWatchdog?.cancel()
        extendedSilenceGeneration &+= 1
        extendedSilenceWatchdog = nil
        setExtendedSilence(false)
    }

    private func noteTaskActivity() {
        lastTaskActivity = Date()
    }

    /// A pending task whose worker went quiet without a verdict. Same shape as
    /// the silence watchdog: one timer that re-arms for whatever is left.
    private func armTaskStatusDeadline() {
        cancelTaskStatusDeadline()
        guard let task = pendingTask else { return }
        let waitingSince: Date
        if let start = taskStatusWaitStart, start.generation == task.generation {
            waitingSince = start.at
        } else {
            waitingSince = Date()
            taskStatusWaitStart = (task.generation, waitingSince)
        }
        scheduleTaskStatusDeadline(for: task, waitingSince: waitingSince,
                                   after: pendingTaskStatusDeadline)
    }

    /// The deadline counts from when the background work finished, not from
    /// the turn that started it.
    private func noteBackgroundTasks(count: Int) {
        let finished = backgroundTaskCount > 0 && count == 0
        backgroundTaskCount = count
        guard finished else { return }
        noteTaskActivity()
        if taskStatusDeadline != nil { armTaskStatusDeadline() }
    }

    private func scheduleTaskStatusDeadline(for task: PendingTask, waitingSince: Date,
                                            after delay: TimeInterval) {
        let generation = taskStatusDeadlineGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.taskStatusDeadlineGeneration == generation,
                  self.taskStatusDeadline != nil else { return }
            guard self.pendingTask == task, !self.turnInFlight, self.isRunning else {
                self.taskStatusDeadline = nil
                return
            }
            if self.backgroundTaskCount > 0 {
                let capRemaining = self.pendingTaskStatusCap
                    - Date().timeIntervalSince(waitingSince)
                guard capRemaining <= Self.extendedSilenceTolerance else {
                    self.scheduleTaskStatusDeadline(for: task, waitingSince: waitingSince,
                                                    after: capRemaining)
                    return
                }
                self.taskStatusDeadline = nil
                self.loseTaskCorrelation(
                    task, .noStatusWithBackgroundWork(
                        self.pendingTaskStatusCap,
                        statedOutsideTask: self.uncorrelatedStatusGeneration == task.generation))
                return
            }
            let remaining = self.pendingTaskStatusDeadline
                - Date().timeIntervalSince(self.lastTaskActivity)
            guard remaining <= Self.extendedSilenceTolerance else {
                self.scheduleTaskStatusDeadline(for: task, waitingSince: waitingSince,
                                                after: remaining)
                return
            }
            self.taskStatusDeadline = nil
            self.loseTaskCorrelation(task, .noStatusDeadline(
                self.pendingTaskStatusDeadline,
                statedOutsideTask: self.uncorrelatedStatusGeneration == task.generation))
        }
        taskStatusDeadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelTaskStatusDeadline() {
        taskStatusDeadline?.cancel()
        taskStatusDeadlineGeneration &+= 1
        taskStatusDeadline = nil
    }

    /// Drop the oldest entries once the session exceeds its cap.
    ///
    /// A long session is a memory leak with a scrollbar. The terminal had the
    /// same problem and answered it with a scrollback limit.
    ///
    /// `streamOpen` and `openTools` hold absolute positions into `entries`, so
    /// dropping from the front without shifting them leaves every open stream
    /// and tool call pointing one row per dropped entry too far back — deltas
    /// would land on someone else's text. That is the reason the two hottest
    /// append paths (streamed content, tool calls) could not simply call
    /// `append` before: they are the only ones that keep positions, they are
    /// the ones that need the cap most, and this is what makes it safe for
    /// them. An entry whose position falls inside the dropped range is gone,
    /// so its key is dropped with it.
    private func trimToCap() {
        guard entries.count > Self.maxEntries else { return }
        let dropped = entries.count - Self.maxEntries
        entries.removeFirst(dropped)
        streamOpen = streamOpen.compactMapValues { $0 >= dropped ? $0 - dropped : nil }
        openTools = openTools.compactMapValues { $0 >= dropped ? $0 - dropped : nil }
    }

    /// Escape sequences are for a grid of cells; there is not one here.
    static func withoutAnsi(_ text: String) -> String {
        text.replacingOccurrences(
            of: "\u{001B}\\[[0-9;?]*[a-zA-Z]",
            with: "", options: .regularExpression
        )
    }

    private static let maxEntries = 2_000

    // MARK: - Testing

    #if DEBUG
    struct RenderMetrics {
        let batches: Int
        let lines: Int
        let bytes: Int
        let revisions: Int
        let autoScrolls: Int
        let entries: Int
        let renderedRows: Int
        let applyTotalMs: Double
        let applyMaxMs: Double
        let bottomY: Double
        let viewportHeight: Double
        let following: Bool
        let followDrops: Int
        let transcriptWidth: Double
        let transcriptWidthApplies: Int
    }

    func noteAutoScrollForDebug() { debugAutoScrolls += 1 }

    /// Whether a silence alarm is still pending.
    var hasStartupWatchdogForTesting: Bool { startupWatchdog != nil }

    /// Fire it now rather than waiting out `startupSilenceGrace`. A cancelled
    /// work item performs nothing, which is exactly the behaviour under test.
    func fireStartupWatchdogForTesting() { startupWatchdog?.perform() }

    var hasExtendedSilenceWatchdogForTesting: Bool {
        extendedSilenceWatchdog != nil
    }

    /// How many timers the silence watchdog has actually scheduled. A turn
    /// that streams thousands of events must still cost one.
    @ObservationIgnored private(set) var extendedSilenceArmsForTesting = 0

    /// Fire the pending item with the idle window already spent. The watchdog
    /// re-reads the clock, so a test that wants the warning has to move the
    /// clock rather than only run the timer.
    func fireExtendedSilenceWatchdogForTesting() {
        lastProtocolActivity = Date()
            .addingTimeInterval(-extendedSilenceThreshold)
        extendedSilenceWatchdog?.perform()
    }

    /// Fire it as the timer would before the window ran out: the turn has
    /// been quiet for less than the threshold, so this must not warn.
    func fireExtendedSilenceWatchdogEarlyForTesting() {
        extendedSilenceWatchdog?.perform()
    }

    func replaceThenFirePreviousExtendedSilenceWatchdogForTesting() {
        let previous = extendedSilenceWatchdog
        armExtendedSilenceWatchdog()
        previous?.perform()
    }

    /// Where the transcript's bottom marker actually sat the last time the
    /// view measured it, alongside the follow decision that measurement fed.
    ///
    /// `auto_scrolls` counts calls to `scrollTo`, which says the view asked;
    /// it cannot say whether the scroll landed. A pane that is streaming,
    /// visible, and still not at the bottom shows up here as a `bottomY` that
    /// stays above the viewport while `following` remains true.
    @ObservationIgnored private(set) var debugBottomY: Double = 0
    @ObservationIgnored private(set) var debugViewportHeight: Double = 0
    @ObservationIgnored private(set) var debugFollowing = true
    @ObservationIgnored private(set) var debugFollowDrops = 0

    func noteFollowGeometryForDebug(bottomY: Double, viewportHeight: Double, following: Bool) {
        if debugFollowing, !following { debugFollowDrops += 1 }
        debugBottomY = bottomY
        debugViewportHeight = viewportHeight
        debugFollowing = following
    }

    /// The width the view last laid the transcript out at. A resize defers
    /// that width (`TranscriptWidthPolicy`), so the deferred value landing is
    /// observable only here.
    @ObservationIgnored private(set) var debugTranscriptWidth: Double = 0
    @ObservationIgnored private(set) var debugTranscriptWidthApplies = 0

    func noteTranscriptWidthForDebug(_ width: Double) {
        debugTranscriptWidth = width
        debugTranscriptWidthApplies += 1
    }

    func renderMetricsForDebug() -> RenderMetrics {
        RenderMetrics(batches: debugAppliedBatches, lines: debugAppliedLines,
                      bytes: debugAppliedBytes, revisions: revision,
                      autoScrolls: debugAutoScrolls, entries: entries.count,
                      renderedRows: rows.count, applyTotalMs: debugApplyTotalMs,
                      applyMaxMs: debugApplyMaxMs, bottomY: debugBottomY,
                      viewportHeight: debugViewportHeight, following: debugFollowing,
                      followDrops: debugFollowDrops, transcriptWidth: debugTranscriptWidth,
                      transcriptWidthApplies: debugTranscriptWidthApplies)
    }

    /// Feed one line of the stream, as the reader would.
    func ingestForTesting(_ line: String) { handle(line) }

    /// Who the next receipt belongs to, without a process to send through.
    func noteSenderForTesting(_ speaker: Speaker) { pendingSpeaker = speaker }

    /// A leader turn in flight, without a process to write it to.
    func beginTurnForTesting(taskId: String?, attempt: Int? = nil) {
        pendingSpeaker = .leader
        beginWrittenTurn(from: .leader, taskId: taskId, attempt: attempt)
    }

    /// A turn opened by either speaker, without a process.
    func openTurnForTesting(from speaker: Speaker, taskId: String? = nil) {
        pendingSpeaker = speaker
        beginWrittenTurn(from: speaker, taskId: taskId)
    }

    var pendingTaskIdForTesting: String? { pendingTask?.taskId }

    var parkedTaskIdForTesting: String? { parkedTask?.taskId }

    var isReplayingHistoryForTesting: Bool { replayingHistory }

    var replayDeadlineForTesting: DispatchWorkItem? { replayDeadline }

    var isTurnInFlightForTesting: Bool { turnInFlight }

    /// A leader instruction arriving while a turn is already running.
    func queueForTesting(_ text: String) {
        queued.append((text, Self.taskId(in: text)))
    }

    /// Bytes as the reader would hand them over, boundaries and all.
    /// Synchronous on purpose: decoder-contract tests (split chunks,
    /// partial trailing lines) assert immediately after feeding bytes.
    /// Production remote bytes take `consume`'s off-main pipeline instead.
    func consumeForTesting(_ data: Data) {
        withEntryTransaction {
            for output in directDecoder.consume(data) {
                switch output {
                case .line(let line):
                    handle(AgentParsedLine(line))
                case .oversized(let count):
                    append(.notice(
                        id: UUID(),
                        "dropped an unterminated line of \(count) bytes"
                    ))
                }
            }
        }
    }

    /// A production-style parsed batch without a Process or pipe.
    func applyBatchForTesting(_ lines: [String]) {
        apply(lines.map(AgentParsedLine.init))
    }

    /// The process going away.
    func finishForTesting(code: Int32) { finishAfterDrain(code: code) }
    #endif
}

/// Versioned model projection, not CLI input/output. This stream is negotiated
/// exclusively by agent.presentation.v1; a terminal client must never attach it.
struct AgentLiveFrame: Codable, Sendable {
    var full: Bool
    var baseRevision: UInt64
    var revision: UInt64
    var order: [UUID]
    var state: AgentSession.LiveState
    /// Present only for a viewer that advertised agent.presentation.append.v1.
    var appends: [AgentLiveAppend]?
}

/// The text a streaming entry gained since the last frame. `baseUTF8Bytes` is the
/// length the viewer must already hold, in bytes, so Korean and emoji agree on
/// both sides without counting characters.
struct AgentLiveAppend: Codable, Equatable, Sendable {
    enum Field: String, Codable, Sendable {
        case answered
        case thought
    }

    let entryID: UUID
    let field: Field
    let baseUTF8Bytes: UInt64
    let appendedText: String
}

enum AgentLiveAppendLimits {
    static let maxPatchesPerFrame = 32
    static let maxBytesPerFrame = 1 << 20
    static let maxSuffixBytes = 256 * 1024
    static let maxPatchesPerEntry = 256
    static let maxBytesPerEntry = 256 * 1024

    static func accepts(_ appends: [AgentLiveAppend]) -> Bool {
        guard appends.count <= maxPatchesPerFrame else { return false }
        var total = 0
        for append in appends {
            let size = append.appendedText.utf8.count
            guard size <= maxSuffixBytes else { return false }
            let (sum, overflow) = total.addingReportingOverflow(size)
            guard !overflow, sum <= maxBytesPerFrame else { return false }
            total = sum
        }
        return true
    }
}

private struct AgentLivePacket: Codable {
    var begin: Bool
    var end: Bool
    var payload: Data
}

/// AsyncStream unfolding supplies backpressure: only the latest pending MODEL
/// is retained, while a frame already in flight is delivered in its entirety.
/// The single stream consumer serializes next(); encoding never runs on main.
final class AgentLiveEncoder: @unchecked Sendable {
    private var iterator: AsyncStream<AgentSession.LiveState>.Iterator
    private var previous: AgentSession.LiveState?
    private var revision: UInt64 = 0
    private var bytes = Data()
    private var offset = 0
    private var seq: UInt64 = 0
    private let supportsAppend: Bool
    /// Patches sent for an entry since its last whole-entry frame.
    private var appended: [UUID: (patches: Int, bytes: Int)] = [:]

    init(_ stream: AsyncStream<AgentSession.LiveState>, supportsAppend: Bool = false) {
        iterator = stream.makeAsyncIterator()
        self.supportsAppend = supportsAppend
    }

    private static func appendPatch(
        from old: AgentSession.Entry, to new: AgentSession.Entry
    ) -> AgentLiveAppend? {
        let id: UUID
        let field: AgentLiveAppend.Field
        let before: String
        let after: String
        switch (old, new) {
        case (.answered(let oldID, let oldText), .answered(let newID, let newText)) where oldID == newID:
            (id, field, before, after) = (oldID, .answered, oldText, newText)
        case (.thought(let oldID, let oldText?), .thought(let newID, let newText?)) where oldID == newID:
            (id, field, before, after) = (oldID, .thought, oldText, newText)
        default:
            return nil
        }
        let base = before.utf8.count
        guard after.utf8.count > base, after.utf8.starts(with: before.utf8) else { return nil }
        let suffix = String(decoding: Array(after.utf8.dropFirst(base)), as: UTF8.self)
        return AgentLiveAppend(entryID: id, field: field, baseUTF8Bytes: UInt64(base), appendedText: suffix)
    }

    /// Splits the changed entries into append patches and whole entries. Anything
    /// that is not a pure extension of a streaming text, or that would outgrow a
    /// budget, goes out whole, which also resets that entry's budget.
    private func splitChanges(
        _ changed: [AgentSession.Entry], old: [UUID: AgentSession.Entry], streaming: Set<UUID>
    ) -> (whole: [AgentSession.Entry], appends: [AgentLiveAppend]) {
        var whole: [AgentSession.Entry] = []
        var appends: [AgentLiveAppend] = []
        var frameBytes = 0
        for entry in changed {
            if let previousEntry = old[entry.id], streaming.contains(entry.id),
               let patch = Self.appendPatch(from: previousEntry, to: entry) {
                let size = patch.appendedText.utf8.count
                let used = appended[entry.id] ?? (0, 0)
                if appends.count < AgentLiveAppendLimits.maxPatchesPerFrame,
                   size <= AgentLiveAppendLimits.maxSuffixBytes,
                   frameBytes + size <= AgentLiveAppendLimits.maxBytesPerFrame,
                   used.patches < AgentLiveAppendLimits.maxPatchesPerEntry,
                   used.bytes + size <= AgentLiveAppendLimits.maxBytesPerEntry {
                    appends.append(patch)
                    frameBytes += size
                    appended[entry.id] = (used.patches + 1, used.bytes + size)
                    continue
                }
            }
            appended[entry.id] = nil
            whole.append(entry)
        }
        return (whole, appends)
    }

    func next() async -> PtyTapChunk? {
        if offset >= bytes.count {
            while let state = await iterator.next() {
                if state == previous { continue }
                let full = previous?.generation != state.generation
                let old = full ? [:] : Dictionary(uniqueKeysWithValues: (previous?.entries ?? []).map { ($0.id, $0) })
                var delta = state
                delta.entries = state.entries.filter { old[$0.id] != $0 }
                var appends: [AgentLiveAppend]?
                if full {
                    appended.removeAll()
                } else if supportsAppend {
                    let split = splitChanges(
                        delta.entries, old: old,
                        streaming: state.streaming.union(previous?.streaming ?? [])
                    )
                    delta.entries = split.whole
                    appends = split.appends.isEmpty ? nil : split.appends
                    if !appended.isEmpty {
                        let live = Set(state.entries.map(\.id))
                        appended = appended.filter { live.contains($0.key) }
                    }
                }
                let frame = AgentLiveFrame(full: full, baseRevision: revision,
                                           revision: revision + 1,
                                           order: state.entries.map(\.id), state: delta,
                                           appends: appends)
                guard let encoded = try? JSONEncoder().encode(frame) else { return nil }
                bytes = encoded
                offset = 0
                revision += 1
                previous = state
                break
            }
            if offset >= bytes.count { return nil }
        }
        let end = min(bytes.count, offset + 32_768)
        let packet = AgentLivePacket(begin: offset == 0, end: end == bytes.count,
                                     payload: bytes.subdata(in: offset..<end))
        guard var encoded = try? JSONEncoder().encode(packet) else { return nil }
        encoded.append(10)
        offset = end
        let chunk = PtyTapChunk(bytes: encoded, seq: seq)
        seq += UInt64(encoded.count)
        return chunk
    }
}

/// Decodes complete frames off-main; partial snapshots never change the model.
final class AgentLiveDecoder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.termmesh.agent-live.decode")
    private var decoder = AgentStreamDecoder(maxLineBytes: 65_536)
    private var pending = Data()
    private var assembling = false
    private var active = true
    private var awaitingSnapshot = true
    private let receive: @Sendable (AgentLiveFrame) -> Void
    private let invalid: @Sendable () -> Void

    init(invalid: @escaping @Sendable () -> Void = {},
         receive: @escaping @Sendable (AgentLiveFrame) -> Void) {
        self.receive = receive
        self.invalid = invalid
    }

    private func fail() {
        active = false
        pending.removeAll()
        invalid()
    }

    func stop() { queue.async { self.active = false; self.pending.removeAll() } }

    /// Called before the relay delivers any bytes from a restarted stream.
    /// Queue ordering separates both partial NDJSON lines and partial frames
    /// from the new connection without blocking the main actor.
    func resetForRestart() {
        queue.async {
            self.decoder = AgentStreamDecoder(maxLineBytes: 65_536)
            self.pending.removeAll()
            self.assembling = false
            self.active = true
            self.awaitingSnapshot = true
        }
    }

    func consume(_ data: Data) {
        queue.async {
            guard self.active else { return }
            for output in self.decoder.consume(data) {
                guard case .line(let line) = output,
                      let packet = try? JSONDecoder().decode(AgentLivePacket.self, from: Data(line.utf8)) else {
                    self.fail()
                    return
                }
                if packet.begin { self.pending.removeAll(keepingCapacity: true); self.assembling = true }
                guard self.assembling else { continue }
                guard self.pending.count + packet.payload.count <= 64 * 1024 * 1024 else {
                    self.fail()
                    return
                }
                self.pending.append(packet.payload)
                if packet.end {
                    if let frame = try? JSONDecoder().decode(AgentLiveFrame.self, from: self.pending) {
                        guard !self.awaitingSnapshot || frame.full else { self.fail(); return }
                        self.awaitingSnapshot = false
                        self.receive(frame)
                    } else { self.fail(); return }
                    self.pending.removeAll(keepingCapacity: true)
                    self.assembling = false
                }
            }
        }
    }
}

/// Per-attachment framing keeps one viewer's partial input from joining another
/// viewer's input. Only existing native composer operations cross this boundary.
final class AgentLiveInput: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.termmesh.agent-live.input")
    private let decoder = AgentStreamDecoder(maxLineBytes: 65_536)
    private weak var session: AgentSession?
    private let lock = NSLock()
    private var active = true

    func stop() { lock.lock(); active = false; lock.unlock() }
    private var isActive: Bool { lock.lock(); defer { lock.unlock() }; return active }

    init(_ session: AgentSession) { self.session = session }

    func consume(_ data: Data) {
        queue.async { [self] in
            for output in self.decoder.consume(data) {
                guard case .line(let line) = output,
                      let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                else { continue }
                let type = object["type"] as? String
                let text = (object["message"] as? [String: Any])?["content"] as? String
                let interrupt = (object["request"] as? [String: Any])?["subtype"] as? String == "interrupt"
                var fields: [String: String] = [:]
                for key in ["model", "effort"] {
                    if let value = object[key] as? String { fields[key] = value }
                }
                let controlFields = fields
                DispatchQueue.main.async { [weak self, weak session = self.session] in
                    guard self?.isActive == true, let session, !session.receivesLivePresentation else { return }
                    if type == "user", let text { _ = try? session.send(text, from: .person) }
                    else if type == "control_request", interrupt { session.interrupt() }
                    else if type == "control" { _ = session.sendControlOverride(controlFields) }
                }
            }
        }
    }
}
