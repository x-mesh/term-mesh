// Phase C-4: PeerRelaySession — wires a Swift PeerSession (host) to
// a term-mesh-peer-relay binary (Ghostty "shell") via a local Unix socket.
//
// Data flow:
//   [remote host PTY]
//        ↓ PeerSession PtyData
//   [PeerRelaySession]
//        ↓ relay socket type=0x01 (raw bytes)
//   [term-mesh-peer-relay process]  ← Ghostty spawns this as the shell
//        ↓ relay writes to stdout → Ghostty master fd → Ghostty renders
//        ↑ user keystrokes (relay stdin) → type=0x02 → app → PeerSession Input
//        ↑ SIGWINCH (relay) → type=0x03 → app → PeerSession Resize

import Foundation
import Bonsplit
import Darwin
import PeerProto

// ── Frame types (must match relay binary) ───────────────────────────

private let kTypePtyData: UInt8  = 0x01
private let kTypeKeyInput: UInt8 = 0x02
private let kTypeResize: UInt8   = 0x03
/// Relay → app telemetry: the helper's stdout write to the local Ghostty
/// PTY stalled — the one segment of the output chain the app cannot time
/// itself. Payload: stall ms (u64 LE) + helper's cumulative output bytes
/// (u64 LE). Helpers that predate the type simply never send it.
private let kTypeStall: UInt8    = 0x04
private let kTypeGoodbye: UInt8  = 0xFF
private let kTypeAuth: UInt8     = 0xFE
private let kRelayMaxFrameBytes = 1024 * 1024
private let kRelayAuthMaxPayload = 256
private typealias RelayFrame = (type: UInt8, payload: Data)
private typealias TimedRelayFrame = (type: UInt8, payload: Data, readAtNs: UInt64)

/// The relay input reader is deliberately detached from `PeerRelaySession`'s
/// MainActor.  It needs the current connection for every key (a resume-heal
/// can replace it between frames), but must not pay a MainActor hop per key.
/// Replacement and terminal clear still happen on MainActor; this lock makes
/// those identity changes visible as one operation to the input pump.
/// Internal for deterministic `@testable` concurrency tests.
final class PeerRelayCurrentSessionSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var session: PeerSession?
    private var isTerminal = false
    private var shellStartedAtNs: UInt64 = 0

    init(_ session: PeerSession) {
        self.session = session
    }

    func snapshot() -> PeerSession? {
        lock.lock(); defer { lock.unlock() }
        return session
    }

    /// A terminal clear wins over every late reconnect result. Pass false for
    /// `continuesShell` when the host restarted or may have: input typed for
    /// the old shell must not run in a new one.
    @discardableResult
    func replace(_ replacement: PeerSession, continuesShell: Bool = true) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !isTerminal else { return false }
        session = replacement
        if !continuesShell { shellStartedAtNs = DispatchTime.now().uptimeNanoseconds }
        return true
    }

    /// Whether input read at `readAtNs` was typed for the shell that the
    /// current session reaches.
    func reachesShell(ofInputReadAt readAtNs: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return readAtNs >= shellStartedAtNs
    }

    /// The session that takes over from `failed`, or nil when the pane ended
    /// or none came by `deadlineNs`.
    func successor(of failed: PeerSession, by deadlineNs: UInt64) async -> PeerSession? {
        while let current = snapshot() {
            if current !== failed { return current }
            guard DispatchTime.now().uptimeNanoseconds < deadlineNs else { return nil }
            do { try await Task.sleep(nanoseconds: 10_000_000) } catch { return nil }
        }
        return nil
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        isTerminal = true
        session = nil
    }
}

/// Sends a pane's typed input, and keeps what is typed while the pane
/// reconnects instead of dropping it. Used by the one input pump of a pane, in
/// order, so waiting here also holds back everything typed after.
struct PeerRelayInputSender {
    /// A daemon replacement reconnects within about 2 s. Text older than this
    /// would run long after its user stopped expecting it.
    static let holdLimitNs: UInt64 = 5_000_000_000

    let slot: PeerRelayCurrentSessionSlot
    let surfaceID: Data
    /// False for a pane on a shared session, which this slot never replaces.
    let reconnects: Bool
    let holdLimitNs: UInt64
    /// The session whose outage outlasted the limit. The rest of what is typed
    /// during it is dropped too: a line without its beginning is worse than none.
    private var abandoned: PeerSession?

    init(
        slot: PeerRelayCurrentSessionSlot, surfaceID: Data, reconnects: Bool,
        holdLimitNs: UInt64 = Self.holdLimitNs
    ) {
        self.slot = slot
        self.surfaceID = surfaceID
        self.reconnects = reconnects
        self.holdLimitNs = holdLimitNs
    }

    /// Returns when the input was sent. Throws the send's error when it is
    /// dropped. `onFailure` hears of every failed send as it happens.
    mutating func send(
        _ keys: Data, readAtNs: UInt64, on session: PeerSession,
        onFailure: (PeerSession, Error) async -> Void
    ) async throws {
        var session = session
        while true {
            do {
                guard slot.reachesShell(ofInputReadAt: readAtNs) else {
                    throw UnixSocketTransportError.closed
                }
                try await session.sendInput(surfaceID: surfaceID, keys: keys)
                return
            } catch {
                await onFailure(session, error)
                // Only `.closed` proves that nothing was written. After any
                // other error the host may have the input, and sending it
                // again could run a command twice.
                guard reconnects, error as? UnixSocketTransportError == .closed,
                      abandoned !== session,
                      slot.reachesShell(ofInputReadAt: readAtNs)
                else { throw error }
                guard let next = await slot.successor(
                    of: session, by: readAtNs &+ holdLimitNs
                ) else {
                    abandoned = session
                    throw error
                }
                session = next
            }
        }
    }
}

// ── Two-stage handshake result ─────────────────────────────────────

/// Carries an open PeerSession and the surface list from a host. Yielded
/// by `PeerRelaySession.connectAndList` so the caller can show a picker
/// and then either call `PeerRelaySession.attach(_, surface:)` or
/// `cancel()` to release the connection cleanly.
struct PeerRelayConnection: Sendable {
    let hostSockPath: String
    let hostDisplayName: String
    /// The host's advertised app version (`PeerSessionInfo.hostAppVersion`),
    /// carried through for version-visibility logging/UX. Optional so a
    /// future caller that cannot re-derive it from a live handshake (e.g. a
    /// cached/reconstructed connection) can represent "unknown" rather than
    /// a misleading empty string.
    let hostAppVersion: String?
    /// Negotiated during handshake (part of `connect()`, no extra round
    /// trip). Callers gate optional RPCs (e.g. workspace CRUD) on this
    /// rather than assuming every host build supports them.
    let hostCapabilities: PeerCapabilities
    /// Authenticated, validated host CLI directories for this connection.
    let hostCLIBinDirs: [String]
    /// Remote path of the daemon this host names as the owner of sessions
    /// that outlive it (`Hello.session_host_socket`), or empty when the host
    /// owns its own sessions.
    ///
    /// Non-empty means "I am serving you, but I am not what a durable session
    /// should be created on" — the Swift GUI host, whose peer server can
    /// neither create agent surfaces nor publish a project manifest, and
    /// which advertises its term-meshd here instead. A path, not a promise:
    /// it is only advertised while something is listening on it.
    let sessionHostSockPath: String
    /// `PeerSessionInfo.hostInstanceID`; empty from a host that predates it.
    let hostInstanceID: Data
    /// `PeerSessionInfo.hostMachineKey`; empty when the host sent none.
    var hostMachineKey = Data()
    let session: PeerSession
    let transport: UnixSocketTransport
    let surfaces: [Termmesh_Peer_V1_SurfaceInfo]
    /// The host key the host sent in its mesh host-proof challenge, or nil
    /// when it sent none. Trusted as far as the route this connection took.
    var meshHostPeerKey: Data? = nil
    /// When this process saw `meshHostPeerKey`, relative to every other
    /// handshake: a larger value saw its key later.
    var meshHostKeySequence: UInt64 = 0

    func cancel() async {
        try? await session.sendGoodbye(reason: "peer-relay picker cancelled")
        await transport.close()
    }
}

// ── Relay socket wrapper ─────────────────────────────────────────────

/// Wraps a connected relay fd; provides framed reads and writes.
final class RelaySocket: @unchecked Sendable {
    let fd: Int32
    private let writeLock = NSLock()
    private let readLock = NSLock()
    // Guards `isClosed` only; never held during a blocking write, so close()
    // can flip the flag without waiting on an in-flight writeFrame.
    private let closeStateLock = NSLock()
    private var isClosed = false

    init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        close()
    }

    // Blocking send of a single frame (called from background tasks).
    func writeFrame(type: UInt8, payload: Data) throws {
        guard payload.count <= kRelayMaxFrameBytes else {
            throw RelayError.ioError("relay frame too large: \(payload.count)")
        }
        var header = Data(count: 5)
        header[0] = type
        let len = UInt32(payload.count)
        withUnsafeBytes(of: len.littleEndian) { header.replaceSubrange(1..<5, with: $0) }
        writeLock.lock()
        defer { writeLock.unlock() }
        try ensureOpen()
        try writeFull(fd: fd, data: header)
        try writeFull(fd: fd, data: payload)
    }

    // Blocking read of one frame.
    func readFrame() throws -> (type: UInt8, payload: Data) {
        readLock.lock()
        defer { readLock.unlock() }
        try ensureOpen()
        var header = Data(count: 5)
        try readFull(fd: fd, into: &header)
        let type = header[0]
        let len = Int(UInt32(littleEndian: header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self) }))
        guard len <= kRelayMaxFrameBytes else {
            throw RelayError.ioError("relay frame too large: \(len)")
        }
        var payload = Data(count: len)
        if len > 0 {
            try readFull(fd: fd, into: &payload)
        }
        return (type, payload)
    }

    func close() {
        // Flip the closed flag under a lock that is NEVER held during a
        // blocking write, so a stalled peer cannot make close() (and its
        // MainActor caller) block. shutdown() then wakes any in-flight
        // writeFrame or readFrame with an error, so the lock acquisitions
        // below cannot hang. shutdown/close run exactly once.
        closeStateLock.lock()
        let alreadyClosed = isClosed
        isClosed = true
        closeStateLock.unlock()
        guard !alreadyClosed else { return }
        Darwin.shutdown(fd, SHUT_RDWR)
        // The kernel reuses a released fd number at once, for another
        // session's relay socket or a PTY. Release it only while holding both
        // I/O locks, and only after `isClosed` is set, so no read or write
        // can still be inside, or later start on, a number that is no longer ours.
        writeLock.lock()
        readLock.lock()
        Darwin.close(fd)
        readLock.unlock()
        writeLock.unlock()
    }

    private func ensureOpen() throws {
        closeStateLock.lock()
        defer { closeStateLock.unlock() }
        if isClosed { throw RelayError.ioError("relay socket closed") }
    }
}

private func writeFull(fd: Int32, data: Data) throws {
    var sent = 0
    while sent < data.count {
        let n = data.withUnsafeBytes { ptr in
            Darwin.write(fd, ptr.baseAddress! + sent, data.count - sent)
        }
        if n <= 0 {
            if n < 0 && errno == EINTR { continue }  // signal-interrupted; retry
            throw RelayError.ioError("write failed: errno \(errno)")
        }
        sent += n
    }
}

private func readFull(fd: Int32, into data: inout Data) throws {
    var received = 0
    let total = data.count
    while received < total {
        let n = data.withUnsafeMutableBytes { ptr -> Int in
            Darwin.read(fd, ptr.baseAddress! + received, total - received)
        }
        if n <= 0 {
            if n < 0 && errno == EINTR { continue }  // signal-interrupted; retry (EOF n==0 stays fatal)
            throw RelayError.ioError("read EOF or error: errno \(errno)")
        }
        received += n
    }
}

enum RelayError: Error, Sendable {
    case ioError(String)
    case noRelayBinary(String)
    case listenerSetupFailed(String)
    case acceptTimedOut
    case capabilityUnavailable(String)
    case ensureRejected(code: String, stage: String, safeContext: String)
    case surfaceIDMismatch
}

/// Decides when a stall episode earns a production log line.
///
/// The DEBUG `dlog` edges in this file record every episode, but release
/// builds carry none of them — a "pane froze, yet every log is silent"
/// incident is invisible precisely because this path only spoke in DEBUG.
/// One rate-limited `RemoteWorkLog` line per sustained episode closes that
/// gap without letting an output flood turn the log into its own flood.
struct RelayStallLogGate {
    /// Below this an episode is scheduling jitter, not a freeze a person
    /// could notice; it is counted but never logged.
    static let defaultThresholdNanos: UInt64 = 200 * 1_000_000
    /// Minimum spacing between lines, so a stall storm is one line per
    /// interval rather than one per episode.
    static let defaultMinIntervalNanos: UInt64 = 5 * 1_000_000_000

    let thresholdNanos: UInt64
    let minIntervalNanos: UInt64
    private(set) var episodeCount: UInt64 = 0
    private(set) var stalledNanosTotal: UInt64 = 0
    private var lastLoggedAt: UInt64?

    init(
        thresholdNanos: UInt64 = Self.defaultThresholdNanos,
        minIntervalNanos: UInt64 = Self.defaultMinIntervalNanos
    ) {
        self.thresholdNanos = thresholdNanos
        self.minIntervalNanos = minIntervalNanos
    }

    /// Records one finished stall episode; true means the caller should
    /// emit its log line now. Only sustained episodes enter the totals —
    /// call sites time every operation (every key frame, every injection),
    /// so counting sub-threshold ones would report ordinary traffic as
    /// "N stalls". Only emitted lines advance the interval, so a storm of
    /// sustained stalls logs once per interval, not once and never again.
    mutating func recordEpisode(durationNanos: UInt64, now: UInt64) -> Bool {
        guard durationNanos >= thresholdNanos else { return false }
        episodeCount += 1
        stalledNanosTotal += durationNanos
        if let lastLoggedAt, now &- lastLoggedAt < minIntervalNanos { return false }
        lastLoggedAt = now
        return true
    }
}

/// `RelayStallLogGate` behind a lock, for the `@Sendable` closures (the
/// host-side peer input path) that cannot hold the gate as local mutable
/// state the way the relay pump tasks do.
final class RelayStallLogGateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var gate: RelayStallLogGate

    init(gate: RelayStallLogGate = RelayStallLogGate()) {
        self.gate = gate
    }

    func recordEpisode(
        durationNanos: UInt64, now: UInt64
    ) -> (shouldLog: Bool, episodeCount: UInt64, stalledNanosTotal: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        let shouldLog = gate.recordEpisode(durationNanos: durationNanos, now: now)
        return (shouldLog, gate.episodeCount, gate.stalledNanosTotal)
    }
}

/// Where the host→relay pump is, for the logs written when a pane stops
/// working. Without it a pump that never noticed a closed transport could
/// have been parked anywhere. Written by the detached pump and read by the
/// input pump and the MainActor, hence a lock box.
final class RelayPumpStageBox: @unchecked Sendable {
    enum Stage: String {
        case notStarted = "not-started"
        case receiving
        case handling
        case deliveringOutput = "delivering-output"
        case receiveFailed = "receive-failed"
        case reconnecting
        case ended
    }

    private let lock = NSLock()
    private var stage: Stage = .notStarted
    private var detail = ""
    private var bytes = -1
    private var since = DispatchTime.now().uptimeNanoseconds

    /// Called per output chunk, so it formats nothing: `detail` is a literal
    /// or a string the caller already holds, and `bytes` is formatted only in
    /// `describe`.
    func enter(_ stage: Stage, _ detail: String = "", bytes: Int = -1) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        self.stage = stage
        self.detail = detail
        self.bytes = bytes
        since = now
        lock.unlock()
    }

    func describe(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> String {
        lock.lock()
        let stage = self.stage
        let detail = self.detail
        let bytes = self.bytes
        let since = self.since
        lock.unlock()
        var parts: [String] = []
        if !detail.isEmpty { parts.append(detail) }
        if bytes >= 0 { parts.append("\(bytes)B") }
        let label = parts.isEmpty ? stage.rawValue : "\(stage.rawValue)(\(parts.joined(separator: " ")))"
        return "\(label) for \((now &- since) / 1_000_000)ms"
    }

    /// The case name only: a message's payload can be terminal output.
    /// PtyData, the per-chunk case, skips the reflection.
    static func kind(of message: PeerIncomingMessage) -> String {
        if case .ptyData = message { return "ptyData" }
        return Mirror(reflecting: message).children.first?.label ?? String(describing: message)
    }
}

