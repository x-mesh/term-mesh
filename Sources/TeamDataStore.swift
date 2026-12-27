import Foundation
import CryptoKit
import Combine
import os

/// Phase 2.5 — per-agent token usage snapshot, mirrored from the daemon's
/// `agent.usage_tick` notify pushes. Values are absolute totals (the daemon is
/// expected to coalesce at ~1Hz before sending). The Swift side simply replaces
/// the entry whenever a fresher snapshot arrives.
struct AgentUsageSnapshot: Equatable, Codable, Sendable {
    var inputTokens: UInt64
    var outputTokens: UInt64
    var cacheReadTokens: UInt64
    var cacheCreationTokens: UInt64
    var updatedAt: Date
    /// Model identifier as reported by the daemon, used to look up a
    /// context-window limit. Empty when unknown.
    var model: String = ""
    /// Current context-window occupancy (last request's input + cache_read +
    /// cache_creation) — distinct from the accumulated totals above. `nil`
    /// when the source cannot report a non-cumulative value.
    var contextTokens: UInt64? = nil

    /// Occupancy as a fraction, when the source states that and nothing else.
    /// kiro reports `contextUsagePercentage` and never a token count, so there
    /// is no numerator to divide and this is the whole answer.
    var contextFraction: Double? = nil

    /// The window this model was given, when the source states it outright.
    /// Codex reports `modelContextWindow` with every usage update, which is
    /// better than a table of model names: it cannot go stale, and it is right
    /// for a model nobody has added to one yet.
    var contextWindow: Int? = nil

    static let empty = AgentUsageSnapshot(
        inputTokens: 0,
        outputTokens: 0,
        cacheReadTokens: 0,
        cacheCreationTokens: 0,
        updatedAt: .distantPast,
        model: "",
        contextTokens: nil,
        contextFraction: nil,
        contextWindow: nil
    )

    /// Cache-hit ratio: cacheRead / (cacheRead + cacheCreation). Nil when both are zero.
    var cacheHitRatio: Double? {
        let denom = cacheReadTokens &+ cacheCreationTokens
        guard denom > 0 else { return nil }
        return Double(cacheReadTokens) / Double(denom)
    }

    /// Context-window usage as a fraction of the model's limit. Nil when
    /// either the current occupancy or the model's limit is unknown.
    var contextUsageFraction: Double? {
        if let contextFraction { return contextFraction }
        guard let contextTokens else { return nil }
        // A stated window wins over a looked-up one: it came from the CLI that
        // is running the model, not from a table this build shipped with.
        guard let limit = contextWindow ?? ModelContextLimits.contextLimit(forModel: model),
              limit > 0 else {
            return nil
        }
        return Double(contextTokens) / Double(limit)
    }
}

/// Thread-safe data store for team operations that don't require MainActor access.
/// Handles messages, tasks, heartbeats, and file-based results independently of the UI thread.
/// This is approach C (Dual Queue) for fixing the IME hang caused by v2MainSync contention.
final class TeamDataStore: ObservableObject, @unchecked Sendable {
    static let shared = TeamDataStore()

    private let lock = NSLock()

    /// Phase 2.5 — published per-team / per-agent usage map. Updated from
    /// `updateUsage(teamName:agents:)` which the daemon notify handler calls.
    /// Observers should `.objectWillChange` via the data store, and read this
    /// map under the assumption it changes on the main thread.
    @MainActor @Published var agentUsage: [String: [String: AgentUsageSnapshot]] = [:]

    /// Bumped whenever a team's task board changes. The board views read the
    /// tasks through `listTasks`, which is lock-guarded and therefore cannot
    /// be `@Published` itself; this is the change signal they subscribe to.
    /// Without it a task could be created, assigned and finished while every
    /// view of the task board sat exactly as it was at launch.
    @Published private(set) var taskRevision: Int = 0

    /// Safe to call with the store's lock held: the bump is dispatched.
    func noteTasksChanged() { noteBoardDataChanged() }