actor RelayFrameByteBudget {
    static let normalLimit = 256 * 1024

    private struct Waiter {
        let id: UUID
        let bytes: Int
        let continuation: CheckedContinuation<UUID, Error>
    }

    private let limit: Int
    private var reservedBytes = 0
    private var reservations: [UUID: Int] = [:]
    private var waiters: [Waiter] = []
    private var stoppedError: Error?
    /// Uptime at the 0→1 waiter edge; nil while writes flow freely.
    private var stallStartedAt: UInt64?
    private var stallLogGate = RelayStallLogGate()
    /// The drained log above is written only when a stall ends, so a stall
    /// that never ends left no trace in a Release build. This reports one
    /// that is still going: first after `ongoingStallFirstLog`, then at
    /// doubling intervals up to `ongoingStallMaxInterval`.
    private let ongoingStallFirstLog: Duration
    private let ongoingStallMaxInterval: Duration
    private let logLabel: String
    private let logOngoingStall: @Sendable (String) -> Void
    private var ongoingStallTask: Task<Void, Never>?

    init(
        limit: Int = normalLimit,
        logLabel: String = "",
        ongoingStallFirstLog: Duration = .seconds(5),
        ongoingStallMaxInterval: Duration = .seconds(300),
        logOngoingStall: @escaping @Sendable (String) -> Void = { RemoteWorkLog.warningOffMain($0) }
    ) {
        self.limit = limit
        self.logLabel = logLabel
        self.ongoingStallFirstLog = ongoingStallFirstLog
        self.ongoingStallMaxInterval = ongoingStallMaxInterval
        self.logOngoingStall = logOngoingStall
    }

    func acquire(bytes: Int) async throws -> UUID {
        precondition(bytes >= 0)
        if let stoppedError {
            throw stoppedError
        }
        let id = UUID()
        if waiters.isEmpty, canReserve(bytes) {
            reserve(id: id, bytes: bytes)
            return id
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let stoppedError {
                    continuation.resume(throwing: stoppedError)
                    return
                }
                if waiters.isEmpty, canReserve(bytes) {
                    reserve(id: id, bytes: bytes)
                    continuation.resume(returning: id)
                    return
                }
                if waiters.isEmpty {
                    let startedAt = DispatchTime.now().uptimeNanoseconds
                    stallStartedAt = startedAt
                    watchOngoingStall(startedAt: startedAt)
                    #if DEBUG
                    dlog("peer.relay.backpressure.stall limit=\(limit) — relay socket write side backed up")
                    #endif
                }
                waiters.append(Waiter(id: id, bytes: bytes, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    func release(_ id: UUID) {
        guard let bytes = reservations.removeValue(forKey: id) else { return }
        reservedBytes -= bytes
        guard stoppedError == nil else { return }
        resumeWaiters()
    }

    func snapshot() -> (reservedBytes: Int, waitingCount: Int) {
        (reservedBytes, waiters.count)
    }

    var isWatchingOngoingStall: Bool { ongoingStallTask != nil }

    private func watchOngoingStall(startedAt: UInt64) {
        ongoingStallTask?.cancel()
        let first = ongoingStallFirstLog
        let cap = ongoingStallMaxInterval
        ongoingStallTask = Task { [weak self] in
            var wait = first
            while !Task.isCancelled {
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled,
                      let self,
                      await self.reportOngoingStall(startedAt: startedAt)
                else { return }
                wait = min(wait * 2, cap)
            }
        }
    }

    /// False once the stall this watch was armed for has ended.
    private func reportOngoingStall(startedAt: UInt64) -> Bool {
        guard stallStartedAt == startedAt else { return false }
        let stalledMs = (DispatchTime.now().uptimeNanoseconds &- startedAt) / 1_000_000
        let label = logLabel.isEmpty ? "" : " \(logLabel)"
        logOngoingStall(
            "Relay output still stalled\(label) — write queue full for \(stalledMs)ms with \(waiters.count) frame(s) waiting; the local pane is not draining, so the pump cannot read the host"
        )
        return true
    }

    private func endOngoingStallWatch() {
        ongoingStallTask?.cancel()
        ongoingStallTask = nil
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
        if waiters.isEmpty {
            stallStartedAt = nil
            endOngoingStallWatch()
        } else {
            resumeWaiters()
        }
    }

    private func canReserve(_ bytes: Int) -> Bool {
        bytes <= limit ? reservedBytes + bytes <= limit : reservedBytes == 0
    }

    private func reserve(id: UUID, bytes: Int) {
        reservations[id] = bytes
        reservedBytes += bytes
    }

    private func resumeWaiters() {
        while let waiter = waiters.first, canReserve(waiter.bytes) {
            waiters.removeFirst()
            reserve(id: waiter.id, bytes: waiter.bytes)
            if waiters.isEmpty, let startedAt = stallStartedAt {
                stallStartedAt = nil
                endOngoingStallWatch()
                let now = DispatchTime.now().uptimeNanoseconds
                if stallLogGate.recordEpisode(durationNanos: now &- startedAt, now: now) {
                    RemoteWorkLog.infoOffMain(
                        "Relay output stalled — write queue full for \((now &- startedAt) / 1_000_000)ms (\(stallLogGate.episodeCount) stalls, \(stallLogGate.stalledNanosTotal / 1_000_000)ms total); output froze briefly"
                    )
                }
                #if DEBUG
                dlog("peer.relay.backpressure.drained")
                #endif
            }
            waiter.continuation.resume(returning: waiter.id)
        }
    }

    func stop(error: Error) {
        guard stoppedError == nil else { return }
        stoppedError = error
        stallStartedAt = nil
        endOngoingStallWatch()
        let pending = waiters
        waiters.removeAll()
        reservations.removeAll()
        reservedBytes = 0
        for waiter in pending {
            waiter.continuation.resume(throwing: error)
        }
    }
}

/// Where a viewer color reset (OSC 110/111) may enter the host's PtyData
/// without landing inside an escape sequence or a UTF-8 character.
struct RelayColorResetPlacement {
    static let reset = Data("\u{1b}]110\u{7}\u{1b}]111\u{7}".utf8)

    // Mirrors the states of Ghostty's parser (ghostty/src/terminal/
    // parse_table.zig) that decide where a sequence ends.
    private enum State {
        case ground
        case escape
        case escapeIntermediate
        case csi
        /// Ends on BEL or ST; bytes 0x80-0xFF are payload.
        case osc
        /// Ends on ST only: BEL and bytes 0x80-0xFF are payload.
        case dcs
        /// Ends on ST or an 8-bit C1 control; BEL is ignored.
        case sosPmApc
        /// ESC inside OSC, DCS, SOS, PM or APC: `\` makes it ST.
        case stringEscape
    }

    private var state = State.ground
    private var utf8Remaining = 0
    /// A fresh writer's first bytes carry the host's pinned colors, so a
    /// reset must follow them, not precede them.
    private var hasOutput = false
    private var pending = false

    /// The reset to write now, or nil when it waits for `afterWriting`.
    mutating func request() -> Data? {
        if hasOutput, isBoundary {
            pending = false
            return Self.reset
        }
        pending = true
        return nil
    }

    /// Advances over a PtyData payload just written. Returns the waiting
    /// reset when the host has sent bytes and the payload ends between
    /// sequences and characters.
    mutating func afterWriting(_ payload: Data) -> Data? {
        payload.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            while index < bytes.count {
                // Every byte below 0x80 except ESC leaves ground with no
                // pending UTF-8 unchanged, and plain ASCII is almost all of a
                // bulk stream; stepping it through advance() per byte cost
                // the app several times the CPU of a native pane.
                if state == .ground, utf8Remaining == 0 {
                    while index < bytes.count, bytes[index] < 0x80, bytes[index] != 0x1B {
                        index += 1
                    }
                    guard index < bytes.count else { break }
                }
                advance(bytes[index])
                index += 1
            }
        }
        if !payload.isEmpty { hasOutput = true }
        guard pending, hasOutput, isBoundary else { return nil }
        pending = false
        return Self.reset
    }

    private var isBoundary: Bool { state == .ground && utf8Remaining == 0 }

    #if DEBUG
    /// The byte-at-a-time walk the fast path in `afterWriting` must match.
    mutating func referenceAdvance(over payload: Data) {
        for byte in payload { advance(byte) }
        if !payload.isEmpty { hasOutput = true }
    }
    #endif

    private mutating func advance(_ byte: UInt8) {
        // CAN and SUB abort any sequence.
        if byte == 0x18 || byte == 0x1A {
            state = .ground
            utf8Remaining = 0
            return
        }
        switch state {
        case .ground:
            // Ghostty decodes UTF-8 here, so a raw 8-bit C1 byte does not
            // start a sequence from ground.
            if byte == 0x1B {
                state = .escape
                utf8Remaining = 0
            } else if utf8Remaining > 0, byte & 0xC0 == 0x80 {
                utf8Remaining -= 1
            } else {
                switch byte {
                case 0xC2...0xDF: utf8Remaining = 1
                case 0xE0...0xEF: utf8Remaining = 2
                case 0xF0...0xF4: utf8Remaining = 3
                default: utf8Remaining = 0
                }
            }
        case .escape:
            switch byte {
            case 0x1B: break
            case 0x80...0x9F: c1(byte)
            case 0x5B: state = .csi
            case 0x5D: state = .osc
            case 0x50: state = .dcs
            case 0x58, 0x5E, 0x5F: state = .sosPmApc
            case 0x20...0x2F: state = .escapeIntermediate
            case 0x30...0x7E: state = .ground
            default: break
            }
        case .escapeIntermediate:
            switch byte {
            case 0x1B: state = .escape
            case 0x80...0x9F: c1(byte)
            case 0x30...0x7E: state = .ground
            default: break
            }
        case .csi:
            switch byte {
            case 0x1B: state = .escape
            case 0x80...0x9F: c1(byte)
            case 0x40...0x7E: state = .ground
            default: break
            }
        case .osc:
            switch byte {
            case 0x07: state = .ground
            case 0x1B: state = .stringEscape
            default: break
            }
        case .dcs:
            if byte == 0x1B { state = .stringEscape }
        case .sosPmApc:
            switch byte {
            case 0x1B: state = .stringEscape
            case 0x80...0x9F: c1(byte)
            default: break
            }
        case .stringEscape:
            if byte == 0x5C {
                state = .ground
            } else {
                // ESC ended the string and starts an escape sequence.
                state = .escape
                advance(byte)
            }
        }
    }

    /// Ghostty's "anywhere" transitions for an 8-bit C1 control.
    private mutating func c1(_ byte: UInt8) {
        switch byte {
        case 0x9B: state = .csi
        case 0x9D: state = .osc
        case 0x90: state = .dcs
        case 0x98, 0x9E, 0x9F: state = .sosPmApc
        default: state = .ground
        }
    }
}

final class RelayFrameWriter: @unchecked Sendable {
    private let writeFrame: @Sendable (UInt8, Data) throws -> Void
    private let queue = DispatchQueue(label: "term-mesh.peer.relay.writer", qos: .userInitiated)
    private let budget: RelayFrameByteBudget
    private let lock = NSLock()
    private var stopped = false
    private let onFailure: @Sendable (Error) -> Void

    init(relay: RelaySocket, logLabel: String = "", onFailure: @escaping @Sendable (Error) -> Void) {
        self.writeFrame = { type, payload in
            try relay.writeFrame(type: type, payload: payload)
        }
        self.onFailure = onFailure
        self.budget = RelayFrameByteBudget(logLabel: logLabel)
    }

    init(
        writeFrame: @escaping @Sendable (UInt8, Data) throws -> Void,
        onFailure: @escaping @Sendable (Error) -> Void,
        budget: RelayFrameByteBudget = RelayFrameByteBudget()
    ) {
        self.writeFrame = writeFrame
        self.onFailure = onFailure
        self.budget = budget
    }

    func enqueue(
        type: UInt8,
        payload: Data,
        onCompletion: (@Sendable (Bool) -> Void)? = nil
    ) async throws {
        let framePayload = payload
        let reservation: UUID
        do {
            reservation = try await budget.acquire(bytes: payload.count + 5)
        } catch {
            onCompletion?(false)
            throw error
        }
        guard !isStopped else {
            await budget.release(reservation)
            onCompletion?(false)
            throw RelayError.ioError("relay writer stopped")
        }

        queue.async {
            defer { Task { await self.budget.release(reservation) } }
            guard !self.isStopped else {
                onCompletion?(false)
                return
            }
            guard self.write(type: type, payload: framePayload) else {
                onCompletion?(false)
                return
            }
            onCompletion?(true)
            if type == kTypePtyData, let reset = self.colorReset.afterWriting(framePayload) {
                self.write(type: kTypePtyData, payload: reset)
            }
        }
    }

    /// Escape and UTF-8 state of the PtyData written so far, and a color
    /// reset waiting for a point where it cannot land inside a sequence.
    /// Touched only on `queue`, so it sees frames in the order they leave.
    private var colorReset = RelayColorResetPlacement()

    /// Writes OSC 110/111 between whole escape sequences and characters of
    /// the host's output: at once when the written stream is at such a point,
    /// otherwise right after the PtyData frame that reaches one. A host
    /// sequence can be split across frames, so a frame boundary alone is not
    /// enough.
    func requestColorReset() {
        queue.async {
            guard !self.isStopped, let reset = self.colorReset.request() else { return }
            self.write(type: kTypePtyData, payload: reset)
        }
    }

    /// PtyData is a byte stream, so a payload over the relay frame cap goes
    /// out as consecutive frames instead of failing the writer: a resume
    /// gate overflow flush is always over the cap, and a fresh-attach
    /// snapshot or scrollback window can be too.
    @discardableResult
    private func write(type: UInt8, payload: Data) -> Bool {
        guard type == kTypePtyData, payload.count > kRelayMaxFrameBytes else {
            return writeOne(type: type, payload: payload)
        }
        var start = payload.startIndex
        while start < payload.endIndex {
            let end = payload.index(start, offsetBy: kRelayMaxFrameBytes, limitedBy: payload.endIndex) ?? payload.endIndex
            guard writeOne(type: type, payload: payload.subdata(in: start..<end)) else { return false }
            start = end
        }
        return true
    }

    private func writeOne(type: UInt8, payload: Data) -> Bool {
        do {
            try writeFrame(type, payload)
            return true
        } catch {
            if markStopped() {
                Task {
                    await self.budget.stop(error: RelayError.ioError("relay writer stopped"))
                }
                onFailure(error)
            }
            return false
        }
    }

    func stop() {
        if markStopped() {
            Task {
                await self.budget.stop(error: RelayError.ioError("relay writer stopped"))
            }
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func markStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return false }
        stopped = true
        return true
    }
}

/// Bounded, payload-free timing from a live peer `PtyData` receipt to the
/// completed write into the local Ghostty relay helper. This is the last
/// app-controlled feed boundary, not a claim about GPU presentation timing.
final class RelayOutputLatencyStats: @unchecked Sendable {
    enum Outcome: String, CaseIterable { case written, cancelled }
    struct Sample {
        let generation: UInt64
        let receiveToFeedNs: UInt64
        let outcome: Outcome
    }

    private let lock = NSLock()
    private let capacity: Int
    private var samples: [Sample] = []
    private var nextIndex = 0
    private var overflowCount: UInt64 = 0
    private var cancelledCount: UInt64 = 0

    init(capacity: Int = 512) {
        precondition(capacity > 0)
        self.capacity = capacity
        samples.reserveCapacity(capacity)
    }

    func record(_ sample: Sample) {
        lock.lock()
        defer { lock.unlock() }
        if sample.outcome == .cancelled { cancelledCount &+= 1 }
        if samples.count < capacity {
            samples.append(sample)
        } else {
            samples[nextIndex] = sample
            overflowCount &+= 1
        }
        nextIndex = (nextIndex + 1) % capacity
    }

    func snapshot() -> [String: Any] {
        lock.lock()
        let generation = samples.map(\.generation).max() ?? 0
        let values = samples.filter { $0.generation == generation && $0.outcome == .written }
            .map(\.receiveToFeedNs).sorted()
        let overflow = overflowCount
        let cancelled = cancelledCount
        let count = samples.count
        lock.unlock()
        func percentile(_ p: Int) -> Double? {
            guard !values.isEmpty else { return nil }
            return Double(values[(values.count * p + 99) / 100 - 1]) / 1_000_000
        }
        var timing: [String: Any] = ["n": values.count]
        if let p50 = percentile(50), let p95 = percentile(95), let max = values.last {
            timing["p50_ms"] = p50
            timing["p95_ms"] = p95
            timing["max_ms"] = Double(max) / 1_000_000
        }
        return [
            "scope": "active_live_ptydata_receive_to_relay_feed",
            "window_capacity": capacity,
            "window_samples": count,
            "session_generation": generation,
            "sample_overflow_count": overflow,
            "cancelled_count": cancelled,
            "receive_to_feed": timing,
        ]
    }
}

/// Lock-boxed count of key-input frames that have entered the helper stream
/// but have not yet been dequeued by the input pump. This observes the
/// existing unbounded `AsyncThrowingStream`; it does not impose a limit.
final class RelayInputBacklogTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var currentFrames: UInt64
    private var highWaterFrames: UInt64

    init(currentFrames: UInt64 = 0, highWaterFrames: UInt64 = 0) {
        precondition(highWaterFrames >= currentFrames)
        self.currentFrames = currentFrames
        self.highWaterFrames = highWaterFrames
    }

    func noteEnqueued() {
        lock.lock()
        // Saturate rather than wrapping: diagnostics must never turn a large
        // backlog into a misleading small one.
        if currentFrames < UInt64.max { currentFrames += 1 }
        highWaterFrames = max(highWaterFrames, currentFrames)
        lock.unlock()
    }

    func noteDequeued() {
        lock.lock()
        // Teardown/cancellation can race a stream callback. Never underflow
        // the observable count if a consumer sees no matching input frame.
        if currentFrames > 0 { currentFrames -= 1 }
        lock.unlock()
    }

    func snapshot() -> (currentFrames: UInt64, highWaterFrames: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (currentFrames, highWaterFrames)
    }
}

private final class RelayFrameReader: @unchecked Sendable {
    private let relay: RelaySocket
    private let queue = DispatchQueue(label: "term-mesh.peer.relay.reader", qos: .userInitiated)
    private let lock = NSLock()
    private var stopped = false
    private let inputBacklog: RelayInputBacklogTracker

    init(relay: RelaySocket, inputBacklog: RelayInputBacklogTracker) {
        self.relay = relay
        self.inputBacklog = inputBacklog
    }

    func frames() -> AsyncThrowingStream<TimedRelayFrame, Error> {
        AsyncThrowingStream { continuation in
            queue.async {
                while !self.isStopped {
                    do {
                        let frame = try self.relay.readFrame()
                        // Local metadata only: never changes the helper wire format.
                        let readAt = frame.type == kTypeKeyInput ? DispatchTime.now().uptimeNanoseconds : 0
                        // Account before yield: a waiting consumer may resume
                        // inside `yield` and dequeue immediately. If the stream
                        // rejects the frame, roll the provisional count back.
                        let isKeyInput = frame.type == kTypeKeyInput
                        if isKeyInput {
                            self.inputBacklog.noteEnqueued()
                        }
                        let yieldResult = continuation.yield((frame.type, frame.payload, readAt))
                        if isKeyInput {
                            switch yieldResult {
                            case .enqueued:
                                break
                            case .dropped, .terminated:
                                self.inputBacklog.noteDequeued()
                            @unknown default:
                                self.inputBacklog.noteDequeued()
                            }
                        }
                    } catch {
                        if self.isStopped {
                            continuation.finish()
                        } else {
                            continuation.finish(throwing: error)
                        }
                        return
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in
                self.stop()
            }
        }
    }

    func stop() {
        lock.lock()
        let shouldStop = !stopped
        stopped = true
        lock.unlock()
        if shouldStop {
            relay.close()
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

/// Track mirror and adopted views even under latestViewer so switching to
/// smallest can use current geometry immediately. Only smallest combines
/// their sizes. Otherwise the host needs each viewer's actual dimensions
/// to follow focus and input, including a zoomed pane.
///
/// Keyed by the host instance as well as the surface: a daemon derives a
/// surface ID from its name, so two hosts can share one. A host that sends no
/// instance ID is not grouped.
final class RelayLocalSurfaceViews: @unchecked Sendable {
    struct Key: Hashable, Sendable {
        let hostInstanceID: Data
        let surfaceID: Data
    }

    static let shared = RelayLocalSurfaceViews()

    private struct Member {
        weak var coalescer: RelayResizeCoalescer?
        var size: (cols: UInt32, rows: UInt32)?
    }

    private let lock = NSLock()
    private var groups: [Key: [ObjectIdentifier: Member]] = [:]

    /// Record a view's own size. Returns the other views of the surface when
    /// the size the group asks for changed, so they can send it too.
    func report(
        _ key: Key, _ coalescer: RelayResizeCoalescer, cols: UInt32, rows: UInt32
    ) -> [RelayResizeCoalescer] {
        lock.lock()
        defer { lock.unlock() }
        let before = Self.minimum(groups[key])
        groups[key, default: [:]][ObjectIdentifier(coalescer)] =
            Member(coalescer: coalescer, size: (cols, rows))
        guard Self.minimum(groups[key]) != before else { return [] }
        return others(in: key, excluding: coalescer)
    }

    /// A view went away. Returns the views left when the group's size grew.
    func leave(_ key: Key, _ coalescer: RelayResizeCoalescer) -> [RelayResizeCoalescer] {
        lock.lock()
        defer { lock.unlock() }
        let before = Self.minimum(groups[key])
        groups[key]?.removeValue(forKey: ObjectIdentifier(coalescer))
        if groups[key]?.isEmpty == true { groups.removeValue(forKey: key) }
        guard let after = Self.minimum(groups[key]), after != before else { return [] }
        return others(in: key, excluding: coalescer)
    }

    /// The size to send for a view that wants `cols`×`rows`: the smallest
    /// across the surface's views on this Mac, per axis.
    func outgoing(_ key: Key, cols: UInt32, rows: UInt32) -> (cols: UInt32, rows: UInt32) {
        lock.lock()
        defer { lock.unlock() }
        guard let group = Self.minimum(groups[key]) else { return (cols, rows) }
        return (min(cols, group.cols), min(rows, group.rows))
    }

    private struct Size: Equatable { let cols: UInt32; let rows: UInt32 }

    private static func minimum(_ group: [ObjectIdentifier: Member]?) -> Size? {
        let sizes = (group ?? [:]).values.compactMap { $0.coalescer == nil ? nil : $0.size }
        guard let cols = sizes.map(\.cols).min(), let rows = sizes.map(\.rows).min() else { return nil }
        return Size(cols: cols, rows: rows)
    }

    private func others(in key: Key, excluding coalescer: RelayResizeCoalescer) -> [RelayResizeCoalescer] {
        (groups[key] ?? [:]).compactMap { id, member in
            id == ObjectIdentifier(coalescer) ? nil : member.coalescer
        }
    }
}

// `internal` (not `private`) so `@testable import` can exercise the P9.2 gap
// heal logic directly — the trailing-debounce/throttle timing is impractical
// to verify through the flaky live workspace-mirror path.
actor RelayResizeCoalescer {
    private enum ResizeReason {
        case helper(pastInitialResize: Bool)
        case focusReassert
        case sessionAdopted
        case sizeRuleChanged
        /// Another view of this surface on this Mac changed size or left.
        case localViewsChanged
    }

    private struct PendingResize {
        let cols: UInt32
        let rows: UInt32
        let reason: ResizeReason
    }

    // `var`, not `let`: a successful R3 resume-heal reconnect (see
    // `PeerRelaySession.performResumeHeal`) hands this actor the new
    // session via `adopt(session:)` so an ordinary resize sent right after
    // a swap still lands on the live connection instead of the retired one.
    private var session: PeerSession
    private let surfaceID: Data
    private let delayNs: UInt64
    /// The coalesced resize waiting to go out. Helper geometry and an explicit
    /// focus reassert are different events: the helper's first observation is
    /// always a passive initial reconcile, while focus regain may explicitly
    /// reclaim authority using the last helper-observed geometry.
    private var pending: PendingResize?
    private var flushTask: Task<Void, Never>?
    private var authorityEligible: Bool
    private var hostKeepsSizeRecord = false
    private var hasObservedInitialResize = false
    private var reassertAfterInitialResize = false
    private var isCancelled = false
    /// Unlike `lastSize`, this is not seeded from attach geometry. Focus regain
    /// may reassert only a size the helper actually observed.
    private var lastHelperObservedSize: (cols: UInt32, rows: UInt32)?
    /// The heal action itself. Owned by `PeerRelaySession`, not this actor:
    /// R3 replaced the old in-place resize nudge with a resume re-attach,
    /// which needs `PeerRelaySession`'s session/transport/seq-tracking state
    /// this actor doesn't (and shouldn't) hold. This actor keeps owning only
    /// the debounce/throttle *timing* — see the class doc comment.
    private let onHeal: @Sendable (String, UInt64) async -> Void
    /// A debounce task belongs to the session generation that observed its
    /// gap. If that session was replaced before the task fires, the heal is
    /// stale and must not start work against the replacement.
    private let generationIsCurrent: @Sendable (UInt64) -> Bool
    private var gapGeneration: UInt64 = 0
    /// Most recent size seen — the baseline for a P9.2 heal nudge.
    private var lastSize: (cols: UInt32, rows: UInt32)?
    /// The single trailing-debounce task for the current gap episode. Started
    /// once per episode and self-reschedules off `lastGapAt`, rather than being
    /// cancelled + recreated on every gap (the hot pump loop drops thousands of
    /// chunks/sec — per-gap Task churn is exactly what this path exists to
    /// survive).
    private var healTask: Task<Void, Never>?
    /// Timestamp of the most recent gap — the trailing debounce fires once this
    /// is `pacing.debounce` in the past (drops have settled).
    private var lastGapAt: Date = .distantPast
    /// Start of the current gap episode (nil = no active drops). Gates the
    /// throttle so a short burst heals only via the trailing debounce.
    private var gapEpisodeStart: Date?
    /// Bounds the throttle so a long CONTINUOUS-drop flood (slow network, no
    /// lull for the trailing debounce to ever fire) still gets periodic
    /// redraws, and backs both paths off while one flood keeps re-lagging.
    private var pacing: RelayGapHealPacing
    private var sizeRuleObserver: RelaySizeRuleObserver?
    /// The size the host was last sent.
    private var lastSent: (cols: UInt32, rows: UInt32)?
    /// The newest size this pane's grid took that the host has not been sent.
    /// When the grid is back at `lastSent`, its rows moved without the host
    /// knowing, so the host gets this size and then the current one, and the
    /// program redraws. Outlives a failed send and a reconnect.
    private var detour: (cols: UInt32, rows: UInt32)?
    private let detourDwellNs: UInt64
    /// The other views of this surface on this Mac; nil when not grouped.
    private let localViewsKey: RelayLocalSurfaceViews.Key?
    private let prefersSmallest: @Sendable () -> Bool
    private let localViews: RelayLocalSurfaceViews

    init(
        session: PeerSession,
        surfaceID: Data,
        initialCols: UInt32,
        initialRows: UInt32,
        authorityEligible: Bool = false,
        delayMs: UInt64 = 24,
        healDebounceMs: UInt64 = 400,
        healMaxWaitSeconds: TimeInterval = 2.0,
        generationIsCurrent: @escaping @Sendable (UInt64) -> Bool = { _ in true },
        detourDwellMs: UInt64 = UInt64(RelayGridSettle.quiet * 1000),
        localViewsKey: RelayLocalSurfaceViews.Key? = nil,
        localViews: RelayLocalSurfaceViews = .shared,
        prefersSmallest: @escaping @Sendable () -> Bool = { PeerFederationSettings.prefersSmallestGrid },
        onHeal: @escaping @Sendable (String, UInt64) async -> Void
    ) {
        self.prefersSmallest = prefersSmallest
        self.localViewsKey = localViewsKey
        self.localViews = localViews
        self.session = session
        self.detourDwellNs = detourDwellMs * 1_000_000
        self.surfaceID = surfaceID
        self.delayNs = delayMs * 1_000_000
        self.authorityEligible = authorityEligible
        self.pacing = RelayGapHealPacing(
            baseDebounce: TimeInterval(healDebounceMs) / 1000.0,
            baseMaxWait: healMaxWaitSeconds
        )
        self.generationIsCurrent = generationIsCurrent
        self.onHeal = onHeal
        // Seed so a gap heal always has a size to nudge, even before the
        // relay's first resize frame reaches `submit` — for some mirror panes
        // that resize lags or never arrives, which silently no-op'd the heal
        // (performGapHeal returned at the `lastSize == nil` guard).
        if initialCols > 0 && initialRows > 0 {
            self.lastSize = (initialCols, initialRows)
        }
        // A nonisolated actor init may not touch stored properties once `self`
        // escapes, so the observer reaches the actor through a box filled last.
        let owner = WeakRef<RelayResizeCoalescer>()
        self.sizeRuleObserver = RelaySizeRuleObserver {
            Task { await owner.value?.resendForSizeRuleChange() }
        }
        owner.value = self
    }

    /// Tell the host about a changed shared-size rule at the size this pane
    /// already has. The host keeps each viewer's rule with its size request,
    /// so nothing reaches it until a Resize does, and the helper only reports
    /// geometry changes. Passive: changing a setting is not the person moving
    /// to this window, so it must not take size authority.
    func resendForSizeRuleChange() {
        guard !isCancelled, pending == nil, let size = lastHelperObservedSize else { return }
        pending = PendingResize(cols: size.cols, rows: size.rows, reason: .sizeRuleChanged)
        scheduleFlushIfNeeded()
    }

    /// Send this view's size again because the group's smallest size changed.
    /// Passive, like a rule change: another view moving is not the person
    /// moving to this one. A queued resize already sends the group's size.
    func resendForLocalViewsChange() {
        guard !isCancelled, pending == nil, let size = lastHelperObservedSize else { return }
        pending = PendingResize(cols: size.cols, rows: size.rows, reason: .localViewsChanged)
        scheduleFlushIfNeeded()
    }

    private func notifyLocalViews(_ views: [RelayResizeCoalescer]) {
        guard prefersSmallest() else { return }
        for view in views {
            Task { await view.resendForLocalViewsChange() }
        }
    }

    /// What goes on the wire for a view that wants `size`.
    private func outgoingSize(_ size: PendingResize, smallest: Bool) -> (cols: UInt32, rows: UInt32) {
        guard smallest, let localViewsKey else { return (size.cols, size.rows) }
        return localViews.outgoing(localViewsKey, cols: size.cols, rows: size.rows)
    }

    /// R3: re-target this actor's normal (non-heal) resize forwarding at a
    /// session that replaced a retired one via a resume-heal reconnect.
    ///
    /// Also re-sends the last helper-observed size, unchanged or not. When the
    /// retired connection was the host pane's last viewer, the host gave the
    /// PTY back to its own pane on detach (`clearRemoteViewerPixelSize`), and
    /// nothing else tells it this viewer's grid again: the attach carries the
    /// host-echoed size, and the helper reports only changes. Without this
    /// resend the host keeps drawing at its own size, and a taller host grid
    /// puts the remote TUI's input box below this pane's last row.
    ///
    /// Against a host that keeps who used the pane last across the reconnect
    /// (`pty.size_record.v1`) the resend is passive: a reconnect is not the
    /// person moving to this window, and a claim let an unattended viewer take
    /// the size from the host pane somebody was typing in every time its
    /// connection came back. A host without it forgot this viewer on detach,
    /// so the focused pane still claims to get its size back.
    ///
    /// A queued resize already carries this geometry to the new session and
    /// keeps its own authority rule (a helper's initial reconcile must stay
    /// passive), so it is left alone. With no observed size there is nothing
    /// truthful to send; the attach-time seed in `lastSize` is the host's
    /// echo, not this pane.
    func adopt(session: PeerSession, hostKeepsSizeRecord: Bool = false) {
        guard !isCancelled else { return }
        self.session = session
        self.hostKeepsSizeRecord = hostKeepsSizeRecord
        guard pending == nil, let size = lastHelperObservedSize else { return }
        pending = PendingResize(
            cols: size.cols, rows: size.rows, reason: .sessionAdopted
        )
        scheduleFlushIfNeeded()
    }

    /// The most recently known remote size, so `performResumeHeal` can
    /// re-attach at the size the pane is actually showing instead of the
    /// (possibly stale) size captured at the original attach.
    func snapshotSize() -> (cols: UInt32, rows: UInt32)? {
        lastSize
    }

    func setAuthorityEligible(_ eligible: Bool) {
        guard !isCancelled else { return }
        let becameEligible = eligible && !authorityEligible
        authorityEligible = eligible
        guard eligible else {
            reassertAfterInitialResize = false
            if case .focusReassert? = pending?.reason {
                pending = nil
                flushTask?.cancel()
                flushTask = nil
            }
            return
        }
        guard becameEligible, let size = lastHelperObservedSize else { return }
        if let pending {
            // Never overwrite a newer helper resize with stale geometry. A
            // post-initial helper resize will claim at flush; an initial one
            // stays passive and is followed by one explicit reassert.
            if case .helper(let pastInitialResize) = pending.reason {
                reassertAfterInitialResize = !pastInitialResize
                return
            }
            // A passive rule/group resend must not swallow a focus change.
            if case .sessionAdopted = pending.reason { return }
        }
        pending = PendingResize(
            cols: size.cols, rows: size.rows, reason: .focusReassert
        )
        scheduleFlushIfNeeded()
    }

    /// Whether the resize about to be written may claim size authority.
    ///
    /// Read here rather than captured in `submit`, and that difference is the
    /// point. A resize is held for `delayNs` before it goes out; focus can
    /// leave the pane in that window (`windowDidResignKey`, a sibling pane
    /// taking focus), and a claim decided beforehand would still be sent. The
    /// host arbitrates PTY size by most recent activity, so that late claim
    /// lands *after* the newly focused pane's own resize and takes the size
    /// back — the remote TUI ends up sized for the pane the person just left.
    /// This actor serialises its state, so the value read at flush is the
    /// eligibility as of the moment the write actually happens.
    private func claimAuthorityNow(_ resize: PendingResize) -> Bool {
        guard authorityEligible else { return false }
        switch resize.reason {
        case .helper(let pastInitialResize):
            return pastInitialResize
        case .focusReassert:
            return true
        case .sessionAdopted:
            return !hostKeepsSizeRecord
        case .sizeRuleChanged, .localViewsChanged:
            return false
        }
    }

    func submit(cols: UInt32, rows: UInt32) {
        guard !isCancelled else { return }
        let size = (cols, rows)
        let pastInitialResize = hasObservedInitialResize
        hasObservedInitialResize = true
        if let lastSent, lastSent != size { detour = size }
        pending = PendingResize(
            cols: cols, rows: rows,
            reason: .helper(pastInitialResize: pastInitialResize)
        )
        // A helper resize supersedes any queued focus reassert. If it is past
        // the initial reconcile it can make the one authoritative claim itself.
        reassertAfterInitialResize = false
        lastSize = size
        lastHelperObservedSize = size
        if let localViewsKey {
            notifyLocalViews(localViews.report(localViewsKey, self, cols: cols, rows: rows))
        }
        scheduleFlushIfNeeded()
    }

    private func scheduleFlushIfNeeded() {
        guard !isCancelled, pending != nil, flushTask == nil else { return }
        let delayNs = self.delayNs
        flushTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            await self.flushPending()
        }
    }

    func flushNow() async {
        guard !isCancelled else { return }
        flushTask?.cancel()
        flushTask = nil
        await flushPending(replayingDetour: false)
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        if let localViewsKey {
            // The views left no longer have to fit this one.
            notifyLocalViews(localViews.leave(localViewsKey, self))
        }
        sizeRuleObserver = nil
        flushTask?.cancel()
        flushTask = nil
        healTask?.cancel()
        healTask = nil
        gapEpisodeStart = nil
        pending = nil
        reassertAfterInitialResize = false
    }

    private func flushPending(replayingDetour: Bool = true) async {
        guard !isCancelled else {
            flushTask = nil
            pending = nil
            return
        }
        guard let size = pending else {
            flushTask = nil
            return
        }
        if replayingDetour, let detour, let lastSent, lastSent == (size.cols, size.rows) {
            await sendDetour(detour, before: size)
            return
        }
        pending = nil
        flushTask = nil
        #if DEBUG
        dlog("peer.relay.resize.send cols=\(size.cols) rows=\(size.rows)")
        #endif
        do {
            let smallest = prefersSmallest()
            let sent = outgoingSize(size, smallest: smallest)
            try await session.sendResize(
                surfaceID: surfaceID,
                cols: sent.cols,
                rows: sent.rows,
                claimAuthority: claimAuthorityNow(size),
                preferSmallestGrid: smallest
            )
            noteSent((size.cols, size.rows))
            scheduleDeferredFocusReassert(after: size)
        } catch {
            NSLog("[peer-relay] resize send failed; retrying latest size once: %@", String(describing: error))
            guard !isCancelled else { return }
            // Preserve a newer resize that arrived while the failed write was
            // suspended. Otherwise retry this size once after a short backoff.
            if pending == nil { pending = size }
            guard flushTask == nil else { return }
            flushTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { return }
                await self?.flushPendingWithoutRetry()
            }
        }
    }

    private func noteSent(_ size: (cols: UInt32, rows: UInt32)) {
        lastSent = size
        if let missed = detour, missed == size { detour = nil }
    }

    /// Sends the size the host missed and leaves `pending` for the flush that
    /// follows once the program had time to see it. A failed send keeps the
    /// detour for the session a reconnect adopts.
    private func sendDetour(_ missed: (cols: UInt32, rows: UInt32), before size: PendingResize) async {
        RemoteWorkLog.infoOffMain(
            "Relay pane took \(missed.cols)x\(missed.rows) and returned to \(size.cols)x\(size.rows) before the host was told; replaying both so its program redraws"
        )
        do {
            let smallest = prefersSmallest()
            let sent = outgoingSize(
                PendingResize(cols: missed.cols, rows: missed.rows, reason: size.reason), smallest: smallest
            )
            try await session.sendResize(
                surfaceID: surfaceID,
                cols: sent.cols,
                rows: sent.rows,
                claimAuthority: claimAuthorityNow(size),
                preferSmallestGrid: smallest
            )
            noteSent(missed)
        } catch {
            NSLog("[peer-relay] resize detour failed: %@", String(describing: error))
            flushTask = Task { [weak self] in await self?.flushPendingWithoutRetry() }
            return
        }
        try? await Task.sleep(nanoseconds: detourDwellNs)
        guard !Task.isCancelled else { return }
        flushTask = nil
        scheduleFlushIfNeeded()
    }

    private func flushPendingWithoutRetry() async {
        guard !isCancelled else {
            flushTask = nil
            pending = nil
            return
        }
        guard let size = pending else {
            flushTask = nil
            return
        }
        pending = nil
        flushTask = nil
        do {
            let smallest = prefersSmallest()
            let sent = outgoingSize(size, smallest: smallest)
            try await session.sendResize(
                surfaceID: surfaceID,
                cols: sent.cols,
                rows: sent.rows,
                claimAuthority: claimAuthorityNow(size),
                preferSmallestGrid: smallest
            )
            noteSent((size.cols, size.rows))
            scheduleDeferredFocusReassert(after: size)
        } catch {
            NSLog("[peer-relay] resize retry failed: %@", String(describing: error))
        }
    }

    private func scheduleDeferredFocusReassert(after resize: PendingResize) {
        guard !isCancelled, authorityEligible, reassertAfterInitialResize,
              case nil = pending,
              case .helper(let pastInitialResize) = resize.reason,
              !pastInitialResize, let size = lastHelperObservedSize
        else { return }
        reassertAfterInitialResize = false
        pending = PendingResize(
            cols: size.cols, rows: size.rows, reason: .focusReassert
        )
        scheduleFlushIfNeeded()
    }

    // ── P9.2 gap heal ────────────────────────────────────────────────
    //
    // A host broadcast-Lag drop (P9.1) leaves the terminal truncated mid-
    // stream — a full-screen TUI stays corrupt until it redraws, and any
    // scrolled-off output in the gap is gone from the live stream for good.
    // R3 (peer-relay-bulk-loss) replaced the original fix — nudging the
    // remote size (shrink 1 col, then restore) to force a SIGWINCH redraw —
    // with an actual resume request: `onHeal` (owned by `PeerRelaySession`)
    // re-attaches the surface with `resume_from_seq` set to the exact point
    // this pane last processed, so the host's replay ring can stream the
    // missing bytes back instead of just prompting a redraw of already-
    // truncated state. This actor still owns the debounce/throttle timing
    // below — only the *action* moved out.
    //
    // Debounced so a burst of thousands of gaps triggers exactly one heal,
    // once output settles (no point healing mid-flood).

    func noteGapForHeal(generation: UInt64 = 0) {
        guard !isCancelled else { return }
        gapGeneration = generation
        let now = Date()
        lastGapAt = now
        pacing.noteGap(at: now)
        if gapEpisodeStart == nil { gapEpisodeStart = now }
        // Throttle path: once an episode has run past `pacing.maxWait`, heal at
        // most once per `pacing.maxWait` even while drops keep streaming. A slow-
        // network flood produces continuous gaps with no lull, so the trailing
        // debounce below never fires until the very end — this guarantees
        // periodic redraws throughout instead of a single (or missed) one.
        if let episodeStart = gapEpisodeStart,
           now.timeIntervalSince(episodeStart) >= pacing.maxWait,
           now.timeIntervalSince(pacing.lastHealAt) >= pacing.maxWait {
            Task { [weak self] in await self?.performGapHeal(reason: "throttle") }
        }
        // Trailing-debounce path: start exactly ONE task per episode; it
        // self-reschedules off `lastGapAt` (updated above) rather than being
        // cancelled + recreated on every gap. Subsequent gaps only touch
        // `lastGapAt`, so no Task allocation scales with the drop rate.
        if healTask == nil {
            healTask = Task { [weak self] in await self?.runTrailingDebounce() }
        }
    }

    private func runTrailingDebounce() async {
        while true {
            let remaining = pacing.debounce - Date().timeIntervalSince(lastGapAt)
            guard remaining > 0 else { break }
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            // Whoever cancelled this task already cleared or replaced
            // `healTask`; clearing it here could orphan a newer one.
            if Task.isCancelled { return }
        }
        // Clear before healing so a gap arriving during the async heal starts a
        // fresh debounce task instead of being dropped.
        healTask = nil
        await performGapHeal(reason: "settle")
        endGapEpisode()
    }

    private func endGapEpisode() {
        gapEpisodeStart = nil
    }

    /// The host repainted the pane with a GridSnapshot, so the gaps seen so
    /// far are already covered; a heal would only reconnect for nothing.
    func noteHostResync() {
        healTask?.cancel()
        healTask = nil
        endGapEpisode()
    }

    private func performGapHeal(reason: String) async {
        guard !isCancelled else { return }
        guard generationIsCurrent(gapGeneration) else {
            endGapEpisode()
            return
        }
        // Update first so the throttle window advances even when there is no
        // size to heal with yet (avoids a tight retry loop before the first
        // resize/attach establishes one).
        pacing.noteHealAttempt(at: Date())
        // A resume re-attach still needs a sane size to send as
        // client_cols/client_rows; a 0-sized pane (e.g. a transient 0-col
        // resize from the relay) isn't worth reconnecting for.
        guard let size = lastSize, size.cols > 0, size.rows > 0 else { return }
        pacing.noteHeal(at: Date())
        #if DEBUG
        dlog("peer.relay.gap.heal reason=\(reason) cols=\(size.cols) rows=\(size.rows)")
        #endif
        await onHeal(reason, gapGeneration)
    }
}

/// Decides when a relay pane's grid takes a new size.
///
/// The program behind a relay pane runs at the host's PTY size and learns a
/// change from SIGWINCH. When a layout pass or a pane slide shrank this grid
/// and grew it back, the terminal moved its rows up, but the program found the
/// size it already had, or was never told, and a program that draws by
/// absolute row (Claude Code) left the screen shifted until the next real
/// resize. So the grid waits until the size has been still for `quiet`, and a
/// size that came back changes nothing. `maxWait` keeps a long window drag
/// moving; the sizes it lets through stay at least `quiet` apart, long enough
/// for the program to see each one.
struct RelayGridSettle {
    static let quiet: TimeInterval = 0.15
    static let maxWait: TimeInterval = 0.3

    private var firstChangeAt: TimeInterval?

    /// How long to wait before the grid takes the size that changed at `now`.
    mutating func noteChange(at now: TimeInterval) -> TimeInterval {
        let first = firstChangeAt ?? now
        firstChangeAt = first
        return max(0, min(now + Self.quiet, first + Self.maxWait) - now)
    }

    mutating func finish() { firstChangeAt = nil }
}

/// Holds one `sharedSizeRuleDidChange` observer and removes it with itself.
final class RelaySizeRuleObserver {
    private let token: NSObjectProtocol

    init(_ onChange: @escaping @Sendable () -> Void) {
        token = NotificationCenter.default.addObserver(
            forName: PeerFederationSettings.sharedSizeRuleDidChange, object: nil, queue: nil
        ) { _ in onChange() }
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}

/// Heal spacing for one pane's gap episodes.
///
/// A heal is a fresh connection plus attach, and during a flood that outruns
/// the link the new session lags again at once, so healing on the base cadence
/// only adds load (one incident: eight heals in sixteen seconds of `find .`).
/// Each heal doubles both the settle quiet period and the throttle interval,
/// up to `2^maxLevel`; a quiet `resetAfter` since the last heal restores the
/// base pace. `resetAfter` always exceeds the longest throttle interval, so a
/// running flood cannot drop back to the base pace mid-flood. The settle heal
/// is never skipped, only delayed, so the pane still repaints once the flood
/// ends.
struct RelayGapHealPacing {
    static let terminalMaxLevel = 3

    let baseDebounce: TimeInterval
    let baseMaxWait: TimeInterval
    let maxLevel: Int
    let resetAfter: TimeInterval
    private(set) var level = 0
    private(set) var lastHealAt: Date = .distantPast

    init(
        baseDebounce: TimeInterval,
        baseMaxWait: TimeInterval,
        maxLevel: Int = RelayGapHealPacing.terminalMaxLevel,
        resetAfter: TimeInterval = 20
    ) {
        self.baseDebounce = baseDebounce
        self.baseMaxWait = baseMaxWait
        self.maxLevel = maxLevel
        self.resetAfter = max(resetAfter, baseMaxWait * Double(1 << maxLevel) * 1.25)
    }

    var debounce: TimeInterval { baseDebounce * scale }
    var maxWait: TimeInterval { baseMaxWait * scale }

    private var scale: Double { Double(1 << level) }

    mutating func noteGap(at now: Date) {
        if now.timeIntervalSince(lastHealAt) >= resetAfter { level = 0 }
    }

    mutating func noteHealAttempt(at now: Date) {
        lastHealAt = now
    }

    mutating func noteHeal(at now: Date) {
        lastHealAt = now
        level = min(level + 1, maxLevel)
    }
}

/// Gap-heal timing for callback-delivery (agent) sessions.
///
/// `RelayResizeCoalescer` owns this exact debounce/throttle contract for
/// relay panes, but it is a relay-only fixture (resize frames, size
/// bookkeeping, authority claims) that callback mode must not create. An
/// agent surface still suffers host broadcast Lag the same way a terminal
/// does, and the replay-ring resume (`performResumeHeal`) is how the
/// dropped NDJSON bytes come back — so the *timing* survives here on its
/// own: one trailing-debounce heal once a burst settles, plus periodic
/// throttle heals while drops stream with no lull (the slow-network case).
/// No size guard: an NDJSON stream has no geometry, and `performResumeHeal`
/// already falls back to the attach-time size for client_cols/client_rows.
actor RelayGapHealScheduler {
    private var pacing: RelayGapHealPacing
    private let onHeal: @Sendable (String, UInt64) async -> Void
    private let generationIsCurrent: @Sendable (UInt64) -> Bool
    private var gapGeneration: UInt64 = 0
    /// The single trailing-debounce task for the current gap episode —
    /// started once per episode and self-rescheduled off `lastGapAt`, the
    /// same no-Task-churn shape as `RelayResizeCoalescer` (the hot pump
    /// drops thousands of chunks/sec).
    private var healTask: Task<Void, Never>?
    private var lastGapAt: Date = .distantPast
    private var gapEpisodeStart: Date?

    init(
        healDebounceMs: UInt64 = 400,
        healMaxWaitSeconds: TimeInterval = 2.0,
        generationIsCurrent: @escaping @Sendable (UInt64) -> Bool = { _ in true },
        onHeal: @escaping @Sendable (String, UInt64) async -> Void
    ) {
        // No backoff here: a callback pane buffers its post-gap stream in a
        // bounded capture until the heal adopts it, so a longer wait both
        // blanks the agent and lets the capture overflow, losing the gap for
        // good.
        self.pacing = RelayGapHealPacing(
            baseDebounce: TimeInterval(healDebounceMs) / 1000.0,
            baseMaxWait: healMaxWaitSeconds,
            maxLevel: 0
        )
        self.generationIsCurrent = generationIsCurrent
        self.onHeal = onHeal
    }

    func noteGap(generation: UInt64 = 0) {
        gapGeneration = generation
        let now = Date()
        lastGapAt = now
        pacing.noteGap(at: now)
        if gapEpisodeStart == nil { gapEpisodeStart = now }
        if let episodeStart = gapEpisodeStart,
           now.timeIntervalSince(episodeStart) >= pacing.maxWait,
           now.timeIntervalSince(pacing.lastHealAt) >= pacing.maxWait {
            Task { [weak self] in await self?.performHeal(reason: "throttle") }
        }
        if healTask == nil {
            healTask = Task { [weak self] in await self?.runTrailingDebounce() }
        }
    }

    func cancel() {
        healTask?.cancel()
        healTask = nil
        gapEpisodeStart = nil
    }

    private func runTrailingDebounce() async {
        while true {
            let remaining = pacing.debounce - Date().timeIntervalSince(lastGapAt)
            guard remaining > 0 else { break }
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            // Whoever cancelled this task already cleared or replaced
            // `healTask`; clearing it here could orphan a newer one.
            if Task.isCancelled { return }
        }
        // Clear before healing so a gap arriving during the async heal
        // starts a fresh debounce instead of being dropped.
        healTask = nil
        await performHeal(reason: "settle")
        gapEpisodeStart = nil
    }

    private func performHeal(reason: String) async {
        guard generationIsCurrent(gapGeneration) else {
            gapEpisodeStart = nil
            return
        }
        pacing.noteHeal(at: Date())
        #if DEBUG
        dlog("peer.relay.gap.heal reason=\(reason) delivery=callback")
        #endif
        await onHeal(reason, gapGeneration)
    }
}

/// Coordinates the exact hand-off between an owned session's live stream and
/// a resume attach. Once a boundary is taken, old-session bytes are held until
/// the attach either commits (the new replay replaces them) or aborts (they are
/// flushed back to the relay in order). It also tracks the last processed wire
/// sequence under the same lock; the hot pump must not pay a MainActor hop.
final class RelayResumeTransitionGate: @unchecked Sendable {
    private final class Buffer {
        var data = Data()

        var count: Int { data.count }

        func append(_ chunk: Data) {
            data.append(chunk)
        }

        func take() -> Data {
            let result = data
            data = Data()
            return result
        }
    }

    struct Transition: Equatable {
        let id: UInt64
        let resumeWireSeq: UInt64
        let generation: UInt64
    }

    enum Route: Equatable {
        case forward(Data)
        case suppress
        /// A chunk read by a retired session after a replacement committed.
        /// It must neither paint nor mutate the replacement's wire position.
        case staleGeneration
        /// The bounded transition buffer filled up. The pump that observed
        /// the overflow owns this combined, ordered flush; the in-flight
        /// attach will see its transition token invalidated and be discarded.
        case overflowFlush(Data)
    }

    private enum Phase {
        case idle
        /// `resumeSeq` is the wire position the transition was anchored at
        /// (`begin`'s side of the Transition token, kept so a later
        /// `begin()` can ADOPT a gap capture instead of re-anchoring).
        /// `isGapCapture` marks a transition the pump opened at gap
        /// detection (callback delivery) rather than one a heal opened.
        case buffering(id: UInt64, resumeSeq: UInt64, isGapCapture: Bool, buffer: Buffer)
        case committed(id: UInt64)
        case draining(id: UInt64, buffer: Buffer)
    }

    private let lock = NSLock()
    private let maxBufferedBytes: Int
    private var wireSeq: UInt64 = 0
    private var nextID: UInt64 = 0
    private var generation: UInt64 = 1
    private var phase: Phase = .idle

    init(maxBufferedBytes: Int = 1_048_576) {
        self.maxBufferedBytes = max(1, maxBufferedBytes)
    }

    func resetWireSeq() {
        lock.lock()
        wireSeq = 0
        lock.unlock()
    }

    @discardableResult
    func resetWireSeq(generation expectedGeneration: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expectedGeneration else { return false }
        wireSeq = 0
        return true
    }

    /// The last processed wire position, without opening a transition.
    /// `begin()` also reports it, but only as the side effect of starting to
    /// buffer — reconnect needs the value alone.
    func currentWireSeq() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return wireSeq
    }

    func currentGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    struct Snapshot: Equatable {
        let generation: UInt64
        let phase: String
        let wireSeq: UInt64
        let bufferedBytes: Int
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let phaseName: String
        let bufferedBytes: Int
        switch phase {
        case .idle:
            phaseName = "idle"
            bufferedBytes = 0
        case .buffering(_, _, let isGapCapture, let buffer):
            phaseName = isGapCapture ? "gap-capture" : "buffering"
            bufferedBytes = buffer.count
        case .committed:
            phaseName = "committed"
            bufferedBytes = 0
        case .draining(_, let buffer):
            phaseName = "draining"
            bufferedBytes = buffer.count
        }
        return Snapshot(
            generation: generation, phase: phaseName, wireSeq: wireSeq,
            bufferedBytes: bufferedBytes
        )
    }

    /// Drop any in-flight transition and restart sequence accounting.
    ///
    /// For the reconnect path, where the session is replaced wholesale after
    /// its transport died. Any buffered old-session bytes are unreachable — the
    /// stream they belonged to is gone — so holding them would only suppress
    /// the new session's output.
    func reset() {
        lock.lock()
        phase = .idle
        wireSeq = 0
        lock.unlock()
    }

    /// Atomically retires one owned-session generation and opens the next.
    ///
    /// The generation check is the commit CAS for both reconnect paths. A
    /// resume-heal or reconnect that completed after another replacement may
    /// close its newly-dialed connection, but it cannot reset the winner's gate
    /// or install itself over the winner. Resetting the phase in the same lock
    /// means the first new-session PtyData can never inherit `.buffering` or
    /// `.committed` from the dead stream.
    func replaceSession(expectedGeneration: UInt64) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expectedGeneration else { return nil }
        generation &+= 1
        if generation == 0 { generation = 1 }
        phase = .idle
        wireSeq = 0
        return generation
    }

    func begin() -> Transition {
        lock.lock()
        defer { lock.unlock() }
        // A gap capture is a transition the pump already opened at the last
        // DELIVERED position, holding everything since. The heal joins it —
        // beginning a fresh one here would discard that buffer and
        // re-anchor past the gap, which is the loss this capture exists to
        // repair. Adopted (flag cleared), it is an ordinary transition from
        // here on: same commit/abort/overflow rules.
        if case .buffering(let id, let resumeSeq, true, let buffer) = phase {
            phase = .buffering(id: id, resumeSeq: resumeSeq, isGapCapture: false, buffer: buffer)
            return Transition(id: id, resumeWireSeq: resumeSeq, generation: generation)
        }
        nextID &+= 1
        phase = .buffering(id: nextID, resumeSeq: wireSeq, isGapCapture: false, buffer: Buffer())
        return Transition(id: nextID, resumeWireSeq: wireSeq, generation: generation)
    }

    /// Generation-checked form for async reconnect work. A stale heal must not
    /// open a transition on the session that already replaced it.
    func begin(generation expectedGeneration: UInt64) -> Transition? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expectedGeneration else { return nil }
        if case .buffering(let id, let resumeSeq, true, let buffer) = phase {
            phase = .buffering(
                id: id, resumeSeq: resumeSeq, isGapCapture: false, buffer: buffer
            )
            return Transition(id: id, resumeWireSeq: resumeSeq, generation: generation)
        }
        nextID &+= 1
        phase = .buffering(
            id: nextID, resumeSeq: wireSeq, isGapCapture: false, buffer: Buffer()
        )
        return Transition(id: nextID, resumeWireSeq: wireSeq, generation: generation)
    }

    /// Callback-delivery gap repair (host broadcast Lag): open a buffering
    /// transition anchored at the CURRENT wire position — the end of the
    /// last chunk actually delivered — BEFORE the gapped chunk is routed.
    /// From here the pump suppresses (buffers) the post-gap stream, so the
    /// heal this gap also schedules can ask the host's replay ring for
    /// everything after the anchor: the dropped bytes AND the buffered
    /// ones, exactly once. If the heal fails instead, its abort flushes the
    /// buffer — the gap stays lost, which is where every path started.
    ///
    /// Only from `.idle`: an open transition already owns the stream, and
    /// its boundary already covers this gap. Relay (terminal) delivery
    /// never calls this — a repainting GridSnapshot makes re-delivery
    /// pointless there, so its heal keeps anchoring past the gap.
    func beginGapCapture() {
        lock.lock()
        defer { lock.unlock() }
        guard case .idle = phase else { return }
        nextID &+= 1
        phase = .buffering(id: nextID, resumeSeq: wireSeq, isGapCapture: true, buffer: Buffer())
    }

    func beginGapCapture(generation expectedGeneration: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expectedGeneration, case .idle = phase else { return }
        nextID &+= 1
        phase = .buffering(id: nextID, resumeSeq: wireSeq, isGapCapture: true, buffer: Buffer())
    }

    /// The pump-opened gap capture still waiting for a heal, if any. A heal
    /// that cannot proceed (connect failure) must abort exactly this
    /// transition, or the capture keeps suppressing a live stream forever.
    func activeGapCapture() -> Transition? {
        lock.lock()
        defer { lock.unlock() }
        guard case .buffering(let id, let resumeSeq, true, _) = phase else { return nil }
        return Transition(id: id, resumeWireSeq: resumeSeq, generation: generation)
    }

    func activeGapCapture(generation expectedGeneration: UInt64) -> Transition? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expectedGeneration,
              case .buffering(let id, let resumeSeq, true, _) = phase
        else { return nil }
        return Transition(id: id, resumeWireSeq: resumeSeq, generation: generation)
    }

    func route(endWireSeq: UInt64, data: Data) -> Route {
        lock.lock()
        defer { lock.unlock() }
        wireSeq = endWireSeq
        switch phase {
        case .idle:
            return .forward(data)
        case .buffering(_, _, _, let buffer):
            guard buffer.count + data.count <= maxBufferedBytes else {
                buffer.append(data)
                phase = .idle
                return .overflowFlush(buffer.take())
            }
            buffer.append(data)
            return .suppress
        case .committed:
            // The replacement attach includes every byte after the boundary.
            // Keep suppressing the old session until the receive loop adopts
            // the replacement, otherwise its final frames duplicate replay.
            return .suppress
        case .draining(_, let buffer):
            // An abort flush is already in progress. Keep later bytes behind
            // that batch so they cannot overtake it at RelayFrameWriter.
            guard buffer.count + data.count <= maxBufferedBytes else {
                // The drain is not keeping up with the pump. Bounded like
                // `.buffering` for the same reason — otherwise a busy stream
                // grows this without limit and the drain loop, which runs
                // until the buffer empties, may never terminate. Hand the
                // combined batch to the pump and stop mediating; ordering
                // still holds because everything buffered goes out ahead of
                // the bytes that triggered the overflow.
                buffer.append(data)
                phase = .idle
                return .overflowFlush(buffer.take())
            }
            buffer.append(data)
            return .suppress
        }
    }

    func route(
        generation expectedGeneration: UInt64,
        endWireSeq: UInt64,
        data: Data
    ) -> Route {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expectedGeneration else { return .staleGeneration }
        wireSeq = endWireSeq
        switch phase {
        case .idle:
            return .forward(data)
        case .buffering(_, _, _, let buffer):
            guard buffer.count + data.count <= maxBufferedBytes else {
                buffer.append(data)
                phase = .idle
                return .overflowFlush(buffer.take())
            }
            buffer.append(data)
            return .suppress
        case .committed:
            return .suppress
        case .draining(_, let buffer):
            guard buffer.count + data.count <= maxBufferedBytes else {
                buffer.append(data)
                phase = .idle
                return .overflowFlush(buffer.take())
            }
            buffer.append(data)
            return .suppress
        }
    }

    func commit(_ transition: Transition) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == transition.generation,
              case .buffering(let id, _, _, _) = phase, id == transition.id
        else { return false }
        phase = .committed(id: id)
        return true
    }

    func adoptCommittedSession() {
        lock.lock()
        if case .committed = phase {
            phase = .idle
            wireSeq = 0
        }
        lock.unlock()
    }

    /// Starts an ordered rollback and returns its first batch. Call
    /// `finishDrain` after enqueueing each batch until it returns nil.
    func abort(_ transition: Transition) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == transition.generation,
              case .buffering(let id, _, _, let buffer) = phase, id == transition.id
        else { return nil }
        phase = .draining(id: id, buffer: buffer)
        return buffer.take()
    }

    func finishDrain(_ transition: Transition) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == transition.generation,
              case .draining(let id, let buffer) = phase, id == transition.id
        else { return nil }
        guard buffer.count > 0 else {
            phase = .idle
            return nil
        }
        return buffer.take()
    }
}