    /// Anything the Review Board's snapshot reads, which is more than tasks:
    /// x-kit panel runs live in this store too and had no signal at all. The
    /// board only ever saw them because its two-second tick rebuilt the whole
    /// snapshot — so one rarely-changing collection was keeping a full rebuild
    /// on a timer for everything else.
    ///
    /// Safe to call with the store's lock held: the bump is dispatched.
    func noteBoardDataChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.taskRevision &+= 1
        }
    }

    private let statusWakeQueue = DispatchQueue(label: "team.data.status-wake", qos: .utility)

    /// `lock` must be held. A remote leader's `tm-agent wait` sleeps on
    /// `team.events.wait` rather than the daemon bus, so a status transition
    /// that skipped the bump left it asleep until its next poll. Bumping here
    /// covers every socket handler that changes a status, not only the ones
    /// that remembered to.
    private func commitTaskBoardLocked(_ tasks: [TeamOrchestrator.TeamTask], teamName: String) {
        let previous = Dictionary(
            (taskBoards[teamName] ?? []).map { ($0.id, $0.status) },
            uniquingKeysWith: { first, _ in first }
        )
        var tasks = tasks
        // Every status writer commits here, not only `updateTask`: a
        // reassignment or a timebox must not leave an earlier report's
        // uncommitted-changes check on the task.
        for index in tasks.indices where previous[tasks[index].id] != tasks[index].status {
            if let check = tasks[index].uncommittedCheck,
               check.current(forTaskStatus: tasks[index].status) == nil {
                tasks[index].uncommittedCheck = nil
            }
            if let failures = tasks[index].toolFailures,
               failures.current(forTaskStatus: tasks[index].status) == nil {
                tasks[index].toolFailures = nil
            }
        }
        taskBoards[teamName] = tasks
        guard tasks.contains(where: { task in previous[task.id].map { $0 != task.status } ?? false })
        else { return }
        statusWakeQueue.async {
            TeamEventWakeSignal.shared.bump(team: teamName)
        }
    }

    struct AgentRegistration: Equatable {
        let name: String
        let instanceId: String?
    }

    struct CorrelatedReply: Equatable {
        let messageId: String
        let agentName: String
        let agentInstanceId: String
        let content: String
    }

    enum CorrelationCompletion: Equatable {
        case completed(messageId: String)
        case notFound
        case identityMismatch
        case alreadyCompleted
    }

    enum CorrelationLookup: Equatable {
        case pending
        case ready(CorrelatedReply)
        case notFound
    }

    private struct CorrelationMailboxEntry {
        let expectedAgentName: String
        let expectedAgentInstanceId: String
        let expiresAt: Date
        var reply: CorrelatedReply?
    }

    // Team registry: name → agents. `name` is a legacy routing alias; result
    // ownership uses the durable per-pane instance id whenever it is known.
    private var teamRegistry: [String: [AgentRegistration]] = [:]
    /// Mirrors the Project's execution setting off-main. Requests snapshot the
    /// effective value here so a later UI change cannot rewrite history.
    private var projectDelegationStates: [String: ProjectDelegationState] = [:]
    private var projectDelegationRevisions: [String: UInt64] = [:]
    private struct PlaceholderBoardGeneration {
        let teamUUID: String
        let contentBytes: Data
        /// Exact durable BoardContent observed for this UUID. Nil means the
        /// board file did not exist when the placeholder was installed.
        let diskContentBytes: Data?
    }
    /// Exact in-memory board committed when an inert placeholder is installed.
    /// Disk bytes are still validated separately, but CAS uses this token so a
    /// real post-restore mutation — including `updatedAt` alone — cannot hide
    /// behind restore normalization. Guarded by `lock`.
    private var placeholderBoardGenerations: [String: PlaceholderBoardGeneration] = [:]

    /// The one gate `writeResult` and `AutoReplyEmit.emit` both call before
    /// attributing a report to a task, so the two paths cannot drift apart
    /// on what counts as a match.
    ///
    /// A task that tracked a real instance (any duplicate-role assignment)
    /// must match it exactly — that is what tells siblings apart, and a
    /// `nil` report against it is a miss, not a pass. A task that tracked
    /// none is the legacy/unique-name case, and a `nil` report only clears
    /// it when the registry currently shows exactly one agent under that
    /// name: two duplicates both missing an instance id would be
    /// indistinguishable from each other, so that is refused rather than
    /// guessed at.
    func agentIdentityMatches(
        teamName: String, agentName: String,
        expectedInstanceId: String?, reportedInstanceId: String?
    ) -> Bool {
        if let expectedInstanceId {
            return expectedInstanceId == reportedInstanceId
        }
        guard reportedInstanceId == nil else { return false }
        lock.lock()
        let count = teamRegistry[teamName]?.filter { $0.name == agentName }.count ?? 0
        lock.unlock()
        return count == 1
    }

    struct ContextEntry {
        var key: String
        var value: String
        var setBy: String
        var updatedAt: Date
    }

    struct LeaderRequest: Codable, Equatable {
        let id: String
        let content: String
        let contentSHA256: String
        let contentBytes: Int
        var status: String       // queued | claimed | completed
        let createdAt: Date
        var claimedAt: Date?
        var completedAt: Date?
        var delegationLevel: ProjectDelegationLevel?
        var taskShape: ProjectTaskShape?
        var riskReasons: [ProjectRoutingRisk]?
        var selectedRoute: ProjectRoutingRoute?
        var routeReasons: [String]?
        var selectedWorkerCount: Int?
        var wakeAttempts: Int?
        var lastWakeAt: Date?

        /// `expired` is derived, never stored: the CLI keeps seeing `queued`,
        /// and an explicit `take <id>` of an expired request still succeeds.
        func effectiveStatus(now: Date) -> String {
            status == "queued" && now.timeIntervalSince(createdAt) > TeamDataStore.leaderRequestAutoWakeMaxAge
                ? "expired" : status
        }

        init(
            id: String, content: String, contentSHA256: String, contentBytes: Int,
            status: String, createdAt: Date, claimedAt: Date?, completedAt: Date?,
            delegationLevel: ProjectDelegationLevel? = nil,
            taskShape: ProjectTaskShape? = nil,
            riskReasons: [ProjectRoutingRisk]? = nil,
            selectedRoute: ProjectRoutingRoute? = nil,
            routeReasons: [String]? = nil, selectedWorkerCount: Int? = nil,
            wakeAttempts: Int? = nil, lastWakeAt: Date? = nil
        ) {
            self.id = id
            self.content = content
            self.contentSHA256 = contentSHA256
            self.contentBytes = contentBytes
            self.status = status
            self.createdAt = createdAt
            self.claimedAt = claimedAt
            self.completedAt = completedAt
            self.delegationLevel = delegationLevel
            self.taskShape = taskShape
            self.riskReasons = riskReasons
            self.selectedRoute = selectedRoute
            self.routeReasons = routeReasons
            self.selectedWorkerCount = selectedWorkerCount
            self.wakeAttempts = wakeAttempts
            self.lastWakeAt = lastWakeAt
        }
    }

    static let leaderRequestAutoWakeMaxAge: TimeInterval = 30 * 60
    static let leaderRequestPreviewLength = 80

    enum LeaderRequestEnqueueResult {
        case created(LeaderRequest, persisted: Bool)
        case replayed(LeaderRequest, persisted: Bool)
        case conflict
        case invalidRequest(String)
        case teamNotFound
    }

    enum LeaderRequestTransitionResult {
        case succeeded(LeaderRequest)
        case notFound
        case invalidState(String)
        case persistenceFailed
    }

    // Data collections (previously in TeamOrchestrator, now lock-protected)
    private var messages: [String: [TeamOrchestrator.TeamMessage]] = [:]
    /// One-shot bearer-capability mailboxes used by `send --expect-reply`.
    /// Kept outside the ordinary retained message queue so unrelated traffic
    /// cannot evict or expose a correlated reply before its owner consumes it.
    private var correlationMailboxes: [String: [String: CorrelationMailboxEntry]] = [:]
    private var taskBoards: [String: [TeamOrchestrator.TeamTask]] = [:]
    private var heartbeats: [String: [String: (at: Date, summary: String?)]] = [:]
    private var contextStore: [String: [String: ContextEntry]] = [:]
    /// Lossless user-to-leader command channel. Terminal input carries only a
    /// short wake-up; the full body lives here and is claimed through RPC.
    private var leaderRequests: [String: [LeaderRequest]] = [:]
    /// Bearer capability injected only into a Project leader process. Workers
    /// share the team socket and name, so neither is sufficient authorization
    /// to read user-to-leader request bodies.
    private var leaderRequestTokens: [String: String] = [:]
    /// Phase 2 idle-park: per-team / per-agent flag mirrored from daemon
    /// (`agents/<name>.json:parked`). Set via `setAgentParked` whenever the
    /// daemon emits a parked-state update.
    private var parkedAgents: [String: Set<String>] = [:]
    /// Busy identity is instance-first. A legacy name entry remains supported
    /// for callers that cannot yet identify their pane, but never collapses
    /// instance-specific callers into the same pool member.
    private var busyAgents: [String: Set<String>] = [:]
    /// Agents that have reported a turn start or end at least once, so a quiet
    /// one is known to be between turns rather than merely unobserved.
    private var turnReportingAgents: [String: Set<String>] = [:]

    /// Watch drift finding in the leader inbox. Deduped by checkId; idempotent on post.
    struct WatchDriftItem {
        let checkId: String
        let target: String
        let driftKind: String        // "execution" | "direction"
        let severity: String         // "high" | "medium" | "low"
        let finding: String
        let specClause: String
        let timestamp: Date
    }

    /// Per-team watch drift items, keyed by checkId for deduplication.
    private var watchDrifts: [String: [String: WatchDriftItem]] = [:]

    private let staleTaskThreshold: TimeInterval = 10 * 60
    private let staleHeartbeatThreshold: TimeInterval = 5 * 60

    /// Max messages retained per team before oldest are dropped.
    private let maxMessagesPerTeam = 500
    /// A stuck or malicious caller cannot turn long expiries into unbounded
    /// bearer-mailbox growth. Normal `send --expect-reply` fan-out is far below
    /// this per-team ceiling.
    private let maxCorrelationMailboxesPerTeam = 512
    private let maxLeaderRequestBytes = 256 * 1024
    private let maxLeaderRequestsPerTeam = 256

    /// Called after data changes to sync state to the daemon (fire-and-forget).
    var onDataChanged: (() -> Void)?

    /// Serial queue for coalescing change notifications to avoid races.
    private let notifyQueue = DispatchQueue(label: "team.data.notify", qos: .utility)
    private var notifyPending = false

    private func notifyChanged() {
        notifyQueue.async { [weak self] in
            guard let self, !self.notifyPending else { return }
            self.notifyPending = true
            self.notifyQueue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.notifyPending = false
                self?.onDataChanged?()
            }
        }
        // Restore Fleet Layer 2: every data change also refreshes the on-disk
        // board snapshots (own debounce + content dedup inside).
        scheduleBoardSave()
    }

    // MARK: - Team Registry

    /// `delegationState` is only written when supplied. Membership updates
    /// (add/detach/restart/adopt) re-register the same team name and must not
    /// reset a configured level back to the default.
    func registerTeam(
        _ name: String, agentNames: [String],
        delegationState: ProjectDelegationState? = nil
    ) {
        registerTeam(
            name, agents: agentNames.map { AgentRegistration(name: $0, instanceId: nil) },
            delegationState: delegationState
        )
    }

    func registerTeam(
        _ name: String, agents: [AgentRegistration],
        delegationState: ProjectDelegationState? = nil
    ) {
        lock.lock()
        teamRegistry[name] = agents
        if let delegationState {
            projectDelegationStates[name] = delegationState
        } else if projectDelegationStates[name] == nil {
            projectDelegationStates[name] = .default
        }
        if projectDelegationRevisions[name] == nil { projectDelegationRevisions[name] = 1 }
        lock.unlock()
        notifyChanged()
    }

    /// Exchange the routing registration for a same-named repair placeholder
    /// only while that name still contains registration metadata and nothing
    /// else. A normal unregister is deliberately forbidden here: it deletes
    /// tasks, requests, messages, and the durable board, while exact repair is
    /// only changing which inert remote manifest the local name represents.
    @MainActor
    func replacePristinePlaceholderRegistration(
        teamName: String,
        expectedAgents: [AgentRegistration],
        expectedDelegationState: ProjectDelegationState,
        expectedTeamUUID: String,
        replacementAgents: [AgentRegistration],
        replacementDelegationState: ProjectDelegationState,
        replacementTeamUUID: String
    ) -> Bool {
        guard agentUsage[teamName]?.isEmpty != false else { return false }
        let replaced = boardIOQueue.sync {
            let expectedDiskContentBytes: Data?
            switch decodeBoard(teamName: teamName, teamUuid: expectedTeamUUID) {
            case .missing: expectedDiskContentBytes = nil
            case .loaded(let board): expectedDiskContentBytes = board.persistedContentBytes
            case .invalid: return false
            }
            let replacementBoard: DecodedBoard?
            switch decodeBoard(teamName: teamName, teamUuid: replacementTeamUUID) {
            case .missing:
                replacementBoard = nil
            case .invalid:
                return false
            case .loaded(let board):
                replacementBoard = board
            }
            let replacementContentBytes = replacementBoard?.restoredGenerationBytes
                ?? Self.emptyBoardGenerationBytes

            lock.lock()
            guard teamRegistry[teamName] == expectedAgents,
                  projectDelegationStates[teamName] == expectedDelegationState,
                  boardUuids[teamName] == expectedTeamUUID,
                  messages[teamName, default: []].isEmpty,
                  correlationMailboxes[teamName, default: [:]].isEmpty,
                  heartbeats[teamName, default: [:]].isEmpty,
                  leaderRequestTokens[teamName] == nil,
                  parkedAgents[teamName, default: []].isEmpty,
                  busyAgents[teamName, default: []].isEmpty,
                  watchDrifts[teamName, default: [:]].isEmpty,
                  let generation = placeholderBoardGenerations[teamName],
                  generation.teamUUID == expectedTeamUUID,
                  generation.diskContentBytes == expectedDiskContentBytes,
                  let currentContentBytes = boardContentBytesLocked(teamName: teamName),
                  currentContentBytes == generation.contentBytes
            else {
                lock.unlock()
                return false
            }
            teamRegistry[teamName] = replacementAgents
            projectDelegationStates[teamName] = replacementDelegationState
            boardUuids[teamName] = replacementTeamUUID
            installDecodedBoardLocked(
                replacementBoard, teamName: teamName, replaceEmptyCollections: true
            )
            placeholderBoardGenerations[teamName] = .init(
                teamUUID: replacementTeamUUID,
                contentBytes: replacementContentBytes,
                diskContentBytes: replacementBoard?.persistedContentBytes
            )
            lock.unlock()

            if let replacementBoard {
                lastBoardContentBytes[replacementTeamUUID] =
                    replacementBoard.persistedContentBytes
            } else {
                lastBoardContentBytes.removeValue(forKey: replacementTeamUUID)
            }
            return true
        }
        guard replaced else { return false }
        noteTasksChanged()
        notifyChanged()
        return true
    }

    /// Prepare the UUID-scoped durable board before an inert placeholder is
    /// visible to any registry or daemon sync. Missing means a genuinely new
    /// empty board; unreadable/corrupt means fail closed without changing the
    /// name mapping, so a later debounce cannot overwrite the bad file with
    /// an empty snapshot.
    @MainActor
    func preparePlaceholderBoardRegistration(
        teamName: String, teamUUID: String
    ) -> Bool {
        guard agentUsage[teamName] == nil else { return false }
        let prepared = boardIOQueue.sync {
            let board: DecodedBoard?
            switch decodeBoard(teamName: teamName, teamUuid: teamUUID) {
            case .missing:
                board = nil
            case .invalid:
                return false
            case .loaded(let decoded):
                board = decoded
            }
            lock.lock()
            guard !hasAnyNameStateLocked(teamName: teamName) else {
                lock.unlock()
                return false
            }
            installDecodedBoardLocked(
                board, teamName: teamName, replaceEmptyCollections: true
            )
            boardUuids[teamName] = teamUUID
            let contentBytes = board?.restoredGenerationBytes
                ?? Self.emptyBoardGenerationBytes
            placeholderBoardGenerations[teamName] = .init(
                teamUUID: teamUUID, contentBytes: contentBytes,
                diskContentBytes: board?.persistedContentBytes
            )
            lock.unlock()
            if let board {
                lastBoardContentBytes[teamUUID] = board.persistedContentBytes
            } else {
                lastBoardContentBytes.removeValue(forKey: teamUUID)
            }
            return true
        }
        guard prepared else { return false }
        noteTasksChanged()
        notifyChanged()
        return true
    }

    func projectDelegationState(teamName: String) -> ProjectDelegationState? {
        lock.lock()
        defer { lock.unlock() }
        guard teamRegistry[teamName] != nil else { return nil }
        return projectDelegationStates[teamName] ?? .default
    }

    func projectDelegationRevision(teamName: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return projectDelegationRevisions[teamName] ?? 1
    }

    @discardableResult
    func configureProjectDelegation(
        teamName: String, level: ProjectDelegationLevel
    ) -> ProjectDelegationState? {
        lock.lock()
        guard teamRegistry[teamName] != nil else {
            lock.unlock()
            return nil
        }
        var state = projectDelegationStates[teamName] ?? .default
        let hasClaimedRequest = leaderRequests[teamName, default: []].contains {
            $0.status == "claimed"
        }
        state.configured = level
        if hasClaimedRequest {
            state.pending = level == state.effective ? nil : level
        } else {
            state.effective = level
            state.pending = nil
        }
        projectDelegationStates[teamName] = state
        projectDelegationRevisions[teamName] = (projectDelegationRevisions[teamName] ?? 1) &+ 1
        lock.unlock()
        notifyChanged()
        return state
    }

    func prepareLeaderRequestToken(teamName: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let existing = leaderRequestTokens[teamName] { return existing }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        leaderRequestTokens[teamName] = token
        return token
    }

    func isAuthorizedLeaderRequestToken(teamName: String, token: String?) -> Bool {
        guard let token, !token.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return leaderRequestTokens[teamName] == token
    }

    func isAuthorizedLeaderMetrics(
        teamName: String, token: String?, callerTTYDevices: Set<UInt32>,
        adoptedLeaderTTYDevice: UInt32?
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let token, !token.isEmpty, leaderRequestTokens[teamName] == token {
            return true
        }
        guard let adoptedLeaderTTYDevice else { return false }
        return callerTTYDevices.contains(adoptedLeaderTTYDevice)
    }

    func unregisterTeam(_ name: String) {
        lock.lock()
        teamRegistry.removeValue(forKey: name)
        messages.removeValue(forKey: name)
        correlationMailboxes.removeValue(forKey: name)
        taskBoards.removeValue(forKey: name)
        heartbeats.removeValue(forKey: name)
        contextStore.removeValue(forKey: name)
        leaderRequests.removeValue(forKey: name)
        leaderRequestTokens.removeValue(forKey: name)
        projectDelegationStates.removeValue(forKey: name)
        projectDelegationRevisions.removeValue(forKey: name)
        placeholderBoardGenerations.removeValue(forKey: name)
        parkedAgents.removeValue(forKey: name)
        turnReportingAgents.removeValue(forKey: name)
        watchDrifts.removeValue(forKey: name)
        let boardUuid = boardUuids.removeValue(forKey: name)
        lock.unlock()
        clearUsageUnsafe(teamName: name)
        // Deliberate destroy → the persisted board is no longer restorable
        // state; remove it. Crash/quit paths never unregister, so their board
        // files survive for Restore Fleet.
        if let boardUuid {
            removeBoardFile(teamUuid: boardUuid)
        }
        notifyChanged()
    }

    // MARK: - Restore Fleet Layer 2: board persistence
    //
    // Task boards (and the shared context store) used to be in-memory only —
    // an app crash or restart lost every task, breaking `tm-agent recycle`'s
    // "durable state remains in the task board" contract at the restart
    // boundary. Every data change now debounces a JSON snapshot to
    // `~/.term-mesh/teams/<team_uuid>/board.json` (atomic write, content
    // deduped). See docs/design/restore-fleet-session-persistence.md §3.2.
    //
    // Inter-agent messages are deliberately NOT persisted: the leader inbox is
    // re-synthesized from task state (`inboxItems`). Durable user-to-leader
    // requests are persisted because terminal wake-ups are intentionally not
    // the command body. Heartbeats/usage are ephemeral or daemon-owned.

    struct PersistedContextEntry: Codable {
        var value: String
        var setBy: String
        var updatedAt: Date
    }

    struct PersistedBoard: Codable {
        var schema: Int
        var teamUuid: String
        var teamName: String
        var savedAt: Date
        var tasks: [TeamOrchestrator.TeamTask]
        var context: [String: PersistedContextEntry]
        /// Optional for backward compatibility with schema-1 boards written
        /// before the durable leader request channel existed.
        var leaderRequests: [LeaderRequest]?
        /// Decode-only compatibility with boards written by the short-lived
        /// capability prototype. Never restore or write this same-user-readable
        /// secret; Project leaders receive a fresh in-memory token at launch.
        var leaderRequestToken: String?
    }

    /// Dedup payload — everything in `PersistedBoard` except `savedAt`, so an
    /// unchanged board doesn't rewrite the file on every debounce tick.
    private struct BoardContent: Codable {
        var tasks: [TeamOrchestrator.TeamTask]
        var context: [String: PersistedContextEntry]
        var leaderRequests: [LeaderRequest]
    }

    private struct DecodedBoard {
        var tasks: [TeamOrchestrator.TeamTask]
        var context: [String: ContextEntry]
        var leaderRequests: [LeaderRequest]
        /// Encoding of the bytes currently on disk, excluding `savedAt`. If
        /// task normalization changed the in-memory state, the next save sees
        /// a different encoding and persists that normalized state.
        var persistedContentBytes: Data
        /// Lossless in-memory generation after restore normalization. Built
        /// before a CAS mutates any registration or board mapping.
        var restoredGenerationBytes: Data
    }

    private static let emptyBoardGenerationBytes = boardGenerationContentBytes(
        tasks: [], context: [:], leaderRequests: []
    ) ?? Data()

    private enum BoardDecodeResult {
        case missing
        case invalid
        case loaded(DecodedBoard)
    }

    static let boardSchemaVersion = 1

    /// Serial queue owning all board file IO plus `boardSavePending` /
    /// `lastBoardContentBytes` below.
    private let boardIOQueue = DispatchQueue(label: "team.board.persist", qos: .utility)
    private var boardSavePending = false
    private var boardSaveGeneration: UInt64 = 0
    private var lastBoardContentBytes: [String: Data] = [:]

    /// team_name → team_uuid. Refreshed by `TeamOrchestrator` on every state
    /// sync (uuid is the on-disk identity; teams without one predate D3-A
    /// P1-A and are not persisted). Guarded by `lock`.
    private var boardUuids: [String: String] = [:]

    static func boardsRoot() -> URL {
        if let override = ProcessInfo.processInfo.environment["TERMMESH_TEAMS_ROOT"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".term-mesh", isDirectory: true)
            .appendingPathComponent("teams", isDirectory: true)
    }

    static func boardFileURL(teamUuid: String) -> URL {
        boardsRoot()
            .appendingPathComponent(teamUuid, isDirectory: true)
            .appendingPathComponent("board.json", isDirectory: false)
    }

    /// Refresh the name→uuid map (merge; uuids are stable for a team's life).
    func updateBoardUuids(_ map: [String: String]) {
        lock.lock()
        boardUuids.merge(map) { _, new in new }
        lock.unlock()
    }

    /// Debounced save of every known team board. Cheap to call on any change.
    private func scheduleBoardSave() {
        boardIOQueue.async { [weak self] in
            guard let self, !self.boardSavePending else { return }
            self.boardSavePending = true
            self.boardSaveGeneration &+= 1
            let generation = self.boardSaveGeneration
            self.boardIOQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                guard self.boardSavePending, self.boardSaveGeneration == generation else {
                    return
                }
                self.boardSavePending = false
                self.saveAllBoardsNow()
            }
        }
    }

    /// Deterministic unit-test seam. Flushes the current debounced generation
    /// without sleeping; the already-scheduled delayed closure observes the
    /// cleared flag and becomes a no-op.
    func drainBoardIOForTests() {
        boardIOQueue.sync {
            guard boardSavePending else { return }
            boardSavePending = false
            boardSaveGeneration &+= 1
            saveAllBoardsNow()
        }
    }

    /// Deterministic test seam for the placeholder generation contract. This
    /// changes no task field except `updatedAt`, so a failed CAS proves the full
    /// in-memory token observes timestamp-only mutations.
    @discardableResult
    func setTaskUpdatedAtForTests(
        teamName: String, taskID: String, updatedAt: Date
    ) -> Bool {
        lock.lock()
        guard var tasks = taskBoards[teamName],
              let index = tasks.firstIndex(where: { $0.id == taskID }) else {
            lock.unlock()
            return false
        }
        tasks[index].updatedAt = updatedAt
        taskBoards[teamName] = tasks
        lock.unlock()
        noteTasksChanged()
        notifyChanged()
        return true
    }

    /// boardIOQueue only.
    private func saveAllBoardsNow() {
        lock.lock()
        let uuids = boardUuids
        lock.unlock()

        for teamName in uuids.keys {
            _ = saveBoardNow(teamName: teamName, requireFile: false)
        }
    }

    /// Persist one team's latest state while running on `boardIOQueue`. The
    /// snapshot is taken inside the serialized IO operation so two concurrent
    /// enqueues cannot write a newer request and then overwrite it with an
    /// older snapshot.
    private func saveBoardNow(teamName: String, requireFile: Bool) -> Bool {
        lock.lock()
        guard let teamUuid = boardUuids[teamName] else {
            lock.unlock()
            return false
        }
        let tasks = taskBoards[teamName] ?? []
        let context = (contextStore[teamName] ?? [:]).mapValues {
            PersistedContextEntry(value: $0.value, setBy: $0.setBy, updatedAt: $0.updatedAt)
        }
        let requests = leaderRequests[teamName] ?? []
        lock.unlock()

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        guard let contentBytes = try? encoder.encode(BoardContent(
            tasks: tasks, context: context, leaderRequests: requests
        )) else { return false }
        let url = Self.boardFileURL(teamUuid: teamUuid)
        if lastBoardContentBytes[teamUuid] == contentBytes,
           (!requireFile || FileManager.default.fileExists(atPath: url.path)) {
            return true
        }

        let board = PersistedBoard(
            schema: Self.boardSchemaVersion,
            teamUuid: teamUuid,
            teamName: teamName,
            savedAt: Date(),
            tasks: tasks,
            context: context,
            leaderRequests: requests,
            leaderRequestToken: nil
        )
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try encoder.encode(board)
            try data.write(to: url, options: .atomic)
            lastBoardContentBytes[teamUuid] = contentBytes
            if let generationContentBytes = Self.boardGenerationContentBytes(
                tasks: tasks, context: context, leaderRequests: requests
            ) {
                lock.lock()
                if let generation = placeholderBoardGenerations[teamName],
                   generation.teamUUID == teamUuid,
                   generation.contentBytes == generationContentBytes {
                    // A normalization-only save may move the durable bytes
                    // (in_progress -> assigned) without moving the immutable
                    // install-time in-memory CAS boundary. Any real mutation
                    // leaves contentBytes unequal, so neither token advances
                    // and exact replacement remains fail-closed after drain.
                    placeholderBoardGenerations[teamName] = .init(
                        teamUUID: teamUuid,
                        contentBytes: generation.contentBytes,
                        diskContentBytes: contentBytes
                    )
                }
                lock.unlock()
            }
            return true
        } catch {
            Logger.team.warning(
                "[board.persist] save failed team=\(teamName, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    /// Wait for the request body to reach the atomic board file before the
    /// terminal wake-up is sent. This intentionally bypasses the normal 0.5s
    /// debounce: the wake-up contains no recoverable copy of the body.
    private func persistLeaderRequestNow(teamName: String) -> Bool {
        boardIOQueue.sync {
            saveBoardNow(teamName: teamName, requireFile: true)
        }
    }

    /// Load a persisted board into memory for a resumed/restored team,
    /// replacing that team's in-memory board. Normalization: `in_progress`
    /// tasks become `assigned` — the worker process died with the app, so
    /// nothing is genuinely in progress; the existing dispatch/auto-claim
    /// machinery re-drives them. All other statuses (blocked / review_ready /
    /// completed / failed) carry over verbatim, including worktree fields
    /// (worktrees are real dirs on disk and stay finishable).
    ///
    /// Returns the number of restored tasks (0 when no/invalid board file).
    @discardableResult
    func loadBoard(teamName: String, teamUuid: String) -> Int {
        let loaded: Int? = boardIOQueue.sync {
            guard case .loaded(let board) = decodeBoard(
                teamName: teamName, teamUuid: teamUuid
            ) else { return nil }
            lock.lock()
            installDecodedBoardLocked(
                board, teamName: teamName, replaceEmptyCollections: false
            )
            boardUuids[teamName] = teamUuid
            lock.unlock()
            lastBoardContentBytes[teamUuid] = board.persistedContentBytes
            return board.tasks.count
        }
        guard let loaded else { return 0 }
        noteTasksChanged()
        notifyChanged()
        Logger.team.info(
            "[board.persist] restored \(loaded) task(s) for team=\(teamName, privacy: .public)"
        )
        return loaded
    }

    /// Decode while serialized with every board writer. Callers may then
    /// change `boardUuids` and install the decoded state under `lock` without
    /// exposing an intermediate UUID→old-content mapping to a pending save.
    private func decodeBoard(
        teamName: String, teamUuid: String
    ) -> BoardDecodeResult {
        let url = Self.boardFileURL(teamUuid: teamUuid)
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return .invalid }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let board = try? decoder.decode(PersistedBoard.self, from: data),
              board.schema == Self.boardSchemaVersion,
              board.teamUuid == teamUuid else {
            Logger.team.warning(
                "[board.persist] load skipped team=\(teamName, privacy: .public): schema/uuid mismatch or corrupt file"
            )
            return .invalid
        }

        var restored = board.tasks
        let restoredAt = Date()
        for i in restored.indices where restored[i].status == "in_progress" {
            restored[i].status = "assigned"
            restored[i].updatedAt = restoredAt
        }
        let context = board.context.reduce(into: [String: ContextEntry]()) { acc, kv in
            acc[kv.key] = ContextEntry(
                key: kv.key, value: kv.value.value, setBy: kv.value.setBy,
                updatedAt: kv.value.updatedAt
            )
        }
        let restoredRequests = board.leaderRequests ?? []
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let persistedContentBytes = try? encoder.encode(BoardContent(
            tasks: board.tasks, context: board.context,
            leaderRequests: restoredRequests
        )), let restoredGenerationBytes = Self.boardGenerationContentBytes(
            tasks: restored, context: board.context, leaderRequests: restoredRequests
        ) else { return .invalid }
        return .loaded(DecodedBoard(
            tasks: restored, context: context, leaderRequests: restoredRequests,
            persistedContentBytes: persistedContentBytes,
            restoredGenerationBytes: restoredGenerationBytes
        ))
    }

    /// `lock` must be held. Exact bytes of the current in-memory domain state.
    /// Date is encoded by its raw Double bit pattern so same-second mutations
    /// cannot collapse the way ISO-8601 string encoding does.
    private func boardContentBytesLocked(teamName: String) -> Data? {
        let context = contextStore[teamName, default: [:]].mapValues {
            PersistedContextEntry(
                value: $0.value, setBy: $0.setBy, updatedAt: $0.updatedAt
            )
        }
        return Self.boardGenerationContentBytes(
            tasks: taskBoards[teamName, default: []], context: context,
            leaderRequests: leaderRequests[teamName, default: []]
        )
    }

    private static func boardGenerationContentBytes(
        tasks: [TeamOrchestrator.TeamTask],
        context: [String: PersistedContextEntry],
        leaderRequests: [LeaderRequest]
    ) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.timeIntervalSinceReferenceDate.bitPattern)
        }
        return try? encoder.encode(BoardContent(
            tasks: tasks, context: context, leaderRequests: leaderRequests
        ))
    }

    /// `lock` must be held. Ordinary resume keeps legacy merge semantics for
    /// empty context/request collections; exact placeholder replacement opts
    /// into clearing them so the old UUID cannot leak into the new Project.
    private func installDecodedBoardLocked(
        _ board: DecodedBoard?, teamName: String, replaceEmptyCollections: Bool
    ) {
        taskBoards[teamName] = board?.tasks ?? []
        if let context = board?.context, !context.isEmpty {
            contextStore[teamName] = context
        } else if replaceEmptyCollections {
            contextStore.removeValue(forKey: teamName)
        }
        if let requests = board?.leaderRequests, !requests.isEmpty {
            leaderRequests[teamName] = requests
        } else if replaceEmptyCollections {
            leaderRequests.removeValue(forKey: teamName)
        }
    }

    /// `lock` must be held. Key presence is intentional: an empty registration
    /// or empty activity bucket is still state owned by another lifecycle.
    private func hasAnyNameStateLocked(teamName: String) -> Bool {
        teamRegistry[teamName] != nil
            || projectDelegationStates[teamName] != nil
            || messages[teamName] != nil
            || correlationMailboxes[teamName] != nil
            || taskBoards[teamName] != nil
            || heartbeats[teamName] != nil
            || contextStore[teamName] != nil
            || leaderRequests[teamName] != nil
            || leaderRequestTokens[teamName] != nil
            || parkedAgents[teamName] != nil
            || busyAgents[teamName] != nil
            || watchDrifts[teamName] != nil
            || boardUuids[teamName] != nil
            || placeholderBoardGenerations[teamName] != nil
    }

    // MARK: - Durable Leader Requests

    static func leaderRequestDigest(_ content: String) -> String {
        SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func enqueueLeaderRequest(
        teamName: String, content: String, requestId: String? = nil,
        taskShape: ProjectTaskShape? = nil,
        riskReasons: Set<ProjectRoutingRisk> = [], now: Date = Date()
    ) -> LeaderRequestEnqueueResult {
        let requestedId = requestId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = requestedId.flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()
        guard id.count <= 64, id.unicodeScalars.allSatisfy({ scalar in
            let value = scalar.value
            return (48...57).contains(value) || (65...90).contains(value)
                || (97...122).contains(value) || value == 46 || value == 95 || value == 45
        }) else {
            return .invalidRequest("request_id must match [A-Za-z0-9._-]{1,64}")
        }
        guard content.lengthOfBytes(using: .utf8) <= maxLeaderRequestBytes else {
            return .invalidRequest("leader request exceeds 256 KiB")
        }
        let digest = Self.leaderRequestDigest(content)

        lock.lock()
        guard teamRegistry[teamName] != nil else {
            lock.unlock()
            return .teamNotFound
        }
        if let existing = leaderRequests[teamName, default: []].first(where: { $0.id == id }) {
            lock.unlock()
            guard existing.contentSHA256 == digest && existing.content == content else {
                return .conflict
            }
            let persisted = persistLeaderRequestNow(teamName: teamName)
            return .replayed(existing, persisted: persisted)
        }
        var state = projectDelegationStates[teamName] ?? .default
        if !leaderRequests[teamName, default: []].contains(where: { $0.status == "claimed" }),
           let pending = state.pending {
            state.effective = pending
            state.pending = nil
            projectDelegationStates[teamName] = state
        }
        let decision = ProjectRoutingDecision.decide(
            level: state.effective, taskShape: taskShape, risks: riskReasons,
            availableWorkers: teamRegistry[teamName]?.count ?? 0,
            maxParallelWorkers: ProjectExecutionOptions.load(teamName: teamName).maxParallelWorkers
        )
        let request = LeaderRequest(
            id: id, content: content, contentSHA256: digest,
            contentBytes: content.lengthOfBytes(using: .utf8), status: "queued",
            createdAt: now, claimedAt: nil, completedAt: nil,
            delegationLevel: state.effective, taskShape: taskShape,
            riskReasons: riskReasons.sorted { $0.rawValue < $1.rawValue },
            selectedRoute: decision.route, routeReasons: decision.reasons,
            selectedWorkerCount: decision.workerCount
        )
        var requests = leaderRequests[teamName, default: []]
        if requests.count >= maxLeaderRequestsPerTeam {
            requests.removeAll { $0.status == "completed" }
        }
        guard requests.count < maxLeaderRequestsPerTeam else {
            lock.unlock()
            return .invalidRequest("leader request queue limit reached")
        }
        requests.append(request)
        leaderRequests[teamName] = requests
        lock.unlock()
        let persisted = persistLeaderRequestNow(teamName: teamName)
        notifyChanged()
        return .created(request, persisted: persisted)
    }

    func listLeaderRequests(teamName: String, includeCompleted: Bool = false) -> [LeaderRequest]? {
        lock.lock()
        defer { lock.unlock() }
        guard teamRegistry[teamName] != nil else { return nil }
        let requests = leaderRequests[teamName] ?? []
        return includeCompleted ? requests : requests.filter { $0.status != "completed" }
    }

    /// The request to wake next: the oldest live queued one. A claimed request
    /// means the leader is already working, and an expired one is never woken
    /// automatically. After a completion `neverWokenOnly` skips requests whose
    /// wake already sits in the leader's input, since a second prompt would only
    /// duplicate it; a restarted leader has an empty input, so its ready wake
    /// passes `false` and re-wakes the oldest request.
    static func nextLeaderRequestForWake(
        in requests: [LeaderRequest], now: Date, neverWokenOnly: Bool = true
    ) -> LeaderRequest? {
        guard !requests.contains(where: { $0.status == "claimed" }) else { return nil }
        return requests
            .filter {
                $0.effectiveStatus(now: now) == "queued"
                    && (!neverWokenOnly || (($0.wakeAttempts ?? 0) == 0 && $0.lastWakeAt == nil))
            }
            .min { $0.createdAt < $1.createdAt }
    }

    func nextLeaderRequestForWake(
        teamName: String, now: Date = Date(), neverWokenOnly: Bool = true
    ) -> LeaderRequest? {
        lock.lock()
        defer { lock.unlock() }
        guard teamRegistry[teamName] != nil else { return nil }
        return Self.nextLeaderRequestForWake(
            in: leaderRequests[teamName] ?? [], now: now, neverWokenOnly: neverWokenOnly
        )
    }

    @discardableResult
    func recordLeaderRequestWake(teamName: String, requestId: String, now: Date = Date()) -> Bool {
        lock.lock()
        guard var requests = leaderRequests[teamName],
              let index = requests.firstIndex(where: { $0.id == requestId }),
              requests[index].status == "queued" else {
            lock.unlock()
            return false
        }
        requests[index].wakeAttempts = (requests[index].wakeAttempts ?? 0) + 1
        requests[index].lastWakeAt = now
        leaderRequests[teamName] = requests
        lock.unlock()
        let persisted = persistLeaderRequestNow(teamName: teamName)
        notifyChanged()
        return persisted
    }

    static func leaderRequestPreview(_ content: String) -> String {
        let flat = content
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return String(flat.prefix(leaderRequestPreviewLength))
    }

    func takeLeaderRequest(
        teamName: String, requestId: String, now: Date = Date()
    ) -> LeaderRequestTransitionResult {
        lock.lock()
        guard var requests = leaderRequests[teamName],
              let index = requests.firstIndex(where: { $0.id == requestId }) else {
            lock.unlock()
            return .notFound
        }
        guard requests[index].status == "queued" else {
            let status = requests[index].status
            lock.unlock()
            return .invalidState(status)
        }
        let previous = requests[index]
        requests[index].status = "claimed"
        requests[index].claimedAt = now
        leaderRequests[teamName] = requests
        let request = requests[index]
        lock.unlock()
        guard persistLeaderRequestNow(teamName: teamName) else {
            rollbackLeaderRequestTransition(teamName: teamName, proposed: request, previous: previous)
            return .persistenceFailed
        }
        notifyChanged()
        return .succeeded(request)
    }

    func completeLeaderRequest(
        teamName: String, requestId: String, now: Date = Date()
    ) -> LeaderRequestTransitionResult {
        lock.lock()
        guard var requests = leaderRequests[teamName],
              let index = requests.firstIndex(where: { $0.id == requestId }) else {
            lock.unlock()
            return .notFound
        }
        guard requests[index].status == "claimed" else {
            let status = requests[index].status
            lock.unlock()
            return .invalidState(status)
        }
        let previous = requests[index]
        requests[index].status = "completed"
        requests[index].completedAt = now
        leaderRequests[teamName] = requests
        let request = requests[index]
        lock.unlock()
        guard persistLeaderRequestNow(teamName: teamName) else {
            rollbackLeaderRequestTransition(teamName: teamName, proposed: request, previous: previous)
            return .persistenceFailed
        }
        notifyChanged()
        return .succeeded(request)
    }

    private func rollbackLeaderRequestTransition(
        teamName: String, proposed: LeaderRequest, previous: LeaderRequest
    ) {
        lock.lock()
        if var requests = leaderRequests[teamName],
           let index = requests.firstIndex(where: { $0.id == proposed.id }),
           requests[index] == proposed {
            requests[index] = previous
            leaderRequests[teamName] = requests
        }
        lock.unlock()
    }

    func leaderRequestDictionary(
        _ request: LeaderRequest, includeContent: Bool, now: Date = Date()
    ) -> [String: Any] {
        var result: [String: Any] = [
            "request_id": request.id,
            "status": request.effectiveStatus(now: now),
            "preview": Self.leaderRequestPreview(request.content),
            "wake_attempts": request.wakeAttempts ?? 0,
            "last_wake_at": request.lastWakeAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
            "content_sha256": request.contentSHA256,
            "content_bytes": request.contentBytes,
            "created_at": ISO8601DateFormatter().string(from: request.createdAt),
            "claimed_at": request.claimedAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
            "completed_at": request.completedAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
            "delegation_level": request.delegationLevel?.rawValue as Any? ?? NSNull(),
            "task_shape": request.taskShape?.rawValue as Any? ?? NSNull(),
            "risk_reasons": request.riskReasons?.map(\.rawValue) ?? [],
            "selected_route": request.selectedRoute?.rawValue as Any? ?? NSNull(),
            "route_reasons": request.routeReasons ?? [],
            "selected_worker_count": request.selectedWorkerCount as Any? ?? NSNull(),
        ]
        if includeContent { result["content"] = request.content }
        return result
    }

    /// Remove a board file after a deliberate destroy.
    private func removeBoardFile(teamUuid: String) {
        boardIOQueue.async { [weak self] in
            self?.lastBoardContentBytes[teamUuid] = nil
            let dir = Self.boardFileURL(teamUuid: teamUuid).deletingLastPathComponent()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Parked agent state (Phase 2)

    /// Update the parked flag for an agent. Called by TeamOrchestrator when
    /// the daemon emits a state update with `agent_state == "parked"`.
    func setAgentParked(teamName: String, agentName: String, parked: Bool) {
        lock.lock()
        var changed = false
        if parked {
            if parkedAgents[teamName, default: []].insert(agentName).inserted {
                changed = true
            }
        } else if parkedAgents[teamName]?.remove(agentName) != nil {
            changed = true
            if parkedAgents[teamName]?.isEmpty == true {
                parkedAgents.removeValue(forKey: teamName)
            }
        }
        lock.unlock()
        if changed { notifyChanged() }
    }

    // MARK: - Turn in flight

    /// Agents with a turn actually running, published by the app.
    ///
    /// Every other state here is derived from the task board, and a broadcast
    /// creates no task — so a whole team mid-answer read as `idle` and "has
    /// everyone replied?" had no way to be asked. A natively-held agent knows
    /// the real answer, but it knows it on the main actor, and `team.status` is
    /// served off it. So the app pushes the fact here, where an off-main reader
    /// can see it.
    func setAgentBusy(
        teamName: String,
        agentName: String,
        agentInstanceId: String? = nil,
        busy: Bool
    ) {
        lock.lock()
        let key = agentInstanceId?.teamDataNilIfBlank ?? agentName
        let had = busyAgents[teamName]?.contains(key) ?? false
        turnReportingAgents[teamName, default: []].insert(key)
        if busy { busyAgents[teamName, default: []].insert(key) }
        else { busyAgents[teamName]?.remove(key) }
        let changed = had != busy
        lock.unlock()
        if changed { notifyChanged() }
    }

    func clearBusyAgents(teamName: String) {
        lock.lock()
        let changed = busyAgents.removeValue(forKey: teamName) != nil
        turnReportingAgents.removeValue(forKey: teamName)
        lock.unlock()
        if changed { notifyChanged() }
    }

    private func isAgentBusyUnsafe(teamName: String, agentName: String, agentInstanceId: String? = nil) -> Bool {
        let busy = busyAgents[teamName] ?? []
        // Name-only reports predate per-pane identity and must remain
        // conservative. An instance-specific report only blocks that pane.
        return busy.contains(agentName) || agentInstanceId.map(busy.contains) == true
    }

    func isAgentBusy(teamName: String, agentName: String, agentInstanceId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let busy = busyAgents[teamName] ?? []
        // A legacy name-only busy report is conservative: it still blocks the
        // pool until that caller upgrades to an instance id.
        return busy.contains(agentInstanceId) || busy.contains(agentName)
    }

    func hasActiveTask(teamName: String, agentInstanceId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let terminal: Set<String> = ["completed", "failed", "abandoned", "cancelled"]
        return taskBoards[teamName, default: []].contains {
            $0.assigneeInstanceId == agentInstanceId && !terminal.contains($0.status)
        }
    }

    /// Public, lock-acquiring query for callers outside the data store.
    func isAgentParked(teamName: String, agentName: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return parkedAgents[teamName]?.contains(agentName) ?? false
    }

    /// Internal query for callers that already hold `lock`.
    private func isAgentParkedUnsafe(teamName: String, agentName: String) -> Bool {
        return parkedAgents[teamName]?.contains(agentName) ?? false
    }

    // MARK: - Agent Usage (Phase 2.5)

    /// Replace usage snapshots for one team. Each `(name, snapshot)` overrides
    /// the existing entry; agents absent from the payload are left untouched
    /// (the daemon emits per-agent tick events, so partial updates are normal).
    /// MUST be called on the main thread — `agentUsage` is `@Published`.
    @MainActor
    func updateUsage(teamName: String, agents: [(name: String, snapshot: AgentUsageSnapshot)]) {
        var bucket = agentUsage[teamName] ?? [:]
        for entry in agents {
            bucket[entry.name] = entry.snapshot
        }
        agentUsage[teamName] = bucket
    }

    /// Convenience accessor — returns `.empty` placeholder snapshot when no
    /// data has arrived yet. Callers can check `updatedAt == .distantPast`
    /// to render an em-dash.
    @MainActor
    func usage(teamName: String, agentName: String) -> AgentUsageSnapshot? {
        agentUsage[teamName]?[agentName]
    }

    /// Drop all usage data for a team (called from `unregisterTeam`).
    private func clearUsageUnsafe(teamName: String) {
        Task { @MainActor [weak self] in
            self?.agentUsage.removeValue(forKey: teamName)
        }
    }

    func teamExists(_ name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return teamRegistry[name] != nil
    }

    func agentNames(for teamName: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return (teamRegistry[teamName] ?? []).map(\.name)
    }

    func agentInstanceId(teamName: String, agentName: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return teamRegistry[teamName]?.first(where: { $0.name == agentName })?.instanceId
    }

    func registeredTeamNames() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(teamRegistry.keys)
    }

    // MARK: - Messages

    /// Register one exact reply route before dispatching the instruction that
    /// carries its bearer token. The expected durable instance must still be
    /// present in the roster; a stale or caller-invented identity is refused.
    @discardableResult
    func registerCorrelation(
        teamName: String,
        token: String,
        expectedAgentName: String,
        expectedAgentInstanceId: String,
        expiresAt: Date,
        now: Date = Date()
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard expiresAt > now,
              teamRegistry[teamName]?.contains(where: {
                  $0.name == expectedAgentName && $0.instanceId == expectedAgentInstanceId
              }) == true else {
            return false
        }
        pruneExpiredCorrelationsLocked(teamName: teamName, now: now)
        guard correlationMailboxes[teamName]?[token] == nil,
              (correlationMailboxes[teamName]?.count ?? 0) < maxCorrelationMailboxesPerTeam else {
            return false
        }
        correlationMailboxes[teamName, default: [:]][token] = CorrelationMailboxEntry(
            expectedAgentName: expectedAgentName,
            expectedAgentInstanceId: expectedAgentInstanceId,
            expiresAt: expiresAt,
            reply: nil
        )
        return true
    }

    /// Complete a registered mailbox without copying its bearer token into the
    /// ordinary message queue. Possession of the token and the exact durable
    /// roster identity are both required.
    func completeCorrelation(
        teamName: String,
        token: String,
        agentName: String,
        agentInstanceId: String,
        content: String,
        now: Date = Date()
    ) -> CorrelationCompletion {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredCorrelationsLocked(teamName: teamName, now: now)
        guard var entry = correlationMailboxes[teamName]?[token] else { return .notFound }
        guard entry.expectedAgentName == agentName,
              entry.expectedAgentInstanceId == agentInstanceId else {
            return .identityMismatch
        }
        guard entry.reply == nil else { return .alreadyCompleted }
        let messageId = UUID().uuidString
        entry.reply = CorrelatedReply(
            messageId: messageId,
            agentName: agentName,
            agentInstanceId: agentInstanceId,
            content: content
        )
        correlationMailboxes[teamName]?[token] = entry
        return .completed(messageId: messageId)
    }

    /// Exact-token lookup. `consume` atomically removes only a ready result;
    /// polling a pending mailbox never destroys the future reply route.
    func correlation(
        teamName: String,
        token: String,
        consume: Bool,
        now: Date = Date()
    ) -> CorrelationLookup {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredCorrelationsLocked(teamName: teamName, now: now)
        guard let entry = correlationMailboxes[teamName]?[token] else { return .notFound }
        guard let reply = entry.reply else { return .pending }
        if consume {
            correlationMailboxes[teamName]?.removeValue(forKey: token)
            if correlationMailboxes[teamName]?.isEmpty == true {
                correlationMailboxes.removeValue(forKey: teamName)
            }
        }
        return .ready(reply)
    }

    @discardableResult
    func cancelCorrelation(teamName: String, token: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredCorrelationsLocked(teamName: teamName, now: now)
        let removed = correlationMailboxes[teamName]?.removeValue(forKey: token) != nil
        if correlationMailboxes[teamName]?.isEmpty == true {
            correlationMailboxes.removeValue(forKey: teamName)
        }
        return removed
    }

    private func pruneExpiredCorrelationsLocked(teamName: String, now: Date) {
        guard let entries = correlationMailboxes[teamName] else { return }
        let live = entries.filter { $0.value.expiresAt > now }
        correlationMailboxes[teamName] = live.isEmpty ? nil : live
    }

    @discardableResult
    func postMessage(teamName: String, from: String, to: String? = nil, content: String, type: String = "report") -> TeamOrchestrator.TeamMessage? {
        lock.lock()
        defer { lock.unlock() }
        guard teamRegistry[teamName] != nil else { return nil }
        let msg = TeamOrchestrator.TeamMessage(
            id: UUID().uuidString,
            from: from,
            to: to,
            teamName: teamName,
            content: content,
            timestamp: Date(),
            type: Self.normalizedMessageType(type)
        )
        messages[teamName, default: []].append(msg)
        // Trim oldest messages if over retention limit
        if let count = messages[teamName]?.count, count > maxMessagesPerTeam {
            messages[teamName]?.removeFirst(count - maxMessagesPerTeam)
        }
        notifyChanged()
        return msg
    }

    func getMessages(teamName: String, from: String? = nil, to: String? = nil, type: String? = nil, since: Date? = nil, limit: Int? = nil) -> [TeamOrchestrator.TeamMessage] {
        lock.lock()
        defer { lock.unlock() }
        guard let msgs = messages[teamName] else { return [] }
        // Single-pass filter to avoid creating intermediate arrays
        let filtered = msgs.filter { msg in
            if let from, msg.from != from { return false }
            if let to, msg.to != to { return false }
            if let type, msg.type != type { return false }
            if let since, msg.timestamp <= since { return false }
            return true
        }
        if let limit { return Array(filtered.suffix(limit)) }
        return filtered
    }

    func clearMessages(teamName: String) {
        lock.lock()
        messages.removeValue(forKey: teamName)
        lock.unlock()
        notifyChanged()
    }

    // MARK: - Tasks

    /// Resolve a task assignment without guessing between duplicate agent names.
    /// Caller must hold `lock`.
    private func resolveAssigneeUnsafe(
        teamName: String,
        assignee: String?,
        assigneeInstanceId: String?,
        allowNameOnlyAutoPin: Bool = false
    ) -> (assignee: String?, instanceId: String?)? {
        let normalizedAssignee = assignee?.teamDataNilIfBlank
        let normalizedInstanceId = assigneeInstanceId?.teamDataNilIfBlank
        guard let normalizedAssignee else {
            return normalizedInstanceId == nil ? (nil, nil) : nil
        }
        let candidates = teamRegistry[teamName, default: []].filter { $0.name == normalizedAssignee }
        if let normalizedInstanceId {
            guard candidates.contains(where: { $0.instanceId == normalizedInstanceId }) else { return nil }
            return (normalizedAssignee, normalizedInstanceId)
        }
        if allowNameOnlyAutoPin {
            // Picking one of several is a guess, and a guess nobody is told
            // about is how work lands on the wrong instance and looks fine.
            // The caller that can act on it gets `duplicateNameWarning`; this
            // is for whoever reads the log afterwards asking why.
            if candidates.count > 1 {
                Logger.team.warning(
                    "[task.assign] \(candidates.count, privacy: .public) agents named '\(normalizedAssignee, privacy: .public)' in team '\(teamName, privacy: .public)'; pinned the first. Pass agent_instance_id to choose."
                )
            }
            return (normalizedAssignee, candidates.first?.instanceId)
        }
        guard candidates.count == 1 else { return nil }
        return (normalizedAssignee, candidates[0].instanceId)
    }

    /// Why a name-only assignment for this team was a choice rather than a
    /// lookup, or nil when the name is unambiguous.
    ///
    /// Read separately from the assignment itself so the socket layer can put
    /// it in its answer without `updateTask` and `reassignTask` having to
    /// change what they return — every one of their callers would otherwise
    /// have to learn a new shape to carry a string that only two of them show.
    func duplicateNameWarning(teamName: String, assignee: String?) -> String? {
        guard let name = assignee?.teamDataNilIfBlank else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let candidates = teamRegistry[teamName, default: []].filter { $0.name == name }
        guard candidates.count > 1 else { return nil }
        return "\(candidates.count) agents are named '\(name)'; the first was used."
            + " Pass agent_instance_id to pick one."
    }

    struct TaskCreation {
        let task: TeamOrchestrator.TeamTask
        let created: Bool
    }

    /// Record that a task's instruction reached a pane.
    ///
    /// First delivery wins: a re-paste after a failed one must not move the
    /// mark forward, because what the mark answers is "has this instruction
    /// ever landed", not "when did it last land".
    @discardableResult
    func markTextDelivered(
        teamName: String,
        taskId: String,
        at moment: Date = Date()
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let index = taskBoards[teamName]?.firstIndex(where: { $0.id == taskId })
        else { return false }
        guard taskBoards[teamName]![index].textDeliveredAt == nil else { return false }
        taskBoards[teamName]![index].textDeliveredAt = moment
        let deliveredTask = taskBoards[teamName]![index]
        LeaderTurnLog.appendTaskLifecycle(
            team: teamName,
            requestID: deliveredTask.request_id,
            taskID: deliveredTask.id,
            worker: deliveredTask.assignee,
            workerInstanceID: deliveredTask.assigneeInstanceId,
            route: deliveredTask.route,
            waveID: deliveredTask.waveId,
            status: "delivered",
            delivery: "confirmed"
        )
        // What a replay after a restart reads is the board snapshot on disk,
        // not this dictionary. Without the notify the mark lived only in
        // memory: quit the app after a delivery landed and the next retry saw
        // an undelivered task and pasted the same instruction a second time —
        // the very hole `textDeliveredAt` exists to close.
        noteTasksChanged()
        notifyChanged()
        return true
    }

    /// The task an idempotent request already created, if any.
    ///
    /// `createTaskWithDisposition` also dedupes on `request_id`, but delegate
    /// picks its target *before* it reaches the store, and the pool gate
    /// rejects any instance still holding a non-terminal task. A retry of a
    /// request whose reply was lost was therefore refused as "all instances
    /// busy" by the very task it was replaying. Callers resolve the request id
    /// through this before target selection so the replay is answered instead.
    func task(teamName: String, requestId: String) -> TeamOrchestrator.TeamTask? {
        guard let normalized = requestId.teamDataNilIfBlank else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return taskBoards[teamName, default: []].first {
            $0.request_id == normalized
        }
    }

    /// Atomically returns both the task and whether this call inserted it.
    /// Delegate needs the disposition: retrying an idempotent request must not
    /// paste the same instruction a second time.
    func createTaskWithDisposition(
        teamName: String,
        title: String,
        details: String? = nil,
        assignee: String? = nil,
        assigneeInstanceId: String? = nil,
        acceptanceCriteria: [String] = [],
        labels: [String] = [],
        estimatedSize: Int? = nil,
        priority: Int = 2,
        dependsOn: [String] = [],
        parentTaskId: String? = nil,
        createdBy: String = "leader",
        worktreePolicy: String? = nil,
        requestId: String? = nil,
        route: String? = nil,
        waveId: String? = nil
    ) -> TaskCreation? {
        lock.lock()
        defer { lock.unlock() }
        guard teamRegistry[teamName] != nil else { return nil }
        let normalizedRequestId = requestId?.teamDataNilIfBlank
        if let normalizedRequestId,
           let duplicate = taskBoards[teamName, default: []].first(where: {
               $0.request_id == normalizedRequestId
           }) {
            return TaskCreation(task: duplicate, created: false)
        }
        guard let resolvedAssignee = resolveAssigneeUnsafe(
            teamName: teamName,
            assignee: assignee,
            assigneeInstanceId: assigneeInstanceId,
            allowNameOnlyAutoPin: true
        ) else { return nil }
        let now = Date()
        let normalizedCreatedBy = createdBy.teamDataNilIfBlank ?? "leader"
        // Preserve the dashboard's legacy debounce when it has no request_id.
        if normalizedCreatedBy.contains("dashboard"),
           let duplicate = taskBoards[teamName, default: []].last(where: {
               $0.title == title &&
               $0.assignee == resolvedAssignee.assignee &&
               $0.assigneeInstanceId == resolvedAssignee.instanceId &&
               $0.createdBy == normalizedCreatedBy &&
               now.timeIntervalSince($0.createdAt) < 5
           }) {
            return TaskCreation(task: duplicate, created: false)
        }
        // Generate ID early so it can be used in dependency validation below.
        let taskId = UUID().uuidString.prefix(8).lowercased().description
        let existingIds = Set((taskBoards[teamName] ?? []).map(\.id))
        // Validate dependsOn: strip blanks, remove self-references and unknown IDs.
        var validatedDependsOn: [String] = []
        for depId in dependsOn.compactMap(\.teamDataNilIfBlank) {
            if depId == taskId {
                NSLog("[TeamDataStore] createTask: skipping self-reference dep '%@' for task '%@'", depId, taskId)
                continue
            }
            guard existingIds.contains(depId) else {
                NSLog("[TeamDataStore] createTask: WARNING dep '%@' not found in team '%@', removing", depId, teamName)
                continue
            }
            validatedDependsOn.append(depId)
        }

        let task = TeamOrchestrator.TeamTask(
            id: taskId,
            title: title,
            details: details?.teamDataNilIfBlank,
            acceptanceCriteria: acceptanceCriteria.compactMap(\.teamDataNilIfBlank),
            labels: labels.compactMap(\.teamDataNilIfBlank),
            estimatedSize: estimatedSize,
            assignee: resolvedAssignee.assignee,
            assigneeInstanceId: resolvedAssignee.instanceId,
            status: resolvedAssignee.assignee == nil ? "queued" : "assigned",
            priority: max(1, min(priority, 3)),
            dependsOn: validatedDependsOn,
            parentTaskId: parentTaskId?.teamDataNilIfBlank,
            childTaskIds: [],
            reassignmentCount: 0,
            supersededBy: nil,
            blockedReason: nil,
            reviewSummary: nil,
            createdBy: normalizedCreatedBy,
            request_id: normalizedRequestId,
            route: route?.teamDataNilIfBlank,
            waveId: waveId?.teamDataNilIfBlank,
            result: nil,
            resultPath: nil,
            worktreePolicy: worktreePolicy?.teamDataNilIfBlank,
            createdAt: now,
            updatedAt: now,
            startedAt: nil,
            completedAt: nil,
            lastProgressAt: nil
        )
        taskBoards[teamName, default: []].append(task)
        if task.assignee != nil {
            LeaderTurnLog.appendTaskDispatch(
                team: teamName,
                requestID: task.request_id,
                taskID: task.id,
                worker: task.assignee,
                workerInstanceID: task.assigneeInstanceId,
                route: task.route,
                waveID: task.waveId,
                delivery: "created"
            )
        }
        noteTasksChanged()
        if let parentTaskId,
           var tasks = taskBoards[teamName],
           let parentIdx = tasks.firstIndex(where: { $0.id == parentTaskId }) {
            tasks[parentIdx].childTaskIds.append(task.id)
            tasks[parentIdx].updatedAt = now
            taskBoards[teamName] = tasks
            noteTasksChanged()
        }
        notifyChanged()
        return TaskCreation(task: task, created: true)
    }

    @discardableResult
    func createTask(
        teamName: String,
        title: String,
        details: String? = nil,
        assignee: String? = nil,
        assigneeInstanceId: String? = nil,
        acceptanceCriteria: [String] = [],
        labels: [String] = [],
        estimatedSize: Int? = nil,
        priority: Int = 2,
        dependsOn: [String] = [],
        parentTaskId: String? = nil,
        createdBy: String = "leader",
        worktreePolicy: String? = nil,
        requestId: String? = nil,
        route: String? = nil,
        waveId: String? = nil
    ) -> TeamOrchestrator.TeamTask? {
        createTaskWithDisposition(
            teamName: teamName,
            title: title,
            details: details,
            assignee: assignee,
            assigneeInstanceId: assigneeInstanceId,
            acceptanceCriteria: acceptanceCriteria,
            labels: labels,
            estimatedSize: estimatedSize,
            priority: priority,
            dependsOn: dependsOn,
            parentTaskId: parentTaskId,
            createdBy: createdBy,
            worktreePolicy: worktreePolicy,
            requestId: requestId,
            route: route,
            waveId: waveId
        )?.task
    }

    @discardableResult
    func updateTask(
        teamName: String,
        taskId: String,
        status: String? = nil,
        result: String? = nil,
        resultPath: String? = nil,
        assignee: String? = nil,
        assigneeInstanceId: String? = nil,
        blockedReason: String? = nil,
        reviewSummary: String? = nil,
        progressNote: String? = nil,
        worktreePolicy: String? = nil,
        worktreePath: String? = nil,
        worktreeBranch: String? = nil,
        worktreeParent: String? = nil,
        worktreeCreated: Bool? = nil,
        worktreeReused: Bool? = nil,
        worktreeInit: String? = nil,
        worktreeFinishedAt: Date? = nil,
        worktreeFinishMode: String? = nil,
        worktreeRemoved: Bool? = nil,
        toolFailures: TaskToolFailures? = nil,
        expectedStatus: String? = nil,
        expectedAssignee: String? = nil,
        // `.some(nil)` expects the task to be unpinned; omitted skips the check.
        expectedAssigneeInstanceId: String?? = nil,
        expectedAttempt: Int? = nil
    ) -> TeamOrchestrator.TeamTask? {
        lock.lock()
        defer { lock.unlock() }
        guard var tasks = taskBoards[teamName],
              let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return nil }
        if let expectedStatus, tasks[idx].status != expectedStatus { return nil }
        if let expectedAttempt, tasks[idx].currentAttempt != expectedAttempt { return nil }
        if let expectedAssignee, tasks[idx].assignee != expectedAssignee { return nil }
        if let expectedAssigneeInstanceId,
           tasks[idx].assigneeInstanceId != expectedAssigneeInstanceId { return nil }
        let now = Date()
        if let assignee {
            guard let resolvedAssignee = resolveAssigneeUnsafe(
                teamName: teamName,
                assignee: assignee,
                assigneeInstanceId: assigneeInstanceId,
                // Same contract `createTask` has always had. A name the
                // registry does not know still assigns — agents are named
                // before they register, and refusing here turned an ordinary
                // `tm-agent task update` into "Task not found", which reads as
                // the task being gone rather than the name being unfamiliar.
                // An explicit `assigneeInstanceId` is still checked above:
                // strictness belongs where the caller asked for a specific
                // instance, not where it named a role.
                allowNameOnlyAutoPin: true
            ) else { return nil }
            tasks[idx].assignee = resolvedAssignee.assignee
            tasks[idx].assigneeInstanceId = resolvedAssignee.instanceId
            if tasks[idx].status == "queued", tasks[idx].assignee != nil {
                tasks[idx].status = "assigned"
            }
        } else if let assigneeInstanceId = assigneeInstanceId?.teamDataNilIfBlank {
            guard tasks[idx].assigneeInstanceId == assigneeInstanceId else { return nil }
        }
        if let blockedReason {
            tasks[idx].blockedReason = blockedReason.teamDataNilIfBlank
        }
        if let reviewSummary {
            tasks[idx].reviewSummary = reviewSummary.teamDataNilIfBlank
        }
        if let result { tasks[idx].result = result }
        if let resultPath { tasks[idx].resultPath = resultPath.teamDataNilIfBlank }
        if let worktreePolicy { tasks[idx].worktreePolicy = worktreePolicy.teamDataNilIfBlank }
        if let worktreePath { tasks[idx].worktreePath = worktreePath.teamDataNilIfBlank }
        if let worktreeBranch { tasks[idx].worktreeBranch = worktreeBranch.teamDataNilIfBlank }
        if let worktreeParent { tasks[idx].worktreeParent = worktreeParent.teamDataNilIfBlank }
        if let worktreeCreated { tasks[idx].worktreeCreated = worktreeCreated }
        if let worktreeReused { tasks[idx].worktreeReused = worktreeReused }
        if let worktreeInit { tasks[idx].worktreeInit = worktreeInit.teamDataNilIfBlank }
        if let worktreeFinishedAt { tasks[idx].worktreeFinishedAt = worktreeFinishedAt }
        if let worktreeFinishMode { tasks[idx].worktreeFinishMode = worktreeFinishMode.teamDataNilIfBlank }
        if let worktreeRemoved { tasks[idx].worktreeRemoved = worktreeRemoved }
        if let progressNote = progressNote?.teamDataNilIfBlank {
            tasks[idx].lastProgressAt = now
            // Post progress message (inline, already holding lock — use messages directly)
            let msg = TeamOrchestrator.TeamMessage(
                id: UUID().uuidString,
                from: tasks[idx].assignee ?? "leader",
                to: nil,
                teamName: teamName,
                content: progressNote,
                timestamp: now,
                type: "progress"
            )
            messages[teamName, default: []].append(msg)
        }
        if let status {
            let normalizedStatus = Self.normalizedTaskStatus(status)
            tasks[idx].status = normalizedStatus
            if TaskUncommittedCheck.reportedStatuses.contains(normalizedStatus) {
                // A worker that retries the same report must not stack a git
                // process pair per retry; the check already in flight answers
                // for it.
                let inFlight = tasks[idx].uncommittedCheck?.answersRepeatedReport(
                    ofStatus: normalizedStatus, checkout: tasks[idx].worktreePath, at: now) ?? false
                if !inFlight {
                    let check = TaskUncommittedCheck.pending(
                        checkout: tasks[idx].worktreePath, forStatus: normalizedStatus, at: now)
                    tasks[idx].uncommittedCheck = check
                    scheduleUncommittedCheck(teamName: teamName, taskId: taskId, check: check)
                }
            } else {
                tasks[idx].uncommittedCheck = nil
            }
            // Only a native turn knows its tool failures. A repeat of the
            // same report from another path keeps them; any other status
            // drops them, so a later verdict never shows an earlier turn's.
            if !TaskUncommittedCheck.reportedStatuses.contains(normalizedStatus) {
                tasks[idx].toolFailures = nil
            } else if var failures = toolFailures {
                failures.forStatus = normalizedStatus
                tasks[idx].toolFailures = failures
            } else if tasks[idx].toolFailures?.forStatus != normalizedStatus {
                tasks[idx].toolFailures = nil
            }
            let lifecycleTask = tasks[idx]
            LeaderTurnLog.appendTaskLifecycle(
                team: teamName,
                requestID: lifecycleTask.request_id,
                taskID: lifecycleTask.id,
                worker: lifecycleTask.assignee,
                workerInstanceID: lifecycleTask.assigneeInstanceId,
                route: lifecycleTask.route,
                waveID: lifecycleTask.waveId,
                status: normalizedStatus
            )
            CodexLeaderWake.shared.noteTaskStatus(
                teamName: teamName, taskId: lifecycleTask.id, status: normalizedStatus
            )
            switch normalizedStatus {
            case "in_progress":
                tasks[idx].startedAt = tasks[idx].startedAt ?? now
                tasks[idx].lastProgressAt = now
                tasks[idx].blockedReason = nil
            case "blocked":
                tasks[idx].lastProgressAt = now
            case "review_ready":
                tasks[idx].lastProgressAt = now
                tasks[idx].blockedReason = nil
            case "completed", "failed", "abandoned", "cancelled":
                // Phase E Wave 1: include "cancelled" so daemon-driven auto
                // transitions stamp completedAt and let `activeTask` filter
                // (terminalStatuses) drop the row — keeps sidebar's
                // active_task_id in sync without a per-agent cache.
                tasks[idx].completedAt = now
                tasks[idx].lastProgressAt = now
                if normalizedStatus == "completed" {
                    tasks[idx].blockedReason = nil
                    // Log dependent tasks that may now be ready to start.
                    let dependents = tasks.filter { $0.dependsOn.contains(taskId) }
                    if !dependents.isEmpty {
                        let depIds = dependents.map(\.id).joined(separator: ", ")
                        NSLog("[TeamDataStore] task '%@' completed: %d dependent task(s) may be unblocked: %@", taskId, dependents.count, depIds)
                    }
                }
            default:
                break
            }
        }
        tasks[idx].updatedAt = now
        commitTaskBoardLocked(tasks, teamName: teamName)
        noteTasksChanged()
        notifyChanged()
        return tasks[idx]
    }

    /// Fill in when a task's turn began after the task already left
    /// `assigned`. Nothing else changes, `updatedAt` included: this is a late
    /// fact about the past, not activity.
    func recordStartOfSettledTask(
        teamName: String,
        taskId: String,
        assignee: String,
        assigneeInstanceId: String?,
        attempt: Int?,
        startedAt: Date
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard var tasks = taskBoards[teamName],
              let idx = tasks.firstIndex(where: { $0.id == taskId }),
              tasks[idx].startedAt == nil,
              !["assigned", "queued"].contains(tasks[idx].status),
              tasks[idx].assignee == assignee,
              tasks[idx].assigneeInstanceId == assigneeInstanceId,
              tasks[idx].currentAttempt == attempt ?? 1
        else { return }
        tasks[idx].startedAt = startedAt
        commitTaskBoardLocked(tasks, teamName: teamName)
        noteTasksChanged()
        notifyChanged()
    }

    func getTask(teamName: String, taskId: String) -> TeamOrchestrator.TeamTask? {
        lock.lock()
        defer { lock.unlock() }
        return taskBoards[teamName]?.first(where: { $0.id == taskId })
    }

    /// `git status` runs off the caller's thread, after the status change: a
    /// report must never wait on git, and the native turn-end path settles on
    /// the main thread.
    private func scheduleUncommittedCheck(
        teamName: String, taskId: String, check: TaskUncommittedCheck
    ) {
        Task.detached(priority: .utility) { [weak self] in
            let outcome = await TaskUncommittedChecker.run(checkout: check.checkout)
            self?.recordUncommittedCheck(
                teamName: teamName, taskId: taskId, token: check.token, outcome: outcome)
        }
    }

    /// Stores a check result without touching the status, `updatedAt`, the
    /// lifecycle log or leader wakes. Only the report that scheduled the check
    /// may fill it in.
    @discardableResult
    func recordUncommittedCheck(
        teamName: String, taskId: String, token: String,
        outcome: TaskUncommittedChecker.Outcome
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard var tasks = taskBoards[teamName],
              let idx = tasks.firstIndex(where: { $0.id == taskId }),
              var check = tasks[idx].uncommittedCheck,
              check.token == token, check.state == .pending,
              check.current(forTaskStatus: tasks[idx].status) != nil else { return false }
        check.state = outcome.state
        check.count = outcome.count
        check.paths = outcome.paths
        check.reason = outcome.reason
        check.checkedAt = Date()
        tasks[idx].uncommittedCheck = check
        commitTaskBoardLocked(tasks, teamName: teamName)
        noteTasksChanged()
        notifyChanged()
        return true
    }

    @discardableResult
    func reassignTask(
        teamName: String,
        taskId: String,
        assignee: String?,
        assigneeInstanceId: String? = nil
    ) -> TeamOrchestrator.TeamTask? {
        lock.lock()
        defer { lock.unlock() }
        guard var tasks = taskBoards[teamName],
              let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return nil }
        guard let resolvedAssignee = resolveAssigneeUnsafe(
            teamName: teamName,
            assignee: assignee,
            assigneeInstanceId: assigneeInstanceId,
            // As above. Rejecting a review sends the work back by name — that
            // is all the Reject button has — so refusing an unregistered or
            // duplicated name made the reassignment fail silently and left the
            // task sitting in the review queue it had just been rejected from.
            allowNameOnlyAutoPin: true
        ) else { return nil }
        let now = Date()
        let previousAssignee = tasks[idx].assignee
        let previousAssigneeInstanceId = tasks[idx].assigneeInstanceId
        tasks[idx].assignee = resolvedAssignee.assignee
        tasks[idx].assigneeInstanceId = resolvedAssignee.instanceId
        let reassignedTask = tasks[idx]
        LeaderTurnLog.appendTaskDispatch(
            team: teamName,
            requestID: reassignedTask.request_id,
            taskID: reassignedTask.id,
            worker: reassignedTask.assignee,
            workerInstanceID: reassignedTask.assigneeInstanceId,
            route: reassignedTask.route,
            waveID: reassignedTask.waveId,
            delivery: "reassigned"
        )
        tasks[idx].status = tasks[idx].assignee == nil ? "queued" : "assigned"
        tasks[idx].blockedReason = nil
        tasks[idx].reviewSummary = nil
        tasks[idx].startedAt = nil
        tasks[idx].completedAt = nil
        tasks[idx].updatedAt = now
        tasks[idx].lastProgressAt = now
        if previousAssignee != tasks[idx].assignee
            || previousAssigneeInstanceId != tasks[idx].assigneeInstanceId {
            tasks[idx].reassignmentCount += 1
        }
        // Counted even when the assignee is unchanged: every caller sends a
        // fresh capsule after a reassignment, and an earlier turn of the same
        // agent must not be able to close it.
        tasks[idx].attempt = tasks[idx].currentAttempt + 1
        commitTaskBoardLocked(tasks, teamName: teamName)
        noteTasksChanged()
        notifyChanged()
        return tasks[idx]
    }

    /// True when every task `task` dependsOn has reached the `completed` state.
    /// A failed / abandoned / cancelled dependency does NOT release the dependent
    /// (its input never arrived) — the leader must intervene. A dep id no longer
    /// on the board is treated as satisfied (long-completed / pruned), so a
    /// pruned dependency can never deadlock the pool. `tasks` is the caller's
    /// live snapshot (caller holds `lock`).
    private func dependenciesSatisfied(
        _ task: TeamOrchestrator.TeamTask,
        in tasks: [TeamOrchestrator.TeamTask]
    ) -> Bool {
        for depId in task.dependsOn {
            guard let dep = tasks.first(where: { $0.id == depId }) else { continue }
            if dep.status != "completed" { return false }
        }
        return true
    }

    /// Work-stealing: atomically find the highest-priority pending/unassigned task
    /// whose dependencies are all completed and assign it to the given agent
    /// (status → assigned). Returns nil if no claimable task exists.
    @discardableResult
    func claimTask(
        teamName: String,
        agentName: String,
        agentInstanceId: String? = nil
    ) -> TeamOrchestrator.TeamTask? {
        lock.lock()
        defer { lock.unlock() }
        guard var tasks = taskBoards[teamName] else { return nil }
        let resolvedInstanceId: String?
        if let agentInstanceId = agentInstanceId?.teamDataNilIfBlank {
            guard teamRegistry[teamName]?.contains(where: {
                $0.name == agentName && $0.instanceId == agentInstanceId
            }) == true,
            !isAgentBusyUnsafe(teamName: teamName, agentName: agentName, agentInstanceId: agentInstanceId),
            !tasks.contains(where: {
                $0.assigneeInstanceId == agentInstanceId
                    && !["completed", "failed", "abandoned", "cancelled"].contains($0.status)
            }) else { return nil }
            resolvedInstanceId = agentInstanceId
        } else {
            // Legacy callers must not mutate an arbitrary duplicate role.
            let candidates = teamRegistry[teamName, default: []].filter { $0.name == agentName }
            guard candidates.count == 1,
                  !isAgentBusyUnsafe(teamName: teamName, agentName: agentName) else { return nil }
            resolvedInstanceId = candidates[0].instanceId
        }
        // Find pending tasks with no assignee AND satisfied dependencies, sorted
        // by priority descending then createdAt ascending. The dependency gate
        // keeps an autonomous claim loop from pulling a task whose inputs aren't
        // ready yet (dependents are only logged, never auto-unblocked, on
        // completion — see updateTask).
        guard let idx = tasks.indices.filter({
            (tasks[$0].status == "pending" || tasks[$0].status == "queued")
                && tasks[$0].assignee == nil
                && dependenciesSatisfied(tasks[$0], in: tasks)
        }).sorted(by: { a, b in
            if tasks[a].priority != tasks[b].priority { return tasks[a].priority > tasks[b].priority }
            return tasks[a].createdAt < tasks[b].createdAt
        }).first else { return nil }
        let now = Date()
        tasks[idx].assignee = agentName
        tasks[idx].assigneeInstanceId = resolvedInstanceId
        let claimedTask = tasks[idx]
        LeaderTurnLog.appendTaskDispatch(
            team: teamName,
            requestID: claimedTask.request_id,
            taskID: claimedTask.id,
            worker: claimedTask.assignee,
            workerInstanceID: claimedTask.assigneeInstanceId,
            route: claimedTask.route,
            waveID: claimedTask.waveId,
            delivery: "claimed"
        )
        tasks[idx].status = "assigned"
        tasks[idx].updatedAt = now
        tasks[idx].lastProgressAt = now
        commitTaskBoardLocked(tasks, teamName: teamName)
        noteTasksChanged()
        notifyChanged()
        return tasks[idx]
    }

    /// Undo a claim only while the same instance still owns it. A late paste
    /// acknowledgement must never unassign work that was subsequently rerouted.
    @discardableResult
    func releaseClaim(teamName: String, taskId: String, assigneeInstanceId: String) -> TeamOrchestrator.TeamTask? {
        lock.lock()
        defer { lock.unlock() }
        guard var tasks = taskBoards[teamName],
              let idx = tasks.firstIndex(where: { $0.id == taskId }),
              tasks[idx].assigneeInstanceId == assigneeInstanceId,
              ["assigned", "in_progress"].contains(tasks[idx].status) else { return nil }
        let now = Date()
        tasks[idx].assignee = nil
        tasks[idx].assigneeInstanceId = nil
        tasks[idx].status = "queued"
        tasks[idx].updatedAt = now
        tasks[idx].lastProgressAt = now
        tasks[idx].reassignmentCount += 1
        commitTaskBoardLocked(tasks, teamName: teamName)
        noteTasksChanged()
        notifyChanged()
        return tasks[idx]
    }

    @discardableResult
    func unblockTask(
        teamName: String, taskId: String, correction: String? = nil
    ) -> TeamOrchestrator.TeamTask? {
        lock.lock()
        defer { lock.unlock() }
        guard var tasks = taskBoards[teamName],
              let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return nil }
        let now = Date()
        if let correction = correction?.teamDataNilIfBlank {
            tasks[idx].details = correction
        }
        tasks[idx].blockedReason = nil
        if tasks[idx].status == "blocked" {
            if tasks[idx].startedAt != nil {
                tasks[idx].status = "in_progress"
            } else {
                tasks[idx].status = tasks[idx].assignee == nil ? "queued" : "assigned"
            }
        }
        tasks[idx].updatedAt = now
        tasks[idx].lastProgressAt = now
        commitTaskBoardLocked(tasks, teamName: teamName)
        noteTasksChanged()
        notifyChanged()
        return tasks[idx]
    }

    /// Converge one parallel wave at a hard deadline. A deadline is evidence
    /// of incompleteness, never evidence of success: only already-completed
    /// tasks remain completed; every other selected task is explicitly blocked.
    @discardableResult
    func convergeTimebox(
        teamName: String,
        taskIds: [String]? = nil,
        reason: String = "Timebox hard deadline reached; converge on completed evidence."
    ) -> [TeamOrchestrator.TeamTask] {
        lock.lock()
        defer { lock.unlock() }
        guard var tasks = taskBoards[teamName] else { return [] }
        let selected = taskIds.map(Set.init)
        let terminal: Set<String> = ["completed", "failed", "abandoned", "cancelled"]
        let now = Date()
        var changed: [TeamOrchestrator.TeamTask] = []
        for index in tasks.indices where selected?.contains(tasks[index].id) ?? true {
            guard !terminal.contains(tasks[index].status) else { continue }
            tasks[index].status = "blocked"
            tasks[index].blockedReason = reason
            tasks[index].lastProgressAt = now
            tasks[index].updatedAt = now
            changed.append(tasks[index])
        }
        guard !changed.isEmpty else { return [] }
        commitTaskBoardLocked(tasks, teamName: teamName)
        noteTasksChanged()
        notifyChanged()
        return changed
    }

    @discardableResult
    func splitTask(
        teamName: String,
        parentTaskId: String,
        title: String,
        assignee: String? = nil,
        createdBy: String = "leader"
    ) -> TeamOrchestrator.TeamTask? {
        // getTask acquires lock, so do it first
        let parent: TeamOrchestrator.TeamTask?
        lock.lock()
        parent = taskBoards[teamName]?.first(where: { $0.id == parentTaskId })
        lock.unlock()
        guard let parent else { return nil }
        var details = "Split from \(parent.id): \(parent.title)"
        if let parentDetails = parent.details?.teamDataNilIfBlank {
            details += "\n\n\(parentDetails)"
        }
        return createTask(
            teamName: teamName,
            title: title,
            details: details,
            assignee: assignee ?? parent.assignee,
            labels: parent.labels,
            estimatedSize: parent.estimatedSize,
            priority: parent.priority,
            parentTaskId: parent.id,
            createdBy: createdBy
        )
    }

    func listTasks(
        teamName: String,
        status: String? = nil,
        assignee: String? = nil,
        needsAttention: Bool = false,
        priority: Int? = nil,
        staleOnly: Bool = false,
        dependsOn: String? = nil
    ) -> [TeamOrchestrator.TeamTask] {
        lock.lock()
        defer { lock.unlock() }
        guard let tasks = taskBoards[teamName] else { return [] }
        var filtered = tasks
        if let status {
            filtered = filtered.filter { $0.status == Self.normalizedTaskStatus(status) }
        }
        if let assignee { filtered = filtered.filter { $0.assignee == assignee } }
        if needsAttention { filtered = filtered.filter { Self.taskNeedsAttention($0, threshold: staleTaskThreshold) } }
        if let priority { filtered = filtered.filter { $0.priority == priority } }
        if staleOnly { filtered = filtered.filter { Self.isTaskStale($0, threshold: staleTaskThreshold) } }
        if let dependsOn {
            filtered = filtered.filter { $0.dependsOn.contains(dependsOn) }
        }
        return filtered
    }

    /// Sizes of all task boards, for hang reports. `fleetState` and
    /// `syncTeamStateToDaemon` rebuild every task on the main thread, so their
    /// cost grows with these.
    func taskBoardCounts() -> TaskBoardCounts {
        lock.lock()
        defer { lock.unlock() }
        var counts = TaskBoardCounts()
        for tasks in taskBoards.values {
            counts.boards += 1
            counts.tasks += tasks.count
            counts.finished += tasks.count { TeamOrchestrator.isTerminalTaskStatusForBudget($0.status) }
            counts.largestBoard = max(counts.largestBoard, tasks.count)
        }
        return counts
    }

    /// Board-clock coordination measurements. Agent-reported durations are
    /// intentionally excluded; only persisted request, task, and message
    /// timestamps participate.
    func coordinationMetrics(teamName: String, requestId: String? = nil) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        let request = requestId.flatMap { id in
            leaderRequests[teamName]?.first(where: { $0.id == id })
        } ?? leaderRequests[teamName]?.last
        guard let request else { return nil }

        let upperBound = request.completedAt ?? Date()
        let tasks = taskBoards[teamName, default: []].filter {
            $0.createdAt >= request.createdAt && $0.createdAt <= upperBound
        }
        let requestMessages = messages[teamName, default: []].filter {
            $0.timestamp >= request.createdAt && $0.timestamp <= upperBound
        }
        let firstTaskCreated = tasks.map(\.createdAt).min()
        let intervals = tasks.compactMap { task -> (Date, Date)? in
            guard let start = task.startedAt, let end = task.completedAt, end >= start else { return nil }
            return (start, end)
        }
        let firstStart = intervals.map(\.0).min()
        let lastComplete = intervals.map(\.1).max()
        let waveSeconds = firstStart.flatMap { start in
            lastComplete.map { max(0, $0.timeIntervalSince(start)) }
        }
        let overlapSeconds = Self.overlapSeconds(intervals)
        let round: (TimeInterval) -> Double = { value in
            (value * 1000).rounded() / 1000
        }
        let seconds: (Date?, Date?) -> Any = { start, end in
            guard let start, let end else { return NSNull() }
            return round(max(0, end.timeIntervalSince(start)))
        }
        return [
            "team_name": teamName,
            "request_id": request.id,
            "request_status": request.status,
            "source": "board_timestamps",
            "dispatch_latency_seconds": seconds(request.createdAt, firstTaskCreated),
            "worker_runtime_seconds": round(intervals.reduce(0) { $0 + $1.1.timeIntervalSince($1.0) }),
            "wave_duration_seconds": waveSeconds.map(round) as Any? ?? NSNull(),
            "overlap_seconds": round(overlapSeconds),
            "overlap_ratio": waveSeconds.map { $0 > 0 ? round(overlapSeconds / $0) : 0 } as Any? ?? NSNull(),
            "synthesis_latency_seconds": seconds(lastComplete, request.completedAt),
            "total_duration_seconds": seconds(request.createdAt, request.completedAt),
            "task_count": tasks.count,
            "completed_task_count": tasks.filter { $0.status == "completed" }.count,
            "reassignment_count": tasks.reduce(0) { $0 + $1.reassignmentCount },
            "message_count": requestMessages.count,
            "report_count": requestMessages.filter { $0.type == "report" }.count,
        ]
    }

    private static func overlapSeconds(_ intervals: [(Date, Date)]) -> TimeInterval {
        struct Boundary {
            let date: Date
            let delta: Int
        }
        var events: [Boundary] = []
        events.reserveCapacity(intervals.count * 2)
        for interval in intervals {
            events.append(Boundary(date: interval.0, delta: 1))
            events.append(Boundary(date: interval.1, delta: -1))
        }
        events.sort { lhs, rhs in
            if lhs.date == rhs.date { return lhs.delta < rhs.delta }
            return lhs.date < rhs.date
        }
        var active = 0
        var overlap: TimeInterval = 0
        var previous: Date?
        for event in events {
            if active >= 2, let previous { overlap += event.date.timeIntervalSince(previous) }
            active += event.delta
            previous = event.date
        }
        return max(0, overlap)
    }

    func dependentTasks(teamName: String, taskId: String) -> [TeamOrchestrator.TeamTask] {
        lock.lock()
        defer { lock.unlock() }
        return taskBoards[teamName, default: []].filter { $0.dependsOn.contains(taskId) || $0.parentTaskId == taskId }
    }

    func clearTasks(teamName: String) {
        lock.lock()
        taskBoards.removeValue(forKey: teamName)
        lock.unlock()
        notifyChanged()
    }

    // MARK: - Heartbeats

    func postHeartbeat(teamName: String, agentName: String, summary: String?) {
        lock.lock()
        guard teamRegistry[teamName] != nil else { lock.unlock(); return }
        let now = Date()
        heartbeats[teamName, default: [:]][agentName] = (now, summary?.teamDataNilIfBlank)
        // Update lastProgressAt for the agent's active non-terminal task
        let nonTerminalStatuses: Set<String> = ["pending", "assigned", "in_progress", "review_ready"]
        if var tasks = taskBoards[teamName],
           let idx = tasks.firstIndex(where: { $0.assignee == agentName && nonTerminalStatuses.contains($0.status) }) {
            tasks[idx].lastProgressAt = now
            taskBoards[teamName] = tasks
            noteTasksChanged()
        }
        lock.unlock()
        notifyChanged()
    }

    func heartbeatInfo(teamName: String, agentName: String) -> (age: Int?, summary: String?, isStale: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = heartbeats[teamName]?[agentName] else {
            return (nil, nil, false)
        }
        let age = Int(Date().timeIntervalSince(entry.at))
        return (age, entry.summary, age >= Int(staleHeartbeatThreshold))
    }

    // MARK: - Watch Drift Items

    /// Idempotently insert/upsert a watch drift item by checkId.
    /// Returns true if successful, false if team not found.
    @discardableResult
    func postWatchDrift(teamName: String, checkId: String, target: String, driftKind: String, severity: String, finding: String, specClause: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard teamRegistry[teamName] != nil else { return false }

        let item = WatchDriftItem(
            checkId: checkId,
            target: target,
            driftKind: driftKind,
            severity: severity,
            finding: finding,
            specClause: specClause,
            timestamp: Date()
        )

        // Idempotent upsert: replace if checkId exists, else append
        watchDrifts[teamName, default: [:]][checkId] = item
        notifyChanged()
        return true
    }

    // MARK: - x-kit Panel Runs (XK-EVENTS-v1)

    /// Live x-panel run mirrored from daemon `xk_run` events
    /// (docs/xk-panel-phase2.md). Instance-global, not team-scoped — runs are
    /// keyed by the `run` id. Never persisted: `.xm/` files remain the durable
    /// record; this map only feeds the dashboard.
    struct XkPanelRun {
        var run: String
        var source: String
        var runKind: String
        var title: String
        var phase: String                    // latest run-level phase ("starting" … "done"/"failed")
        var modelStates: [String: String]    // model → last reported state
        var elapsedMs: Int
        var tail: String?
        var logPath: String?                  // absolute path to this run's events.jsonl (review/panel only)
        var firstSeenAt: Date
        var updatedAt: Date

        var isTerminal: Bool { phase == "done" || phase == "failed" }
    }

    /// run id → live run state. Guarded by `lock`.
    private var xkPanelRuns: [String: XkPanelRun] = [:]

    /// Terminal runs linger this long for the dashboard, then are pruned.
    private let xkPanelRunRetention: TimeInterval = 15 * 60
    private let maxXkPanelRuns = 24

    /// Ingest one `xk_run` event (any thread). Mirrors the xk-bridge rules
    /// (`handle_xk_run` in tm_agent.rs): unknown `v` is ignored; run-level
    /// events (empty `model`) drive `phase`; per-model events only update that
    /// model's state; a terminal event for an unknown run never creates an
    /// entry (late replay).
    func ingestXkPanelRun(payload: [String: Any]) {
        guard (payload["v"] as? NSNumber)?.intValue ?? 1 == 1,
              let run = (payload["run"] as? String)?.teamDataNilIfBlank else { return }
        let model = (payload["model"] as? String)?.teamDataNilIfBlank
        let phase = (payload["phase"] as? String)?.teamDataNilIfBlank
        let now = Date()

        lock.lock()
        defer { lock.unlock() }
        var updated: XkPanelRun
        if let existing = xkPanelRuns[run] {
            updated = existing
        } else {
            if model == nil, phase == "done" || phase == "failed" { return }
            updated = XkPanelRun(
                run: run, source: "", runKind: "run", title: run,
                phase: phase ?? "starting", modelStates: [:], elapsedMs: 0,
                tail: nil, logPath: nil, firstSeenAt: now, updatedAt: now
            )
        }
        if let source = (payload["source"] as? String)?.teamDataNilIfBlank { updated.source = source }
        if let kind = (payload["run_kind"] as? String)?.teamDataNilIfBlank { updated.runKind = kind }
        if let title = (payload["title"] as? String)?.teamDataNilIfBlank { updated.title = title }
        if let model {
            if let state = (payload["state"] as? String)?.teamDataNilIfBlank {
                updated.modelStates[model] = state
            }
        } else if let phase {
            updated.phase = phase
        }
        if let elapsed = (payload["elapsed_ms"] as? NSNumber)?.intValue {
            updated.elapsedMs = max(updated.elapsedMs, elapsed)
        }
        if let tail = (payload["tail"] as? String)?.teamDataNilIfBlank { updated.tail = tail }
        // log_path rides the run-level frame (empty model) once — the socket advertises the
        // durable events.jsonl PATH; the dashboard reads the bytes off disk (richer per-model
        // stdout/stderr than the 256-char socket tail). review/panel runs only; cross omits it.
        if let lp = (payload["log_path"] as? String)?.teamDataNilIfBlank { updated.logPath = lp }
        updated.updatedAt = now
        xkPanelRuns[run] = updated
        pruneXkPanelRunsUnsafe(now: now)
        noteBoardDataChanged()
    }

    /// Caller holds `lock`.
    private func pruneXkPanelRunsUnsafe(now: Date) {
        xkPanelRuns = xkPanelRuns.filter {
            !$0.value.isTerminal || now.timeIntervalSince($0.value.updatedAt) < xkPanelRunRetention
        }
        let overflow = xkPanelRuns.count - maxXkPanelRuns
        guard overflow > 0 else { return }
        // Evict oldest terminal runs first, then oldest overall.
        let victims = xkPanelRuns.values
            .sorted {
                if $0.isTerminal != $1.isTerminal { return $0.isTerminal }
                return $0.updatedAt < $1.updatedAt
            }
            .prefix(overflow)
        for victim in victims {
            xkPanelRuns.removeValue(forKey: victim.run)
        }
    }

    /// Dashboard snapshot — active runs first, most recently updated first.
    func xkPanelRunsSnapshot() -> [[String: Any]] {
        lock.lock()
        let now = Date()
        pruneXkPanelRunsUnsafe(now: now)
        let runs = Array(xkPanelRuns.values)
        lock.unlock()
        return runs
            .sorted {
                if $0.isTerminal != $1.isTerminal { return $1.isTerminal }
                return $0.updatedAt > $1.updatedAt
            }
            .map { run in
                [
                    "run": run.run,
                    "source": run.source,
                    "run_kind": run.runKind,
                    "title": run.title,
                    "phase": run.phase,
                    "terminal": run.isTerminal,
                    "models": run.modelStates
                        .sorted { $0.key < $1.key }
                        .map { ["model": $0.key, "state": $0.value] },
                    "elapsed_ms": run.elapsedMs,
                    "age_seconds": Int(now.timeIntervalSince(run.updatedAt)),
                    "tail": run.tail as Any? ?? NSNull(),
                    "log_path": run.logPath as Any? ?? NSNull(),
                ]
            }
    }

    // MARK: - Agent Status Enrichment (off-main data for team.status)

    /// Returns data-layer enrichment for a given agent, avoiding MainActor.
    /// Includes active task, heartbeat, and runtime state derived from task status.
    func agentDataEnrichment(
        teamName: String,
        agentName: String,
        agentInstanceId: String? = nil
    ) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }

        // Active task: the one in progress, else the most recently updated
        // non-terminal task assigned to this agent.
        // Phase E Wave 1: "cancelled" joins the terminal set so daemon-driven
        // cancellation clears the sidebar's active_task_id pointer in the same
        // tick as the status flip (no per-agent cache to invalidate — the
        // derived filter is the single source of truth).
        let terminalStatuses: Set<String> = ["completed", "failed", "abandoned", "cancelled"]
        let activeTask = taskBoards[teamName, default: []]
            .filter {
                $0.assignee == agentName
                    && (agentInstanceId == nil || $0.assigneeInstanceId == agentInstanceId)
                    && !terminalStatuses.contains($0.status)
            }
            .min { $0.precedesAsActiveTask($1) }

        // Task staleness (computed before agent_state so we can derive
        // "assigned_stale" when an assigned task hasn't progressed in time).
        let isTaskStale: Bool
        if let task = activeTask, !terminalStatuses.contains(task.status) {
            let anchor = task.lastProgressAt ?? task.startedAt ?? task.updatedAt
            isTaskStale = Date().timeIntervalSince(anchor) >= staleTaskThreshold
        } else {
            isTaskStale = false
        }

        // Runtime state derived from task status
        // Phase 2: "parked" is a daemon-authoritative state — when an agent's
        // subprocess has been terminated but metadata is preserved on disk
        // (idle auto-park or explicit park_agent RPC). The daemon mirrors the
        // flag into headlessAgentParked[teamName][agentName]. Parked overrides
        // task-derived state because there is no live subprocess regardless of
        // the task board entry. See docs/phase2-rpc-contract.md §5.
        //
        // Phase E Wave 1: "assigned_stale" surfaces a task that was assigned
        // but never picked up (or has gone silent past the stale threshold).
        // Sidebar renders this as an amber/⏳ indicator. Derived locally;
        // daemon may also push the same label via an anomaly event in the
        // future — both paths converge on the same case string.
        var agentState: String
        if isAgentParkedUnsafe(teamName: teamName, agentName: agentName) {
            agentState = "parked"
        } else if let task = activeTask {
            // A turn can end without a STATUS and leave its task in progress.
            // The worker is then between turns, and `tm-agent wait --mode idle`
            // and delegation read that from this value.
            let reporting = turnReportingAgents[teamName] ?? []
            let isBetweenTurns = task.status == "in_progress"
                && (reporting.contains(agentName) || agentInstanceId.map(reporting.contains) == true)
            if (task.status == "assigned" || task.status == "queued" || isBetweenTurns) && isTaskStale {
                agentState = "assigned_stale"
            } else if isBetweenTurns {
                agentState = "idle"
            } else {
                switch task.status {
                case "blocked": agentState = "blocked"
                case "review_ready": agentState = "review_ready"
                case "failed": agentState = "error"
                case "queued", "assigned": agentState = "idle"
                case "parked": agentState = "parked"
                default: agentState = "running"
                }
            }
        } else {
            agentState = "idle"
        }
        // A turn in flight outranks anything the board can say: the board knows
        // about tasks, and this agent may simply have been asked a question.
        if isAgentBusyUnsafe(teamName: teamName, agentName: agentName, agentInstanceId: agentInstanceId) {
            agentState = "running"
        }

        // Heartbeat
        let heartbeat = heartbeats[teamName]?[agentName]
        let heartbeatAge: Int? = heartbeat.map { max(0, Int(Date().timeIntervalSince($0.at))) }
        let heartbeatStale = heartbeat.map { Date().timeIntervalSince($0.at) >= staleHeartbeatThreshold } ?? false

        return [
            "agent_state": agentState,
            "active_task_id": activeTask?.id as Any? ?? NSNull(),
            "active_task_title": activeTask?.title as Any? ?? NSNull(),
            "active_task_status": activeTask?.status as Any? ?? NSNull(),
            "active_task_wave_id": activeTask.map { $0.waveId ?? $0.id } as Any? ?? NSNull(),
            "active_task_wave_id_stated": activeTask?.waveId != nil,
            "active_task_is_stale": isTaskStale,
            "active_task_uncommitted_check": activeTask.flatMap { $0.uncommittedCheck?.current(forTaskStatus: $0.status) }?.dictionary() as Any? ?? NSNull(),
            "heartbeat_age_seconds": heartbeatAge as Any? ?? NSNull(),
            "last_heartbeat_summary": heartbeat?.summary as Any? ?? NSNull(),
            "heartbeat_is_stale": heartbeatStale,
        ]
    }

    /// Task count for a team (off-main).
    func taskCount(teamName: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return taskBoards[teamName, default: []].count
    }

    // MARK: - Context Store

    @discardableResult
    func contextSet(teamName: String, key: String, value: String, setBy: String) -> [String: Any] {
        lock.lock()
        guard teamRegistry[teamName] != nil else {
            lock.unlock()
            return ["ok": false, "error": "team '\(teamName)' is not registered"]
        }
        let entry = ContextEntry(
            key: key,
            value: value,
            setBy: setBy,
            updatedAt: Date()
        )
        contextStore[teamName, default: [:]][key] = entry
        lock.unlock()
        notifyChanged()
        return ["ok": true, "key": key]
    }

    func contextGet(teamName: String, key: String) -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = contextStore[teamName]?[key] else { return nil }
        return [
            "key": entry.key,
            "value": entry.value,
            "set_by": entry.setBy,
            "updated_at": ISO8601DateFormatter().string(from: entry.updatedAt),
        ]
    }

    func contextList(teamName: String) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return contextStore[teamName, default: [:]].values
            .sorted { $0.key < $1.key }
            .map { entry in
                [
                    "key": entry.key,
                    "value": entry.value,
                    "set_by": entry.setBy,
                    "updated_at": ISO8601DateFormatter().string(from: entry.updatedAt),
                ]
            }
    }

    // MARK: - File-Based Results

    /// Local copy of result directory path (avoids calling @MainActor TeamOrchestrator.resultDirectory)
    private static func resultDirectory(teamName: String) -> String {
        "/tmp/term-mesh-team-\(teamName)"
    }

    /// Persist a result. A task result is keyed by `taskId`, never by a role
    /// name: two executor panes may share that alias. The name-keyed file is
    /// retained only as a legacy read fallback for reports without a task.
    func writeResult(
        teamName: String,
        agentName: String,
        agentInstanceId: String? = nil,
        taskId: String? = nil,
        content: String,
        resultPath: String? = nil
    ) -> Bool {
        if let taskId {
            lock.lock()
            let task = taskBoards[teamName]?.first(where: { $0.id == taskId })
            lock.unlock()
            guard let task, task.assignee == agentName,
                  agentIdentityMatches(
                      teamName: teamName, agentName: agentName,
                      expectedInstanceId: task.assigneeInstanceId,
                      reportedInstanceId: agentInstanceId)
            else { return false }
        }
        let dir = Self.resultDirectory(teamName: teamName)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let primaryKey = taskId ?? agentName
        let path = (dir as NSString).appendingPathComponent("\(primaryKey).result.json")
        var payload: [String: Any] = [
            "agent": agentName,
            "content": content,
            "timestamp": ISO8601DateFormatter().string(from: Date()),
        ]
        if let taskId { payload["task_id"] = taskId }
        if let agentInstanceId { payload["agent_instance_id"] = agentInstanceId }
        if let rp = resultPath, !rp.isEmpty {
            payload["result_path"] = rp
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) else {
            return false
        }
        return FileManager.default.createFile(atPath: path, contents: data)
    }

    func readResult(teamName: String, taskId: String, agentName: String? = nil) -> [String: Any]? {
        let dir = Self.resultDirectory(teamName: teamName)
        let path = (dir as NSString).appendingPathComponent("\(taskId).result.json")
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // Legacy reports did not have a task id and were keyed by role.
            guard let agentName else { return nil }
            let legacy = (dir as NSString).appendingPathComponent("\(agentName).result.json")
            guard let legacyData = FileManager.default.contents(atPath: legacy),
                  let legacyObj = try? JSONSerialization.jsonObject(with: legacyData) as? [String: Any]
            else { return nil }
            return legacyObj
        }
        return obj
    }

    /// Returns result-file presence per agent.
    ///
    /// - Parameters:
    ///   - agentFilter: if non-empty, restrict to these agent names (intersected with team members).
    ///   - activeOnly: if true (and `agentFilter` is empty), restrict to agents who currently have
    ///     a non-terminal task assigned. Used by `tm-agent wait` fallback to avoid counting
    ///     team members who were never delegated to in this round.
    func resultStatus(
        teamName: String,
        agentFilter: [String]? = nil,
        activeOnly: Bool = false
    ) -> [String: Any] {
        lock.lock()
        let allAgents = teamRegistry[teamName, default: []]
        let tasks = taskBoards[teamName, default: []]
        lock.unlock()
        guard !allAgents.isEmpty else { return [:] }
        let agents: [AgentRegistration]
        if let filter = agentFilter, !filter.isEmpty {
            let filterSet = Set(filter)
            agents = allAgents.filter { filterSet.contains($0.name) }
        } else if activeOnly {
            let terminalStatuses: Set<String> = ["completed", "failed", "abandoned", "cancelled"]
            let activeInstances = Set(tasks.compactMap { task in
                !terminalStatuses.contains(task.status) ? task.assigneeInstanceId : nil
            })
            agents = allAgents.filter { registration in
                registration.instanceId.map(activeInstances.contains) == true
            }
        } else {
            agents = allAgents
        }
        let dir = Self.resultDirectory(teamName: teamName)
        var agentStatus: [[String: Any]] = []
        for agent in agents {
            let assignedTask = tasks
                .filter { $0.assignee == agent.name && $0.assigneeInstanceId == agent.instanceId }
                .sorted { $0.updatedAt > $1.updatedAt }
                .first
            let path = assignedTask.map { task in
                (dir as NSString).appendingPathComponent("\(task.id).result.json")
            } ?? (dir as NSString).appendingPathComponent("\(agent.name).result.json")
            var row: [String: Any] = [
                "agent_name": agent.name,
                "has_result": FileManager.default.fileExists(atPath: path),
                "task_id": assignedTask?.id as Any? ?? NSNull(),
                "agent_instance_id": agent.instanceId as Any? ?? NSNull(),
            ]
            if let assignedTask {
                row["parallel_telemetry"] = Self.parallelTelemetry(for: assignedTask)
            }
            agentStatus.append(row)
        }
        let completed = agentStatus.filter { $0["has_result"] as? Bool == true }.count
        let total = agents.count
        return [
            "team_name": teamName,
            "agents": agentStatus,
            "completed": completed,
            "total": total,
            // all_done requires at least one agent to be meaningful — empty filter
            // means "no work tracked yet", not "all done".
            "all_done": total > 0 && completed == total,
        ]
    }

    func collectResults(teamName: String) -> [[String: Any]] {
        // One row per task/instance. Name aliases are only a fallback for
        // old result files, never the primary collect key.
        let tasks = listTasks(teamName: teamName, status: nil, assignee: nil,
                              needsAttention: false, priority: nil, staleOnly: false, dependsOn: nil)
        var results: [[String: Any]] = []
        var seen = Set<String>()
        for task in tasks where task.assignee != nil {
            guard let result = readResult(teamName: teamName, taskId: task.id, agentName: task.assignee) else { continue }
            guard let instance = result["agent_instance_id"] as? String else {
                // Legacy fallback is only safe for a task with an unambiguous alias.
                if tasks.filter({ $0.assignee == task.assignee }).count != 1 { continue }
                var enriched = result
                enriched["parallel_telemetry"] = Self.parallelTelemetry(for: task)
                enriched["content_bytes"] = (result["content"] as? String)?.lengthOfBytes(using: .utf8) ?? 0
                enriched["uncommitted_check"] = task.uncommittedCheck?.current(forTaskStatus: task.status)?.dictionary() as Any? ?? NSNull()
                enriched["tool_failures"] = task.toolFailures?.current(forTaskStatus: task.status)?.dictionary as Any? ?? NSNull()
                results.append(enriched)
                continue
            }
            guard instance == task.assigneeInstanceId, seen.insert(task.id).inserted else { continue }
            var enriched = result
            enriched["parallel_telemetry"] = Self.parallelTelemetry(for: task)
            enriched["content_bytes"] = (result["content"] as? String)?.lengthOfBytes(using: .utf8) ?? 0
            enriched["uncommitted_check"] = task.uncommittedCheck?.current(forTaskStatus: task.status)?.dictionary() as Any? ?? NSNull()
            enriched["tool_failures"] = task.toolFailures?.current(forTaskStatus: task.status)?.dictionary as Any? ?? NSNull()
            results.append(enriched)
        }
        return results.sorted { ($0["task_id"] as? String ?? "") < ($1["task_id"] as? String ?? "") }
    }

    func clearResults(teamName: String) {
        try? FileManager.default.removeItem(atPath: Self.resultDirectory(teamName: teamName))
    }

    // MARK: - Task Dictionary (for JSON responses)

    func taskDictionary(_ task: TeamOrchestrator.TeamTask) -> [String: Any] {
        var dict: [String: Any] = [
            "id": task.id,
            "title": task.title,
            "description": task.details as Any? ?? NSNull(),
            "acceptance_criteria": task.acceptanceCriteria,
            "labels": task.labels,
            "estimated_size": task.estimatedSize as Any? ?? NSNull(),
            "status": task.status,
            "priority": task.priority,
            "depends_on": task.dependsOn,
            "parent_task_id": task.parentTaskId as Any? ?? NSNull(),
            "child_task_ids": task.childTaskIds,
            "reassignment_count": task.reassignmentCount,
            "attempt": task.currentAttempt,
            "superseded_by": task.supersededBy as Any? ?? NSNull(),
            "assignee": task.assignee as Any? ?? NSNull(),
            "agent_instance_id": task.assigneeInstanceId as Any? ?? NSNull(),
            "parallel_telemetry": Self.parallelTelemetry(for: task),
            "blocked_reason": task.blockedReason as Any? ?? NSNull(),
            "review_summary": task.reviewSummary as Any? ?? NSNull(),
            "created_by": task.createdBy,
            "request_id": task.request_id as Any? ?? NSNull(),
            "route": task.route as Any? ?? NSNull(),
            "wave_id": task.waveId as Any? ?? NSNull(),
            "result": task.result as Any? ?? NSNull(),
            "result_path": task.resultPath as Any? ?? NSNull(),
            "worktree_policy": task.worktreePolicy as Any? ?? NSNull(),
            "worktree_path": task.worktreePath as Any? ?? NSNull(),
            "worktree_branch": task.worktreeBranch as Any? ?? NSNull(),
            "worktree_parent": task.worktreeParent as Any? ?? NSNull(),
            "worktree_created": task.worktreeCreated as Any? ?? NSNull(),
            "worktree_reused": task.worktreeReused as Any? ?? NSNull(),
            "worktree_init": task.worktreeInit as Any? ?? NSNull(),
            "worktree_finish_mode": task.worktreeFinishMode as Any? ?? NSNull(),
            "worktree_removed": task.worktreeRemoved as Any? ?? NSNull(),
            "uncommitted_check": task.uncommittedCheck?.current(forTaskStatus: task.status)?.dictionary() as Any? ?? NSNull(),
            "tool_failures": task.toolFailures?.current(forTaskStatus: task.status)?.dictionary as Any? ?? NSNull(),
            "created_at": sharedISO8601.string(from: task.createdAt),
            "updated_at": sharedISO8601.string(from: task.updatedAt),
            "needs_attention": Self.taskNeedsAttention(task, threshold: staleTaskThreshold),
            "is_stale": Self.isTaskStale(task, threshold: staleTaskThreshold),
        ]
        if let startedAt = task.startedAt {
            dict["started_at"] = sharedISO8601.string(from: startedAt)
        }
        if let completedAt = task.completedAt {
            dict["completed_at"] = sharedISO8601.string(from: completedAt)
        }
        if let worktreeFinishedAt = task.worktreeFinishedAt {
            dict["worktree_finished_at"] = sharedISO8601.string(from: worktreeFinishedAt)
        }
        if let lastProgressAt = task.lastProgressAt {
            dict["last_progress_at"] = sharedISO8601.string(from: lastProgressAt)
        }
        if let stale = Self.staleAgeSeconds(for: task, threshold: staleTaskThreshold) {
            dict["stale_seconds"] = stale
        } else {
            dict["stale_seconds"] = NSNull()
        }
        return dict
    }

    /// Additive, body-free routing telemetry for machine readers. Values are
    /// identifiers, digests/status strings, and byte counts only; task details,
    /// prompts, reports, and result bodies never enter this object.
    private static func parallelTelemetry(for task: TeamOrchestrator.TeamTask) -> [String: Any] {
        [
            // A stated wave is the real grouping. The parent/self fallback is
            // kept only so tasks written before `waveId` existed still answer
            // this field, but it is a task identity, not a wave — never treat
            // the two as interchangeable when analyzing wave size.
            "wave_id": task.waveId ?? task.parentTaskId ?? task.id,
            "wave_id_stated": task.waveId != nil,
            "task_id": task.id,
            "agent_instance_id": task.assigneeInstanceId as Any? ?? NSNull(),
            "host": NSNull(),
            "checkout": (task.worktreePath ?? task.worktreeBranch) as Any? ?? NSNull(),
            "delivery": task.status == "assigned" || task.status == "in_progress" ? "scheduled" : task.status,
            "synthesis": task.reviewSummary == nil ? "pending" : "available",
        ]
    }

    func messageDictionary(_ message: TeamOrchestrator.TeamMessage) -> [String: Any] {
        var dict: [String: Any] = [
            "id": message.id,
            "from": message.from,
            "type": message.type,
            "content": message.content,
            "timestamp": ISO8601DateFormatter().string(from: message.timestamp),
        ]
        if let to = message.to {
            dict["to"] = to
        }
        return dict
    }

    // MARK: - Inbox (off-main alternative to TeamOrchestrator.inboxItems)

    func inboxItems(teamName: String, agentName: String? = nil, topOnly: Bool = false) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard teamRegistry[teamName] != nil else { return [] }
        let now = Date()
        var items: [[String: Any]] = []

        for task in taskBoards[teamName, default: []] {
            let staleSeconds = Self.staleAgeSeconds(for: task, threshold: staleTaskThreshold)
            let attention: (Int, String)?
            switch task.status {
            case "blocked":
                attention = (1, task.blockedReason ?? "Blocked")
            case "review_ready":
                attention = (2, task.reviewSummary ?? "Ready for review")
            case "failed":
                attention = (3, task.result ?? "Task failed")
            default:
                if let staleSeconds {
                    attention = (4, "Stale for \(staleSeconds)s")
                } else if task.status == "completed" {
                    attention = (5, task.result ?? "Completed")
                } else {
                    attention = nil
                }
            }
            guard let attention else { continue }
            items.append([
                "kind": "task",
                "priority": attention.0,
                "team_name": teamName,
                "task_id": task.id,
                "agent_name": task.assignee as Any? ?? NSNull(),
                "reason": attention.1,
                "age_seconds": Int(now.timeIntervalSince(task.updatedAt)),
                "summary": task.title,
                "task_title": task.title,
                "result": task.result as Any? ?? NSNull(),
                "review_summary": task.reviewSummary as Any? ?? NSNull(),
                "status": task.status,
                "uncommitted_check": task.uncommittedCheck?.current(forTaskStatus: task.status)?.dictionary() as Any? ?? NSNull(),
                "tool_failures": task.toolFailures?.current(forTaskStatus: task.status)?.dictionary as Any? ?? NSNull(),
                "is_stale": staleSeconds != nil,
                "stale_seconds": staleSeconds as Any? ?? NSNull()
            ])
        }

        for message in messages[teamName, default: []] {
            let priority: Int?
            switch message.type {
            case "blocked":
                priority = 1
            case "review_ready":
                priority = 2
            case "error":
                priority = 3
            default:
                // When agentName is provided, include all messages addressed to this agent
                // (e.g. agent-to-agent "note" type messages)
                if let agent = agentName, message.to == agent {
                    priority = 6
                } else {
                    priority = nil
                }
            }
            guard let priority else { continue }
            var item: [String: Any] = [
                "kind": "message",
                "priority": priority,
                "team_name": teamName,
                "task_id": NSNull(),
                "agent_name": message.from,
                "from": message.from,
                "status": message.type,
                "reason": message.content,
                "age_seconds": Int(now.timeIntervalSince(message.timestamp)),
                "summary": String(message.content.prefix(120)),
                "message_type": message.type,
                "message_id": message.id,
            ]
            if let to = message.to { item["to"] = to }
            items.append(item)
        }

        // Watch drift items (Phase 5)
        for drift in watchDrifts[teamName, default: [:]].values {
            let summary = "[watch:\(drift.driftKind)/\(drift.severity)] \(String(drift.finding.prefix(80)))"
            items.append([
                "kind": "watch_drift",
                "priority": 2,
                "team_name": teamName,
                "check_id": drift.checkId,
                "target": drift.target,
                "drift_type": drift.driftKind,
                "severity": drift.severity,
                "finding": drift.finding,
                "spec_clause": drift.specClause,
                "age_seconds": Int(now.timeIntervalSince(drift.timestamp)),
                "summary": summary,
                "timestamp": ISO8601DateFormatter().string(from: drift.timestamp)
            ])
        }

        items.sort {
            let lhsPriority = $0["priority"] as? Int ?? Int.max
            let rhsPriority = $1["priority"] as? Int ?? Int.max
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            let lhsAge = $0["age_seconds"] as? Int ?? .min
            let rhsAge = $1["age_seconds"] as? Int ?? .min
            return lhsAge > rhsAge
        }
        if topOnly, let first = items.first { return [first] }
        return items
    }

    // MARK: - Static Helpers (no instance state needed)

    static func normalizedMessageType(_ type: String) -> String {
        switch type.lowercased() {
        case "note", "progress", "blocked", "review_ready", "error", "report":
            return type.lowercased()
        case "complete":
            return "report"
        default:
            return "note"
        }
    }

    static func normalizedTaskStatus(_ status: String) -> String {
        switch status.lowercased() {
        case "pending":
            return "queued"
        case "done":
            return "completed"
        case "review":
            return "review_ready"
        case "queued", "assigned", "in_progress", "blocked", "review_ready", "completed", "failed", "abandoned":
            return status.lowercased()
        default:
            return status.lowercased()
        }
    }

    static func taskNeedsAttention(_ task: TeamOrchestrator.TeamTask, threshold: TimeInterval) -> Bool {
        ["blocked", "review_ready", "failed"].contains(task.status) || isTaskStale(task, threshold: threshold)
    }

    static func isTaskStale(_ task: TeamOrchestrator.TeamTask, threshold: TimeInterval) -> Bool {
        staleAgeSeconds(for: task, threshold: threshold) != nil
    }

    static func staleAgeSeconds(for task: TeamOrchestrator.TeamTask, threshold: TimeInterval) -> Int? {
        guard !["completed", "failed", "abandoned"].contains(task.status) else { return nil }
        let anchor = task.lastProgressAt ?? task.startedAt ?? task.updatedAt
        let age = Int(Date().timeIntervalSince(anchor))
        return age >= Int(threshold) ? age : nil
    }
}

// MARK: - String extension (avoids dependency on TeamOrchestrator's private extension)

extension String {
    var teamDataNilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