/// tmux-copy-mode-style scrollback browse state, shared between the
/// MainActor (wheel events enter/steer the browse) and the pump task
/// (which must suppress live PtyData while a past window is on screen —
/// otherwise live output paints over the browsed history). Same
/// NSLock-box shape as `RelayResumeTransitionGate`, for the same reason: the pump
/// touches this per chunk and must not pay a MainActor hop.
final class ScrollbackBrowse: @unchecked Sendable {
    /// Where the pane's local view has to move after a chunk is painted.
    enum LocalViewportMove: Equatable {
        /// A host window is on the active screen; show it.
        case bottom
        /// The browse came back down to where it started; show the oldest
        /// local row again.
        case top
    }

    struct ChunkOutcome: Equatable {
        /// The parked follow-up request to send, if any.
        var followUp: UInt32?
        /// False once the live screen (offset 0) is back on display.
        var browsingAfter: Bool
        /// False when the chunk must not reach the screen: the host has no
        /// row older than the local scrollback already holds.
        var paint: Bool
        var viewport: LocalViewportMove?
    }

    /// The local view at its oldest row.
    struct LocalTop: Equatable {
        /// Rows in the local scrollback above the screen.
        var historyRows: UInt32
        /// Rows the local view shows.
        var screenRows: UInt32
    }

    private let lock = NSLock()
    /// Rows above the live bottom currently displayed. nil = live screen.
    private var offset: UInt32?
    /// Local history rows when the browse started. The local scrollback
    /// mirrors the host's last rows in order, so a host window at offset
    /// `base` shows what the local top shows; the browse asks only for
    /// windows above it.
    private var base: UInt32 = 0
    /// The lowest offset whose window holds no local row: the window right
    /// above the local top.
    private var floor: UInt32 = 0
    /// A `base` the host had nothing older than. The wheel at that same
    /// local top is left to the local view instead of asking again.
    private var exhaustedBase: UInt32?
    /// The pending offset-0 request returns to the local top, not the live
    /// bottom.
    private var returningToLocalTop = false
    /// The host said the last rendered window is its oldest history.
    private var atTop = false
    /// One request on the wire at a time; wheel steps meanwhile land in
    /// `pending` and are re-requested when the current chunk arrives.
    private var inFlight = false
    private var pending: UInt32?

    var isBrowsing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return offset != nil
    }

    /// Turn a wheel step into the offset that should be requested now, or
    /// nil when nothing should be sent (mid-flight steps park in
    /// `pending`; upward steps at the top are dropped).
    /// `localTop` is set only when the local view is at its oldest row.
    func requestForWheel(up: Bool, step: UInt32, localTop: LocalTop?) -> UInt32? {
        lock.lock()
        defer { lock.unlock() }
        switch offset {
        case nil:
            // Enter only on an upward step when the local scrollback is
            // already exhausted — downward wheel on the live screen is
            // none of our business. The first window is the one right above
            // the oldest local row.
            guard up, let localTop, exhaustedBase != localTop.historyRows else { return nil }
            base = localTop.historyRows
            floor = localTop.historyRows &+ max(localTop.screenRows, 1)
            returningToLocalTop = false
            return stage(floor)
        case .some(let current):
            if up {
                guard !atTop else { return nil }
                return stage(current &+ step)
            }
            // Downward: back at or below the rows the pane already holds,
            // restore the live screen and hand the wheel back to the local
            // view where the browse started.
            let next = current > step ? current - step : 0
            guard next >= floor else {
                returningToLocalTop = base > 0
                return stage(0)
            }
            return stage(next)
        }
    }

    /// The exit request (offset 0 = the live render). nil when not browsing.
    func requestForExit() -> UInt32? {
        lock.lock()
        defer { lock.unlock() }
        guard offset != nil else { return nil }
        returningToLocalTop = false
        return stage(0)
    }

    /// Must be called with the lock held.
    private func stage(_ wanted: UInt32) -> UInt32? {
        if inFlight {
            pending = wanted
            return nil
        }
        inFlight = true
        return wanted
    }

    /// Record an arrived chunk: what to send next, whether to paint it, and
    /// where the local view has to go.
    func noteChunk(effectiveOffset: UInt32, atTop: Bool) -> ChunkOutcome {
        lock.lock()
        defer { lock.unlock() }
        inFlight = false
        let entering = offset == nil
        if entering, effectiveOffset <= base {
            // The host's history ends at or below the local scrollback's
            // oldest row (offset 0 when neither side has any history):
            // nothing older to show. Leave the screen and the local view
            // alone.
            exhaustedBase = base
            pending = nil
            return ChunkOutcome(followUp: nil, browsingAfter: false, paint: false, viewport: nil)
        }
        self.atTop = atTop
        offset = effectiveOffset == 0 ? nil : effectiveOffset
        var viewport: LocalViewportMove?
        if offset == nil {
            if returningToLocalTop { viewport = .top }
            returningToLocalTop = false
        } else if entering {
            viewport = .bottom
        }
        if let next = pending, next != effectiveOffset {
            pending = nil
            inFlight = true
            return ChunkOutcome(followUp: next, browsingAfter: offset != nil, paint: true, viewport: viewport)
        }
        pending = nil
        return ChunkOutcome(followUp: nil, browsingAfter: offset != nil, paint: true, viewport: viewport)
    }

    /// The host proved itself grid-snapshot-capable (sent a typed
    /// GridSnapshot). Requests to an older host would just be dropped, so
    /// the browse refuses to engage until this flips — the wheel then
    /// stays on the local scrollback, which still holds replayed bytes on
    /// the legacy path.
    private var hostCapable = false

    func markHostCapable() {
        lock.lock()
        hostCapable = true
        // A GridSnapshot replaced the local scrollback, so an earlier
        // "nothing older" answer no longer holds.
        exhaustedBase = nil
        lock.unlock()
    }

    var isHostCapable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return hostCapable
    }

    /// Hard reset (session teardown / reconnect).
    func reset() {
        lock.lock()
        offset = nil
        atTop = false
        inFlight = false
        pending = nil
        base = 0
        floor = 0
        exhaustedBase = nil
        returningToLocalTop = false
        lock.unlock()
    }
}

/// Adopted by `PeerRelaySession`; consumed by the pane's scroll-view
/// wrapper so wheel events can steer a scrollback browse instead of the
/// local (empty-above-the-snapshot) Ghostty scrollback.
@MainActor
protocol PeerScrollbackBrowseHandling: AnyObject {
    /// Returns true when the event was consumed by the browse.
    /// `localTop`: set only when the local view is at its oldest row.
    func handleBrowseWheel(up: Bool, localTop: ScrollbackBrowse.LocalTop?) -> Bool
}

// ── PeerRelaySession ─────────────────────────────────────────────────

/// Byte accounting for a single relay session, for post-hoc diagnosis of a
/// pane that opened but never rendered.
///
/// Nothing in the host→pane chain counted bytes before this, which left the
/// two halves of a blank pane indistinguishable: "the host sent nothing" and
/// "we received bytes and lost them downstream" produced identical logs
/// (namely, none). `peer.relay.gap` cannot cover the first case — it only
/// arms once a first frame establishes `expectedByteSeq`, so a session that
/// receives zero bytes never reports anything at all.
///
/// Lock-guarded and deliberately outside the MainActor annotation below: the
/// counters are written from the pump loop, so an actor hop per chunk would
/// be a real cost. Same shape as `RelayResumeTransitionGate` above.
private final class RelayIOStats: @unchecked Sendable {
    private let lock = NSLock()
    private var received: UInt64 = 0
    private var enqueued: UInt64 = 0
    /// Callback-delivery chunks emitted while `onPtyData` was unset. Kept
    /// out of `enqueued` on purpose: enqueued means "handed to a consumer",
    /// and counting a consumer-less drop there made received≈enqueued read
    /// as healthy on a session that was rendering nothing.
    private var dropped: UInt64 = 0
    private var chunks: UInt64 = 0
    private var sawFirst = false
    private var lastHostByteUptimeNs: UInt64 = 0
    private var lastDeliveredByteUptimeNs: UInt64 = 0

    /// Returns true only for the first chunk, so the caller logs `firstByte`
    /// exactly once without keeping a second flag. No timestamp is kept here:
    /// `dlog` already stamps every line, and holding a `Date` would drag this
    /// type onto the main actor under the project's default isolation.
    func noteReceived(_ count: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        received += UInt64(count)
        chunks += 1
        lastHostByteUptimeNs = DispatchTime.now().uptimeNanoseconds
        guard !sawFirst else { return false }
        sawFirst = true
        return true
    }

    func noteEnqueued(_ count: Int) {
        lock.lock()
        enqueued += UInt64(count)
        lastDeliveredByteUptimeNs = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }

    func noteDropped(_ count: Int) {
        lock.lock()
        dropped += UInt64(count)
        lock.unlock()
    }

    var sawFirstByte: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sawFirst
    }

    func read() -> (
        received: UInt64, enqueued: UInt64, dropped: UInt64, chunks: UInt64,
        lastHostByteUptimeNs: UInt64, lastDeliveredByteUptimeNs: UInt64
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (
            received, enqueued, dropped, chunks,
            lastHostByteUptimeNs, lastDeliveredByteUptimeNs
        )
    }
}

final class RelayTelemetryStore: @unchecked Sendable {
    private struct RemoteTransportSnapshot {
        let eagainCount: UInt64
        let waitNsTotal: UInt64
        let waitNsMax: UInt64
        let timeoutCount: UInt64
    }

    private let lock = NSLock()
    private var remote: Termmesh_Peer_V1_RelaySurfaceTelemetry?
    private var remoteTransport: RemoteTransportSnapshot?
    private var remoteReceivedAtNs: UInt64 = 0
    private var gapCount: UInt64 = 0
    private var gapBytes: UInt64 = 0

    func record(_ sample: Termmesh_Peer_V1_RelayTelemetry, surfaceID: Data) {
        guard let matching = sample.surfaces.first(where: { $0.surfaceID == surfaceID }) else { return }
        lock.lock()
        remote = matching
        remoteTransport = RemoteTransportSnapshot(
            eagainCount: sample.transportEagainCount,
            waitNsTotal: sample.transportWaitNsTotal,
            waitNsMax: sample.transportWaitNsMax,
            timeoutCount: sample.transportTimeoutCount
        )
        remoteReceivedAtNs = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }

    func noteGap(bytes: UInt64) {
        lock.lock()
        gapCount &+= 1
        gapBytes &+= bytes
        lock.unlock()
    }

    func resetRemote() {
        lock.lock()
        remote = nil
        remoteTransport = nil
        remoteReceivedAtNs = 0
        lock.unlock()
    }

    func status() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        var result: [String: Any] = [
            "receiver_gap_count": gapCount,
            "receiver_gap_bytes_total": gapBytes,
            "remote_supported": remote != nil,
        ]
        if let remote, let remoteTransport {
            result["remote_sample_age_ns"] = now &- remoteReceivedAtNs
            result["host_produced_chunks"] = remote.producedChunks
            result["host_produced_bytes"] = remote.producedBytes
            result["host_aggregate_dropped_chunks"] = remote.hostAggregateDroppedChunks
            result["host_aggregate_dropped_bytes"] = remote.hostAggregateDroppedBytes
            result["transport_eagain_count"] = remoteTransport.eagainCount
            result["transport_wait_ns_total"] = remoteTransport.waitNsTotal
            result["transport_wait_ns_max"] = remoteTransport.waitNsMax
            result["transport_timeout_count"] = remoteTransport.timeoutCount
            if remote.inputPath.schemaVersion != 0 {
                func distribution(
                    _ n: UInt64, _ p50: UInt64, _ p95: UInt64, _ p99: UInt64, _ max: UInt64
                ) -> [String: Any] {
                    ["n": n, "p50_ms": Double(p50) / 1_000_000,
                     "p95_ms": Double(p95) / 1_000_000, "p99_ms": Double(p99) / 1_000_000,
                     "max_ms": Double(max) / 1_000_000]
                }
                let inputPath = remote.inputPath
                result["host_input_path"] = [
                    "scope": "next_raw_output_after_input",
                    "completed_count": inputPath.completedCount,
                    "pending_count": inputPath.pendingCount,
                    "expired_count": inputPath.expiredCount,
                    "overflow_count": inputPath.overflowCount,
                    "invalidated_count": inputPath.invalidatedCount,
                    "receive_to_inject": distribution(inputPath.receiveToInjectN, inputPath.receiveToInjectP50Ns, inputPath.receiveToInjectP95Ns, inputPath.receiveToInjectP99Ns, inputPath.receiveToInjectMaxNs),
                    "inject_to_raw_callback": distribution(inputPath.injectToRawCallbackN, inputPath.injectToRawCallbackP50Ns, inputPath.injectToRawCallbackP95Ns, inputPath.injectToRawCallbackP99Ns, inputPath.injectToRawCallbackMaxNs),
                    "raw_callback_to_pty_data_send": distribution(inputPath.rawCallbackToPtyDataSendN, inputPath.rawCallbackToPtyDataSendP50Ns, inputPath.rawCallbackToPtyDataSendP95Ns, inputPath.rawCallbackToPtyDataSendP99Ns, inputPath.rawCallbackToPtyDataSendMaxNs),
                    "receive_to_pty_data_send": distribution(inputPath.receiveToPtyDataSendN, inputPath.receiveToPtyDataSendP50Ns, inputPath.receiveToPtyDataSendP95Ns, inputPath.receiveToPtyDataSendP99Ns, inputPath.receiveToPtyDataSendMaxNs),
                ]
            }
        }
        return result
    }
}

/// Recent helper-input timings. No payloads, per-key logging, tasks, or timers.
/// A fixed ring bounds memory; sorting happens only when diagnostics are read,
/// outside the lock. These are local handoff timings, NOT remote echo latency.
final class RelayInputLatencyStats: @unchecked Sendable {
    enum Outcome: String, CaseIterable {
        case sent, failed, cancelled, noSession = "no_session"
    }

    struct Sample {
        let generation: UInt64
        let queueNs: UInt64
        let sessionAccessNs: UInt64?
        let browseExitNs: UInt64?
        let sendNs: UInt64?
        let totalNs: UInt64
        let outcome: Outcome
    }

    private let lock = NSLock()
    private let capacity: Int
    private var samples: [Sample] = []
    private var nextIndex = 0
    private var counts: [String: UInt64] = [:]

    init(capacity: Int = 512) {
        precondition(capacity > 0)
        self.capacity = capacity
        samples.reserveCapacity(capacity)
    }

    func record(_ sample: Sample) {
        lock.lock()
        defer { lock.unlock() }
        counts[sample.outcome.rawValue, default: 0] += 1
        if samples.count < capacity {
            samples.append(sample)
        } else {
            samples[nextIndex] = sample
        }
        nextIndex = (nextIndex + 1) % capacity
    }

    func snapshot(
        backlog: (currentFrames: UInt64, highWaterFrames: UInt64) = (0, 0)
    ) -> [String: Any] {
        lock.lock()
        let generation = samples.map(\.generation).max() ?? 0
        let recent = samples.filter { $0.generation == generation }
        let totals = counts
        lock.unlock()

        func distribution(_ values: [UInt64]) -> [String: Any] {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return ["n": 0] }
            func percentile(_ p: Int) -> Double {
                // Nearest rank; n=1 has the same p50/p95/p99/max.
                Double(sorted[(sorted.count * p + 99) / 100 - 1]) / 1_000_000
            }
            return ["n": sorted.count, "p50_ms": percentile(50),
                    "p95_ms": percentile(95), "p99_ms": percentile(99),
                    "max_ms": Double(sorted.last!) / 1_000_000]
        }

        return [
            "scope": "relay_helper_local_handoff",
            "backlog": [
                "current_frames": backlog.currentFrames,
                "high_water_frames": backlog.highWaterFrames,
            ],
            "window_capacity": capacity,
            "window_samples": recent.count,
            "session_generation": generation,
            "outcomes_total": Dictionary(uniqueKeysWithValues: Outcome.allCases.map {
                ($0.rawValue, totals[$0.rawValue, default: 0])
            }),
            "queue": distribution(recent.map(\.queueNs)),
            "session_access": distribution(recent.compactMap(\.sessionAccessNs)),
            "browse_exit": distribution(recent.compactMap(\.browseExitNs)),
            "send": distribution(recent.compactMap(\.sendNs)),
            "total": distribution(recent.map(\.totalNs)),
        ]
    }
}

/// Lock-boxed home for the `onPtyData` callback (t14 callback delivery).
/// The pump reads it per chunk from a detached task while the owner
/// (re)assigns it from the main actor — same NSLock-box shape as
/// `RelayIOStats`, for the same reason. The callback is invoked OUTSIDE
/// the lock so a consumer that re-enters (e.g. swaps the callback from
/// inside a delivery) cannot deadlock; the cost is that one chunk already
/// read by the pump may still land on a just-replaced callback, which the
/// swap contract on `onPtyData` documents.
private final class RelayPtyDataSink: @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (Data) -> Void)?

    func set(_ newCallback: (@Sendable (Data) -> Void)?) {
        lock.lock()
        callback = newCallback
        lock.unlock()
    }

    func current() -> (@Sendable (Data) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return callback
    }

    /// Returns false when no callback is set (the chunk was dropped).
    @discardableResult
    func emit(_ data: Data) -> Bool {
        guard let callback = current() else { return false }
        callback(data)
        return true
    }
}

/// Serializes correctness-critical reverse leader RPCs with a resume-heal
/// session swap. A leader request is received on one authenticated peer
/// connection and its response must go back on that exact connection. Closing
/// that connection while the app is still computing the response loses the
/// result and used to make the response send tear down the replacement session.
///
/// Commands may overlap. Once they drain to zero, a waiting heal gets exclusive
/// ownership before a new command batch starts. While a command is still active,
/// new commands join that batch: a hung command already prevents the exact
/// connection from healing, and parking unrelated commands behind that heal
/// would recreate the total control-plane stall this gate exists to avoid.
actor RelayLeaderSessionGate {
    private var activeCommands = 0
    private var healActive = false
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waitingCommands: [Waiter] = []
    private var waitingHeals: [Waiter] = []

    func acquireCommand() async -> Bool {
        guard !Task.isCancelled else { return false }
        if !healActive, waitingHeals.isEmpty || activeCommands > 0 {
            activeCommands += 1
            return true
        }
        let id = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                waitingCommands.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelCommandWaiter(id: id) }
        }
        if acquired, Task.isCancelled {
            releaseCommand()
            return false
        }
        return acquired
    }

    func releaseCommand() {
        precondition(activeCommands > 0)
        activeCommands -= 1
        grantNextIfPossible()
    }

    func acquireHeal() async -> Bool {
        guard !Task.isCancelled else { return false }
        if !healActive, activeCommands == 0 {
            healActive = true
            return true
        }
        // A held `team.events.wait` is an active command; release it now so
        // the heal waits for real work, not for a long-poll window.
        // The interrupt is process-wide: the gate has no link to a team, so
        // every other relay's held waiter is released too. Each pays one
        // `changed: false` answer and one re-poll, which the CLI spaces at
        // least 1 s after the previous long-poll start.
        if activeCommands > 0 {
            TeamEventWakeSignal.shared.interruptAll()
        }
        let id = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                waitingHeals.append(Waiter(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelHealWaiter(id: id) }
        }
        if acquired, Task.isCancelled {
            releaseHeal()
            return false
        }
        return acquired
    }

    func releaseHeal() {
        precondition(healActive)
        healActive = false
        grantNextIfPossible()
    }

    private func grantNextIfPossible() {
        guard activeCommands == 0, !healActive else { return }
        if !waitingHeals.isEmpty {
            healActive = true
            waitingHeals.removeFirst().continuation.resume(returning: true)
            return
        }
        guard !waitingCommands.isEmpty else { return }
        let commands = waitingCommands
        waitingCommands.removeAll(keepingCapacity: true)
        activeCommands = commands.count
        for command in commands { command.continuation.resume(returning: true) }
    }

    private func cancelCommandWaiter(id: UUID) {
        guard let index = waitingCommands.firstIndex(where: { $0.id == id }) else { return }
        waitingCommands.remove(at: index).continuation.resume(returning: false)
    }

    private func cancelHealWaiter(id: UUID) {
        guard let index = waitingHeals.firstIndex(where: { $0.id == id }) else { return }
        waitingHeals.remove(at: index).continuation.resume(returning: false)
        grantNextIfPossible()
    }

    #if DEBUG
    func waitingCountsForTesting() -> (commands: Int, heals: Int) {
        (waitingCommands.count, waitingHeals.count)
    }
    #endif
}

/// The host refused or could not answer a surface call (a transcript or a
/// background log). Carries the host's own wording: only it knows whether the
/// session or file was unreadable, the connection was never attached, or the
/// build cannot serve the call.
struct PeerSurfaceTranscriptFailure: Error {
    let code: String
    let message: String
}

/// Manages the full relay lifetime for one remote-pane window.
/// 1. Creates a listener socket that the relay binary will connect to.
/// 2. Holds a PeerSession to the remote host.
/// 3. After start(), pumps data between host and relay.
@MainActor
final class PeerRelaySession {
    private enum OwnedReconnectAttemptResult {
        case connected
        case failed
        case refreshTransport
        /// The host refused this surface or attached a different one.
        case surfaceRejected
        /// The host restarted and has no surface under this id any more.
        case hostRestartedSurfaceGone
    }

    /// How host→viewer PtyData leaves this session.
    enum PtyDelivery: Sendable {
        /// Classic path: framed bytes to the term-mesh-peer-relay helper
        /// over a local Unix socket; Ghostty renders its stdout.
        case relaySocket
        /// Agent-surface path (t14): no helper, no local socket — each
        /// PtyData chunk is handed to `onPtyData` in arrival order. Input
        /// returns via `sendRemoteKeys`, and the relay-only fixtures
        /// (listener socket, per-session secret, resize coalescer) are
        /// never created.
        case callback
        /// Terminal pane without the helper (F1e): the pane's Ghostty surface
        /// runs in manual IO mode and `manualIO` stands in for the helper's
        /// socket, so every relay-path fixture except the socket, the
        /// listener and the secret exists as it does for `.relaySocket`.
        case manualSurface
    }

    private static let setupReadTimeoutSeconds: TimeInterval = 10
    /// How long after `start()` a session may render nothing before it is
    /// worth a log line. Long enough that a slow shell spawn is not noise,
    /// short enough that the marker lands while the incident is live.
    private static let firstByteWatchdogSeconds: TimeInterval = 3

    /// Byte counters for this session. Private like `RelayResumeTransitionGate`: the
    /// project's default isolation pins an internal type to MainActor, and
    /// these are written from the pump loop. Exposed through `ioSnapshot`.
    private let ioStats = RelayIOStats()
    private let relayTelemetry = RelayTelemetryStore()
    private let inputLatencyStats = RelayInputLatencyStats()
    private let outputLatencyStats = RelayOutputLatencyStats()
    /// Shared by the helper reader and detached input pump. Callback delivery
    /// has no helper reader, so its diagnostic stays at zero.
    private let inputBacklog = RelayInputBacklogTracker()

    /// Counter snapshot for `debugPaneStatus()` — lets a live probe tell
    /// "nothing ever arrived" from "arrived and was lost downstream".
    /// Where this session's transport stands right now, as opposed to
    /// whether it ever started.
    ///
    /// `.live` is the ordinary case AND the not-yet-started case: a session
    /// exists only because an attach succeeded, and a pane still arming its
    /// helper has nothing wrong with its transport. `.reconnecting` means the
    /// owned retry loop has it, or the current transport is closed and the
    /// pump has not started that loop; either can persist indefinitely, so a
    /// reader must put a deadline on it. `.ended` is terminal.
    enum TransportLiveness: String {
        case live
        case reconnecting
        case ended
    }

    struct OutputHealthSnapshot: Equatable {
        let sessionGeneration: UInt64
        let resumeGatePhase: String
        let resumeGateWireSeq: UInt64
        let resumeGateBufferedBytes: Int
        let bytesReceived: UInt64
        let bytesDelivered: UInt64
        let bytesDropped: UInt64
        let chunksReceived: UInt64
        let lastHostByteUptimeNs: UInt64
        let lastDeliveredByteUptimeNs: UInt64
    }

    var outputHealthSnapshot: OutputHealthSnapshot {
        let gate = resumeTransitionGate.snapshot()
        let io = ioStats.read()
        return OutputHealthSnapshot(
            sessionGeneration: gate.generation,
            resumeGatePhase: gate.phase,
            resumeGateWireSeq: gate.wireSeq,
            resumeGateBufferedBytes: gate.bufferedBytes,
            bytesReceived: io.received,
            bytesDelivered: io.enqueued,
            bytesDropped: io.dropped,
            chunksReceived: io.chunks,
            lastHostByteUptimeNs: io.lastHostByteUptimeNs,
            lastDeliveredByteUptimeNs: io.lastDeliveredByteUptimeNs
        )
    }

    /// Deliberately derived, never stored: a stored copy would need writing
    /// on every teardown path (`disconnect` funnels three of them) and the
    /// one that got missed would report a dead pane as live — the exact
    /// mistake this property exists to stop the mirror from making.
    ///
    /// A closed transport is never `.live`: a pane whose pump is wedged never
    /// starts the reconnect loop, and reading only `reconnectInFlight` made
    /// the mirror keep that pane forever. `transport` is the current
    /// session's, so one a heal retired after installing its replacement is
    /// not read here. A nil transport (shared-session panes) reads as open.
    var transportLiveness: TransportLiveness {
        if isTorndown { return .ended }
        if reconnectInFlight { return .reconnecting }
        return transport?.isClosed == true ? .reconnecting : .live
    }

    var ioSnapshot: [String: Any] {
        let c = outputHealthSnapshot
        let reconnect = reconnectCircuit
        return [
            "bytes_received": c.bytesReceived,
            "bytes_enqueued": c.bytesDelivered,
            "bytes_dropped": c.bytesDropped,
            "chunks": c.chunksReceived,
            "saw_first_byte": ioStats.sawFirstByte,
            "session_generation": c.sessionGeneration,
            "resume_gate_phase": c.resumeGatePhase,
            "resume_gate_wire_seq": c.resumeGateWireSeq,
            "resume_gate_buffered_bytes": c.resumeGateBufferedBytes,
            "last_host_byte_uptime_ns": c.lastHostByteUptimeNs,
            "last_delivered_byte_uptime_ns": c.lastDeliveredByteUptimeNs,
            "reconnect_attempts": reconnect.attempts,
            "reconnect_cooldowns": reconnect.cooldowns,
            "reconnect_recoveries": reconnect.recoveries,
            "reconnect_circuit": reconnect.state.rawValue,
            "pump_stage": pumpStage.describe(),
        ]
    }

    var relayTelemetrySnapshot: [String: Any] { relayTelemetry.status() }

    /// Explicit diagnostics only: health polling of ioSnapshot must not sort
    /// latency samples for every pane. No mutation of the measurement window.
    var inputLatencySnapshot: [String: Any] {
        inputLatencyStats.snapshot(backlog: inputBacklog.snapshot())
    }

    var outputLatencySnapshot: [String: Any] { outputLatencyStats.snapshot() }

    /// One-line counter summary for the disconnect / watchdog log lines.
    var ioSummary: String {
        let c = outputHealthSnapshot
        return "generation=\(c.sessionGeneration) gate=\(c.resumeGatePhase) received=\(c.bytesReceived) enqueued=\(c.bytesDelivered) dropped=\(c.bytesDropped) chunks=\(c.chunksReceived) lastHostNs=\(c.lastHostByteUptimeNs) lastDeliveredNs=\(c.lastDeliveredByteUptimeNs)"
    }

    // Path the relay binary should connect to.
    let relaySockPath: String
    // Per-session secret the relay binary must echo before we forward input.
    let relaySecret: String
    // Relay binary location (must exist before calling start()).
    let relayBinaryPath: String
    // Shell-safe command string for Ghostty's command parser. Debug app
    // bundle paths contain spaces ("term-mesh DEV <tag>.app"), and
    // Ghostty treats `command` as a shell command rather than argv.
    var relayLaunchCommand: String { Self.shellQuote(relayBinaryPath) }

    /// Environment for the relay helper. Single source for all three spawn
    /// sites (pane, relay window, workspace-relay window), which previously
    /// each inlined the same two keys — so a third key had to be remembered
    /// in three places or it silently applied to only some panes.
    var relayEnvironment: [String: String] {
        var env = [
            "TERMMESH_PEER_RELAY_SOCKET": relaySockPath,
            "TERMMESH_PEER_RELAY_SECRET": relaySecret,
        ]
        #if DEBUG
        if let readDelay = ProcessInfo.processInfo.environment["TERMMESH_E2E_PEER_RELAY_READ_DELAY_MS"] {
            env["TERMMESH_E2E_PEER_RELAY_READ_DELAY_MS"] = readDelay
        }
        // The helper logs cumulative output and its exit cause with errno,
        // but `rlog` is inert unless this is set (or a marker file was created
        // beforehand) — so that instrumentation was dark exactly when it was
        // needed, after an incident nobody predicted. The helper spans the one
        // process boundary the app cannot see across.
        env["TERMMESH_PEER_RELAY_DEBUG"] = "1"
        #endif
        return env
    }

    /// Mutable only through `retargetOwnedTransport`: a replaced SSH tunnel
    /// listens on a new local path, and a pane that keeps its helper across
    /// the replacement has to dial that path from then on.
    private(set) var hostSockPath: String
    let hostDisplayName: String
    /// Which machine this session reaches, for state that belongs to the
    /// host rather than to one pane (its load, memory, and I/O rates).
    /// `hostSockPath` cannot stand in: for an SSH host it is the local end
    /// of a tunnel, which says nothing about which machine is on the far
    /// side. Set by the caller that owns the lease; nil for sessions opened
    /// without one, which simply record nothing.
    var hostKey: PeerPaneHostKey?
    private let surfaceID: Data
    private let remoteCols: UInt32
    private let remoteRows: UInt32

    /// Which delivery mode this session was built for. Fixed at creation:
    /// the relay-only fixtures either exist for the whole session or never
    /// exist at all, so the mode cannot flip midway.
    let ptyDelivery: PtyDelivery
    /// A terminal pane, as opposed to an agent surface's byte stream.
    var rendersTerminal: Bool { ptyDelivery != .callback }

    /// The manual-IO surface a `.manualSurface` session feeds. Set by the
    /// pane's owner before `start()`.
    var manualIO: RelayManualIO?

    private var listenerFd: Int32 = -1
    private var relaySocket: RelaySocket?
    private var session: PeerSession?
    /// Off-main identity snapshot for the relay key-input hot path.
    private let currentSessionSlot: PeerRelayCurrentSessionSlot
    private var transport: UnixSocketTransport?
    private var pumpTask: Task<Void, Never>?
    nonisolated let pumpStage = RelayPumpStageBox()
    private var isTorndown = false
    /// True only while `reconnectOwnedSession`'s retry loop is running.
    ///
    /// Nothing else could answer "is this transport up RIGHT NOW".
    /// `isTorndown` answers "is it finished", and `PeerPaneSession`'s
    /// `relayStartupState` latches at `.started` on the first successful
    /// start and is never written again — a pane whose transport died an
    /// hour ago still reports `.started`. The workspace mirror has to
    /// distinguish those three states before it decides a pane needs no
    /// respawn, so the reconnect loop records its own presence here.
    private var reconnectInFlight = false
    /// The session whose closed transport a failed key send already started
    /// a wedged-pump check for. Every keystroke into a dead pane fails the
    /// same way; without this latch each one would arm another check.
    private weak var wedgedPumpCheckedSession: PeerSession?
    /// The session whose receive failure the host-to-relay pump has reached.
    /// From there the pump adopts a replacement, runs the owned reconnect, or
    /// ends the relay, so a closed transport on this session is not a wedge.
    private weak var pumpObservedFailureOfSession: PeerSession?
    /// The relay ended because its transport closed and the pump never
    /// reached its receive-failure path. A mirror asks for a reconcile pass
    /// when it sees this, since a fresh attach is what gets a new pump.
    private(set) var endedOnWedgedPump = false
    #if DEBUG
    private var ownedReconnectLoopStarts = 0
    var debugHoldsHostToRelayFailure = false
    #endif
    private var reconnectCircuit = PeerReconnectCircuit()
    // Stored (not just local to `startPumping`) so `performResumeHeal` can
    // read the live remote size and re-target its session after a swap.
    // Relay delivery only; callback mode never creates one.
    private var resizeCoalescer: RelayResizeCoalescer?
    /// Callback-delivery twin of `resizeCoalescer`'s heal timing (see
    /// `RelayGapHealScheduler`). At most one of the two exists per session.
    private var gapHealScheduler: RelayGapHealScheduler?
    private var resizeAuthorityEligible = false
    /// A resume reconnect may not retire the connection carrying an in-flight
    /// reverse leader request. See `RelayLeaderSessionGate`.
    private let leaderSessionGate = RelayLeaderSessionGate()

    // ── Callback (agent) delivery ────────────────────────────────────
    //
    // t14: an agent surface's NDJSON byte stream has no terminal to render
    // into, so the relay helper (a process whose whole job is writing to
    // Ghostty's PTY) is dead weight. `.callback` delivery hands every
    // PtyData chunk to `onPtyData` instead — in arrival order, one chunk
    // at a time, from the pump's detached task (NOT the main actor).
    // Replay bytes from a resume heal and the abort flush ride the exact
    // same path, so the exactly-once contract `RelayResumeTransitionGate`
    // enforces for relay panes holds unchanged here.
    private let ptyDataSink = RelayPtyDataSink()

    /// The callback-delivery consumer. Ownership contract:
    /// - Assign before `start()`; chunks emitted while unset are dropped
    ///   (a DEBUG line records the loss).
    /// - Reassignment (main actor) redirects delivery; at most one chunk
    ///   already read by the pump may still reach the previous callback.
    ///   The recreated-from-scratch reattach path relies on this: the
    ///   owner builds a fresh AgentSession and swaps the callback inside
    ///   `onPtyDeliveryRestart`, which fires strictly before any restarted
    ///   byte is delivered.
    /// - `disconnect()` stops the pump but deliberately leaves the
    ///   callback in place — the owner decides its lifetime via
    ///   `onDisconnect`.
    var onPtyData: (@Sendable (Data) -> Void)? {
        get { ptyDataSink.current() }
        set { ptyDataSink.set(newValue) }
    }

    /// Fired (main actor) when a reconnect/resume attach could NOT resume
    /// at the exact wire position this pane last processed — the host is
    /// about to re-send bytes the consumer has already seen (an un-ringed
    /// host restarts from a fresh snapshot; a ring that no longer reaches
    /// back that far replays from earlier). An NDJSON consumer is not
    /// idempotent, so a callback-delivery owner must swap in a fresh
    /// consumer (via `onPtyData`) inside this hook: it fires strictly
    /// before any byte of the restarted stream is delivered. Terminal
    /// (relay) panes never set it — repainted bytes are harmless there.
    var onPtyDeliveryRestart: (@MainActor () -> Void)?

    /// Host-absolute seq of the first byte this relay delivered, or nil when
    /// the host had no replay ring (its seqs cannot be compared). A consumer
    /// that is dropped at the first restart sees one contiguous stream from
    /// here, so its byte count maps onto the host's seq space.
    let originHostSeq: UInt64?
    /// The first attach asked for the whole replay ring, so `originHostSeq`
    /// can sit further back than the daemon's fresh-attach tail.
    let originReplaysWholeRing: Bool
    /// The host process `originHostSeq` counts in (`AttachResult.
    /// process_instance_id`), or empty when the host did not say. Fixed with
    /// `originHostSeq`: a later reconnect to another process does not move the
    /// seq space a consumer's byte count is measured from.
    let originProcessInstanceID: Data
    /// Wire bytes at the start of the first attach that repeat what the
    /// surface wrote before it (`AttachResult.replay_end_seq` minus
    /// `initial_seq`). An agent viewer applies them as history. 0 when the
    /// host did not say.
    let originReplayHistoryBytes: UInt64

    func setResizeAuthorityEligible(_ eligible: Bool) {
        resizeAuthorityEligible = eligible
        Task { await resizeCoalescer?.setAuthorityEligible(eligible) }
    }

    // ── R3 resume heal (peer-relay-bulk-loss) ─────────────────────────
    //
    // Absolute host seq (`PtyChunk.seq` space) that this attach's wire
    // byte_seq == 0 maps to — see `PeerServer.swift`'s wire↔host seq
    // mapping doc for the full contract. Together with
    // `resumeTransitionGate`'s wire position
    // this is everything `performResumeHeal` needs to compute
    // `resume_from_seq = attachInitialSeq + <last processed wire seq>`.
    // Updated on the initial attach and on every successful resume
    // re-attach (the new attach's own wire byte_seq resets to 0).
    private var attachInitialSeq: UInt64
    // Whether the live host advertised `replay.ring.v1` at the last
    // (re)attach. An older host neither reads nor honors
    // `resume_from_seq`, so this client gates it explicitly rather than
    // relying on the host silently ignoring an unrecognized field.
    private var hostSupportsReplayRing: Bool
    // Whether the host advertised `overflow.resync.v1` on a session this pane
    // owns (whose handshake took `grid.snapshot.v1`): only then does the host
    // repaint its own overflow and close when it cannot.
    private let hostResyncsOnOverflow: Bool
    /// When the current session was adopted. A session that survived
    /// `reconnectRecoverySurvivalSeconds` before failing recovers the
    /// circuit; one dropped sooner keeps backing off.
    private var sessionAdoptedAtUptime = ProcessInfo.processInfo.systemUptime
    private let resumeTransitionGate = RelayResumeTransitionGate()
    /// Scrollback browse state (tmux copy-mode model). Shared with the
    /// pump task, hence a lock box rather than MainActor state.
    private let scrollbackBrowse = ScrollbackBrowse()
    /// Runs a Ghostty scroll binding on the pane that shows this session.
    var localViewportAction: ((String) -> Void)?

    // Guards against piling up concurrent reconnect attempts if the
    // debounce and throttle heal paths both fire before the first one
    // finishes.
    private var resumeInFlight = false
    private var relayFrameWriter: RelayFrameWriter?

    // ── Session ownership (P1 narrow session sharing) ────────────────
    //
    // ownsSession == true is the classic path: this instance opened its
    // own transport + PeerSession + handshake and tears them all down on
    // disconnect. ownsSession == false is the shared path: the pane
    // reuses the workspace's already-authenticated subscription session,
    // so teardown must only close the local relay socket + deregister
    // this surface from the demux — never stop the shared session's
    // heartbeat, send it a Goodbye, or close its transport (that would
    // kill every sibling pane).
    private let ownsSession: Bool
    // Shared path only: host→relay PtyData for THIS surface arrives here
    // (already de-multiplexed by surface_id) instead of via
    // `session.receiveNextMessage()`. nil on the owned-session path.
    private let ptyStream: AsyncStream<PeerPtyChunk>?
    // Shared path only: deregister this surface from the demux so its
    // stream finishes and the host→relay pump loop exits. nil otherwise.
    private let onSharedDetach: (@Sendable () async -> Void)?

    var onError: (@MainActor (Error) -> Void)?
    var onDisconnect: (@MainActor () -> Void)?
    /// Host-confirmed terminal status for this exact attached surface. Fired
    /// after its final output chunk and before the ordinary disconnect hook.
    var onSurfaceExited: (@MainActor (
        _ exitCode: Int32,
        _ signal: Int32,
        _ reason: String
    ) async -> Void)?
    /// A program in the pane asked to open a link. The text is untrusted.
    var onOpenURL: (@MainActor (_ url: String) -> Void)?
    var onReconnecting: (@MainActor (_ attempt: Int) -> Void)?
    var onReconnected: (@MainActor () -> Void)?
    /// The agent CLI ("claude", "codex") the host reports in this surface's
    /// terminal foreground, nil once it is gone. Called on change only. A
    /// host that predates `HostStats.surface_agents` reports none.
    var onRemoteAgentCLI: (@MainActor (_ cli: String?) -> Void)?
    private var reportedRemoteAgentCLI: String?
    private var hasReportedRemoteAgentCLI = false

    private func noteRemoteAgentCLI(_ cli: String?) {
        guard !hasReportedRemoteAgentCLI || reportedRemoteAgentCLI != cli else { return }
        hasReportedRemoteAgentCLI = true
        reportedRemoteAgentCLI = cli
        onRemoteAgentCLI?(cli)
    }
    /// Pooled SSH recovery hook installed by `PeerPaneSession`. The relay
    /// carries the generation it originally attached through so sibling panes
    /// coalesce one half-alive tunnel reset instead of restarting each other.
    private var ownedTransportGeneration: UInt64 = 0
    // Different leases can have the same recovery generation and socket path.
    private var ownedTransportRevision: UInt64 = 0
    private var ownedTransportRecovery: ((UInt64) async -> UInt64)?
    /// False once Disconnect Host retires the lease behind this pane. The old
    /// local socket path remains on the session for diagnostics, but nothing
    /// will ever listen there again.
    private var ownedTransportMayReconnect: (() -> Bool)?
    /// Set when the host transport behind this pane is being retired on
    /// purpose (Reconnect Host, or a dead tunnel replaced after wake) and a
    /// replacement is expected. Ending the pump there sends the relay helper
    /// a Goodbye, and the helper is the Ghostty pane's shell — so the pane,
    /// and the scrollback it holds, died with the tunnel and had to be
    /// respawned. With this set the owned reconnect loop parks instead and
    /// resumes once `retargetOwnedTransport` names the replacement.
    private var awaitingTransportReplacement = false
    /// The parked reconnect loop. Resumed exactly once, by
    /// `resumeTransportReplacementWaiter`, from retarget or teardown — a pane
    /// closed while parked must still release its helper.
    private var transportReplacementWaiter: CheckedContinuation<Void, Never>?
    var onAwaitingTransportReplacement: (@MainActor () -> Void)?
    /// Set by a retarget until the next attach settles. Only that first
    /// attach treats a refused surface as final.
    private var firstAttachAfterRetargetPending = false
    /// The relay ended because the replacement transport refused this
    /// surface. The pane's banner names the cause, and its Reconnect skips
    /// the transport refresh: the refusal already proved the tunnel is up.
    private(set) var retargetedSurfaceWasRejected = false
    /// Which life of the host's PTY owner this pane's shell belongs to
    /// (`Hello.host_instance_id`). Empty when the host did not say.
    private(set) var hostInstanceID: Data
    /// The owning machine's key from this pane's latest handshake, or empty
    /// when the host sent none. Feeds `TerminalPanel.paneOriginFacts`.
    private(set) var hostMachineKey: Data
    private(set) var portsControlNonce: Data?
    var onPortsControlNonceChanged: (@MainActor (Data?) -> Void)?
    /// The owned reconnect found a restarted host with no surface under this
    /// pane's id: the shell ended with the old host process.
    private(set) var hostRestartEndedSurface = false
    /// The transport answered and the host refused this pane's surface:
    /// another attempt or a fresh transport cannot bring it back.
    var hostNoLongerOffersSurface: Bool {
        retargetedSurfaceWasRejected || hostRestartEndedSurface
    }

    func configureOwnedTransportRecovery(
        generation: UInt64,
        mayReconnect: @escaping () -> Bool,
        handler: @escaping (UInt64) async -> UInt64
    ) {
        ownedTransportGeneration = generation
        ownedTransportMayReconnect = mayReconnect
        ownedTransportRecovery = handler
    }

    /// Keep this pane alive across a deliberate host-transport replacement.
    /// Terminal panes only: their surface (and the helper, when there is one)
    /// is what is worth keeping, and callback (agent) panes rebuild through
    /// their own reattach path.
    func awaitTransportReplacement() {
        guard Self.mayAwaitTransportReplacement(
            ownsSession: ownsSession, rendersTerminal: rendersTerminal, isTorndown: isTorndown
        ) else { return }
        awaitingTransportReplacement = true
    }

    nonisolated static func mayAwaitTransportReplacement(
        ownsSession: Bool,
        rendersTerminal: Bool,
        isTorndown: Bool
    ) -> Bool {
        ownsSession && rendersTerminal && !isTorndown
    }

    /// Stop waiting for a replacement that is not coming. The parked loop
    /// then ends the pane the way a retired lease always did, which hands it
    /// the ordinary disconnected banner and its Reconnect.
    func abandonTransportReplacement() {
        guard awaitingTransportReplacement else { return }
        awaitingTransportReplacement = false
        resumeTransportReplacementWaiter()
    }

    var isAwaitingTransportReplacement: Bool { awaitingTransportReplacement }

    /// Point this pane at the transport that replaced the one it attached
    /// through. False when nothing is left to move — the relay already ended,
    /// so only a respawn brings the pane back.
    @discardableResult
    func retargetOwnedTransport(
        hostSockPath: String,
        hostKey: PeerPaneHostKey,
        generation: UInt64,
        mayReconnect: @escaping () -> Bool,
        handler: @escaping (UInt64) async -> UInt64
    ) -> Bool {
        guard ownsSession, !isTorndown else { return false }
        ownedTransportRevision &+= 1
        self.hostSockPath = hostSockPath
        self.hostKey = hostKey
        configureOwnedTransportRecovery(
            generation: generation, mayReconnect: mayReconnect, handler: handler
        )
        awaitingTransportReplacement = false
        firstAttachAfterRetargetPending = true
        // Failures against the retired tunnel say nothing about the new one.
        // Left counted, a loop that burned its attempts while the host was
        // asleep would open the circuit on its first try at the replacement.
        reconnectCircuit.recordRecovery()
        RemoteWorkLog.infoOffMain(
            "Peer transport retarget host=\(hostKey) surface=\(surfaceID.base64EncodedString().prefix(12)) parked=\(transportReplacementWaiter != nil) transportGen=\(generation)"
        )
        if transportReplacementWaiter != nil {
            resumeTransportReplacementWaiter()
        } else if let transport {
            // The retired tunnel's EOF has not reached the pump yet. Closing
            // the transport now sends it into the reconnect loop, which dials
            // the replacement, instead of leaving it on a dead socket until
            // the heartbeat gives up.
            Task { await transport.close() }
        }
        return true
    }

    enum OwnedReconnectStep: Equatable {
        case proceed
        case park
        case stop
    }

    /// `shouldReconnectOwnedSession`, plus the one case that must neither
    /// proceed nor stop: the lease is retired but a replacement is expected.
    nonisolated static func ownedReconnectStep(
        ownsSession: Bool,
        isTorndown: Bool,
        isCurrentSession: Bool,
        hostLeaseIsActive: Bool,
        awaitingTransportReplacement: Bool
    ) -> OwnedReconnectStep {
        if shouldReconnectOwnedSession(
            ownsSession: ownsSession,
            isTorndown: isTorndown,
            isCurrentSession: isCurrentSession,
            hostLeaseIsActive: hostLeaseIsActive
        ) {
            return .proceed
        }
        if ownsSession, !isTorndown, isCurrentSession, !hostLeaseIsActive,
           awaitingTransportReplacement {
            return .park
        }
        return .stop
    }

    /// The reconnect loop's eligibility check at each suspension boundary.
    /// Parks for as long as a replacement is awaited, then re-judges: a
    /// retarget makes the lease active again, a teardown ends it.
    private func ownedReconnectMayProceed(afterLosing failedSession: PeerSession) async -> Bool {
        while true {
            switch Self.ownedReconnectStep(
                ownsSession: ownsSession,
                isTorndown: isTorndown,
                isCurrentSession: session === failedSession,
                hostLeaseIsActive: ownedTransportMayReconnect?() ?? true,
                awaitingTransportReplacement: awaitingTransportReplacement
            ) {
            case .proceed: return true
            case .stop: return false
            case .park: await parkUntilTransportReplaced()
            }
        }
    }

    private func parkUntilTransportReplaced() async {
        RemoteWorkLog.infoOffMain(
            "Peer reconnect parked host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) — waiting for the replacement host transport"
        )
        onAwaitingTransportReplacement?()
        await withCheckedContinuation { continuation in
            guard awaitingTransportReplacement, !isTorndown else {
                continuation.resume()
                return
            }
            // Only the pump's reconnect loop parks, and a pane has one pump,
            // so there is never a waiter here already. Overwriting one would
            // leak its continuation, so it is resumed first; two loops would
            // still not be supported — each would wake the other.
            transportReplacementWaiter?.resume()
            transportReplacementWaiter = continuation
        }
    }

    private func resumeTransportReplacementWaiter() {
        let waiter = transportReplacementWaiter
        transportReplacementWaiter = nil
        waiter?.resume()
    }

    func refreshOwnedTransportForReconnect(reason: String) async {
        guard ownsSession, let ownedTransportRecovery else { return }
        let hostLabel = hostKey?.description ?? hostDisplayName
        let surfaceLabel = surfaceID.base64EncodedString().prefix(12)
        let sessionGeneration = resumeTransitionGate.currentGeneration()
        let transportGeneration = ownedTransportGeneration
        RemoteWorkLog.infoOffMain(
            "Peer transport refresh start host=\(hostLabel) surface=\(surfaceLabel) sessionGen=\(sessionGeneration) transportGen=\(transportGeneration) reason=\(reason)"
        )
        PeerFederationSettings.logInputLatencyLifecycle(
            "event=pane_refresh_start host=\(hostLabel) surface=\(surfaceLabel) session_gen=\(sessionGeneration) transport_gen=\(transportGeneration) reason=\(reason)"
        )
        ownedTransportGeneration = await ownedTransportRecovery(ownedTransportGeneration)
        RemoteWorkLog.infoOffMain(
            "Peer transport refresh end host=\(hostLabel) surface=\(surfaceLabel) sessionGen=\(resumeTransitionGate.currentGeneration()) transportGen=\(ownedTransportGeneration) reason=\(reason)"
        )
        PeerFederationSettings.logInputLatencyLifecycle(
            "event=pane_refresh_end host=\(hostLabel) surface=\(surfaceLabel) session_gen=\(resumeTransitionGate.currentGeneration()) transport_gen=\(ownedTransportGeneration) reason=\(reason)"
        )
    }

    /// How many resume-heals this pane has performed. A pane that dies
    /// mid-flood dies *after* a run of these, and the count is the only
    /// thing that says whether the session it lost was the original or the
    /// Nth replacement.
    private var resumeHealCount = 0

    /// Short stable identity for a `PeerSession` instance.
    ///
    /// Every resume-heal swaps one session for another, so "the receive
    /// failed" is ambiguous without saying *which* session failed: the
    /// retiring one (expected — that IS the swap) or the just-adopted
    /// replacement (a real fault). Object identity is the only thing that
    /// distinguishes them.
    /// `nonisolated`: the pump that needs it runs detached, off the main
    /// actor, and object identity needs no isolation to read.
    private nonisolated static func sessionTag(_ session: PeerSession) -> String {
        let bits = UInt(bitPattern: ObjectIdentifier(session).hashValue)
        return String(format: "%04X", UInt16(truncatingIfNeeded: bits))
    }

    /// Explicit host-side termination. Ordinary local pane close must not call
    /// this; it only detaches the relay and leaves the remote PTY alive.
    func requestRemoteClose() async throws {
        guard let session else { return }
        try await session.requestClosePane(paneID: surfaceID)
    }

    /// Close some OTHER pane on this host, over the connection this session
    /// already holds. Returns false when the session is gone, so a caller
    /// sweeping several panes can move to another borrowed session.
    ///
    /// The host caps concurrent peer connections (`MAX_PEER_CONNECTIONS`), and
    /// every attached pane holds one. A cleanup sweep that dials its own
    /// connection therefore fails precisely when it is needed — a host crowded
    /// with leftover shells is a host with no free connection slot. Borrowing
    /// an open session asks the host for nothing new.
    @discardableResult
    func requestClosePane(_ paneID: Data) async throws -> Bool {
        guard let session else { return false }
        try await session.requestClosePane(paneID: paneID)
        return true
    }

    /// Submit authoritative termination over this already-admitted relay.
    /// PeerSession's single inbound pump demuxes the correlated response by
    /// request id, so a saturated host needs no extra connection slot.
    func requestTerminateSurface(
        _ surfaceID: Data
    ) async throws -> Termmesh_Peer_V1_TerminateSurfaceResult? {
        guard let session else { return nil }
        return try await session.requestTerminateSurface(surfaceID: surfaceID)
    }

    /// Send bytes straight to this attached remote PTY.
    ///
    /// Bootstrap commands must not depend on Ghostty synthesizing Return:
    /// a relay surface can accept the local key event while the remote PTY
    /// never receives it. Going through the authenticated peer session makes
    /// command + CR one ordered input frame.
    func sendRemoteKeys(_ keys: Data) async throws -> Bool {
        guard let session else { return false }
        try await session.sendInput(surfaceID: surfaceID, keys: keys)
        return true
    }

    /// Ask the host for this pane's agent transcript.
    ///
    /// It has to go over this session: the host authorizes the read by the
    /// surfaces this connection attached, so a fresh connection would be
    /// refused even with the same credentials. `nil` when the transport is
    /// down.
    func requestSurfaceTranscript(limit: Int) async throws -> String? {
        try await requestSurfaceCall(
            method: "surface.transcript",
            params: ["limit": limit],
            requiring: PeerCapability.surfaceTranscriptV1
        )
    }

    /// Ask the host for the tail of a backgrounded shell's output that this
    /// pane's agent reported at `outputPath`. The file is on the host, and
    /// the host reads it only for a surface this session attached, which is
    /// why it goes over this session. Answers `{"text", "truncated"}`;
    /// `nil` when the transport is down.
    func requestBackgroundLog(outputPath: String) async throws -> String? {
        try await requestSurfaceCall(
            method: "surface.background_log",
            params: ["output_path": outputPath],
            requiring: PeerCapability.surfaceBackgroundV1
        )
    }

    /// Ask the host for the transcript lines of the Claude session in this
    /// pane that report background jobs, continuing `sessionID`'s transcript
    /// at `offset`. Answers `{"session_id", "started_at", "offset", "lines",
    /// "more"}`, or `{"session_id": null}` with no session; `nil` when the
    /// transport is down.
    func requestClaudeBackground(sessionID: String?, offset: UInt64?) async throws -> String? {
        var params: [String: Any] = [:]
        params["session_id"] = sessionID
        params["offset"] = offset
        return try await requestSurfaceCall(
            method: "surface.claude_background",
            params: params,
            requiring: PeerCapability.surfaceBackgroundV1
        )
    }

    /// Ask the host for the background jobs of the codex, cursor or agy
    /// session in this pane. `sessionID` and `offset` continue a daemon
    /// host's codex rollout; a Mac host ignores them. See
    /// `RemoteAgentBackgroundWire` for the answer. `nil` when the transport
    /// is down.
    func requestAgentBackground(sessionID: String?, offset: UInt64?) async throws -> String? {
        var params: [String: Any] = [:]
        params["session_id"] = sessionID
        params["offset"] = offset
        return try await requestSurfaceCall(
            method: "surface.agent_background",
            params: params,
            requiring: PeerCapability.surfaceAgentBackgroundV1
        )
    }

    /// `PeerSession` matches the answer to the request itself, so this works
    /// on a mirror's shared session, which only the mirror's loop reads, as
    /// well as on this pane's own.
    private func requestSurfaceCall(
        method: String,
        params: [String: Any],
        requiring capability: String
    ) async throws -> String? {
        guard let session else { return nil }
        var params = params
        params["surface_id"] = surfaceID.map { String(format: "%02x", $0) }.joined()
        guard
            let data = try? JSONSerialization.data(withJSONObject: params),
            let paramsJSON = String(data: data, encoding: .utf8)
        else { return nil }
        let response: Termmesh_Peer_V1_TeamCallResponse
        do {
            response = try await session.surfaceCall(
                method: method, paramsJSON: paramsJSON, requiring: capability
            )
        } catch PeerSessionError.rpcTimedOut {
            throw PeerSurfaceTranscriptFailure(
                code: "timeout", message: "The host did not answer in time"
            )
        }
        guard response.ok else {
            throw PeerSurfaceTranscriptFailure(
                code: response.errorCode,
                message: response.errorMessage
            )
        }
        return response.resultJson
    }

    // ── Stale-socket sweep ──────────────────────────────────────────
    //
    // Per-session sockets land in a private per-user directory.
    // Normal teardown removes them in deinit, but a crash leaves the
    // file behind. Call this at app startup to remove any whose
    // listener is no longer accepting (i.e. a `connect()` returns
    // ECONNREFUSED). Sockets with a live listener — for example one
    // owned by another running debug app instance — are left alone.

    static func sweepStaleRelaySockets() {
        let dir = "/tmp/term-mesh-relays-\(getuid())"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
        for name in entries
            where name.hasSuffix(".sock")
        {
            let path = "\(dir)/\(name)"
            if !relaySocketHasLiveListener(at: path) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }

    private static func relaySocketHasLiveListener(at path: String) -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return true } // can't tell — keep
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8) + [0]
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return true }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            pathBytes.withUnsafeBufferPointer { src in
                dst.copyBytes(from: UnsafeRawBufferPointer(start: src.baseAddress, count: pathBytes.count))
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { ap -> Int32 in
            ap.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, len)
            }
        }
        if rc == 0 { return true }
        // ECONNREFUSED means the file exists but nobody is listening —
        // the leftover from a previous crashed run.
        return errno != ECONNREFUSED
    }

    // ── Factory (two-stage) ────────────────────────────────────────
    //
    // Stage 1 — `connectAndList`: open the transport, handshake, list
    //   surfaces. The caller inspects the list (e.g. shows a picker)
    //   and either decides on a surface or aborts.
    // Stage 2 — `attach`: take an open connection plus the chosen
    //   surface and return a ready-to-start PeerRelaySession.
    //
    // The split keeps surface selection transport-agnostic so a future
    // SSH transport (or Bonjour discovery) only changes how stage 1
    // dials the socket — the picker UX and stage 2 are unaffected.

    static func connectAndList(hostSockPath: String) async throws -> PeerRelayConnection {
        let connection = try await connect(hostSockPath: hostSockPath)
        await connection.transport.setReadTimeoutSeconds(setupReadTimeoutSeconds)
        let surfaces: [Termmesh_Peer_V1_SurfaceInfo]
        do {
            surfaces = try await connection.session.listSurfaces()
        } catch {
            await connection.transport.setReadTimeoutSeconds(nil)
            await connection.cancel()
            throw error
        }
        await connection.transport.setReadTimeoutSeconds(nil)
        return PeerRelayConnection(
            hostSockPath: hostSockPath,
            hostDisplayName: connection.hostDisplayName,
            hostAppVersion: connection.hostAppVersion,
            hostCapabilities: connection.hostCapabilities,
            hostCLIBinDirs: connection.hostCLIBinDirs,
            sessionHostSockPath: connection.sessionHostSockPath,
            hostInstanceID: connection.hostInstanceID,
            hostMachineKey: connection.hostMachineKey,
            session: connection.session,
            transport: connection.transport,
            surfaces: surfaces,
            meshHostPeerKey: connection.meshHostPeerKey,
            meshHostKeySequence: connection.meshHostKeySequence
        )
    }

    static func connect(hostSockPath: String) async throws -> PeerRelayConnection {
        let transport = try await UnixSocketTransport.connect(socketPath: hostSockPath)
        await transport.setReadTimeoutSeconds(setupReadTimeoutSeconds)
        // The transport-aware initializer gives PeerSession a close hook.
        // Cancelling a correlated ensure then shuts down the socket, which
        // wakes a suspended read before the caller releases its tunnel lease.
        let session = PeerSession(transport: transport)
        let peerKey = MeshHostPeerKey()
        let info: PeerSessionInfo
        do {
            info = try await session.handshake(options: PeerSessionOptions(
                meshHostSigner: { recipient, nonce in
                    peerKey.record(recipient)
                    return await MeshHostProofDaemon.sign(recipient: recipient, nonce: nonce)
                }
            ))
        } catch {
            await transport.close()
            throw error
        }
        await transport.setReadTimeoutSeconds(nil)
        #if DEBUG
        dlog("peer.relay.hostVersion displayName=\(info.hostDisplayName) appVersion=\(info.hostAppVersion) protocolVersion=\(info.hostProtocolVersion)")
        #endif
        // Debug rather than info: it is the same three values on every
        // connection until the day they are not, and a version skew is the
        // first thing to check when a feature works on one host and not
        // another.
        RemoteWorkLog.debugOffMain(
            "Host \(info.hostDisplayName) — app \(info.hostAppVersion), protocol \(info.hostProtocolVersion)"
        )
        return PeerRelayConnection(
            hostSockPath: hostSockPath,
            hostDisplayName: info.hostDisplayName,
            hostAppVersion: info.hostAppVersion,
            hostCapabilities: info.hostCapabilities,
            hostCLIBinDirs: info.hostCLIBinDirs,
            sessionHostSockPath: info.sessionHostSocketPath,
            hostInstanceID: info.hostInstanceID,
            hostMachineKey: info.hostMachineKey,
            session: session,
            transport: transport,
            surfaces: [],
            meshHostPeerKey: peerKey.value,
            meshHostKeySequence: peerKey.sequence
        )
    }

    /// How many wire bytes of an attach repeat history. A host that predates
    /// `replay_end_seq` reports 0, which reads as no history.
    static func replayHistoryBytes(_ outcome: PeerAttachOutcome) -> UInt64 {
        guard outcome.replayEndSeq > outcome.initialByteSeq else { return 0 }
        return outcome.replayEndSeq - outcome.initialByteSeq
    }

    /// Where a first attach asks the host to start.
    ///
    /// Zero is a fresh attach, and for an agent surface the host answers it
    /// with only the last 64 KiB of its ring: an agent that had written more
    /// than that came back after an app relaunch with its earlier turns gone.
    /// A position past the ring's end makes the host send the whole ring
    /// instead, which is what an agent transcript needs because its NDJSON
    /// rebuilds the conversation from the first event. A host without
    /// `replay.ring.v1` ignores the field, and a host that draws agents as
    /// live presentation frames sends a snapshot, not NDJSON, so both keep 0.
    ///
    /// A surface the host has just created keeps 0 too. Its ring is empty
    /// until the process writes, and a daemon before the fix in
    /// `PtySurface::replay_snapshot_from` answers a resume into an empty ring
    /// as an exact continuation from that position: `initial_seq` came back
    /// as `UInt64.max` and every byte the agent wrote afterwards was dropped
    /// as already seen. A new surface has no history to ask for anyway.
    static func initialResumeSeq(
        surfaceType: String,
        hostCapabilities: PeerCapabilities,
        freshSurface: Bool = false
    ) -> UInt64 {
        guard !freshSurface,
              SessionHostPanes.isAgentSurfaceType(surfaceType),
              hostCapabilities.has(PeerCapability.replayRingV1),
              !hostCapabilities.has(PeerCapability.agentPresentationV1)
        else { return 0 }
        return .max
    }

    static func attach(
        _ connection: PeerRelayConnection,
        surface: Termmesh_Peer_V1_SurfaceInfo,
        ptyDelivery: PtyDelivery = .relaySocket,
        freshSurface: Bool = false
    ) async throws -> PeerRelaySession {
        await connection.transport.setReadTimeoutSeconds(setupReadTimeoutSeconds)
        let resumeFromSeq = Self.initialResumeSeq(
            surfaceType: surface.surfaceType,
            hostCapabilities: connection.hostCapabilities,
            freshSurface: freshSurface
        )
        let outcome: PeerAttachOutcome
        do {
            outcome = try await connection.session.attachSurface(
                id: surface.surfaceID,
                mode: .coWrite,
                cols: UInt32(surface.cols),
                rows: UInt32(surface.rows),
                resumeFromSeq: resumeFromSeq,
                preferSmallestGrid: PeerFederationSettings.prefersSmallestGrid
            )
        } catch {
            await connection.transport.setReadTimeoutSeconds(nil)
            throw error
        }
        await connection.transport.setReadTimeoutSeconds(nil)
        guard outcome.surfaceID == surface.surfaceID else {
            // Nothing logged this at all, and the error reaches the user as a
            // pane that simply never opens. Both ids are here because the
            // difference between them is the diagnosis: the host redirected
            // the attachment to a surface other than the one that was picked.
            RemoteWorkLog.infoOffMain(
                "Attach refused: asked for surface \(surface.surfaceID), host attached \(outcome.surfaceID)"
            )
            throw RelayError.surfaceIDMismatch
        }

        // Callback delivery has no helper to dial in, so no socket path and
        // no secret exist to leak — they are relay-only fixtures (t14).
        let relaySockPath: String
        let relaySecret: String
        switch ptyDelivery {
        case .relaySocket:
            relaySockPath = try Self.makeRelaySocketPath()
            relaySecret = Self.makeRelaySecret()
        case .callback, .manualSurface:
            relaySockPath = ""
            relaySecret = ""
        }

        return PeerRelaySession(
            hostSockPath: connection.hostSockPath,
            hostDisplayName: connection.hostDisplayName,
            relaySockPath: relaySockPath,
            relaySecret: relaySecret,
            surfaceID: outcome.surfaceID,
            remoteCols: UInt32(surface.cols),
            remoteRows: UInt32(surface.rows),
            session: connection.session,
            transport: connection.transport,
            ownsSession: true,
            ptyStream: nil,
            onSharedDetach: nil,
            attachInitialSeq: outcome.initialByteSeq,
            hostSupportsReplayRing: connection.hostCapabilities.has(PeerCapability.replayRingV1),
            originReplaysWholeRing: resumeFromSeq == .max,
            originProcessInstanceID: outcome.processInstanceID,
            originReplayHistoryBytes: Self.replayHistoryBytes(outcome),
            hostResyncsOnOverflow: connection.hostCapabilities.has(PeerCapability.overflowResyncV1),
            hostInstanceID: connection.hostInstanceID,
            hostMachineKey: connection.hostMachineKey,
            portsControlNonce: outcome.portsControlNonce,
            ptyDelivery: ptyDelivery
        )
    }

    /// Reconcile a saved process recipe over the already-handshaked
    /// connection. This is deliberately separate from `connectAndList`: no
    /// surface roster is fetched and no picker can influence the returned id.
    static func ensureSurface(
        _ connection: PeerRelayConnection,
        spec: PeerRunnerSurfaceSpec,
        environment: [String: String] = [:]
    ) async throws -> PeerEnsureSurfaceOutcome {
        guard connection.hostCapabilities.has(PeerCapability.surfaceEnsureV1) else {
            throw RelayError.capabilityUnavailable(PeerCapability.surfaceEnsureV1)
        }
        // An agent kind asks the host to own a `tm-agent-bridge` child, which
        // a daemon that never advertised `surface.agent.v1` cannot do. It
        // would answer INVALID_REQUEST anyway; refusing here keeps the caller
        // choosing a fallback instead of reading a wire error to find out.
        if SessionHostPanes.isAgentSurfaceType(spec.kind),
           !RemoteHostStore.hostSupportsPeerOwnedAgentFactory(connection.hostCapabilities) {
            for capability in [
                PeerCapability.surfaceAgentV1,
                PeerCapability.surfaceExitV1,
                PeerCapability.surfaceEnsureEnvV1,
            ] where !connection.hostCapabilities.has(capability) {
                throw RelayError.capabilityUnavailable(capability)
            }
        }
        // A daemon from before terminal env refuses the whole ensure for a
        // user's own shell. That shell then runs without it, as it did
        // before: it works, but `tm-agent` inside cannot find the app. Any
        // other terminal ensure keeps its env and the host's answer.
        var environment = environment
        if spec.key.hasPrefix(DaemonOwnedPanes.keyPrefix),
           !environment.isEmpty,
           !connection.hostCapabilities.has(PeerCapability.surfaceTerminalEnvV1) {
            RemoteWorkLog.info("The background service predates terminal env; this shell starts without the app's socket")
            environment = [:]
        }
        await connection.transport.setReadTimeoutSeconds(setupReadTimeoutSeconds)
        let outcome: PeerEnsureSurfaceOutcome
        do {
            outcome = try await connection.session.ensureSurface(
                key: spec.key,
                cwd: spec.cwd,
                executable: spec.executable,
                args: spec.args,
                restartPolicy: spec.restartPolicy.wireValue,
                kind: spec.kind,
                environment: environment
            )
        } catch {
            await connection.transport.setReadTimeoutSeconds(nil)
            throw error
        }
        await connection.transport.setReadTimeoutSeconds(nil)

        switch outcome.result {
        case .created, .reused, .recreated:
            guard !outcome.surfaceID.isEmpty else {
                throw RelayError.ensureRejected(
                    code: "MALFORMED_RESPONSE", stage: "ensure", safeContext: "missing surface_id"
                )
            }
            return outcome
        case .specConflict, .failed, .unspecified, .UNRECOGNIZED:
            let failure = outcome.error
            throw RelayError.ensureRejected(
                code: failure.map { Self.ensureErrorCode($0.code) }
                    ?? Self.ensureResultErrorCode(outcome.result),
                stage: failure?.stage.isEmpty == false ? failure!.stage : "ensure",
                safeContext: failure?.safeContext ?? ""
            )
        }
    }

    private static func ensureResultErrorCode(
        _ result: Termmesh_Peer_V1_EnsureSurfaceResult
    ) -> String {
        switch result {
        case .specConflict: return "SPEC_CONFLICT"
        case .failed: return "ENSURE_FAILED"
        case .unspecified: return "MALFORMED_RESPONSE"
        case .UNRECOGNIZED(let raw): return "UNRECOGNIZED_RESULT_\(raw)"
        case .created, .reused, .recreated: return "ENSURE_FAILED"
        }
    }

    private static func ensureErrorCode(
        _ code: Termmesh_Peer_V1_EnsureSurfaceErrorCode
    ) -> String {
        switch code {
        case .unspecified: return "ENSURE_FAILED"
        case .invalidRequest: return "INVALID_REQUEST"
        case .requestTooLarge: return "REQUEST_TOO_LARGE"
        case .duplicateRequestID: return "DUPLICATE_REQUEST_ID"
        case .cwdNotFound: return "CWD_NOT_FOUND"
        case .cwdNotDirectory: return "CWD_NOT_DIRECTORY"
        case .cwdPermissionDenied: return "CWD_PERMISSION_DENIED"
        case .commandNotFound: return "COMMAND_NOT_FOUND"
        case .commandExited: return "COMMAND_EXITED"
        case .specConflict: return "SPEC_CONFLICT"
        case .internal: return "INTERNAL"
        case .commandPermissionDenied: return "COMMAND_PERMISSION_DENIED"
        case .commandSignaled: return "COMMAND_SIGNALED"
        case .commandExecError: return "COMMAND_EXEC_ERROR"
        case .cwdError: return "CWD_ERROR"
        case .execHandshakeTruncated: return "EXEC_HANDSHAKE_TRUNCATED"
        case .execHandshakeInvalidStage: return "EXEC_HANDSHAKE_INVALID_STAGE"
        case .execHandshakeTimeout: return "EXEC_HANDSHAKE_TIMEOUT"
        case .UNRECOGNIZED(let raw): return "UNRECOGNIZED_\(raw)"
        }
    }

    /// P1 narrow session sharing: attach a pane onto an already-handshaked
    /// session (the workspace subscription session) instead of opening a
    /// fresh transport + handshake. The single receive loop that owns
    /// `sharedSession` routes this surface's PtyData through `demux`; the
    /// returned session consumes that stream rather than reading frames
    /// directly (which would steal sibling panes' frames). Teardown never
    /// touches the shared session — see `ownsSession`.
    ///
    /// The consumer is registered with the demux BEFORE AttachSurface so
    /// the host's initial replay bytes are buffered, not dropped. On a
    /// failed attach the registration is rolled back and the error is
    /// rethrown so the caller can fall back to the owned-session path.
    static func attachShared(
        sharedSession: PeerSession,
        demux: PeerSessionDemux,
        hostSockPath: String,
        hostDisplayName: String,
        surface: Termmesh_Peer_V1_SurfaceInfo,
        // R3: no caller passes this today (WorkspaceMirror doesn't thread
        // its handshake's capabilities through here), and the shared path
        // can't safely resume-reattach on a session it doesn't own anyway
        // (see `performResumeHeal`'s `ownsSession` fallback) — kept as an
        // explicit, defaulted parameter rather than hardcoding `false` so a
        // future caller that DOES have it doesn't have to fight a hidden
        // assumption.
        hostCapabilities: PeerCapabilities = PeerCapabilities()
    ) async throws -> PeerRelaySession {
        let surfaceID = surface.surfaceID
        let ptyStream = await demux.register(surfaceID: surfaceID)
        let outcome: PeerAttachOutcome
        do {
            outcome = try await sharedSession.attachSurface(
                id: surfaceID,
                mode: .coWrite,
                cols: UInt32(surface.cols),
                rows: UInt32(surface.rows),
                preferSmallestGrid: PeerFederationSettings.prefersSmallestGrid
            )
        } catch {
            await demux.deregister(surfaceID: surfaceID)
            throw error
        }
        guard outcome.surfaceID == surfaceID else {
            await demux.deregister(surfaceID: surfaceID)
            throw RelayError.surfaceIDMismatch
        }

        let relaySockPath = try Self.makeRelaySocketPath()

        return PeerRelaySession(
            hostSockPath: hostSockPath,
            hostDisplayName: hostDisplayName,
            relaySockPath: relaySockPath,
            relaySecret: Self.makeRelaySecret(),
            surfaceID: outcome.surfaceID,
            remoteCols: UInt32(surface.cols),
            remoteRows: UInt32(surface.rows),
            session: sharedSession,
            transport: nil,
            ownsSession: false,
            ptyStream: ptyStream,
            onSharedDetach: { [weak demux] in
                await demux?.deregister(surfaceID: surfaceID)
            },
            attachInitialSeq: outcome.initialByteSeq,
            hostSupportsReplayRing: hostCapabilities.has(PeerCapability.replayRingV1),
            originProcessInstanceID: outcome.processInstanceID,
            originReplayHistoryBytes: Self.replayHistoryBytes(outcome),
            portsControlNonce: outcome.portsControlNonce
        )
    }

    /// Convenience for callers that don't care which surface — auto-picks
    /// the first attachable. Kept so existing in-process tests / scripts
    /// keep working.
    static func create(hostSockPath: String) async throws -> PeerRelaySession {
        let conn = try await connectAndList(hostSockPath: hostSockPath)
        guard let chosen = conn.surfaces.first(where: { $0.attachable }) ?? conn.surfaces.first else {
            await conn.cancel()
            throw RelayError.ioError("host has no attachable surfaces")
        }
        do {
            return try await attach(conn, surface: chosen)
        } catch {
            await conn.cancel()
            throw error
        }
    }

    /// `internal` (not `private`) so unit tests can build a session around a
    /// scripted `PeerSession(read:write:)` without a live transport — the
    /// factories above all require a real handshake/attach round trip.
    /// Production code must keep entering through the factories.
    init(
        hostSockPath: String,
        hostDisplayName: String,
        relaySockPath: String,
        relaySecret: String,
        surfaceID: Data,
        remoteCols: UInt32,
        remoteRows: UInt32,
        session: PeerSession,
        transport: UnixSocketTransport?,
        ownsSession: Bool,
        ptyStream: AsyncStream<PeerPtyChunk>?,
        onSharedDetach: (@Sendable () async -> Void)?,
        attachInitialSeq: UInt64,
        hostSupportsReplayRing: Bool,
        originReplaysWholeRing: Bool = false,
        originProcessInstanceID: Data = Data(),
        originReplayHistoryBytes: UInt64 = 0,
        hostResyncsOnOverflow: Bool = false,
        hostInstanceID: Data = Data(),
        hostMachineKey: Data = Data(),
        portsControlNonce: Data? = nil,
        ptyDelivery: PtyDelivery = .relaySocket
    ) {
        self.hostSockPath = hostSockPath
        self.hostDisplayName = hostDisplayName
        self.relaySockPath = relaySockPath
        self.relaySecret = relaySecret
        self.surfaceID = surfaceID
        self.remoteCols = remoteCols
        self.remoteRows = remoteRows
        self.session = session
        self.currentSessionSlot = PeerRelayCurrentSessionSlot(session)
        self.transport = transport
        self.ownsSession = ownsSession
        self.ptyStream = ptyStream
        self.onSharedDetach = onSharedDetach
        self.attachInitialSeq = attachInitialSeq
        self.hostSupportsReplayRing = hostSupportsReplayRing
        self.originHostSeq = hostSupportsReplayRing ? attachInitialSeq : nil
        self.originReplaysWholeRing = originReplaysWholeRing
        self.originProcessInstanceID = originProcessInstanceID
        self.originReplayHistoryBytes = originReplayHistoryBytes
        self.hostResyncsOnOverflow = hostResyncsOnOverflow
        self.hostInstanceID = hostInstanceID
        self.hostMachineKey = hostMachineKey
        self.portsControlNonce = portsControlNonce
        self.ptyDelivery = ptyDelivery
        switch ptyDelivery {
        case .relaySocket:
            self.relayBinaryPath = Self.findRelayBinary()
        case .callback, .manualSurface:
            // No helper will ever be spawned; don't probe the filesystem
            // for a binary this mode never runs.
            self.relayBinaryPath = ""
        }
        Self.liveSessions.add(self)
    }

    private static let liveSessions = NSHashTable<PeerRelaySession>.weakObjects()

    /// Set once this viewer switched appearance while the session was live;
    /// every later relay writer (a reconnect re-sends the host's pinned
    /// colors) gets the reset again after the host's first bytes.
    private var viewerOwnsDefaultColors = false

    /// The host pins its own default colors at attach
    /// (`peerTerminalPalettePrefix`) so a TUI's explicit colors match the
    /// cells around them. Ghostty keeps pinned colors over the config, so a
    /// light/dark switch on this viewer left every relay pane in the host's
    /// colors. Called on that switch: the panes take the viewer's theme, and
    /// explicit TUI colors follow once the program repaints.
    static func releaseHostPinnedColorsInAllSessions() {
        for session in liveSessions.allObjects {
            session.releaseHostPinnedColors()
        }
    }

    private func releaseHostPinnedColors() {
        // Callback delivery feeds an agent session's decoder, not a terminal
        // the host's colors were pinned on.
        guard rendersTerminal else { return }
        viewerOwnsDefaultColors = true
        relayFrameWriter?.requestColorReset()
    }

    deinit {
        // Defense-in-depth: if a session is dropped WITHOUT disconnect()
        // (e.g. an owner deallocated without calling teardown/stop), the
        // detached pumpTask keeps the RelaySocket alive off-object, so the
        // relay helper never gets EOF and leaks. Cancelling the pump and
        // closing the socket here forces EOF → the relay exits. Both are
        // idempotent (no-ops after disconnect() already ran).
        pumpTask?.cancel()
        relaySocket?.close()
        if listenerFd >= 0 { Darwin.close(listenerFd) }
        // Callback delivery never allocates a socket path (empty string).
        if !relaySockPath.isEmpty {
            try? FileManager.default.removeItem(atPath: relaySockPath)
        }
    }

    private static func makeRelaySocketPath() throws -> String {
        let dir = "/tmp/term-mesh-relays-\(getuid())"
        var isDirectory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory) {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } else if !isDirectory.boolValue {
            throw RelayError.listenerSetupFailed("relay socket parent is not a directory")
        }
        Darwin.chmod(dir, 0o700)
        return "\(dir)/\(UUID().uuidString.lowercased()).sock"
    }

    private static func makeRelaySecret() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // ── Relay binary location ────────────────────────────────────────

    static func findRelayBinary() -> String {
        let fm = FileManager.default
        let bundlePath = Bundle.main.bundlePath

        let bundledResource = bundlePath + "/Contents/Resources/bin/term-mesh-peer-relay"
        let candidates = relayBinaryCandidates(
            bundlePath: bundlePath,
            sourceFilePath: #filePath,
            currentDirectoryPath: fm.currentDirectoryPath
        )
        if let executable = candidates.first(where: fm.isExecutableFile(atPath:)) {
            return executable
        }

        return bundledResource  // will fail at runtime; caller handles error
    }

    /// Ordered locations for the local relay helper. A normal release always
    /// wins with its own bundle. Bare Xcode builds do not run `reload.sh` and
    /// therefore have no `Resources/bin`; for those builds only, the checkout
    /// binary or installed release helper keeps local daemon sessions usable.
    nonisolated static func relayBinaryCandidates(
        bundlePath: String,
        sourceFilePath: String,
        currentDirectoryPath: String,
        installedAppPath: String = "/Applications/term-mesh.app"
    ) -> [String] {
        var candidates = [
            bundlePath + "/Contents/Resources/bin/term-mesh-peer-relay",
            bundlePath + "/Contents/MacOS/term-mesh-peer-relay",
        ]
#if DEBUG
        let sourceRoot = URL(fileURLWithPath: sourceFilePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        candidates.append(
            sourceRoot + "/daemon/target/release/term-mesh-peer-relay"
        )
        candidates.append(
            installedAppPath + "/Contents/Resources/bin/term-mesh-peer-relay"
        )
        // cwd-relative is for `swift run` / unit tests launched from the repo
        // root — a development shape. A RELEASE app must never execute a
        // binary out of whatever directory it happens to have been launched
        // from; its helper comes from a bundle or not at all.
        candidates.append(
            currentDirectoryPath + "/daemon/target/release/term-mesh-peer-relay"
        )
#endif
        return candidates
    }

    // ── Start ────────────────────────────────────────────────────────

    /// Sets up the listener socket. The Ghostty surface must be created
    /// AFTER this returns (so the relay binary can connect to relaySockPath).
    func prepareListener() throws {
        // Callback (agent) delivery: no relay helper will ever dial in, so
        // there is nothing to listen for. Deliberately a no-op rather than
        // a throw, so a caller with a uniform setup sequence needs no branch.
        guard case .relaySocket = ptyDelivery else { return }
        guard FileManager.default.fileExists(atPath: relayBinaryPath) else {
            throw RelayError.noRelayBinary("relay binary not found at \(relayBinaryPath)")
        }

        // Remove stale socket if any.
        try? FileManager.default.removeItem(atPath: relaySockPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RelayError.listenerSetupFailed("socket() errno \(errno)") }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        // Copy path into sun_path using raw pointer to avoid Swift exclusivity violations.
        let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutableBytes(of: &addr.sun_path) { sunPathBuf in
            relaySockPath.withCString { src in
                _ = Darwin.strlcpy(
                    sunPathBuf.baseAddress!.assumingMemoryBound(to: CChar.self),
                    src,
                    sunPathSize
                )
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, addrLen)
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            throw RelayError.listenerSetupFailed("bind() errno \(errno)")
        }
        Darwin.chmod(relaySockPath, 0o600)
        guard Darwin.listen(fd, 1) == 0 else {
            Darwin.close(fd)
            throw RelayError.listenerSetupFailed("listen() errno \(errno)")
        }

        self.listenerFd = fd
    }

    /// Call after the Ghostty surface has been created. Accepts the relay
    /// connection (with a timeout) and starts bidirectional pumping.
    ///
    /// Callback delivery skips the whole accept dance: nothing listens,
    /// nothing dials in, no helper process exists. All this start does
    /// there is arm the diagnostics/heartbeat and the pump itself.
    func start() async throws {
        if ptyDelivery == .manualSurface {
            guard let manualIO else {
                throw RelayError.ioError("manual-IO surface not connected before start")
            }
            scheduleFirstByteWatchdog()
            if ownsSession, let session, let transport {
                await startHeartbeatMonitoring(session: session, transport: transport)
            }
            startPumping(endpoint: .manual(manualIO))
            return
        }
        guard case .relaySocket = ptyDelivery else {
            #if DEBUG
            if onPtyData == nil {
                // Not fatal — the sink drops (and logs) chunks — but an
                // owner that meant to consume from byte one set it too late.
                dlog("peer.relay.callback.start.noSink — set onPtyData before start(); chunks arriving now are dropped")
            }
            #endif
            scheduleFirstByteWatchdog()
            if ownsSession, let session, let transport {
                await startHeartbeatMonitoring(session: session, transport: transport)
            }
            startPumping(endpoint: nil)
            return
        }
        let relay = try await acceptRelay()
        self.relaySocket = relay
        #if DEBUG
        // A successful accept was previously invisible, which made "the helper
        // never launched" and "the helper connected but nothing came through"
        // look identical after the fact.
        dlog("peer.relay.accept ok sock=\(relaySockPath)")
        #endif
        scheduleFirstByteWatchdog()
        // The listener has done its single job (one relay connection, no
        // reconnect). Release the fd + socket file now instead of holding them
        // until deinit. The accept poll has already resolved, so nothing else
        // touches listenerFd — closing it here cannot race a concurrent accept.
        if listenerFd >= 0 {
            Darwin.close(listenerFd)
            listenerFd = -1
        }
        try? FileManager.default.removeItem(atPath: relaySockPath)
        // Only the owned-session path drives its own heartbeat. On the
        // shared path the workspace controller owns the subscription
        // session's heartbeat, so a per-pane one would double-ping and,
        // worse, close the shared transport for every sibling on a miss.
        if ownsSession, let session, let transport {
            await startHeartbeatMonitoring(session: session, transport: transport)
        }
        startPumping(endpoint: .helper(relay))
    }

    /// Watchdog: a pane that attaches and receives nothing produces no log
    /// at all otherwise — `peer.relay.gap` only arms after a first frame sets
    /// `expectedByteSeq`, so the zero-byte case is exactly the one that
    /// stays silent. One deferred line makes it visible. Shared by both
    /// delivery modes; a blank AgentPanel and a blank relay pane are the
    /// same investigation.
    private func scheduleFirstByteWatchdog() {
        Task { [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(Self.firstByteWatchdogSeconds * 1_000_000_000)
            )
            // `isTorndown` as well as the byte check: a session that
            // disconnected before its first byte is still held by the pane
            // (it renders the disconnect banner), so without this the
            // watchdog fires on an already-dead connection and tells the
            // user a closed pane "may render blank".
            guard let self, !self.ioStats.sawFirstByte, !self.isTorndown else { return }
            #if DEBUG
            dlog("peer.relay.firstByte.timeout — no PtyData \(Int(Self.firstByteWatchdogSeconds))s after accept (\(self.ioSummary))")
            #endif
            RemoteWorkLog.infoOffMain(
                "Remote pane has received no output \(Int(Self.firstByteWatchdogSeconds))s after connecting — it may render blank"
            )
        }
    }

    /// The size adoption and heartbeat of a session an owned reconnect has
    /// already installed. Both suspend, and `stillEligible()` tests
    /// `session === failedSession`, which the install itself made false, so
    /// it cannot guard them. A teardown or Disconnect Host landing in these
    /// awaits must not leave a heartbeat running on a session no one owns.
    /// False when one did.
    private func adoptCommittedSession(_ connection: PeerRelayConnection) async -> Bool {
        func stillOwned() -> Bool {
            !isTorndown && session === connection.session
                && (ownedTransportMayReconnect?() ?? true)
        }
        await resizeCoalescer?.adopt(
            session: connection.session,
            hostKeepsSizeRecord: connection.hostCapabilities.has(PeerCapability.ptySizeRecordV1)
        )
        guard stillOwned() else { return false }
        await startHeartbeatMonitoring(session: connection.session, transport: connection.transport)
        guard stillOwned() else {
            await connection.session.stopHeartbeat()
            return false
        }
        return true
    }

    /// App-level heartbeat: detect a remote daemon that has stopped
    /// responding while its TCP socket is still considered alive (laptop
    /// sleep on the remote, deadlocked daemon, etc.). When the heartbeat
    /// declares the session dead we close the transport so the pump's
    /// `receiveNextMessage()` unblocks with an error and `disconnect()`
    /// runs through the normal teardown path instead of leaving the user
    /// staring at a hung terminal. Owned-session path only (see call
    /// sites) — shared by `start()`'s initial attach and, since R3, by
    /// `performResumeHeal`'s resumed re-attach, both of which need the
    /// exact same monitoring wired onto whichever session is current.
    private func startHeartbeatMonitoring(session: PeerSession, transport: UnixSocketTransport) async {
        #if DEBUG
        heartbeatMonitoringStartsForTesting += 1
        #endif
        let weakTransport = transport
        await session.startHeartbeat(
            intervalSeconds: 10,
            deadAfterSeconds: 30,
            onFirstMiss: {
                #if DEBUG
                dlog("peer.relay.heartbeat.firstMiss — pong overdue > 1 interval (output backpressure starving the receive loop?)")
                #endif
            },
            onMissRecovered: {
                #if DEBUG
                dlog("peer.relay.heartbeat.recovered")
                #endif
            }
        ) {
            #if DEBUG
            dlog("peer.relay.heartbeat.dead — no pong for 30s, closing transport (this will end hostToRelay with receive-error → pane closes)")
            #endif
            RemoteWorkLog.infoOffMain("Host stopped answering for 30s — closing the connection")
            Task { await weakTransport.close() }
        }
    }

    // ── Accept ───────────────────────────────────────────────────────

    private func acceptRelay() async throws -> RelaySocket {
        let lfd = listenerFd
        let expectedSecret = relaySecret
        // Set non-blocking so we can poll in a background Task.
        _ = Darwin.fcntl(lfd, F_SETFL, O_NONBLOCK)
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                // Poll up to 100 × 100ms = 10s for the relay to connect.
                for _ in 0..<100 {
                    let fd = Darwin.accept(lfd, nil, nil)
                    if fd >= 0 {
                        // Accepted fd inherits O_NONBLOCK from listener; reset to blocking.
                        _ = Darwin.fcntl(fd, F_SETFL, Darwin.fcntl(fd, F_GETFL) & ~O_NONBLOCK)
                        // Prevent a slow/stalled relay from blocking auth indefinitely.
                        var timeout = timeval(tv_sec: 5, tv_usec: 0)
                        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                        guard Self.clientHasSameUser(fd: fd) else {
                            Darwin.close(fd)
                            cont.resume(throwing: RelayError.ioError("relay peer uid mismatch"))
                            return
                        }
                        let relay = RelaySocket(fd: fd)
                        do {
                            try Self.verifyRelaySecret(relay, expected: expectedSecret)
                            Self.clearSocketReceiveTimeout(fd)
                            cont.resume(returning: relay)
                        } catch {
                            relay.close()
                            cont.resume(throwing: error)
                        }
                        return
                    }
                    if errno != EAGAIN && errno != EWOULDBLOCK {
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                cont.resume(throwing: RelayError.acceptTimedOut)
            }
        }
    }

    private nonisolated static func verifyRelaySecret(_ relay: RelaySocket, expected: String) throws {
        let frame = try relay.readFrame()
        guard frame.payload.count <= kRelayAuthMaxPayload else {
            throw RelayError.ioError("relay auth frame too large: \(frame.payload.count)")
        }
        let expectedBytes = Array(expected.utf8)
        let receivedBytes = Array(frame.payload)
        guard frame.type == kTypeAuth,
              constantTimeEquals(receivedBytes, expectedBytes)
        else {
            throw RelayError.ioError("relay auth failed")
        }
    }

    private nonisolated static func clearSocketReceiveTimeout(_ fd: Int32) {
        var timeout = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Length-aware, constant-time byte comparison. Iterates the
    /// longer of the two inputs so total work is independent of where
    /// the first divergence sits, defeating the wall-clock side
    /// channel that ordinary `==` exposes.
    private nonisolated static func constantTimeEquals(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let n = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<n {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            diff |= x ^ y
        }
        return diff == 0
    }

    private nonisolated static func clientHasSameUser(fd: Int32) -> Bool {
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        let result = getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen)
        return result == 0 && cred.cr_uid == getuid()
    }

    // ── Bidirectional pumping ────────────────────────────────────────

    /// What carries a terminal pane's frames: the helper's socket, or a
    /// manual-IO surface speaking the same frames in this process.
    private enum RelayPumpEndpoint {
        case helper(RelaySocket)
        case manual(RelayManualIO)
    }

    private func startPumping(endpoint: RelayPumpEndpoint?) {
        guard let session else { return }
        let surfaceID = self.surfaceID
        let disconnect: @Sendable (String) -> Void = { [weak self] reason in
            Task { @MainActor in
                self?.disconnect(reason: reason)
            }
        }
        let disconnectWithoutRecovery: @Sendable (String) -> Void = { [weak self] reason in
            Task { @MainActor in
                self?.disconnect(reason: reason, notifyDisconnect: false)
            }
        }
        // Relay delivery gets the framed writer/reader pair; callback
        // delivery gets neither — bytes leave through `ptyDataSink` and
        // input arrives via `sendRemoteKeys`, so there is no second socket
        // to pump.
        let writer: RelayFrameWriter?
        let reader: RelayFrameSource?
        if let endpoint {
            let logLabel = "host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12))"
            let onWriterFailure: @Sendable (Error) -> Void = { [weak self] error in
                // Surface the failure instead of letting every relay I/O error look
                // like a clean disconnect: log it (DEBUG) and fire onError so a
                // consumer can distinguish a crash from a goodbye.
                #if DEBUG
                dlog("peer.relay.writer.failure error=\(error)")
                #endif
                Task { @MainActor in self?.onError?(error) }
                disconnect("writer-failure")
            }
            let liveWriter: RelayFrameWriter
            switch endpoint {
            case .helper(let relay):
                liveWriter = RelayFrameWriter(relay: relay, logLabel: logLabel, onFailure: onWriterFailure)
                reader = RelayFrameReader(relay: relay, inputBacklog: inputBacklog)
            case .manual(let io):
                liveWriter = RelayFrameWriter(
                    writeFrame: { type, payload in try io.writeFrame(type: type, payload: payload) },
                    onFailure: onWriterFailure,
                    budget: RelayFrameByteBudget(logLabel: logLabel)
                )
                reader = io.frameSource(inputBacklog: inputBacklog)
            }
            relayFrameWriter = liveWriter
            if viewerOwnsDefaultColors { liveWriter.requestColorReset() }
            writer = liveWriter
        } else {
            writer = nil
            reader = nil
        }
        // Captured by the heal schedulers and both detached pumps below. It
        // must be bound before those closures are created.
        let resumeTransitionGate = self.resumeTransitionGate
        let inputLatencyStats = self.inputLatencyStats
        let outputLatencyStats = self.outputLatencyStats
        let inputBacklog = self.inputBacklog
        // Gap-heal timing. The relay path hangs it off the resize coalescer
        // (which also owns resize forwarding and so needs the session);
        // callback delivery has no resize traffic, so a dedicated scheduler
        // carries the same debounce/throttle contract on its own.
        let resizeCoalescer: RelayResizeCoalescer?
        let gapHealScheduler: RelayGapHealScheduler?
        let noteGapForHeal: @Sendable (UInt64) async -> Void
        let noteHostResync: @Sendable () async -> Void
        if endpoint != nil {
            let coalescer = RelayResizeCoalescer(
                session: session,
                surfaceID: surfaceID,
                initialCols: remoteCols,
                initialRows: remoteRows,
                authorityEligible: resizeAuthorityEligible,
                healDebounceMs: Self.gapHealDebounceMs(hostResyncsOnOverflow: hostResyncsOnOverflow),
                generationIsCurrent: { generation in
                    resumeTransitionGate.currentGeneration() == generation
                },
                localViewsKey: hostInstanceID.isEmpty
                    ? nil
                    : RelayLocalSurfaceViews.Key(hostInstanceID: hostInstanceID, surfaceID: surfaceID),
                onHeal: { [weak self] reason, generation in
                    await self?.performResumeHeal(
                        reason: reason, generation: generation
                    )
                }
            )
            // Stored so `performResumeHeal` (an instance method outside this
            // closure) can read the live remote size and re-target this actor's
            // session after a resume-heal swap.
            self.resizeCoalescer = coalescer
            resizeCoalescer = coalescer
            gapHealScheduler = nil
            noteGapForHeal = { generation in
                await coalescer.noteGapForHeal(generation: generation)
            }
            noteHostResync = { await coalescer.noteHostResync() }
        } else {
            let scheduler = RelayGapHealScheduler(
                generationIsCurrent: { generation in
                    resumeTransitionGate.currentGeneration() == generation
                },
                onHeal: { [weak self] reason, generation in
                    await self?.performResumeHeal(
                        reason: reason, generation: generation
                    )
                }
            )
            self.gapHealScheduler = scheduler
            resizeCoalescer = nil
            gapHealScheduler = scheduler
            noteGapForHeal = { generation in
                await scheduler.noteGap(generation: generation)
            }
            noteHostResync = {}
        }
        // One delivery function for every PtyData exit point, so callback
        // delivery rides the exact live/replay/abort ordering the relay
        // path has: same pump task, same gate decisions, same order. It
        // owns its own byte accounting: only a chunk a consumer actually
        // took counts as enqueued — a callback emit with no `onPtyData`
        // set is a DROP, tallied separately so a probe reading
        // received≈enqueued cannot mistake a consumer-less session for a
        // healthy one.
        let ptyDataSink = self.ptyDataSink
        let ioStats = self.ioStats
        let deliverPtyData: @Sendable (Data, UInt64?) async throws -> Void
        if let writer {
            deliverPtyData = { data, receivedAtNs in
                let generation = resumeTransitionGate.currentGeneration()
                try await writer.enqueue(type: kTypePtyData, payload: data) { written in
                    guard let receivedAtNs else { return }
                    outputLatencyStats.record(.init(
                        generation: generation,
                        receiveToFeedNs: DispatchTime.now().uptimeNanoseconds &- receivedAtNs,
                        outcome: written ? .written : .cancelled
                    ))
                }
                ioStats.noteEnqueued(data.count)
            }
        } else {
            deliverPtyData = { data, _ in
                if ptyDataSink.emit(data) {
                    ioStats.noteEnqueued(data.count)
                } else {
                    ioStats.noteDropped(data.count)
                    #if DEBUG
                    dlog("peer.relay.callback.dropped bytes=\(data.count) — onPtyData unset")
                    #endif
                }
            }
        }
        // Capture the sharing mode for the detached pumps. On the shared
        // path host→relay bytes arrive pre-demuxed via `ptyStream`; on the
        // owned path this task reads frames itself and filters by surface_id.
        let ptyStream = self.ptyStream
        let ownsSession = self.ownsSession
        let mySurfaceID = surfaceID
        let scrollbackBrowse = self.scrollbackBrowse
        let telemetryStore = self.relayTelemetry
        let hostLabel = self.hostKey?.description ?? self.hostDisplayName
        let surfaceLabel = self.surfaceID.base64EncodedString().prefix(12)
        let pumpStage = self.pumpStage

        pumpTask = Task.detached(priority: .userInitiated) {
            // Host → relay: deliver PtyData frames to the relay socket.
            let hostToRelay = Task.detached(priority: .userInitiated) { [self] in
                if let ptyStream {
                    // Shared session: the workspace demux already routed only
                    // THIS surface's PtyData here — no sibling frame to steal
                    // and nothing to filter. Stream end == demux deregistered
                    // this surface (pane close) or the shared session died.
                    //
                    // P9 gap detection on the SHARED path too: the demux
                    // carries each frame's byte_seq, and a jump past the
                    // previous frame's end means bytes were dropped upstream
                    // (host tap overflow, or the demux's own bounded buffer)
                    // — the mirror pane is now truncated. Before this the
                    // check lived only on the owned path below, so workspace
                    // mirror panes never detected drops and never healed.
                    var expectedByteSeq: UInt64?
                    var gapBytesTotal: UInt64 = 0
                    var gapCount = 0
                    pumpStage.enter(.receiving, "shared")
                    for await chunk in ptyStream {
                        if Task.isCancelled { break }
                        // Timestamp before gap bookkeeping and recovery scheduling so
                        // the metric covers this pump's whole receive-to-feed path.
                        let receivedAtNs = PeerFederationSettings.outputPathTelemetryEnabled
                            ? DispatchTime.now().uptimeNanoseconds : nil
                        if let expected = expectedByteSeq, chunk.byteSeq > expected {
                            let gap = chunk.byteSeq - expected
                            gapBytesTotal += gap
                            gapCount += 1
                            telemetryStore.noteGap(bytes: gap)
                            // Rate-limited like the owned path: one line per
                            // 500 gaps keeps a flood from wiping the ring.
                            if gapCount == 1 || gapCount % 500 == 0 {
                                #if DEBUG
                                // "peer.relay.gap" is on DebugEventLog's circuit-breaker
                                // bypass whitelist — a flood that trips the 500 logs/s
                                // breaker must not also swallow the one line that explains
                                // why the pane just went blank.
                                dlog("peer.relay.gap #\(gapCount) dropped=\(gap) totalDropped=\(gapBytesTotal) — shared-path drop (content truncated)")
                                #endif
                                // `.info`, not `.debug`: this must reach the drawer on
                                // gapCount == 1 regardless of the user's log-level
                                // setting (default .info drops .debug lines), so the
                                // very first drop of a flood is seen at least once —
                                // not just recorded in a file nobody is watching.
                                RemoteWorkLog.infoOffMain(
                                    "Output dropped on the shared path — \(gap) bytes (\(gapBytesTotal) total over \(gapCount) gaps); the pane is missing content"
                                )
                            }
                            await noteGapForHeal(
                                resumeTransitionGate.currentGeneration()
                            )
                        }
                        expectedByteSeq = chunk.byteSeq + UInt64(chunk.payload.count)
                        if self.ioStats.noteReceived(chunk.payload.count) {
                            await self.noteReconnectOutputRecovery(generation: resumeTransitionGate.currentGeneration())
                            #if DEBUG
                            // Splits the blank-pane failure space in half: with
                            // this line the host did send and any loss is
                            // downstream; without it nothing ever arrived.
                            dlog("peer.relay.firstByte path=shared bytes=\(chunk.payload.count)")
                            #endif
                        }
                        pumpStage.enter(.deliveringOutput, bytes: chunk.payload.count)
                        do {
                            try await deliverPtyData(chunk.payload, receivedAtNs)
                        } catch {
                            pumpStage.enter(.ended)
                            disconnect("hostToRelay-enqueue-failed error=\(error)")
                            return
                        }
                        pumpStage.enter(.receiving, "shared")
                    }
                    pumpStage.enter(.ended)
                    disconnect("hostToRelay-ptyStream-end")
                    return
                }
                // Owned session: read frames directly.
                // Labeled so a relay-write failure breaks the pump loop, not
                // just the switch — a bare `break` inside the switch would keep
                // looping and silently drop frames to a dead writer.
                var endReason = "hostToRelay-loop-end"
                // An authoritative process exit is not a transport failure.
                // Its owner keeps the finished AgentPanel visible, whereas a
                // transport loss invokes onDisconnect so Workspace can recover
                // the still-live daemon session in a fresh pane.
                var notifyDisconnect = true
                // nil until the first PtyData establishes the baseline — without
                // this the initial frame (whose byte_seq may be the attach's
                // non-zero initial_seq) reads as a spurious gap vs 0.
                var expectedByteSeq: UInt64?
                var gapBytesTotal: UInt64 = 0
                var gapCount = 0
                // R3: mutable, not the closure-captured `session` constant —
                // `performResumeHeal` retires this session (Goodbye + close)
                // only once its resumed replacement is already live in
                // `self.session`, so a receive error here can mean either a
                // real disconnect or a deliberate swap to pump up next.
                var currentSession = session
                var currentTag = Self.sessionTag(session)
                var currentGeneration = resumeTransitionGate.currentGeneration()
                pumpLoop: while !Task.isCancelled {
                    let msg: PeerIncomingMessage
                    pumpStage.enter(.receiving, currentTag)
                    do {
                        msg = try await currentSession.receiveNextMessage()
                    } catch {
                        pumpStage.enter(.receiveFailed, currentTag)
                        #if DEBUG
                        while await self.debugHoldsHostToRelayFailure {
                            try? await Task.sleep(nanoseconds: 50_000_000)
                        }
                        #endif
                        await self.notePumpObservedReceiveFailure(of: currentSession)
                        let failedTag = Self.sessionTag(currentSession)
                        if let swapped = await self.session, swapped !== currentSession {
                            RemoteWorkLog.infoOffMain(
                                "Peer heal swap host=\(hostLabel) surface=\(surfaceLabel) retired=\(failedTag) adopted=\(Self.sessionTag(swapped)) sessionGen=\(currentGeneration)"
                            )
                            #if DEBUG
                            // The benign case: a resume-heal retired this
                            // session on purpose. Logged so the fatal case
                            // below can be read as "and this time nothing
                            // had replaced it".
                            dlog("peer.relay.receive.swapAdopted failed=\(failedTag) adopted=\(Self.sessionTag(swapped)) error=\(error)")
                            #endif
                            // Deliberate resume-heal swap, not a failure: adopt
                            // the resumed session and keep pumping. Its wire
                            // byte_seq restarts at 0, so the gap baseline must
                            // reset too — otherwise the first post-resume chunk
                            // reads as a spurious gap against the old session's
                            // trailing byte_seq.
                            currentSession = swapped
                            currentTag = Self.sessionTag(swapped)
                            currentGeneration = resumeTransitionGate.currentGeneration()
                            expectedByteSeq = nil
                            gapBytesTotal = 0
                            gapCount = 0
                            continue pumpLoop
                        }
                        RemoteWorkLog.warningOffMain(
                            "Peer receive failed host=\(hostLabel) surface=\(surfaceLabel) session=\(failedTag) sessionGen=\(currentGeneration) error=\(error)"
                        )
                        if ownsSession {
                            pumpStage.enter(.reconnecting, failedTag)
                        }
                        if ownsSession,
                           await self.reconnectOwnedSession(
                               afterLosing: currentSession, generation: currentGeneration
                           ),
                           let swapped = await self.session, swapped !== currentSession {
                            #if DEBUG
                            dlog("peer.relay.receive.reconnected failed=\(failedTag) adopted=\(Self.sessionTag(swapped))")
                            #endif
                            currentSession = swapped
                            currentTag = Self.sessionTag(swapped)
                            currentGeneration = resumeTransitionGate.currentGeneration()
                            expectedByteSeq = nil
                            gapBytesTotal = 0
                            gapCount = 0
                            continue pumpLoop
                        }
                        if let writer, !(await self.isTorndown) {
                            try? await writer.enqueue(type: kTypeGoodbye, payload: Data("host-error".utf8))
                        }
                        // Carry the error itself, not just the fact that one
                        // happened: `unexpectedEof` (host dropped the socket),
                        // `sessionClosed` (host said goodbye) and `framing`
                        // (protocol desync) look identical in the pane and
                        // want completely different fixes. `heal#` says
                        // whether this was the original session or the Nth
                        // resume replacement.
                        let healCount = await self.resumeHealCount
                        endReason = "hostToRelay-receive-error session=\(failedTag) heal#\(healCount) error=\(error)"
                        break pumpLoop
                    }
                    pumpStage.enter(.handling, RelayPumpStageBox.kind(of: msg))
                    switch msg {
                    case .teamLeaderCommandRequest(let request, let correlationID):
                        // A tm-agent running inside the remote pane can reach
                        // only the remote daemon. The daemon sends this scoped
                        // request back over the already-authenticated peer
                        // session. Run the control call beside the receive loop:
                        // a slow team command must not stop PtyData or unrelated
                        // leader requests from being received. The gate still
                        // pins execution and response to this exact connection.
                        let commandSession = currentSession
                        Task.detached(priority: .userInitiated) { [weak self] in
                            guard let self,
                                  await self.leaderSessionGate.acquireCommand() else { return }
                            guard !Task.isCancelled,
                                  let liveSession = await self.session,
                                  liveSession === commandSession else {
                                await self.leaderSessionGate.releaseCommand()
                                return
                            }
                            let response = await GhosttyPaneSurfaceProvider
                                .handleRemoteLeaderCommand(request)
                            guard !Task.isCancelled,
                                  let responseSession = await self.session,
                                  responseSession === commandSession else {
                                await self.leaderSessionGate.releaseCommand()
                                return
                            }
                            do {
                                try await commandSession.sendTeamLeaderCommandResponse(
                                    response,
                                    correlationID: correlationID
                                )
                            } catch {
                                #if DEBUG
                                dlog("peer.relay.leaderResponse.failed error=\(error)")
                                #endif
                                RemoteWorkLog.warningOffMain(
                                    "Remote leader response failed: \(error)"
                                )
                            }
                            await self.leaderSessionGate.releaseCommand()
                        }
                        continue pumpLoop
                    // Forward only this surface's output. Other-surface PtyData
                    // (never expected on a single-attach owned session, but the
                    // guard makes a shared session's stray frame a drop, not a
                    // mis-echo to the wrong pane's relay) falls to `default`.
                    case .ptyData(let sid, let byteSeq, let data, _, _) where sid == mySurfaceID:
                        // Take the optional timestamp before any gap or resume
                        // bookkeeping. Disabled diagnostics take no timestamp.
                        let receivedAtNs = PeerFederationSettings.outputPathTelemetryEnabled
                            ? DispatchTime.now().uptimeNanoseconds : nil
                        // P9 gap detection: a byte_seq that jumps past the end of
                        // the previous frame means the host's broadcast dropped
                        // (Lagged) the bytes in between under load — the terminal
                        // is now truncated. Surface it here (heal = P9.2).
                        if let expected = expectedByteSeq, byteSeq > expected {
                            let gap = byteSeq - expected
                            gapBytesTotal += gap
                            gapCount += 1
                            telemetryStore.noteGap(bytes: gap)
                            // Rate-limited: a heavy flood drops thousands of
                            // chunks/sec; logging every one floods the debug
                            // ring (opening its circuit breaker and dropping
                            // OTHER events, including the heal logs). One line
                            // per 500 gaps is enough to see truncation happening.
                            if gapCount == 1 || gapCount % 500 == 0 {
                                #if DEBUG
                                // "peer.relay.gap" is on DebugEventLog's circuit-breaker
                                // bypass whitelist — a flood that trips the 500 logs/s
                                // breaker must not also swallow the one line that explains
                                // why the pane just went blank.
                                dlog("peer.relay.gap #\(gapCount) dropped=\(gap) totalDropped=\(gapBytesTotal) — host broadcast Lag (content truncated)")
                                #endif
                                // `.info`, not `.debug`: this must reach the drawer on
                                // gapCount == 1 regardless of the user's log-level
                                // setting (default .info drops .debug lines), so the
                                // very first drop of a flood is seen at least once —
                                // not just recorded in a file nobody is watching.
                                RemoteWorkLog.infoOffMain(
                                    "Host output lagged — \(gap) bytes dropped (\(gapBytesTotal) total over \(gapCount) gaps); the pane is missing content"
                                )
                            }
                            // Callback (agent) delivery: anchor a capture at
                            // the end of the last DELIVERED chunk, before
                            // this gapped chunk is routed. The pump then
                            // buffers the post-gap stream, and the heal
                            // below adopts the capture (`begin()`), so the
                            // host's replay ring re-carries the dropped
                            // NDJSON bytes plus the buffered ones exactly
                            // once — an NDJSON consumer has no repainting
                            // GridSnapshot to fall back on. Terminal (relay)
                            // delivery keeps its post-gap anchor unchanged.
                            if writer == nil {
                                resumeTransitionGate.beginGapCapture(
                                    generation: currentGeneration
                                )
                            }
                            // P9.2: schedule a debounced redraw heal so a TUI
                            // corrupted by the drop recovers once output settles.
                            await noteGapForHeal(currentGeneration)
                        }
                        expectedByteSeq = byteSeq + UInt64(data.count)
                        // R3: `expectedByteSeq` IS "last processed wire seq" —
                        // the wire position `performResumeHeal` resumes from on
                        // the next heal. Written every chunk (hot path), so a
                        // lock-protected box rather than a MainActor hop.
                        let isBrowsingScrollback = scrollbackBrowse.isBrowsing
                        let route = resumeTransitionGate.route(
                            generation: currentGeneration,
                            endWireSeq: expectedByteSeq!,
                            // Browsing intentionally drops live display bytes;
                            // do not resurrect them if a resume attempt fails.
                            data: isBrowsingScrollback ? Data() : data
                        )
                        // A retired pump may already have decoded one last
                        // frame when another task commits the replacement. It
                        // is not output from the current session, so do not let
                        // it advance current-generation health counters or the
                        // last-host-byte timestamp.
                        if case .staleGeneration = route { break }
                        if self.ioStats.noteReceived(data.count) {
                            await self.noteReconnectOutputRecovery(generation: currentGeneration)
                            #if DEBUG
                            dlog("peer.relay.firstByte path=owned bytes=\(data.count)")
                            #endif
                        }
                        // While a scrollback window is on display, live
                        // bytes must not paint over it. They are DROPPED,
                        // not buffered: the browse-exit render (offset 0)
                        // is the host's own current screen, so nothing is
                        // lost — the same contract tmux's copy-mode has.
                        // Seq accounting above stays live either way.
                        if isBrowsingScrollback {
                            break
                        }
                        switch route {
                        case .forward(let payload), .overflowFlush(let payload):
                            pumpStage.enter(.deliveringOutput, bytes: payload.count)
                            do {
                                try await deliverPtyData(payload, receivedAtNs)
                            } catch {
                                endReason = "hostToRelay-enqueue-failed error=\(error)"
                                break pumpLoop
                            }
                        case .suppress:
                            break
                        case .staleGeneration:
                            // Handled before accounting above. Kept exhaustive
                            // in case the routing code moves independently.
                            break
                        }
                    case .openURL(let sid, let url) where sid == mySurfaceID:
                        await MainActor.run {
                            if let onOpenURL = self.onOpenURL {
                                onOpenURL(url)
                            } else {
                                PeerLinkOpener.shared.openWithoutRoute(url)
                            }
                        }
                    case .surfaceExited(let sid, let exitCode, let signal, let reason)
                        where sid == mySurfaceID:
                        // The capability contract guarantees this follows the
                        // final PtyData, so the callback can finish the agent
                        // immediately without racing any later output.
                        if let onSurfaceExited = await self.onSurfaceExited {
                            await onSurfaceExited(exitCode, signal, reason)
                        }
                        endReason = "surface-exited code=\(exitCode) signal=\(signal) reason=\(reason)"
                        notifyDisconnect = false
                        break pumpLoop
                    case .error(let code, let message):
                        // Protocol errors are connection-scoped (the wire
                        // message has no surface_id). On an owned agent
                        // connection that means this pane can no longer trust
                        // the stream. Surface the host's bounded, secret-free
                        // diagnostic and take the ordinary recovery path.
                        let error = RelayError.ioError("host error \(code): \(message)")
                        await MainActor.run {
                            self.onError?(error)
                        }
                        endReason = "host-error code=\(code) message=\(message)"
                        break pumpLoop
                    case .gridSnapshot(let sid, let hostByteSeq, _, let ansi, _, _) where sid == mySurfaceID:
                        guard let writer else {
                            // Callback (agent) delivery: the wire contract says
                            // an agent surface never emits GridSnapshot, and
                            // rendered-cell ANSI means nothing to an NDJSON
                            // consumer — drop the payload defensively rather
                            // than corrupting the decoder. The seq bookkeeping
                            // still applies: a typed-snapshot host restarts the
                            // wire-seq space after this message, so skipping
                            // the reset would misread the next live chunk as a
                            // gap and schedule a needless heal.
                            await MainActor.run { self.attachInitialSeq = hostByteSeq }
                            expectedByteSeq = 0
                            _ = resumeTransitionGate.resetWireSeq(
                                generation: currentGeneration
                            )
                            #if DEBUG
                            dlog("peer.relay.callback.gridSnapshot.ignored bytes=\(ansi.count)")
                            #endif
                            break
                        }
                        // The host just proved it speaks the grid model —
                        // scrollback browsing may engage from here on.
                        scrollbackBrowse.markHostCapable()
                        await noteHostResync()
                        // Typed fresh-attach keyframe (grid.snapshot.v1).
                        // ESC[3J first: repeated attaches used to stack one
                        // stale screen per open into the viewer's local
                        // scrollback, and only the typed form can safely
                        // clear it — an untyped byte stream might be
                        // mid-escape. Then the rendered screen itself.
                        var payload = Data([0x1b, 0x5b, 0x33, 0x4a]) // ESC [ 3 J
                        payload.append(ansi)
                        // Reset the gap baseline to wire zero, NOT to the
                        // snapshot's host-absolute byte_seq: `expectedByteSeq`
                        // lives in the per-attach wire space, and a host on
                        // the typed path spends no wire seq on the snapshot —
                        // the first live PtyData after this message starts at
                        // byte_seq 0. This mid-stream keyframe moves the
                        // absolute anchor, so retain it for a later resume
                        // before resetting the wire baseline. Without the
                        // reset every attach
                        // would read as a jump, fire a spurious gap log, and
                        // schedule a needless redraw heal.
                        await MainActor.run { self.attachInitialSeq = hostByteSeq }
                        expectedByteSeq = 0
                        _ = resumeTransitionGate.resetWireSeq(
                            generation: currentGeneration
                        )
                        if self.ioStats.noteReceived(payload.count) {
                            #if DEBUG
                            dlog("peer.relay.firstByte path=owned-snapshot bytes=\(payload.count)")
                            #endif
                        }
                        do {
                            try await writer.enqueue(type: kTypePtyData, payload: payload)
                            self.ioStats.noteEnqueued(payload.count)
                        } catch {
                            endReason = "hostToRelay-enqueue-failed error=\(error)"
                            break pumpLoop
                        }
                    case .scrollbackChunk(let sid, let effOffset, let ansi, let atTop, _) where sid == mySurfaceID:
                        // Callback delivery never requests a scrollback browse
                        // (no relay wheel events exist to start one), so a
                        // stray chunk has no pane to paint — drop it.
                        guard let writer else { break }
                        // One browse window (or, at offset 0, the live
                        // screen again). The render is a full replacement —
                        // clear+home first — so it goes down the same relay
                        // byte pipe as everything else.
                        let outcome = scrollbackBrowse.noteChunk(
                            effectiveOffset: effOffset,
                            atTop: atTop
                        )
                        if outcome.paint {
                            do {
                                try await writer.enqueue(type: kTypePtyData, payload: ansi)
                            } catch {
                                endReason = "hostToRelay-enqueue-failed error=\(error)"
                                break pumpLoop
                            }
                        }
                        if let move = outcome.viewport {
                            await MainActor.run { self.moveLocalViewport(move) }
                        }
                        #if DEBUG
                        dlog("peer.relay.scrollback offset=\(effOffset) atTop=\(atTop) browsing=\(outcome.browsingAfter) paint=\(outcome.paint)")
                        #endif
                        // A wheel step that landed mid-flight parked its
                        // target; chase it now that the wire is free.
                        if let next = outcome.followUp {
                            try? await session.requestScrollback(
                                surfaceID: mySurfaceID,
                                offsetRows: next
                            )
                        }
                    case .hostStats(let stats):
                        // About the machine, not this pane, so it does not go
                        // to the relay — it lands in the host-keyed store the
                        // titlebar reads. Only for a session that knows which
                        // host it reached.
                        if let hostKey = await self.hostKey {
                            await MainActor.run {
                                PeerHostStatsStore.shared.record(stats, for: hostKey)
                            }
                        }
                        // The same push names the surfaces that run an agent
                        // CLI; this pane cares only about its own.
                        let agentCLI = stats.surfaceAgents
                            .first(where: { $0.surfaceID == mySurfaceID })
                            .map(\.cli)
                        await MainActor.run { self.noteRemoteAgentCLI(agentCLI) }
                    case .relayTelemetry(let sample):
                        telemetryStore.record(sample, surfaceID: mySurfaceID)
                    case .goodbye:
                        if let writer {
                            try? await writer.enqueue(type: kTypeGoodbye, payload: Data("host-goodbye".utf8))
                        }
                        // Tear down now so the sibling relayToHost task unblocks
                        // immediately instead of hanging until the heartbeat (~30s).
                        disconnect("host-goodbye")
                        return
                    default:
                        break
                    }
                }
                pumpStage.enter(.ended)
                if notifyDisconnect {
                    disconnect(endReason)
                } else {
                    disconnectWithoutRecovery(endReason)
                }
            }

            // Relay → host: read frames from relay socket, forward to
            // PeerSession. Exists only in relay delivery — callback mode has
            // no relay socket to read, and its input path is `sendRemoteKeys`.
            let relayToHost: Task<Void, Never>?
            if let reader, let resizeCoalescer {
            relayToHost = Task.detached(priority: .userInitiated) {
                var inputStallGate = RelayStallLogGate()
                // Threshold 0: every helper report is already a sustained
                // stall by the helper's own 200ms bar. What this gate adds is
                // the part the app must not delegate: a remote process's
                // throttle is not a trust boundary, and a hostile or looping
                // helper could otherwise write a log line per frame.
                // Known trade: the gate samples at RECEIPT time, so two
                // legitimate reports arriving back-to-back after a backlog
                // (slow sendInput ahead of them) log once — the suppressed
                // episode still lands in the totals the next line carries.
                var helperStallGate = RelayStallLogGate(
                    thresholdNanos: 0,
                    minIntervalNanos: RelayStallLogGate.defaultMinIntervalNanos
                )
                var inputSendFailures: UInt64 = 0
                var inputSender = PeerRelayInputSender(
                    slot: self.currentSessionSlot, surfaceID: surfaceID, reconnects: ownsSession
                )
                do {
                    for try await frame in reader.frames() {
                        if frame.type == kTypeKeyInput {
                            // The frame has left the helper-stream backlog
                            // before any MainActor/session work can suspend.
                            inputBacklog.noteDequeued()
                        }
                        // Classify the frame by the session generation that
                        // owned it when processing began. sendInput suspends;
                        // a resume-heal during that await must not relabel an
                        // old-session stall as a sample from the replacement.
                        let inputGeneration = resumeTransitionGate.currentGeneration()
                        if Task.isCancelled {
                            if frame.type == kTypeKeyInput {
                                let elapsed = DispatchTime.now().uptimeNanoseconds - frame.readAtNs
                                inputLatencyStats.record(.init(
                                    generation: inputGeneration,
                                    queueNs: elapsed, sessionAccessNs: nil, browseExitNs: nil,
                                    sendNs: nil, totalNs: elapsed, outcome: .cancelled
                                ))
                            }
                            break
                        }
                        switch frame.type {
                        case kTypeKeyInput:
                            let dequeuedAt = DispatchTime.now().uptimeNanoseconds
                            var sessionAccessNs: UInt64?
                            var browseExitNs: UInt64?
                            var sendNs: UInt64?
                            var completedAt: UInt64?
                            var outcome: RelayInputLatencyStats.Outcome = .noSession
                            defer {
                                inputLatencyStats.record(.init(
                                    generation: inputGeneration,
                                    queueNs: dequeuedAt - frame.readAtNs,
                                    sessionAccessNs: sessionAccessNs, browseExitNs: browseExitNs,
                                    sendNs: sendNs,
                                    totalNs: (completedAt ?? DispatchTime.now().uptimeNanoseconds) - frame.readAtNs,
                                    outcome: outcome
                                ))
                            }
                            // R3: read the CURRENT session, not the one captured
                            // when pumping started — a resume-heal may have
                            // swapped it out from under this pane transparently.
                            let accessStartedAt = DispatchTime.now().uptimeNanoseconds
                            let currentSession = self.currentSessionSlot.snapshot()
                            sessionAccessNs = DispatchTime.now().uptimeNanoseconds - accessStartedAt
                            guard let current = currentSession else { break }
                            // Typing while browsing scrollback exits the
                            // browse first (offset-0 render restores the
                            // live screen), then the key goes through — the
                            // same "any input snaps back to live" rule as
                            // tmux copy-mode's q.
                            if let exit = scrollbackBrowse.requestForExit() {
                                let browseStartedAt = DispatchTime.now().uptimeNanoseconds
                                try? await current.requestScrollback(
                                    surfaceID: surfaceID,
                                    offsetRows: exit
                                )
                                browseExitNs = DispatchTime.now().uptimeNanoseconds - browseStartedAt
                            }
                            let sendStartedAt = DispatchTime.now().uptimeNanoseconds
                            do {
                                try await inputSender.send(
                                    frame.payload, readAtNs: frame.readAtNs, on: current,
                                    onFailure: { await self.noteKeySendFailure(on: $0, error: $1) }
                                )
                                completedAt = DispatchTime.now().uptimeNanoseconds
                                outcome = .sent
                            } catch {
                                completedAt = DispatchTime.now().uptimeNanoseconds
                                outcome = error is CancellationError ? .cancelled : .failed
                                // Don't tear down on a single dropped keystroke, but
                                // make the loss visible instead of silently swallowing.
                                #if DEBUG
                                dlog("peer.relay.sendInput.failed error=\(error)")
                                #endif
                                inputSendFailures &+= 1
                                if inputSendFailures == 1 || inputSendFailures % 100 == 0 {
                                    RemoteWorkLog.warningOffMain(
                                        "Peer key input dropped — send failed (\(inputSendFailures) total): \(error) host=\(hostLabel) surface=\(surfaceLabel) session=\(Self.sessionTag(current)) pump=\(pumpStage.describe())"
                                    )
                                }
                            }
                            // A slow send is the input-path counterpart of the
                            // writer stall above: the wire, the remote session,
                            // or its MainActor is briefly wedged while typed
                            // keys pile up in the reader's unbounded stream.
                            // This episode record is the only production trace
                            // that path leaves.
                            let sendEndedAt = completedAt!
                            sendNs = sendEndedAt - sendStartedAt
                            if inputStallGate.recordEpisode(
                                durationNanos: sendEndedAt &- sendStartedAt, now: sendEndedAt
                            ) {
                                let backlog = inputBacklog.snapshot().currentFrames
                                RemoteWorkLog.infoOffMain(
                                    "Peer input stalled — a key frame took \((sendEndedAt &- sendStartedAt) / 1_000_000)ms to send (\(backlog) frames queued behind it); typing lagged briefly"
                                )
                            }
                        case kTypeResize where frame.payload.count >= 4:
                            let cols = UInt32(UInt16(littleEndian: frame.payload.withUnsafeBytes {
                                $0.loadUnaligned(fromByteOffset: 0, as: UInt16.self)
                            }))
                            let rows = UInt32(UInt16(littleEndian: frame.payload.withUnsafeBytes {
                                $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self)
                            }))
                            await resizeCoalescer.submit(cols: cols, rows: rows)
                        case kTypeStall where frame.payload.count >= 16:
                            // The helper rate-limits its reports to one per
                            // 5s, but that throttle runs in a process this
                            // app did not verify — gate again here so a
                            // hostile or looping helper cannot flood the
                            // production log one line per frame.
                            let stallMs = UInt64(littleEndian: frame.payload.withUnsafeBytes {
                                $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
                            })
                            let helperTotalOut = UInt64(littleEndian: frame.payload.withUnsafeBytes {
                                $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)
                            })
                            if helperStallGate.recordEpisode(
                                durationNanos: stallMs &* 1_000_000,
                                now: DispatchTime.now().uptimeNanoseconds
                            ) {
                                RemoteWorkLog.infoOffMain(
                                    "Relay terminal write stalled — writing to the local pane took \(stallMs)ms (\(helperTotalOut) bytes relayed so far); the local renderer was not draining"
                                )
                            }
                        case kTypeGoodbye:
                            await resizeCoalescer.flushNow()
                            // Owned session only: a Goodbye on the shared
                            // subscription session would tear it down for every
                            // sibling pane. On the shared path disconnect() below
                            // just deregisters this surface from the demux.
                            if ownsSession, let current = await self.session {
                                try? await current.sendGoodbye(reason: "relay disconnected")
                            }
                            // Tear down now so the sibling hostToRelay task unblocks
                            // immediately instead of hanging until the heartbeat (~30s).
                            disconnect("relay-goodbye")
                            return
                        default:
                            break
                        }
                    }
                } catch {
                    // The normal teardown path also arrives here after the relay
                    // fd is closed. `disconnect()` below owns the user-visible state.
                }
                await resizeCoalescer.flushNow()
                disconnect("relayToHost-end")
            }
            } else {
                relayToHost = nil
            }

            _ = await hostToRelay.result
            if let relayToHost { _ = await relayToHost.result }
            writer?.stop()
            reader?.stop()
            await resizeCoalescer?.cancel()
            await gapHealScheduler?.cancel()
        }
    }

    // ── R3 resume heal (peer-relay-bulk-loss) ─────────────────────────
    //
    // The P9.2 gap-heal action. A host broadcast-Lag drop means bytes are
    // gone from the live stream for good — nudging the remote PTY size (the
    // pre-R3 fix) only forces the child to redraw its CURRENT state, so the
    // truncated scrollback stays lost. This reconnects instead: a fresh
    // transport + handshake to the same host, then AttachSurface on the
    // SAME surface_id with `resume_from_seq` set to the exact wire position
    // this pane last processed (translated into the host's absolute seq
    // space via `attachInitialSeq` — see `PeerServer.swift`'s wire↔host
    // mapping doc), so the host's replay ring streams the missing bytes
    // back before live data resumes.
    //
    // Deliberately a NEW session, not a re-attach on the live one: the live
    // session's `hostToRelay` pump keeps an outstanding `receiveNextMessage`
    // in flight essentially the whole time (that's how the gap that
    // triggered this heal was even observed), and `PeerSession.attachSurface`
    // is a direct-response RPC that rejects a concurrent receive
    // (`concurrentReceiveOperation`) — see the file header. Racing that
    // guard, or interrupting the in-flight receive to clear it, tears down
    // the live session's transport, which is exactly the resource this pane
    // still needs while the resume attach is in flight. Host-side, this is
    // safe: `attached` (`connection.rs`) is scoped per TCP connection, not
    // per surface, so a second connection attaching the same surface_id
    // never collides with the still-live one — it simply gets its own
    // subscriber + replay snapshot.
    private func performResumeHeal(reason: String, generation: UInt64) async {
        guard !isTorndown, !resumeInFlight,
              resumeTransitionGate.currentGeneration() == generation
        else { return }
        resumeInFlight = true
        defer { resumeInFlight = false }

        // A reverse leader request must answer on the same authenticated
        // connection that delivered it. Wait before capturing `oldSession`,
        // and keep exclusive ownership until the replacement is committed and
        // the old transport is retired. This closes #292's lag/heal/RPC race.
        guard await leaderSessionGate.acquireHeal() else { return }
        guard !Task.isCancelled, !isTorndown,
              resumeTransitionGate.currentGeneration() == generation
        else {
            await leaderSessionGate.releaseHeal()
            return
        }
        await performResumeHealExclusively(
            reason: reason, generation: generation
        )
        await leaderSessionGate.releaseHeal()
    }

    private func performResumeHealExclusively(
        reason: String, generation oldGeneration: UInt64
    ) async {
        guard !isTorndown, let oldSession = session,
              resumeTransitionGate.currentGeneration() == oldGeneration
        else { return }

        guard ownsSession else {
            // Shared (workspace-mirror) session: this pane doesn't own the
            // transport — WorkspaceMirror does, on behalf of every sibling
            // pane attached to it — so a resume re-attach isn't reachable
            // from here without that controller's cooperation (out of R3's
            // scope; see the task's file-scope note). Fall back to the
            // pre-R3 resize nudge so mirror panes keep SOME heal instead of
            // silently losing the one they already had: real bytes stay
            // lost, but the pane at least redraws its current state.
            guard let size = await resizeCoalescer?.snapshotSize(), size.cols > 1 else { return }
            #if DEBUG
            dlog("peer.relay.gap.heal.sharedFallback nudge redraw reason=\(reason) cols=\(size.cols) rows=\(size.rows)")
            #endif
            let preferSmallest = PeerFederationSettings.prefersSmallestGrid
            try? await oldSession.sendResize(
                surfaceID: surfaceID, cols: size.cols - 1, rows: size.rows,
                preferSmallestGrid: preferSmallest
            )
            try? await oldSession.sendResize(
                surfaceID: surfaceID, cols: size.cols, rows: size.rows,
                preferSmallestGrid: preferSmallest
            )
            return
        }
        guard let oldTransport = transport else { return }
        let transportRevision = ownedTransportRevision
        let dialedPath = hostSockPath

        let size = await resizeCoalescer?.snapshotSize() ?? (remoteCols, remoteRows)
        guard transportRevision == ownedTransportRevision else { return }

        let newConnection: PeerRelayConnection
        do {
            newConnection = try await Self.connect(hostSockPath: dialedPath)
        } catch {
            #if DEBUG
            dlog("peer.relay.gap.heal.resume.connectFailed error=\(error)")
            #endif
            // A callback-delivery gap capture is buffering the live stream
            // while it waits for this heal. The heal cannot proceed, so
            // flush the capture back out — a transient connect failure must
            // not leave the pane suppressed forever. The gap stays lost,
            // which is where every path started.
            if let capture = resumeTransitionGate.activeGapCapture(
                generation: oldGeneration
            ) {
                await abortResumeTransition(capture)
            }
            return
        }
        guard !isTorndown, transportRevision == ownedTransportRevision else {
            await newConnection.cancel()
            return
        }
        // A different host process answered: the session this heal would
        // resume is gone with the old one. Leave the pane to the owned
        // reconnect, which handles a restart, the same way a failed connect
        // does.
        guard PeerHostInstanceContinuity.compare(
            remembered: hostInstanceID, observed: newConnection.hostInstanceID
        ) != .restarted else {
            await newConnection.cancel()
            if let capture = resumeTransitionGate.activeGapCapture(
                generation: oldGeneration
            ) {
                await abortResumeTransition(capture)
            }
            return
        }

        // Take an exact hand-off boundary after the connection round trip.
        // From here until commit/abort, the old pump advances sequence
        // accounting but buffers its display bytes. A successful new attach
        // replays those bytes, while a failed attach flushes the old bytes in
        // order. This closes the attach-RPC race that used to paint both.
        //
        // Gating: an older host that never advertised replay.ring.v1 has no
        // replay ring to serve a resume from, so this client doesn't rely on
        // it silently ignoring the field — 0 asks for the same full-snapshot
        // attach a fresh connection would get anyway.
        //
        // `&+`, not `+`: the host derives `initialByteSeq` with a *wrapping*
        // subtraction (`tapSeq &- initial.count`, see
        // `GhosttyPaneSurfaceProvider.attach`), so on a fresh hub — where the
        // replayed snapshot is longer than everything the tap has ever
        // emitted — `attachInitialSeq` legitimately sits just below
        // `UInt64.max`. Re-adding the wire offset is the modular inverse that
        // lands back on the real host seq, so it must wrap too; a trapping `+`
        // crashed the whole app here (arithmetic overflow) on the first gap
        // heal of such an attach, and since the heal IS the recovery path, the
        // pane could never come back.
        // `begin()` adopts a pump-opened gap capture when one is buffering
        // (callback delivery): the transition then anchors at the last
        // DELIVERED byte, so the resume below asks the ring for the dropped
        // bytes too. Without one it anchors at the current position — the
        // unchanged terminal behavior.
        guard let transition = resumeTransitionGate.begin(
            generation: oldGeneration
        ) else {
            await newConnection.cancel()
            return
        }
        let resumeFromSeq: UInt64 = hostSupportsReplayRing
            ? (attachInitialSeq &+ transition.resumeWireSeq)
            : 0

        #if DEBUG
        dlog("peer.relay.gap.heal.resume reason=\(reason) resumeFromSeq=\(resumeFromSeq) gated=\(hostSupportsReplayRing) cols=\(size.cols) rows=\(size.rows)")
        #endif

        let outcome: PeerAttachOutcome
        do {
            outcome = try await newConnection.session.attachSurface(
                id: surfaceID,
                mode: .coWrite,
                cols: size.cols,
                rows: size.rows,
                resumeFromSeq: resumeFromSeq,
                preferSmallestGrid: PeerFederationSettings.prefersSmallestGrid
            )
        } catch {
            #if DEBUG
            dlog("peer.relay.gap.heal.resume.attachFailed error=\(error)")
            #endif
            await newConnection.cancel()
            await abortResumeTransition(transition)
            return
        }
        guard outcome.surfaceID == surfaceID, !isTorndown,
              transportRevision == ownedTransportRevision else {
            await newConnection.cancel()
            await abortResumeTransition(transition)
            return
        }
        guard resumeTransitionGate.commit(transition) else {
            // The bounded buffer overflowed while attach was in flight. Its
            // old bytes have already been restored by the pump, so adopting
            // this replay would duplicate them. Keep the old session.
            await newConnection.cancel()
            return
        }

        // Swap BEFORE retiring the old session: `hostToRelay`'s receive-error
        // handler adopts the resumed session by re-reading `self.session`, so
        // it must already be in place by the time the old transport closes
        // and unblocks that pending receive (see the doc comment above).
        await oldSession.stopHeartbeat()
        // Re-check: `stopHeartbeat()` is this method's first suspension point
        // since the last guard, and MainActor cooperative scheduling means
        // `disconnect()` (e.g. the user closed the pane mid-reconnect) could
        // have run and torn everything down while this was suspended. Without
        // this the mutations below would revive session/transport state right
        // after teardown nilled them.
        guard !isTorndown, session === oldSession,
              transportRevision == ownedTransportRevision,
              let newGeneration = resumeTransitionGate.replaceSession(
                  expectedGeneration: transition.generation
              )
        else {
            await newConnection.cancel()
            return
        }
        resumeHealCount += 1
        let retiredTag = Self.sessionTag(oldSession)
        // The slot is the detached input pump's source of truth. Do not let a
        // late resume result install only the MainActor copy after teardown
        // terminally cleared the slot.
        //
        // Nothing drives THIS call site's false branch, and nothing can as the
        // code stands: `clear()` is called only by `disconnect()`, which sets
        // `isTorndown` in the same synchronous body, and both that and this
        // function are MainActor-isolated. The `!isTorndown` guard above and
        // this line have no `await` between them, so teardown cannot interleave
        // here and `replace` cannot return false. (The slot's own false branch
        // is covered directly by `PeerRelayCurrentSessionSlotTests`; what has no
        // coverage is arriving at it from here.) Kept rather than deleted: one
        // suspension point added to that window makes it reachable again, and
        // this is the case it exists for.
        guard currentSessionSlot.replace(
            newConnection.session,
            continuesShell: PeerHostInstanceContinuity.compare(
                remembered: hostInstanceID, observed: newConnection.hostInstanceID
            ) != .restarted
        ) else {
            await newConnection.cancel()
            return
        }
        relayTelemetry.resetRemote()
        session = newConnection.session
        sessionAdoptedAtUptime = ProcessInfo.processInfo.systemUptime
        firstAttachAfterRetargetPending = false
        transport = newConnection.transport
        attachInitialSeq = outcome.initialByteSeq
        portsControlNonce = outcome.portsControlNonce
        hostSupportsReplayRing = newConnection.hostCapabilities.has(PeerCapability.replayRingV1)
        hostInstanceID = newConnection.hostInstanceID
        hostMachineKey = newConnection.hostMachineKey
        onPortsControlNonceChanged?(portsControlNonce)
        await resizeCoalescer?.adopt(
            session: newConnection.session,
            hostKeepsSizeRecord: newConnection.hostCapabilities.has(PeerCapability.ptySizeRecordV1)
        )
        await startHeartbeatMonitoring(session: newConnection.session, transport: newConnection.transport)

        // The host anchored the new attach somewhere other than the exact
        // wire position this pane asked to resume from — bytes the consumer
        // already processed are about to repeat. Tell the owner BEFORE the
        // old transport closes: the pump cannot adopt (and so deliver from)
        // the resumed session until that close unblocks its pending
        // receive, so a callback owner swapping its consumer here always
        // beats the first restarted byte.
        if outcome.initialByteSeq != resumeFromSeq {
            onPtyDeliveryRestart?()
        }

        try? await oldSession.sendGoodbye(reason: "resume-heal reconnect")
        await oldTransport.close()

        #if DEBUG
        dlog("peer.relay.gap.heal.resume.swapped heal#\(resumeHealCount) generation=\(newGeneration) retired=\(retiredTag) adopted=\(Self.sessionTag(newConnection.session)) newInitialSeq=\(outcome.initialByteSeq)")
        #endif
    }

    /// How long the pump gets to notice a closed transport by itself once a
    /// key send has failed on it.
    ///
    /// A pump parked in `receiveNextMessage` fails as soon as the transport
    /// closes. One that is delivering a frame gets back there once the relay
    /// writer takes the frame, and `RelayFrameByteBudget` already logs a
    /// 200ms wait for that as a stall (`RelayStallLogGate`'s default). 2s is
    /// ten of those, and short enough that someone typing into a frozen pane
    /// sees it replaced while still typing. A pump that is slower than this
    /// without being stuck is ended too; its transport was closed either way,
    /// so what it loses is the in-place reconnect, not a working pane.
    nonisolated static let wedgedPumpGraceSeconds: Int64 = 2

    /// Same reason as the mirror's `recoveringPaneGraceClock`: transports die
    /// across system sleep, and a clock that ran through it would call a pump
    /// wedged before it had run at all.
    nonisolated static let wedgedPumpGraceClock = SuspendingClock()

    private func notePumpObservedReceiveFailure(of failedSession: PeerSession) {
        pumpObservedFailureOfSession = failedSession
    }

    /// A key send that failed on a closed transport proves the pane is dead,
    /// and the pump is the only thing that recovers it. Reconnecting from
    /// here would hand a new session to a pump that may never read it: input
    /// would flow, the screen would stay frozen, and liveness would read
    /// `.live` again. So this only checks, after a grace, that the pump got
    /// there; if it did not, the relay ends and its owner replaces the pane,
    /// which is the one way to get a new pump.
    private func noteKeySendFailure(on failedSession: PeerSession, error: Error) {
        guard !(error is CancellationError), ownsSession, !isTorndown,
              session === failedSession,
              wedgedPumpCheckedSession !== failedSession,
              pumpObservedFailureOfSession !== failedSession,
              transport?.isClosed == true
        else { return }
        wedgedPumpCheckedSession = failedSession
        let failedTag = Self.sessionTag(failedSession)
        let label = "host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) session=\(failedTag)"
        RemoteWorkLog.warningOffMain(
            "Peer key send found the transport closed \(label) error=\(error) pump=\(pumpStage.describe()) — giving the pump \(Self.wedgedPumpGraceSeconds)s to notice"
        )
        Task { [weak self] in
            try? await Task.sleep(
                for: .seconds(Self.wedgedPumpGraceSeconds), clock: Self.wedgedPumpGraceClock
            )
            guard let self, !self.isTorndown, self.session === failedSession,
                  self.pumpObservedFailureOfSession !== failedSession
            else { return }
            self.endedOnWedgedPump = true
            RemoteWorkLog.warningOffMain(
                "Peer pump wedged \(label) pump=\(self.pumpStage.describe()) — it never noticed the closed transport; ending the relay so the pane is replaced"
            )
            self.disconnect(reason: "pump-wedged session=\(failedTag)")
        }
    }

    /// Recover an owned pane in place after its transport dies. The local
    /// relay helper and Ghostty surface remain alive while this retries, so
    /// the same pane resumes once the same remote surface is reachable.
    /// Workspace-mirror panes use their controller's shared reconnect loop.
    private func reconnectOwnedSession(
        afterLosing failedSession: PeerSession,
        generation failedGeneration: UInt64
    ) async -> Bool {
        guard ownsSession, !isTorndown, session === failedSession else {
            // Teardown clears `session`; nil means this pane ended, not that a
            // replacement took over.
            return session != nil && session !== failedSession
        }
        guard resumeTransitionGate.currentGeneration() == failedGeneration else {
            return session !== failedSession
        }
        // From here to the return, this pane is RECONNECTING rather than
        // live — the distinction the workspace mirror reads before it keeps
        // a pane instead of respawning it. That includes time parked on a
        // retired lease: the mirror must watch such a pane, not respawn it.
        reconnectInFlight = true
        #if DEBUG
        ownedReconnectLoopStarts += 1
        let reconnectStartedAt = Date()
        defer {
            dlog("peer.relay.reconnect.return elapsed=\(String(format: "%.3f", Date().timeIntervalSince(reconnectStartedAt))) swapped=\(session !== failedSession) failed=\(Self.sessionTag(failedSession))")
        }
        #endif
        defer {
            reconnectInFlight = false
            // A retarget's first attach happens inside this loop. However the
            // loop ends — attached, refused, swapped by a heal, or stopped —
            // a later, unrelated disconnect must retry a refusal as usual.
            firstAttachAfterRetargetPending = false
        }
        RemoteWorkLog.infoOffMain(
            "Peer reconnect start host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) failedSession=\(Self.sessionTag(failedSession)) sessionGen=\(failedGeneration) transportGen=\(ownedTransportGeneration)"
        )
        await failedSession.stopHeartbeat()
        // The circuit otherwise recovered only on the pane's first byte ever,
        // so each host drop in a long flood lengthened the backoff until the
        // circuit opened. Time survived, not bytes seen: a sick host that
        // attaches, sends its snapshot and drops must keep backing off.
        if Self.failedSessionEarnedRecovery(
            adoptedAt: sessionAdoptedAtUptime, failedAt: ProcessInfo.processInfo.systemUptime
        ) {
            reconnectCircuit.recordRecovery()
        }
        guard await ownedReconnectMayProceed(afterLosing: failedSession) else {
            return session !== failedSession
        }
        guard resumeTransitionGate.currentGeneration() == failedGeneration else {
            return session !== failedSession
        }
        var didRefreshTransport = false
        var tunnelUpsAtLastAttempt = ownedTunnel?.upTransitionCount ?? 0
        while await ownedReconnectMayProceed(afterLosing: failedSession) {
            guard let next = reconnectCircuit.nextAttempt() else {
                if Self.circuitOpenDisposition(
                    tunnelState: ownedTunnel?.currentState, canPark: onOwnedTunnelGaveUp != nil
                ) == .waitForTunnel, await waitForRestartingOwnedTunnel(failedSession) {
                    // The tunnel this pane rides came back on its own; its
                    // attempts so far were spent against a dead route.
                    reconnectCircuit.recordRecovery()
                    tunnelUpsAtLastAttempt = ownedTunnel?.upTransitionCount ?? 0
                    RemoteWorkLog.infoOffMain(
                        "Peer reconnect re-armed host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) — the tunnel is back"
                    )
                    continue
                }
                // A tunnel that gave up means the host is unreachable, which
                // is a host-level loss, not this pane's. Ending the pane here
                // closed a Project's leader, dropped its agents and let an
                // emptied workspace fill with a local shell; the restored
                // panes then landed beside it. Park the pane the way a
                // deliberate host disconnect does, so the replacement
                // transport reattaches it where it is.
                // Judged again: the wait above ends on the tunnel's verdict.
                if Self.circuitOpenDisposition(
                    tunnelState: ownedTunnel?.currentState, canPark: onOwnedTunnelGaveUp != nil
                ) == .parkUntilHostAnswers, let gaveUp = onOwnedTunnelGaveUp {
                    gaveUp()
                    if awaitingTransportReplacement {
                        RemoteWorkLog.infoOffMain(
                            "Peer reconnect parked host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) — the tunnel gave up; waiting for the host to answer"
                        )
                        await parkUntilTransportReplaced()
                        reconnectCircuit.recordRecovery()
                        tunnelUpsAtLastAttempt = ownedTunnel?.upTransitionCount ?? 0
                        continue
                    }
                }
                RemoteWorkLog.warningOffMain(
                    "Peer reconnect circuit open host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) attempts=\(reconnectCircuit.attempts)"
                )
                break
            }
            let attempt = next.attempt
            let delay = next.delaySeconds
            if delay > 0 {
                // The pump waits inside this call, so a heal that commits a
                // replacement during the backoff would go unread until the
                // delay ends; the host then drops the unread session and the
                // next backoff is longer. Wake as soon as the session moves,
                // or as soon as the tunnel comes back.
                await sleepUnlessSessionReplaced(
                    failedSession, seconds: delay, tunnelUpsAtLastAttempt: tunnelUpsAtLastAttempt
                )
            }
            guard await ownedReconnectMayProceed(afterLosing: failedSession) else { break }
            tunnelUpsAtLastAttempt = ownedTunnel?.upTransitionCount ?? 0
            RemoteWorkLog.infoOffMain(
                "Peer reconnect attempt host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) n=\(attempt) delay=\(delay) sessionGen=\(failedGeneration) transportGen=\(ownedTransportGeneration)"
            )
            onReconnecting?(attempt)
            let transportRevision = ownedTransportRevision
            let result = await attemptOwnedSessionReconnect(
                from: failedSession, generation: failedGeneration,
                transportRevision: transportRevision
            )
            guard transportRevision == ownedTransportRevision else { continue }
            if case .connected = result {
                firstAttachAfterRetargetPending = false
                onReconnected?()
                RemoteWorkLog.infoOffMain("Remote pane reconnected on attempt \(attempt)")
                RemoteWorkLog.infoOffMain(
                    "Peer reconnect success host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) n=\(attempt) sessionGen=\(resumeTransitionGate.currentGeneration()) transportGen=\(ownedTransportGeneration)"
                )
                return true
            }
            if case .hostRestartedSurfaceGone = result {
                // Retrying cannot bring back a shell that ended with the old
                // host process; end now so the banner says so at once.
                hostRestartEndedSurface = true
                RemoteWorkLog.warningOffMain(
                    "Peer reconnect ended host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) — the host restarted and this surface is gone"
                )
                break
            }
            if case .surfaceRejected = result, firstAttachAfterRetargetPending {
                // Across a replaced transport a refusal usually means the host
                // restarted and the surface is gone. Retrying the same id would
                // spend the whole circuit (about two minutes) before the pane
                // ends and its banner offers Reconnect; ending now offers it at
                // once.
                firstAttachAfterRetargetPending = false
                retargetedSurfaceWasRejected = true
                RemoteWorkLog.warningOffMain(
                    "Peer reconnect ended host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) — the replacement host transport no longer offers this surface"
                )
                break
            }
            reconnectCircuit.recordFailure()
            if case .refreshTransport = result, !didRefreshTransport {
                didRefreshTransport = true
                await refreshOwnedTransportForReconnect(reason: "owned peer reconnect failed")
            }
            if attempt <= 3 || attempt % 10 == 0 {
                RemoteWorkLog.warningOffMain(
                    "Peer reconnect failed host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) n=\(attempt) sessionGen=\(failedGeneration) transportGen=\(ownedTransportGeneration)"
                )
            }
        }
        return session !== failedSession
    }

    private func sleepUnlessSessionReplaced(
        _ failedSession: PeerSession,
        seconds: TimeInterval,
        tunnelUpsAtLastAttempt: Int
    ) async {
        await Self.waitOutBackoff(seconds: seconds) {
            !isTorndown && session === failedSession && (ownedTransportMayReconnect?() ?? true)
                && (ownedTunnel?.upTransitionCount ?? 0) == tunnelUpsAtLastAttempt
        }
    }

    /// The tunnel currently pooled for this pane's host, which after a
    /// replacement is no longer the one the pane first attached through.
    private var ownedTunnel: PeerSSHTunnel? {
        hostKey.flatMap { PeerPaneHostRegistry.shared.activeLease(forKey: $0)?.tunnel }
    }

    enum CircuitOpenDisposition: Equatable {
        /// The tunnel is still restarting on its own; its verdict decides.
        case waitForTunnel
        /// The tunnel gave up: the host is gone, not this pane. Park it.
        case parkUntilHostAnswers
        /// The tunnel is up (the host refused this pane) or was stopped on
        /// purpose, or no owner can preserve the pane: end it on its banner.
        case end
    }

    /// What a pane does once its own reconnect attempts are spent.
    nonisolated static func circuitOpenDisposition(
        tunnelState: PeerSSHTunnelState?,
        canPark: Bool
    ) -> CircuitOpenDisposition {
        guard let tunnelState else { return .end }
        if isRestarting(tunnelState) { return .waitForTunnel }
        if case .failed = tunnelState, canPark { return .parkUntilHostAnswers }
        return .end
    }

    /// Lets the owning pane mark itself preserved-for-the-host before the
    /// reconnect loop parks it. Relay-helper panes park; callback panes have
    /// no helper to keep, end, and rebuild in place through the same mark.
    var onOwnedTunnelGaveUp: (@MainActor () -> Void)?

    /// The circuit budgets this pane's own attempts (about three and a half
    /// minutes), but the tunnel's restart budget is longer (about seven).
    /// Ending the pane while its tunnel is still restarting threw away a
    /// relay the tunnel was about to carry again, leaving a Reconnect banner
    /// for an outage that had already healed. Wait for the tunnel's verdict
    /// instead: true when it came back. A tunnel that gives up ends the pane
    /// as before, and the automatic Retry for the failed host takes over.
    private func waitForRestartingOwnedTunnel(_ failedSession: PeerSession) async -> Bool {
        guard let tunnel = ownedTunnel, Self.isRestarting(tunnel.currentState) else { return false }
        await Self.waitOutBackoff(seconds: Self.tunnelVerdictWaitSeconds, pollSeconds: 0.5) {
            !isTorndown && session === failedSession && (ownedTransportMayReconnect?() ?? true)
                && Self.isRestarting(tunnel.currentState)
        }
        return !isTorndown && session === failedSession && tunnel.currentState == .up
    }

    /// Longer than the tunnel's whole restart budget, so the wait ends on the
    /// tunnel's verdict rather than on this bound.
    nonisolated static let tunnelVerdictWaitSeconds: TimeInterval = 600

    nonisolated static func isRestarting(_ state: PeerSSHTunnelState) -> Bool {
        switch state {
        case .starting, .down, .reconnecting: return true
        case .up, .failed, .stopped: return false
        }
    }

    /// A host advertising `overflow.resync.v1` pauses its output for
    /// `PeerOverflowResync.minSnapshotInterval` and then for the snapshot
    /// capture. That pause reads as a lull, so a short settle reconnected into
    /// the capture and cancelled it. Such a host closes the connection when a
    /// repair fails, so the viewer's heal is only a backstop there.
    static func gapHealDebounceMs(hostResyncsOnOverflow: Bool) -> UInt64 {
        hostResyncsOnOverflow ? 2500 : 400
    }

    static let reconnectRecoverySurvivalSeconds: TimeInterval = 10

    static func failedSessionEarnedRecovery(adoptedAt: TimeInterval, failedAt: TimeInterval) -> Bool {
        failedAt - adoptedAt >= reconnectRecoverySurvivalSeconds
    }

    static func waitOutBackoff(
        seconds: TimeInterval,
        pollSeconds: TimeInterval = 0.1,
        isStillWaiting: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(seconds)
        while isStillWaiting() {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(min(remaining, pollSeconds) * 1_000_000_000))
            if Task.isCancelled { return }
        }
    }

    private func noteReconnectOutputRecovery(generation: UInt64) {
        guard generation == resumeTransitionGate.currentGeneration(),
              reconnectCircuit.attempts > 0 else { return }
        reconnectCircuit.recordRecovery()
        RemoteWorkLog.infoOffMain(
            "Peer reconnect recovered host=\(hostKey?.description ?? hostDisplayName) surface=\(surfaceID.base64EncodedString().prefix(12)) generation=\(generation)"
        )
    }

    nonisolated static func shouldReconnectOwnedSession(
        ownsSession: Bool,
        isTorndown: Bool,
        isCurrentSession: Bool,
        hostLeaseIsActive: Bool
    ) -> Bool {
        ownsSession && !isTorndown && isCurrentSession && hostLeaseIsActive
    }

    /// One reconnect attempt after the old receive loop has already failed.
    /// Unlike gap healing, no old-session bytes can race this attach boundary.
    private func attemptOwnedSessionReconnect(
        from failedSession: PeerSession,
        generation failedGeneration: UInt64,
        transportRevision: UInt64
    ) async -> OwnedReconnectAttemptResult {
        // The outer loop's predicate, re-checked at every await boundary
        // INSIDE the attempt up to the commit; `adoptCommittedSession` takes
        // over after it, since the commit makes `isCurrentSession` false.
        // `connect` and `attachSurface` are exactly
        // where a Disconnect Host lands mid-flight; the original guards
        // rechecked only teardown and session identity, so an attempt that
        // straddled the disconnect could still commit a session against a
        // retired lease — "reconnecting" against the user's explicit
        // disconnect. (Both panel review runs flagged this independently.)
        func stillEligible() -> Bool {
            Self.shouldReconnectOwnedSession(
                ownsSession: ownsSession,
                isTorndown: isTorndown,
                isCurrentSession: session === failedSession,
                hostLeaseIsActive: ownedTransportMayReconnect?() ?? true
            ) && resumeTransitionGate.currentGeneration() == failedGeneration
                && ownedTransportRevision == transportRevision
        }
        guard stillEligible() else { return .failed }
        let dialedPath = hostSockPath
        let size = await resizeCoalescer?.snapshotSize() ?? (remoteCols, remoteRows)
        guard stillEligible() else { return .failed }
        let connection: PeerRelayConnection
        do {
            connection = try await Self.connect(hostSockPath: dialedPath)
        } catch {
            #if DEBUG
            dlog("peer.relay.reconnect.connectFailed error=\(error)")
            #endif
            return .refreshTransport
        }
        guard stillEligible() else {
            await connection.cancel()
            return .failed
        }
        // A gap capture (callback delivery) holds bytes that were never
        // delivered; the transport died before its heal ran. Anchoring the
        // reconnect at the capture's position lets the ring re-carry both
        // the gap and the withheld bytes — `reset()` below then discards
        // the buffer, which is correct only because the replay covers it.
        // Without a capture this is the plain current position, unchanged.
        //
        // The sum is 0 when this pane stopped exactly at host seq 0, and the
        // wire reads 0 as "no resume". A macOS host replays the same bytes
        // for both (seq 0 is its hub's origin). A Rust host hands a fresh
        // attach only its newest 64 KiB, so only a surface that produced
        // more than that while this pane saw none of it loses older bytes;
        // telling the two apart needs a wire field, not a client rewrite.
        //
        // A restarted host may still offer this id (a declared or ensured
        // surface is named, not random), but its seqs count a new process's
        // output. Resuming from an old position there is meaningless, so the
        // pane takes the new shell from its start.
        let hostRestarted = PeerHostInstanceContinuity.compare(
            remembered: hostInstanceID, observed: connection.hostInstanceID
        ) == .restarted
        let resumeFromSeq = hostSupportsReplayRing && !hostRestarted
            ? (attachInitialSeq &+ (resumeTransitionGate.activeGapCapture()?.resumeWireSeq
                                        ?? resumeTransitionGate.currentWireSeq()))
            : 0
        let outcome: PeerAttachOutcome
        do {
            outcome = try await connection.session.attachSurface(
                id: surfaceID, mode: .coWrite, cols: size.cols, rows: size.rows,
                resumeFromSeq: resumeFromSeq,
                preferSmallestGrid: PeerFederationSettings.prefersSmallestGrid
            )
        } catch {
            #if DEBUG
            dlog("peer.relay.reconnect.attachFailed error=\(error)")
            #endif
            await connection.cancel()
            if case PeerSessionError.attachRejected = error {
                return hostRestarted ? .hostRestartedSurfaceGone : .surfaceRejected
            }
            return .refreshTransport
        }
        guard stillEligible() else {
            await connection.cancel()
            return .failed
        }
        guard outcome.surfaceID == surfaceID else {
            await connection.cancel()
            return hostRestarted ? .hostRestartedSurfaceGone : .surfaceRejected
        }

        guard let newGeneration = resumeTransitionGate.replaceSession(
            expectedGeneration: failedGeneration
        ) else {
            await connection.cancel()
            return .failed
        }
        // The generation CAS and gate reset above happen before installation.
        // Old-session chunks already read by the detached pump carry the retired
        // generation and are rejected; the first new-session chunk carries this
        // generation and sees an idle gate.
        //
        // Unreachable for the same reason as the twin guard in
        // `performResumeHealExclusively`: `stillEligible()` above already tests
        // `isTorndown`, the only writer of the slot's terminal state is the
        // MainActor-isolated `disconnect()`, and no `await` separates that
        // check from this line. What teardown during a reconnect actually trips
        // is `stillEligible()`, which
        // `test_ownedReconnectTornDownDuringAttachCancelsWithoutInstalling`
        // covers. Both guards end in "cancel, install nothing", so the outcome
        // alone cannot say which one ran; that test tells them apart by the gate
        // generation, which advances only once `replaceSession` below has run.
        // This stays as the backstop for a future suspension point.
        guard currentSessionSlot.replace(
            connection.session,
            continuesShell: PeerHostInstanceContinuity.compare(
                remembered: hostInstanceID, observed: connection.hostInstanceID
            ) == .same
        ) else {
            await connection.cancel()
            return .failed
        }
        relayTelemetry.resetRemote()
        session = connection.session
        sessionAdoptedAtUptime = ProcessInfo.processInfo.systemUptime
        transport = connection.transport
        attachInitialSeq = outcome.initialByteSeq
        portsControlNonce = outcome.portsControlNonce
        hostSupportsReplayRing = connection.hostCapabilities.has(PeerCapability.replayRingV1)
        hostInstanceID = connection.hostInstanceID
        hostMachineKey = connection.hostMachineKey
        onPortsControlNonceChanged?(portsControlNonce)
        // Same restart contract as `performResumeHeal`: the pump adopts the
        // replacement session only after `reconnectOwnedSession` returns,
        // so this hook always fires before the first restarted byte. A new
        // host process can start its seqs where the request did (both 0), so
        // the position match alone does not prove the stream continued.
        // It fires before the check below: the anchor and host instance were
        // already replaced above, so a later attempt could not see the restart.
        if hostRestarted || outcome.initialByteSeq != resumeFromSeq {
            onPtyDeliveryRestart?()
        }
        guard await adoptCommittedSession(connection) else {
            // Teardown already closed this session. A retired lease did not,
            // so close it here: the pump's receive then fails and its next
            // reconnect parks or stops on the lease like any other.
            if !isTorndown { await connection.cancel() }
            return .failed
        }
        #if DEBUG
        dlog("peer.relay.reconnect.committed generation=\(newGeneration) session=\(Self.sessionTag(connection.session))")
        #endif
        return .connected
    }

    static func reconnectDelaySeconds(attempt: Int) -> Double {
        guard attempt > 1 else { return 0 }
        return min(30, pow(2, Double(min(attempt - 1, 5))))
    }

    private func abortResumeTransition(_ transition: RelayResumeTransitionGate.Transition) async {
        // Ordering holds in both modes for the same reason: while the gate
        // is `.draining`, the pump routes every live chunk INTO the drain
        // buffer instead of delivering it, so these batches cannot be
        // overtaken (and an `.overflowFlush` hand-back atomically ends the
        // drain before the pump delivers the combined batch itself).
        switch ptyDelivery {
        case .callback:
            var pending = resumeTransitionGate.abort(transition)
            while let payload = pending {
                if !payload.isEmpty {
                    // Same accounting contract as the pump's delivery
                    // function: a consumer-less emit is a drop, never an
                    // enqueue.
                    if ptyDataSink.emit(payload) {
                        ioStats.noteEnqueued(payload.count)
                    } else {
                        ioStats.noteDropped(payload.count)
                    }
                }
                pending = resumeTransitionGate.finishDrain(transition)
            }
        case .relaySocket, .manualSurface:
            guard let writer = relayFrameWriter else { return }
            var pending = resumeTransitionGate.abort(transition)
            while let payload = pending {
                if !payload.isEmpty {
                    do {
                        try await writer.enqueue(type: kTypePtyData, payload: payload)
                        ioStats.noteEnqueued(payload.count)
                    } catch {
                        disconnect(reason: "resume-abort-enqueue-failed error=\(error)")
                        return
                    }
                }
                pending = resumeTransitionGate.finishDrain(transition)
            }
        }
    }

    #if DEBUG
    // ── Test seams (PeerRelaySessionCallbackDeliveryTests) ───────────
    //
    // The resume-transition gate's begin/commit/abort normally run inside
    // `performResumeHeal`, which needs a live host to reconnect to. These
    // drive the same gate + delivery paths without one, so the callback
    // mode's exactly-once contract is testable deterministically.

    func beginResumeTransitionForTesting() -> RelayResumeTransitionGate.Transition {
        resumeTransitionGate.begin()
    }

    /// The gate generation, which advances only once `replaceSession` has
    /// committed a replacement. The reconnect path guards the install twice and
    /// both guards end in "cancel, install nothing", so the outcome alone
    /// cannot say which one ran — this can.
    var resumeGenerationForTesting: UInt64 { resumeTransitionGate.currentGeneration() }

    /// How many times this pane started heartbeat monitoring on a session.
    private(set) var heartbeatMonitoringStartsForTesting = 0

    /// Reproduce an unexpected owned transport EOF without tearing down the
    /// pane, relay helper, or host surface. The ordinary pump must reconnect
    /// this exact session and advance its generation.
    @discardableResult
    func debugDropOwnedTransport() -> Bool {
        guard ownsSession, !isTorndown, let transport else { return false }
        Task { await transport.close() }
        return true
    }

    /// The production zombie: the transport closes while the host-to-relay
    /// pump is wedged and never runs its receive-failure path. The pump is
    /// held short of that path until `debugReleaseHostToRelayFailure()`;
    /// teardown does not free it, as it would not free a pump stuck outside
    /// its transport and relay socket.
    @discardableResult
    func debugDropOwnedTransportWithWedgedPump() -> Bool {
        guard ownsSession, !isTorndown, transport != nil else { return false }
        debugHoldsHostToRelayFailure = true
        return debugDropOwnedTransport()
    }

    func debugReleaseHostToRelayFailure() {
        debugHoldsHostToRelayFailure = false
    }

    func commitResumeTransitionForTesting(_ transition: RelayResumeTransitionGate.Transition) -> Bool {
        resumeTransitionGate.commit(transition)
    }

    func adoptCommittedResumeSessionForTesting() {
        resumeTransitionGate.adoptCommittedSession()
    }

    func abortResumeTransitionForTesting(_ transition: RelayResumeTransitionGate.Transition) async {
        await abortResumeTransition(transition)
    }

    /// -1 unless a relay listener was actually bound — the callback-mode
    /// "no listener socket" assertion reads this.
    var listenerFileDescriptorForTesting: Int32 { listenerFd }

    /// `awaitTransportReplacement` without its relay-helper gate. The mock
    /// host harness only drives callback delivery, and the park/retarget loop
    /// under test is the same for both deliveries.
    func awaitTransportReplacementForTesting() {
        awaitingTransportReplacement = true
    }

    /// Whether the owned reconnect loop is still running. A loop parked on a
    /// retired lease and never resumed would hold this true forever.
    var reconnectInFlightForTesting: Bool { reconnectInFlight }

    var ownedReconnectLoopStartsForTesting: Int { ownedReconnectLoopStarts }

    var transportIsClosedForTesting: Bool { transport?.isClosed == true }

    var wedgedPumpCheckIsArmedForTesting: Bool {
        session != nil && wedgedPumpCheckedSession === session
    }

    /// Feeds the key-send failure funnel the error a key send into this
    /// pane's current session would throw, without a relay helper.
    func noteKeySendFailureForTesting(_ error: Error) {
        guard let session else { return }
        noteKeySendFailure(on: session, error: error)
    }
    #endif

    private func disconnect(reason: String, notifyDisconnect: Bool = true) {
        // Multiple teardown paths (writer onFailure, hostToRelay end,
        // relayToHost end) all funnel here; without this guard onDisconnect?()
        // fires 2-3 times per session.
        guard !isTorndown else { return }
        isTorndown = true
        awaitingTransportReplacement = false
        resumeTransportReplacementWaiter()
        #if DEBUG
        // Which teardown path fired first is the key signal for the
        // "heavy input → truncate → pane closes" investigation: e.g. a
        // `hostToRelay-receive-error` right after a `heartbeat.dead` means
        // the heartbeat starved and killed the session under output load.
        // Counters ride along: a disconnect with received=0 says the pane was
        // blank because nothing ever arrived, while received>0 with
        // enqueued<received localizes the loss to the writer/semaphore.
        dlog("peer.relay.disconnect reason=\(reason) ownsSession=\(ownsSession) \(ioSummary)")
        #endif
        // The reason is the whole value here: "heartbeat.dead" and
        // "user closed the pane" produce an identical empty pane, and which
        // one it was decides whether anything is wrong.
        RemoteWorkLog.infoOffMain(
            "Relay session ended: \(reason) surface=\(surfaceID.base64EncodedString().prefix(12)) \(ioSummary)"
        )
        pumpTask?.cancel()
        pumpTask = nil
        relayFrameWriter?.stop()
        relayFrameWriter = nil
        relaySocket?.close()
        relaySocket = nil
        let transport = self.transport
        let session = self.session
        // Clear before closing the owned transport. A detached input pump may
        // have captured an earlier session, but no later frame can start on a
        // session this teardown retired.
        currentSessionSlot.clear()
        relayTelemetry.resetRemote()
        self.session = nil
        self.transport = nil
        if ownsSession {
            // Owned path: this instance created the transport + heartbeat,
            // so it tears them all down.
            Task {
                await session?.stopHeartbeat()
                try? await session?.sendGoodbye(reason: "relay-session teardown")
                await transport?.close()
            }
        } else {
            // Shared path: leave the subscription session/transport/heartbeat
            // alone (the workspace controller owns them and its siblings still
            // use them). Only deregister this surface from the demux so its
            // PtyData stream finishes.
            let detach = onSharedDetach
            Task { await detach?() }
        }
        if notifyDisconnect {
            onDisconnect?()
        }
    }

    func stop() async {
        disconnect(reason: "stop")
    }
}


// ── Scrollback browse (tmux copy-mode model) ─────────────────────────

extension PeerRelaySession: PeerScrollbackBrowseHandling {
    /// Wheel steps arrive from the pane's scroll-view wrapper. Page-sized
    /// steps (the remote viewport height) keep request volume low — the
    /// same granularity tmux's PageUp browsing has.
    /// Run a Ghostty scroll binding on this pane's local view (set by the
    /// workspace that shows the pane). The browse paints host windows on the
    /// active screen, so the view must sit at the bottom to show them.
    func moveLocalViewport(_ move: ScrollbackBrowse.LocalViewportMove) {
        switch move {
        case .bottom: localViewportAction?("scroll_to_bottom")
        case .top: localViewportAction?("scroll_to_top")
        }
    }

    func handleBrowseWheel(up: Bool, localTop: ScrollbackBrowse.LocalTop?) -> Bool {
        guard scrollbackBrowse.isHostCapable else { return false }
        let step = max(3, remoteRows)
        guard let offset = scrollbackBrowse.requestForWheel(
            up: up,
            step: step,
            localTop: localTop
        ) else {
            // Consumed silently while browsing (a parked mid-flight step),
            // untouched otherwise (let the local scrollback scroll).
            return scrollbackBrowse.isBrowsing
        }
        guard let session else { return false }
        let surfaceID = self.surfaceID
        Task {
            try? await session.requestScrollback(surfaceID: surfaceID, offsetRows: offset)
        }
        return true
    }
}

/// The host key a handshake's signer saw, read once the handshake returns,
/// with the order in which this process saw it.
final class MeshHostPeerKey: @unchecked Sendable {
    private static let counterLock = NSLock()
    private static var counter: UInt64 = 0

    private let lock = NSLock()
    private var key: Data?
    private var seen: UInt64 = 0

    func record(_ key: Data) {
        Self.counterLock.lock()
        Self.counter += 1
        let order = Self.counter
        Self.counterLock.unlock()
        lock.lock()
        self.key = key
        seen = order
        lock.unlock()
    }

    var sequence: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    var value: Data? {
        lock.lock()
        defer { lock.unlock() }
        return key
    }
}

/// This Mac's machine key, fetched from the daemon once and then kept.
///
/// The daemon RPC behind it can take its full timeout when the daemon is busy
/// or down, so a handshake reads `cachedValue()`, which never waits for it.
/// The key lives in a this-device-only keychain item, so it does not change
/// while the app runs. Only a successful answer is kept: a daemon that was not
/// up yet gets asked again later. Concurrent first callers share one RPC. The mesh proof path does not read this cache, so a key the
/// cache got wrong can mislabel a machine but cannot break authentication.
actor MeshHostMachineKeyCache {
    static let shared = MeshHostMachineKeyCache(fetch: { await MeshHostProofDaemon.publicKey() })

    private let fetch: @Sendable () async -> Data?
    private var cached: Data?
    private var inFlight: Task<Data?, Never>?

    init(fetch: @escaping @Sendable () async -> Data?) {
        self.fetch = fetch
    }

    func value() async -> Data? {
        if let cached { return cached }
        return await finish(startFetch())
    }

    /// The key if one is already known. Otherwise it starts the daemon RPC
    /// for a later caller and answers nil at once.
    func cachedValue() -> Data? {
        if let cached { return cached }
        let task = startFetch()
        Task { _ = await self.finish(task) }
        return nil
    }

    private func startFetch() -> Task<Data?, Never> {
        if let inFlight { return inFlight }
        let fetch = self.fetch
        let task = Task { () -> Data? in
            guard let key = await fetch(), key.count == PeerMachineKey.byteCount else { return nil }
            return key
        }
        inFlight = task
        return task
    }

    private func finish(_ task: Task<Data?, Never>) async -> Data? {
        let key = await task.value
        if let key { cached = key }
        if inFlight == task { inFlight = nil }
        return key
    }
}

enum MeshHostProofDaemon {
    static func publicKey() async -> Data? {
        let response = await call("mesh.host_proof.public_key", params: [:])
        return response["public_key"].flatMap(RemoteAdoptedPanes.data(hex:))
    }

    static func sign(recipient: Data, nonce: Data) async -> PeerMeshHostProof? {
        let response = await call("mesh.host_proof.sign", params: [
            "recipient": RemoteAdoptedPanes.hex(recipient),
            "nonce": RemoteAdoptedPanes.hex(nonce),
        ])
        guard let sender = response["sender"].flatMap(RemoteAdoptedPanes.data(hex:)),
              let signature = response["signature"].flatMap(RemoteAdoptedPanes.data(hex:))
        else { return nil }
        return PeerMeshHostProof(sender: sender, signature: signature)
    }

    static func verify(
        _ proof: PeerMeshHostProof, recipient: Data, nonce: Data
    ) async -> PeerMeshHostPrincipal? {
        let response = await call("mesh.host_proof.verify", params: [
            "recipient": RemoteAdoptedPanes.hex(recipient),
            "nonce": RemoteAdoptedPanes.hex(nonce),
            "sender": RemoteAdoptedPanes.hex(proof.sender),
            "signature": RemoteAdoptedPanes.hex(proof.signature),
        ])
        return response["fingerprint"].flatMap(PeerMeshHostPrincipal.init(fingerprint:))
    }

    /// The fingerprint of another host's key, computed by the daemon as it
    /// computes a verified principal.
    static func fingerprint(publicKey: Data) async -> String? {
        let response = await call("mesh.host_proof.fingerprint", params: [
            "public_key": RemoteAdoptedPanes.hex(publicKey),
        ])
        return response["fingerprint"].flatMap(PeerMeshHostPrincipal.init(fingerprint:))?.fingerprint
    }

    private static func call(_ method: String, params: [String: String]) async -> [String: String] {
        await Task.detached {
            guard let raw = TermMeshDaemon.shared.rpcCallRaw(method: method, params: params, timeout: 2),
                  let result = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
            else { return [:] }
            return result
        }.value
    }
}


// ── Manual-IO relay pane (F1e) ──────────────────────────────────────

/// Where a relay pane's input frames come from: the helper's socket, or a
/// manual-IO surface in this process.
protocol RelayFrameSource: AnyObject, Sendable {
    func frames() -> AsyncThrowingStream<(type: UInt8, payload: Data, readAtNs: UInt64), Error>
    func stop()
}

extension RelayFrameReader: RelayFrameSource {}

/// A relay pane whose Ghostty surface runs in manual IO mode, so host bytes
/// reach Ghostty without the relay helper and its second PTY.
///
/// It stands in for the helper on both ends of the helper's socket: it takes
/// PtyData frames and returns KeyInput, Resize and Stall frames. The session
/// therefore runs the helper path unchanged around it — the frame writer and
/// its byte budget, the color reset placement, the resize coalescer and the
/// latency stats. On by default for relay panes the app creates as a new
/// surface, for a new daemon-owned pane while the daemon is listening, and
/// for panes that show a shell the daemon already runs (restored or reopened
/// daemon-owned panes, restored adopted panes);
/// `TERMMESH_PEER_RELAY_MANUAL_IO=0` in the app's environment restores the
/// helper.
final class RelayManualIO: @unchecked Sendable {
    static var isEnabled: Bool {
        isEnabled(environmentValue: ProcessInfo.processInfo.environment["TERMMESH_PEER_RELAY_MANUAL_IO"])
    }

    static func isEnabled(environmentValue: String?) -> Bool {
        environmentValue != "0"
    }

    /// The helper reports a write to its PTY that took this long, at most
    /// once per `stallReportMinIntervalNs` (its `STALL_REPORT_*` constants).
    static let stallReportThresholdNs: UInt64 = 200_000_000
    static let stallReportMinIntervalNs: UInt64 = 5_000_000_000

    typealias Process = (ghostty_surface_t, Data) -> Void

    /// Every `ghostty_surface_process_output` call runs here, one at a time,
    /// which is the serialization the fork requires of manual-IO embedders.
    private let feeder = DispatchQueue(label: "term-mesh.relay-manual-io.feed", qos: .userInitiated)
    private let process: Process
    // Feeder-only state.
    private var surface: ghostty_surface_t?
    private var pending: [Data] = []
    private var retired = false
    private var totalOut: UInt64 = 0
    private var lastStallReportNs: UInt64?

    /// Input-side state, touched only on `inputQueue`: the response filter,
    /// its flush timer, and the frame stream the session reads.
    private let inputQueue = DispatchQueue(label: "term-mesh.relay-manual-io.input", qos: .userInitiated)
    private var filter = RelayInputFilter()
    private var flushTimer: DispatchSourceTimer?
    private var continuation: AsyncThrowingStream<(type: UInt8, payload: Data, readAtNs: UInt64), Error>.Continuation?
    private var backlog: RelayInputBacklogTracker?
    /// Frames produced before the session starts reading, such as the
    /// first size: the helper's socket buffered those the same way.
    private var early: [(type: UInt8, payload: Data, readAtNs: UInt64)] = []
    private var inputClosed = false
    /// Where typed keys go once the pane handed them to another pane; see
    /// `handOverTypedInput`.
    private var typedInputSink: (@Sendable (Data) -> Void)?
    /// Set while the pane shows why it has no shell; see `showFailureNotice`.
    private var noticeKeyHandler: (@Sendable (Data) -> Void)?

    /// Main-thread state: `TerminalSurface` creates and resizes on main.
    private var lastGrid: (cols: UInt16, rows: UInt16)?

    init(process: @escaping Process = RelayManualIO.processOutput) {
        self.process = process
    }

    static func processOutput(_ surface: ghostty_surface_t, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
            ghostty_surface_process_output(surface, base, UInt(raw.count))
        }
    }

    // MARK: Output

    func attach(_ surface: ghostty_surface_t) {
        feeder.async { [self] in
            guard !retired else { return }
            self.surface = surface
            for chunk in pending { process(surface, chunk) }
            pending.removeAll()
        }
    }

    /// The frame writer's sink. A PtyData frame returns once Ghostty parsed
    /// it, which gives the writer the backpressure a slow helper socket gave
    /// it. GOODBYE is not written anywhere: the session disconnects right
    /// after sending it, which ends this pane's input the way the helper's
    /// exit did.
    func writeFrame(type: UInt8, payload: Data) throws {
        guard type == kTypePtyData else { return }
        let outcome: (accepted: Bool, stall: (ms: UInt64, totalOut: UInt64)?) = feeder.sync {
            guard !retired else { return (false, nil) }
            let started = DispatchTime.now().uptimeNanoseconds
            if let surface {
                process(surface, payload)
            } else {
                pending.append(payload)
            }
            totalOut &+= UInt64(payload.count)
            let ended = DispatchTime.now().uptimeNanoseconds
            guard ended &- started >= Self.stallReportThresholdNs else { return (true, nil) }
            if let last = lastStallReportNs, ended &- last < Self.stallReportMinIntervalNs {
                return (true, nil)
            }
            lastStallReportNs = ended
            return (true, ((ended &- started) / 1_000_000, totalOut))
        }
        guard outcome.accepted else {
            throw RelayError.ioError("manual-IO surface closed")
        }
        if let stall = outcome.stall {
            var payload = Data()
            withUnsafeBytes(of: stall.ms.littleEndian) { payload.append(contentsOf: $0) }
            withUnsafeBytes(of: stall.totalOut.littleEndian) { payload.append(contentsOf: $0) }
            inputQueue.async { self.emit((kTypeStall, payload, 0)) }
        }
    }

    /// Show `text` in the pane, as if its host had written it.
    func showNotice(_ text: String) {
        try? writeFrame(type: kTypePtyData, payload: Data(text.utf8))
    }

    /// Show `text`, a failure the pane waits on, and send every key typed
    /// after it to `onKey` until `resumeSessionInput`. Keys typed before it
    /// were for a shell that did not come and are dropped, so a command typed
    /// while waiting is not read as the answer. The pane's size is still kept
    /// for the session a retry starts.
    func showFailureNotice(_ text: String, onKey: @escaping @Sendable (Data) -> Void) {
        inputQueue.async { [self] in
            guard !inputClosed, typedInputSink == nil else { return }
            early.removeAll { $0.type == kTypeKeyInput }
            continuation?.finish()
            continuation = nil
            noticeKeyHandler = onKey
        }
        showNotice(text)
    }

    /// End `showFailureNotice`: keys typed from now on wait for a session.
    func resumeSessionInput() {
        inputQueue.async { [self] in noticeKeyHandler = nil }
    }

    /// Ends the input stream, then stops feeding once no feed is in flight,
    /// then runs `free` on the main thread, in that order. Main must never
    /// wait on the feeder: a feed can be parked on the app mailbox that only
    /// main drains (docs/ghostty-fork.md, section 5).
    func retire(then free: @escaping @MainActor () -> Void) {
        closeInput { [self] in
            feeder.async { [self] in
                retired = true
                surface = nil
                pending.removeAll()
                DispatchQueue.main.async { MainActor.assumeIsolated { free() } }
            }
        }
    }

    // MARK: Input

    /// Ghostty's termio thread calls this with the bytes it would have
    /// written to a PTY: encoded keys, pastes, mouse reports, and its
    /// answers to queries in the host's output.
    static let writeCallback: ghostty_io_write_cb = { userdata, bytes, len in
        guard let userdata, len > 0 else { return }
        let io = Unmanaged<RelayManualIO>.fromOpaque(userdata).takeUnretainedValue()
        io.receiveInput(Data(bytes: bytes, count: Int(len)))
    }

    func receiveInput(_ data: Data) {
        let readAt = DispatchTime.now().uptimeNanoseconds
        inputQueue.async { [self] in
            guard !inputClosed else { return }
            let filtered = filter.process(data)
            if !filtered.isEmpty { emit((kTypeKeyInput, filtered, readAt)) }
            armFlushTimer()
        }
    }

    /// The helper waits this long for the rest of an incomplete sequence
    /// before it sends the held bytes as typing; see `RelayInputFilter`.
    private func armFlushTimer() {
        flushTimer?.cancel()
        flushTimer = nil
        guard filter.hasPendingSequence else { return }
        let timer = DispatchSource.makeTimerSource(queue: inputQueue)
        timer.schedule(deadline: .now() + .milliseconds(RelayInputFilter.sequenceFlushTimeoutMs))
        timer.setEventHandler { [weak self] in self?.flushPendingSequence() }
        timer.resume()
        flushTimer = timer
    }

    private func flushPendingSequence() {
        flushTimer?.cancel()
        flushTimer = nil
        guard !inputClosed else { return }
        let held = filter.flushPendingSequence()
        guard !held.isEmpty else { return }
        emit((kTypeKeyInput, Data(held), DispatchTime.now().uptimeNanoseconds))
    }

    /// Manual IO has no PTY and no SIGWINCH; the surface's grid is the size
    /// the host must use. Main thread only.
    func noteSurfaceSize(_ surface: ghostty_surface_t) {
        let size = ghostty_surface_size(surface)
        noteGrid(cols: size.columns, rows: size.rows)
    }

    func noteGrid(cols: UInt16, rows: UInt16) {
        guard cols > 0, rows > 0 else { return }
        if let lastGrid, lastGrid.cols == cols, lastGrid.rows == rows { return }
        lastGrid = (cols, rows)
        var payload = Data()
        withUnsafeBytes(of: cols.littleEndian) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: rows.littleEndian) { payload.append(contentsOf: $0) }
        inputQueue.async { self.emit((kTypeResize, payload, 0)) }
    }

    /// The frames for the session's relay-to-host pump. One reader only.
    func frames(inputBacklog: RelayInputBacklogTracker)
        -> AsyncThrowingStream<(type: UInt8, payload: Data, readAtNs: UInt64), Error>
    {
        AsyncThrowingStream { continuation in
            inputQueue.async { [self] in
                guard !inputClosed, typedInputSink == nil, noticeKeyHandler == nil, self.continuation == nil else {
                    continuation.finish()
                    return
                }
                backlog = inputBacklog
                self.continuation = continuation
                let buffered = early
                early.removeAll()
                for frame in buffered { yield(frame, to: continuation) }
            }
            continuation.onTermination = { @Sendable _ in self.endSessionInput() }
        }
    }

    /// A session stopped reading, so input closes with it, unless a failure
    /// notice ended that session (or refused to start it) and now takes the
    /// keys typed into the pane.
    private func endSessionInput() {
        inputQueue.async { [self] in
            guard noticeKeyHandler == nil else { return }
            closeInput()
        }
    }

    /// Returns the keys typed before any session read them, in order, and
    /// sends every key typed after that to `sink` instead of a session.
    /// A pane that will not get its shell hands its keys to the pane that
    /// replaces it this way. A key can still be on Ghostty's termio thread
    /// when this runs, and reach this object later, even after
    /// `closeInput`: `sink` gets it until the surface is freed, which ends
    /// the callbacks. An incomplete sequence the filter holds goes to `sink`
    /// when its flush timer fires, after the keys returned here. No session
    /// can read input afterwards. Waits on the input queue, which never
    /// waits on main.
    func handOverTypedInput(to sink: @escaping @Sendable (Data) -> Void) -> Data {
        inputQueue.sync {
            guard !inputClosed, typedInputSink == nil else { return Data() }
            var typed = Data()
            for frame in early where frame.type == kTypeKeyInput { typed.append(frame.payload) }
            early.removeAll()
            continuation?.finish()
            continuation = nil
            typedInputSink = sink
            return typed
        }
    }

    /// `then` runs on the input queue once input is closed.
    func closeInput(then: (() -> Void)? = nil) {
        inputQueue.async { [self] in
            defer { then?() }
            // Handed-over keys keep going to the other pane until the
            // surface is freed; see `handOverTypedInput`.
            guard !inputClosed, typedInputSink == nil else { return }
            inputClosed = true
            flushTimer?.cancel()
            flushTimer = nil
            early.removeAll()
            continuation?.finish()
            continuation = nil
        }
    }

    private func emit(_ frame: (type: UInt8, payload: Data, readAtNs: UInt64)) {
        guard !inputClosed else { return }
        if let typedInputSink {
            if frame.type == kTypeKeyInput { typedInputSink(frame.payload) }
            return
        }
        if let noticeKeyHandler, frame.type == kTypeKeyInput {
            noticeKeyHandler(frame.payload)
            return
        }
        guard let continuation else {
            early.append(frame)
            return
        }
        yield(frame, to: continuation)
    }

    /// Same accounting as `RelayFrameReader`: count a key frame before the
    /// yield, since a waiting consumer can dequeue inside it.
    private func yield(
        _ frame: (type: UInt8, payload: Data, readAtNs: UInt64),
        to continuation: AsyncThrowingStream<(type: UInt8, payload: Data, readAtNs: UInt64), Error>.Continuation
    ) {
        let isKeyInput = frame.type == kTypeKeyInput
        if isKeyInput { backlog?.noteEnqueued() }
        switch continuation.yield(frame) {
        case .enqueued:
            break
        default:
            if isKeyInput { backlog?.noteDequeued() }
        }
    }

    /// The frame source the session's pump reads; stopping it ends input.
    func frameSource(inputBacklog: RelayInputBacklogTracker) -> RelayFrameSource {
        ManualFrameSource(io: self, inputBacklog: inputBacklog)
    }

    private final class ManualFrameSource: RelayFrameSource, @unchecked Sendable {
        let io: RelayManualIO
        let inputBacklog: RelayInputBacklogTracker
        init(io: RelayManualIO, inputBacklog: RelayInputBacklogTracker) {
            self.io = io
            self.inputBacklog = inputBacklog
        }
        func frames() -> AsyncThrowingStream<(type: UInt8, payload: Data, readAtNs: UInt64), Error> {
            io.frames(inputBacklog: inputBacklog)
        }
        func stop() { io.closeInput() }
    }

    #if DEBUG
    /// Test seam: true once `retire` has run on the feeder.
    var isRetiredForTesting: Bool { feeder.sync { retired } }
    var isInputClosedForTesting: Bool { inputQueue.sync { inputClosed } }
    /// Test seam: runs `work` on the input queue, to hold it busy.
    func runOnInputQueueForTesting(_ work: @escaping () -> Void) { inputQueue.async(execute: work) }
    #endif
}
