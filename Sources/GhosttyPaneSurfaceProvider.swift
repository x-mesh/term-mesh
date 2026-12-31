// Phase C-3c.3.3b: bridges the app's live Ghostty terminal panes into the
// PeerServer's PeerSurfaceProvider abstraction.
//
// Surface enumeration: TabManager → Workspace.panels → TerminalPanel.surface
// (TerminalSurface) → ghostty_surface_t.
//
// Input forwarding: ghostty_surface_text() on MainActor.
// Output tapping:   ghostty_surface_set_pty_data_callback_with_output_sequence()
//                   registers a callback that yields raw PTY bytes and its
//                   processed-output boundary into an AsyncStream.
//                   The callback is invoked on Ghostty's IO reader thread
//                   under renderer_state.mutex, so it must be non-blocking.
//
// Memory contract:
//   • attach() retains a PtyTapContext (strong ref keeps TerminalSurface alive)
//   • detach() clears the C callback then releases the context
//   • If the surface is freed before detach: TerminalSurface.deinit clears the
//     C callback and then ghostty_surface_free proceeds safely; the context is
//     released by the detach closure when the PeerServer eventually calls it.

import AppKit
import Bonsplit
import PeerProto
import Darwin

// MARK: - C callback (top-level; @convention(c) cannot capture)

private func ptyTapCallbackWithRawOutputSequence(
    userdata: UnsafeMutableRawPointer?,
    data: UnsafePointer<UInt8>?,
    len: UInt,
    rawEnd: UInt64
) {
    guard let userdata else { return }
    let hub = Unmanaged<PtyTapHub>.fromOpaque(userdata).takeUnretainedValue()
    hub.enqueueRawOutput(data, length: Int(len), rawEnd: rawEnd)
}

enum PeerAttachRedraw {
    /// `ghostty_surface_foreground_pid` reports 0 when the PTY has no
    /// foreground group, and a group of 1 or less would address init or every
    /// process of the caller. Neither may receive a signal.
    static func signalTarget(foregroundProcessGroup: UInt64) -> pid_t? {
        guard foregroundProcessGroup > 1, foregroundProcessGroup <= UInt64(Int32.max) else {
            return nil
        }
        return pid_t(foregroundProcessGroup)
    }
}

// MARK: - PtyTapHub

/// Bounded recent-output history for attach-time ANSI-preserving replay
/// (Phase P4). Ports the Rust `ReplayBuffer`
/// (`daemon/term-meshd/src/peer/surface.rs:52-75`) 1:1 in cap and eviction
/// semantics — "drop the oldest whole chunks until back under the byte
/// cap" — so both implementations share identical truncation behavior.
/// Chunks are stored with a lazily-compacted head index instead of
/// `removeFirst()` per evict, so `push` stays O(1) amortized on both ends
/// (no per-chunk element shift): required because `push` runs inside
/// `PtyTapHub.broadcast(_:)`'s lock, called directly from Ghostty's IO
/// reader thread (see file header — must be non-blocking).
struct PeerTerminalReplayBuffer {
    private var chunks: [Data] = []
    private var head: Int = 0
    private(set) var totalBytes: Int = 0
    /// Sticky once true: at least one chunk was evicted to stay under cap,
    /// so the buffer can no longer certify it holds the surface's
    /// *complete* output history. Never resets.
    private(set) var hasEvicted: Bool = false

    var isEmpty: Bool { head >= chunks.count }
    var chunkCount: Int { chunks.count - head }

    mutating func push(_ data: Data) {
        guard !data.isEmpty else { return }
        chunks.append(data)
        totalBytes += data.count
        while totalBytes > PtyTapHub.replayCapacityBytes, head < chunks.count {
            totalBytes -= chunks[head].count
            head += 1
            hasEvicted = true
        }
        // Lazy compaction: reclaim consumed head slots once they dominate
        // the backing array, so a long-lived surface's `chunks` array
        // doesn't grow unboundedly even though live bytes stay capped.
        // Threshold of 64 keeps this off the common path.
        if head > 64, head * 2 > chunks.count {
            chunks.removeFirst(head)
            head = 0
        }
    }

    /// Non-empty AND never evicted ⇒ certifiably the surface's complete
    /// output history — safe to replay verbatim in place of a plain-text
    /// snapshot. Deliberately conservative: reaching this exact byte cap
    /// without ever evicting still reads as "safe" here (only an actual
    /// eviction flips `hasEvicted`), which is fine — the eviction check is
    /// the correctness boundary, not the byte count.
    var isSafeForCompleteReplay: Bool { !isEmpty && !hasEvicted }

    func concatenatedBytes() -> Data {
        var out = Data()
        out.reserveCapacity(totalBytes)
        for i in head..<chunks.count { out.append(chunks[i]) }
        return out
    }

    /// `concatenatedBytes()`, cut to only the bytes at or after `fromSeq` —
    /// the resume-tail counterpart to the Rust `ReplayBuffer::snapshot_from`
    /// (`daemon/term-meshd/src/peer/surface.rs`) this type otherwise mirrors.
    ///
    /// Unlike the Rust ring, this buffer doesn't retain a `seq` per chunk —
    /// only the concatenated bytes and a running total — so the absolute
    /// seq of the OLDEST buffered byte has to be derived here instead of
    /// read off a chunk: `tapSeqAtCall` (the tap's cumulative counter at
    /// the moment of the call, one past the newest buffered byte) minus
    /// `totalBytes` (how many contiguous bytes are behind it). PTY output
    /// has no internal gaps, so that subtraction is exact.
    ///
    /// `fromSeq` outside `[oldest, tapSeqAtCall]` means exact continuation is
    /// unavailable. Returning nil is deliberate: the caller must repaint
    /// the current viewport instead of feeding old ring bytes into an
    /// already-populated terminal and visibly replaying history.
    /// `fromSeq == tapSeqAtCall` (caught up exactly) returns empty data.
    func exactBytes(from fromSeq: UInt64, tapSeqAtCall: UInt64) -> Data? {
        let oldest = tapSeqAtCall - UInt64(totalBytes)
        guard fromSeq >= oldest, fromSeq <= tapSeqAtCall else {
            return nil
        }
        let skip = Int(fromSeq - oldest)
        let all = concatenatedBytes()
        guard skip < all.count else { return Data() }
        return all.suffix(from: all.startIndex + skip)
    }

    func snapshotBytes(
        _ snapshot: Data,
        capturedAt snapshotSeq: UInt64,
        tapSeqAtCall: UInt64
    ) -> Data? {
        guard let tail = exactBytes(from: snapshotSeq, tapSeqAtCall: tapSeqAtCall) else {
            return nil
        }
        return snapshot + tail
    }

    /// Initial frame for a viewer that has no prior screen. A missing/empty
    /// viewport is a valid blank pane; an observed snapshot still has to be
    /// reconciled with output that arrived before subscriber registration.
    func freshInitialBytes(
        snapshot: Data?,
        capturedAt snapshotSeq: UInt64,
        tapSeqAtCall: UInt64
    ) -> Data? {
        guard let snapshot else {
            return snapshotBytes(
                Data(),
                capturedAt: snapshotSeq,
                tapSeqAtCall: tapSeqAtCall
            ) ?? Data()
        }
        return snapshotBytes(
            snapshot,
            capturedAt: snapshotSeq,
            tapSeqAtCall: tapSeqAtCall
        )
    }
}

struct RawToFilteredCheckpointStore {
    private struct Checkpoint {
        let rawEnd: UInt64
        let filteredEnd: UInt64
    }

    private static let capacity = 1_024
    private var checkpoints = Array<Checkpoint?>(repeating: nil, count: capacity)
    private var positions: [UInt64: Int]
    private var nextIndex = 0
    private var count = 0
    private var lastRawEnd: UInt64?

    init() {
        positions = [:]
        positions.reserveCapacity(Self.capacity)
    }

    mutating func append(rawEnd: UInt64, rawByteCount: Int, filteredEnd: UInt64) {
        let rawStart = rawEnd &- UInt64(rawByteCount)
        let continuous = lastRawEnd.map { $0 == rawStart } ?? (rawByteCount == 0)
        guard continuous else {
            restart(at: rawEnd)
            return
        }
        guard positions[rawEnd] == nil else {
            restart(at: rawEnd)
            return
        }
        self.lastRawEnd = rawEnd
        if let evicted = checkpoints[nextIndex] {
            positions.removeValue(forKey: evicted.rawEnd)
        } else {
            count += 1
        }
        checkpoints[nextIndex] = .init(rawEnd: rawEnd, filteredEnd: filteredEnd)
        positions[rawEnd] = nextIndex
        nextIndex = (nextIndex + 1) % Self.capacity
    }

    /// Forgets every boundary and resumes mapping from the next contiguous
    /// one. The boundary that broke continuity is never recorded, so a
    /// resync still cannot land on it. Staying invalid forever instead left
    /// every later atomic resync of the pane to time out after 12 s: one
    /// raw-drain overflow in a flood disabled overflow snapshots for good.
    private mutating func restart(at rawEnd: UInt64) {
        positions.removeAll(keepingCapacity: true)
        checkpoints = Array(repeating: nil, count: Self.capacity)
        nextIndex = 0
        count = 0
        lastRawEnd = rawEnd
    }

    var latestRawEnd: UInt64? { lastRawEnd }

    func filteredEnd(forRawEnd rawEnd: UInt64) -> UInt64? {
        guard let index = positions[rawEnd], let checkpoint = checkpoints[index],
              checkpoint.rawEnd == rawEnd else { return nil }
        return checkpoint.filteredEnd
    }
}

struct RawOutputDrainEvent {
    let callback: PtyTapCallback?
    let byteCount: Int
    let rawEnd: UInt64
}

struct RawOutputDrainBatch {
    let bytes: Data
    let rawEnd: UInt64
    let events: [RawOutputDrainEvent]
}

struct RawOutputDrainBuffer {
    static let byteLimit = 8 * 1024 * 1024

    private var bytes = Data()
    private var rawEnd: UInt64?
    private var lastAppendedRawEnd: UInt64?
    private var events: [RawOutputDrainEvent] = []
    private var coveredByteCount = 0

    init() {
        bytes.reserveCapacity(64 * 1024)
    }

    /// `recordBoundary` keeps this append's end as its own event even
    /// without a callback, so the drain records a raw-to-filtered checkpoint
    /// there instead of only at the end of the merged batch.
    mutating func append(
        _ source: UnsafePointer<UInt8>,
        count: Int,
        rawEnd: UInt64,
        callback: PtyTapCallback? = nil,
        recordBoundary: Bool = false
    ) -> Bool {
        guard count <= Self.byteLimit - bytes.count else { return false }
        let previousByteCount = bytes.count
        bytes.append(source, count: count)
        self.rawEnd = rawEnd
        if callback != nil || recordBoundary {
            if coveredByteCount < previousByteCount {
                events.append(
                    RawOutputDrainEvent(
                        callback: nil,
                        byteCount: previousByteCount - coveredByteCount,
                        rawEnd: lastAppendedRawEnd ?? rawEnd &- UInt64(count)
                    )
                )
                coveredByteCount = previousByteCount
            }
            events.append(
                RawOutputDrainEvent(
                    callback: callback,
                    byteCount: count,
                    rawEnd: rawEnd
                )
            )
            coveredByteCount += count
        }
        lastAppendedRawEnd = rawEnd
        return true
    }

    mutating func take() -> RawOutputDrainBatch? {
        guard let rawEnd else { return nil }
        var finalEvents = events
        if !finalEvents.isEmpty, coveredByteCount < bytes.count {
            finalEvents.append(
                RawOutputDrainEvent(
                    callback: nil,
                    byteCount: bytes.count - coveredByteCount,
                    rawEnd: rawEnd
                )
            )
        }
        let batch = RawOutputDrainBatch(bytes: bytes, rawEnd: rawEnd, events: finalEvents)
        bytes.removeAll(keepingCapacity: true)
        self.rawEnd = nil
        lastAppendedRawEnd = nil
        events.removeAll(keepingCapacity: true)
        coveredByteCount = 0
        return batch
    }

    mutating func discard() {
        bytes.removeAll(keepingCapacity: true)
        rawEnd = nil
        lastAppendedRawEnd = nil
        events.removeAll(keepingCapacity: true)
        coveredByteCount = 0
    }
}

private enum RawOutputDrainStep {
    case batch(RawOutputDrainBatch)
    case closed
    case overflowed
    case idle
}

/// Bounded stage timing for one attachment's input path, off unless the
/// user turns `PeerFederationSettings.inputPathTelemetryEnabled` on.
///
/// Every entry point returns immediately while disabled, and the flag is
/// re-read on the telemetry tick, so the setting can be flipped on a host
/// that is already mirroring.
final class PeerInputPathLatencyTracker: @unchecked Sendable {
    private static let capacity = 512
    private static let expiryNs: UInt64 = 10_000_000_000

    private struct Pending {
        let receivedAtNs: UInt64
        var injectedAtNs: UInt64 = 0
        var minimumRawBoundary: UInt64 = 0
        var rawAtNs: UInt64 = 0
        var rawBoundary: UInt64 = 0
    }

    private struct Sample {
        let receiveToInject: UInt64
        let injectToRaw: UInt64
        let rawToSend: UInt64
        let receiveToSend: UInt64
    }

    private let lock = NSLock()
    private var enabledFastPath: Int32 = 0
    private var enabled = false
    private var pending: [Pending] = []
    private var samples: [Sample] = []
    private var expired: UInt64 = 0
    private var overflow: UInt64 = 0
    private var invalidated: UInt64 = 0

    /// Adopt the current setting. Switching either way drops the accumulated
    /// window: percentiles spanning a gap in measurement describe nothing.
    func refresh(enabled nowEnabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard enabled != nowEnabled else { return }
        enabled = nowEnabled
        pending.removeAll(keepingCapacity: false)
        samples.removeAll(keepingCapacity: false)
        expired = 0
        overflow = 0
        invalidated = 0
        _ = OSAtomicCompareAndSwap32Barrier(
            nowEnabled ? 0 : 1,
            nowEnabled ? 1 : 0,
            &enabledFastPath
        )
    }

    func recordReceived(at now: UInt64) {
        guard OSAtomicAdd32Barrier(0, &enabledFastPath) != 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return }
        expire(now)
        guard pending.count < Self.capacity else { overflow &+= 1; return }
        pending.append(Pending(receivedAtNs: now))
    }

    func recordInjected(afterRawBoundary boundary: UInt64, at now: UInt64) {
        guard OSAtomicAdd32Barrier(0, &enabledFastPath) != 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return }
        expire(now)
        guard let index = pending.firstIndex(where: { $0.injectedAtNs == 0 }) else { return }
        pending[index].injectedAtNs = now
        pending[index].minimumRawBoundary = boundary
    }

    func observeRawCallback(boundary: UInt64, at now: UInt64) {
        guard boundary != 0 else { return }
        guard OSAtomicAdd32Barrier(0, &enabledFastPath) != 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return }
        expire(now)
        guard let index = pending.firstIndex(where: {
            $0.injectedAtNs != 0 && $0.rawAtNs == 0 && boundary > $0.minimumRawBoundary
        }) else { return }
        guard now >= pending[index].injectedAtNs else { invalidated &+= 1; return }
        pending[index].rawAtNs = now
        pending[index].rawBoundary = boundary
    }

    func observeDelivery(boundary: UInt64, at now: UInt64) {
        guard boundary != 0 else { return }
        guard OSAtomicAdd32Barrier(0, &enabledFastPath) != 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return }
        expire(now)
        guard let index = pending.firstIndex(where: { $0.rawBoundary == boundary }) else { return }
        let item = pending.remove(at: index)
        guard now >= item.rawAtNs, item.rawAtNs >= item.injectedAtNs,
              item.injectedAtNs >= item.receivedAtNs else { invalidated &+= 1; return }
        let sample = Sample(
            receiveToInject: item.injectedAtNs - item.receivedAtNs,
            injectToRaw: item.rawAtNs - item.injectedAtNs,
            rawToSend: now - item.rawAtNs,
            receiveToSend: now - item.receivedAtNs
        )
        if samples.count == Self.capacity { samples.removeFirst(); overflow &+= 1 }
        samples.append(sample)
    }

    func invalidate() {
        guard OSAtomicAdd32Barrier(0, &enabledFastPath) != 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard enabled else { return }
        invalidated &+= UInt64(pending.count)
        pending.removeAll(keepingCapacity: true)
    }

    func snapshot() -> Termmesh_Peer_V1_InputPathTelemetry? {
        guard OSAtomicAdd32Barrier(0, &enabledFastPath) != 0 else { return nil }
        lock.lock()
        guard enabled else { lock.unlock(); return nil }
        let snapshot = samples
        let pendingCount = pending.count
        let expired = expired
        let overflow = overflow
        let invalidated = invalidated
        lock.unlock()
        var result = Termmesh_Peer_V1_InputPathTelemetry()
        result.schemaVersion = 1
        result.completedCount = UInt64(snapshot.count)
        result.pendingCount = UInt64(pendingCount)
        result.expiredCount = expired
        result.overflowCount = overflow
        result.invalidatedCount = invalidated
        apply(snapshot.map(\.receiveToInject), to: &result, stage: 0)
        apply(snapshot.map(\.injectToRaw), to: &result, stage: 1)
        apply(snapshot.map(\.rawToSend), to: &result, stage: 2)
        apply(snapshot.map(\.receiveToSend), to: &result, stage: 3)
        return result
    }

    private func expire(_ now: UInt64) {
        let before = pending.count
        pending.removeAll { now >= $0.receivedAtNs && now - $0.receivedAtNs >= Self.expiryNs }
        expired &+= UInt64(before - pending.count)
    }

    private func apply(_ values: [UInt64], to result: inout Termmesh_Peer_V1_InputPathTelemetry, stage: Int) {
        let sorted = values.sorted()
        let n = UInt64(sorted.count)
        let p: (Int) -> UInt64 = { percent in
            guard !sorted.isEmpty else { return 0 }
            return sorted[(sorted.count * percent + 99) / 100 - 1]
        }
        switch stage {
        case 0:
            result.receiveToInjectN = n; result.receiveToInjectP50Ns = p(50); result.receiveToInjectP95Ns = p(95); result.receiveToInjectP99Ns = p(99); result.receiveToInjectMaxNs = sorted.last ?? 0
        case 1:
            result.injectToRawCallbackN = n; result.injectToRawCallbackP50Ns = p(50); result.injectToRawCallbackP95Ns = p(95); result.injectToRawCallbackP99Ns = p(99); result.injectToRawCallbackMaxNs = sorted.last ?? 0
        case 2:
            result.rawCallbackToPtyDataSendN = n; result.rawCallbackToPtyDataSendP50Ns = p(50); result.rawCallbackToPtyDataSendP95Ns = p(95); result.rawCallbackToPtyDataSendP99Ns = p(99); result.rawCallbackToPtyDataSendMaxNs = sorted.last ?? 0
        default:
            result.receiveToPtyDataSendN = n; result.receiveToPtyDataSendP50Ns = p(50); result.receiveToPtyDataSendP95Ns = p(95); result.receiveToPtyDataSendP99Ns = p(99); result.receiveToPtyDataSendMaxNs = sorted.last ?? 0
        }
    }
}

/// One Ghostty PTY callback per surface, fan-out to bounded per-peer streams.
final class PtyTapHub: @unchecked Sendable {
    private static let rawDrainBatchWindowNanoseconds: UInt64 = 2_000_000

    struct RelayTelemetrySnapshot: Sendable, Equatable {
        let surfaceID: UUID
        let producedChunks: UInt64
        let producedBytes: UInt64
        let hostAggregateDroppedChunks: UInt64
        let hostAggregateDroppedBytes: UInt64
    }
    /// Bytes of recent PTY output retained for attach-time replay. Mirrors
    /// the Rust `REPLAY_CAPACITY_BYTES` constant exactly
    /// (`daemon/term-meshd/src/peer/surface.rs:43`).
    static let replayCapacityBytes = 64 * 1024

    private let lock = NSLock()
    private let rawDrainLock = NSLock()
    /// Held while one drain step takes and consumes its batch, so `shutdown()`
    /// flushes what is left only after a batch already in flight, in order.
    private let rawDrainOrderLock = NSLock()
    #if DEBUG
    /// Runs on the drain task after it takes a batch and before it sends it,
    /// with `rawDrainOrderLock` held, so a test can hold a batch in flight.
    var drainBatchTakenHookForTests: (() -> Void)?
    /// Set when `shutdown()` found a drain batch in flight and waited for it.
    private(set) var shutdownWaitedForInFlightBatchForTests = false
    #endif
    /// Serializes the stateful query filter without extending the shared hub
    /// lock across a scan/allocation of every PTY chunk. The handoff in
    /// `broadcast(_:)` acquires `lock` before releasing this lock, preserving
    /// callback order across both filtered output and sequence offsets.
    private let filterLock = NSLock()
    private var continuations: [UUID: AsyncStream<PtyTapChunk>.Continuation] = [:]
    private var replay = PeerTerminalReplayBuffer()
    /// Strips terminal-control queries before anything downstream sees them.
    ///
    /// Held here rather than per-consumer because its state is a property of
    /// the PTY stream, not of who is watching: a sequence split across two
    /// reads has to reassemble once. Mutated only under `filterLock` on
    /// Ghostty's IO reader thread.
    private var queryStripper = PeerTerminalQueryStripper()
    private var rawToFilteredCheckpoints = RawToFilteredCheckpointStore()
    private var rawDrainBuffer = RawOutputDrainBuffer()
    private var rawDrainScheduled = false
    private var rawDrainOverflowed = false
    private var rawDrainClosed = false
    private var latestRawOutputBoundary: UInt64 = 0
    /// Resync captures in progress. While any is, every raw append gets its
    /// own checkpoint: a capture lands on a raw callback boundary, and a
    /// boundary buried inside a merged 2 ms batch can never be mapped.
    private var resyncBoundaryTrackers = 0
    /// Guarded by `rawDrainLock` so the raw-output callback reads it inside
    /// the critical section it already holds: measurement costs one branch
    /// per callback while off, not a second lock.
    private var inputPathTelemetryEnabled = false
    /// Cumulative bytes ever broadcast through this hub. Advanced under
    /// `lock` for EVERY chunk — including ones a consumer's bounded
    /// buffer then drops — and stamped onto each `PtyTapChunk.seq`, so a
    /// drop shows up downstream as a seq hole (`PeerServer.pumpByteStream`
    /// forwards it into `PtyData.byte_seq`, which is what the viewer's P9
    /// gap detection keys on). Before this, drops were invisible on the
    /// wire: the pump counted only delivered chunks, seq stayed
    /// contiguous, and flood truncation could never trigger a heal.
    private var tapSeq: UInt64 = 0
    /// Cumulative count of `broadcast()` yields dropped by ANY consumer's
    /// `bufferingNewest(256)` stream (a slow/stalled peer's buffer
    /// overflowing while PTY output keeps arriving). `AsyncStream`
    /// silently overwrites on overflow, but `Continuation.yield(_:)`'s
    /// `YieldResult` DOES report `.dropped` per call — this counts that
    /// directly rather than approximating via a separate push/consume
    /// tally (R11 phase 1: counter + dlog; phase 2 auto-resnapshot is
    /// out of scope here).
    private var hostAggregateDropCount: UInt64 = 0
    private var producedChunks: UInt64 = 0
    private var producedBytes: UInt64 = 0
    private var hostAggregateDroppedBytes: UInt64 = 0

    let surfaceID: UUID
    /// Nil only for a hub made with `init(surfaceID:)`. No hub path reads it.
    let surfacePtr: ghostty_surface_t?
    // Strong reference prevents TerminalSurface.deinit during active relay.
    // Nulled by shutdown() when the panel closes to release the surface.
    private var surfaceRef: TerminalSurface?
    /// Guarded by `lock`. `childExit` holds Ghostty's report until the panel
    /// closes; `exit` is set by `shutdown()` before it finishes the streams,
    /// so a pump that sees its stream end can read why.
    private var childExit: PeerSurfaceExit?
    private var exit: PeerSurfaceExit?

    init(surfaceID: UUID, surfacePtr: ghostty_surface_t, surfaceRef: TerminalSurface) {
        self.surfaceID = surfaceID
        self.surfacePtr = surfacePtr
        self.surfaceRef = surfaceRef
    }

    /// A hub with no Ghostty surface. The output drain, the streams, and the
    /// exit report do not use the surface, so tests can drive them directly
    /// through `enqueueRawOutput`, `makeStream`, and `shutdown`.
    init(surfaceID: UUID) {
        self.surfaceID = surfaceID
        self.surfacePtr = nil
        self.surfaceRef = nil
    }

    /// Call when the backing panel closes (not on normal peer detach).
    /// Finishes all streams and drops the TerminalSurface strong reference.
    func shutdown() {
        // The shell's last output may still sit in the drain buffer. It goes
        // out before the streams finish, so a viewer sees it before
        // `SurfaceExited`. An overflowed buffer already lost bytes and gets no
        // tail.
        #if DEBUG
        if !rawDrainOrderLock.try() {
            shutdownWaitedForInFlightBatchForTests = true
            rawDrainOrderLock.lock()
        }
        #else
        rawDrainOrderLock.lock()
        #endif
        rawDrainLock.lock()
        let tail = rawDrainOverflowed ? nil : rawDrainBuffer.take()
        rawDrainClosed = true
        rawDrainBuffer.discard()
        rawDrainLock.unlock()
        if let tail {
            consumeRawBatch(tail)
        }
        rawDrainOrderLock.unlock()
        // Closing the panel ends its shell either way. Without Ghostty's
        // child-exit report the host knows no status, which the proto calls
        // "unknown".
        lock.lock()
        exit = childExit ?? PeerSurfaceExit(exitCode: 0, signal: 0, reason: "unknown")
        lock.unlock()
        finishAll()
        surfaceRef = nil
    }

    deinit {
        #if DEBUG
        dlog("deinit \(Self.self)")
        #endif
    }

    /// Atomically — one `lock` hold shared with `broadcast(_:)` — decides
    /// the attach-time backlog (ring replay vs the caller-supplied
    /// viewport fallback), registers the consumer continuation, and
    /// stamps the initial chunk against the tap's cumulative counter.
    /// This closes the P4-era seam where `replaySnapshot()` and
    /// registration were two separate lock acquisitions: a `broadcast()`
    /// landing between them was neither in the replay copy nor delivered
    /// live. Now nothing can interleave, and even if a producer-side
    /// drop hits immediately after, the seq stamps make it visible.
    ///
    /// `fallbackSnapshot` must be computed outside this lock because Ghostty's
    /// IO callback takes its renderer lock before calling `broadcast`. The
    /// caller also supplies the tap boundary captured before that grid read.
    /// If output lands before registration, the older boundary makes the next
    /// live chunk expose a byte-seq gap instead of silently claiming the stale
    /// snapshot included those bytes.
    ///
    /// `resumeFromSeq` (R1, peer-relay-bulk-loss): when nonzero, replay
    /// only the tail starting at that absolute tap seq instead of the full
    /// ring — but ONLY when the ring is `isSafeForCompleteReplay`. An
    /// evicted ring can't honor an exact cut without risking a slice that
    /// starts mid-escape-sequence, so it falls through to the ordinary
    /// full-ring-or-fallback-snapshot decision below exactly as if no
    /// resume had been requested. Callers gate this on the `replay.ring.v1`
    /// capability before ever passing a nonzero value — see
    /// `PeerServerSession.handleAttach`'s doc comment for the full wire↔host
    /// seq mapping.
    func makeStream(
        fallbackSnapshot: Data?,
        fallbackSnapshotSeq: UInt64,
        initialPrefix: Data?,
        resumeFromSeq: UInt64 = 0
    ) -> (
        attachID: UUID,
        stream: AsyncStream<PtyTapChunk>,
        usedBufferReplay: Bool,
        initialByteCount: Int,
        replayChunkCount: Int,
        initialSeq: UInt64
    )? {
        let attachID = UUID()
        lock.lock()
        var initial: Data
        var usedBufferReplay = replay.isSafeForCompleteReplay
        if resumeFromSeq != 0, usedBufferReplay,
           let exact = replay.exactBytes(from: resumeFromSeq, tapSeqAtCall: tapSeq) {
            initial = exact
        } else if resumeFromSeq != 0 {
            usedBufferReplay = false
            guard let fallbackSnapshot,
                  let reconciled = replay.snapshotBytes(
                fallbackSnapshot,
                capturedAt: fallbackSnapshotSeq,
                tapSeqAtCall: tapSeq
            ) else {
                lock.unlock()
                return nil
            }
            initial = reconciled
        } else {
            if usedBufferReplay {
                initial = replay.concatenatedBytes()
            } else {
                // A fresh attach has no previous screen to preserve. An empty
                // viewport is therefore a valid empty initial frame, not a
                // missing surface. Resume still fails closed above because it
                // must replace an already-populated viewer without replaying
                // stale bytes into it.
                guard let freshInitial = replay.freshInitialBytes(
                    snapshot: fallbackSnapshot,
                    capturedAt: fallbackSnapshotSeq,
                    tapSeqAtCall: tapSeq
                ) else {
                    lock.unlock()
                    return nil
                }
                initial = freshInitial
            }
        }
        if let initialPrefix, !initialPrefix.isEmpty {
            initial = initialPrefix + initial
        }
        let replayChunkCount = replay.chunkCount
        // Absolute tap seq that this attach's wire byte_seq == 0 maps to —
        // backdated `initial.count` bytes from the current tap offset.
        // Ring-replay/resume-tail bytes genuinely ARE the tap stream's last
        // `initial.count` bytes, so this is exact for them; for the
        // viewport fallback (and the palette/mouse prefix, always synthetic)
        // it's a deliberate fiction that still establishes a consistent
        // baseline — see `PeerServerSession.handleAttach`'s doc comment.
        // (`&-` may wrap on a fresh hub; the pump only uses chunk END
        // offsets, and `wrap &+ count` round-trips back to `tapSeq`.)
        let initialSeq = tapSeq &- UInt64(initial.count)
        let stream = AsyncStream<PtyTapChunk>(bufferingPolicy: .bufferingNewest(256)) { continuation in
            // The build closure runs synchronously inside init — still
            // under the outer lock hold, so registration + initial yield
            // are atomic with any concurrent broadcast().
            continuations[attachID] = continuation
            if !initial.isEmpty {
                // Stamp so the chunk's END lands exactly on the current
                // tap offset — see `initialSeq` above for why this exact
                // value is correct for every source `initial` can come from.
                continuation.yield(PtyTapChunk(bytes: initial, seq: initialSeq))
            }
        }
        lock.unlock()
        return (attachID, stream, usedBufferReplay, initial.count, replayChunkCount, initialSeq)
    }

    func snapshotBoundary() -> UInt64 {
        lock.lock()
        let boundary = tapSeq
        lock.unlock()
        return boundary
    }

    /// Capture a viewport whose grid contents and PTY sequence refer to the
    /// same quiet boundary. A callback may run between either side of the
    /// grid read; in that case the snapshot may already contain the callback's
    /// bytes, so appending the ring tail would duplicate visible output.
    /// Retry a few times instead and let the attach fail cleanly under a
    /// continuously busy producer.
    func stableSnapshot(
        attempts: Int = 3,
        capture: () -> Data?
    ) -> (bytes: Data?, seq: UInt64) {
        Self.stableSnapshot(
            attempts: attempts,
            boundary: snapshotBoundary,
            capture: capture
        )
    }

    /// Pure retry policy used by `stableSnapshot`, exposed for regression
    /// tests without constructing a Ghostty surface. If a continuously busy
    /// pane never presents a quiet boundary, use the last captured repaint at
    /// its pre-capture boundary. `makeStream` then appends the entire concurrent
    /// tail. That may repeat bytes already reflected in the viewport, but the
    /// snapshot begins with clear+home, so it cannot replay old scrollback and
    /// it avoids turning the heal itself into a permanent attach failure.
    static func stableSnapshot(
        attempts: Int,
        boundary: () -> UInt64,
        capture: () -> Data?
    ) -> (bytes: Data?, seq: UInt64) {
        var lastBytes: Data?
        var lastBefore = boundary()
        for _ in 0..<max(1, attempts) {
            let before = boundary()
            let bytes = capture()
            let after = boundary()
            lastBytes = bytes
            lastBefore = before
            if before == after {
                return (bytes, after)
            }
        }
        return (lastBytes, lastBefore)
    }

    func broadcast(_ bytes: Data) {
        // Filtering is stateful but potentially scans and allocates for the
        // whole chunk. Keep that work out of the shared replay/subscriber
        // lock. Hold `filterLock` until `lock` is acquired so another callback
        // cannot overtake this one between filtering and sequence stamping.
        filterLock.lock()
        let bytes = queryStripper.strip(bytes)
        guard !bytes.isEmpty else {
            filterLock.unlock()
            return
        }
        lock.lock()
        filterLock.unlock()

        // Yield directly under the lock — `AsyncStream.Continuation.yield`
        // with `bufferingNewest(256)` is a non-blocking enqueue into a
        // bounded ring buffer, so holding the lock for the duration is
        // bounded by N × O(1) rather than waiting on consumers. Avoids
        // the per-chunk `Array(continuations.values)` allocation that
        // showed up on tail-following workloads (cat /dev/urandom etc.)
        // where the PTY callback fires thousands of times per second.
        // Phase P4: `replay.push` joins the same lock scope — it's an
        // O(1)-amortized Data append (+ occasional whole-chunk evict), so
        // it doesn't change the non-blocking contract this scope already
        // had to satisfy. Phase P7/R11: checking `yield`'s `YieldResult`
        // for `.dropped` is the same O(1)-per-consumer shape this loop
        // already had; the actual `dlog` call (I/O-adjacent) is deferred
        // until after `unlock()` below so logging never happens while
        // holding the lock, even though drops are expected to be rare.
        // The chunk was stripped before this lock acquisition, so neither the
        // live stream nor the replay buffer ever carries a query. A viewer
        // that answered one would send its reply back across the link and into
        // the shell prompt — see `PeerTerminalQueryStripper`. Replaying a
        // stored query at attach time would do the same thing later.
        //
        // Returns the same buffer untouched when there is nothing to strip,
        // and `tapSeq` counts what actually goes out, so a stripped query
        // consumes no offsets and gap detection stays exact.
        replay.push(bytes)
        producedChunks &+= 1
        producedBytes &+= UInt64(bytes.count)
        // Stamp BEFORE fan-out and advance unconditionally: a dropped
        // yield must still consume tap offsets, or the drop is invisible
        // in the seq stream (see `tapSeq` doc).
        let chunk = PtyTapChunk(bytes: bytes, seq: tapSeq)
        tapSeq &+= UInt64(bytes.count)
        var droppedCount: UInt64?
        for continuation in continuations.values {
            if case .dropped = continuation.yield(chunk) {
                hostAggregateDropCount &+= 1
                hostAggregateDroppedBytes &+= UInt64(bytes.count)
                droppedCount = hostAggregateDropCount
            }
        }
        lock.unlock()
        #if DEBUG
        // Rate-limited (first + every 500th): a flood drops thousands of
        // chunks/sec, and one line per drop rewrites the entire 500-entry
        // debug ring with drop spam — evicting the very gap/heal events
        // needed to diagnose the flood. Same pattern as the P9 gap log in
        // PeerRelaySession.
        if let droppedCount, droppedCount == 1 || droppedCount % 500 == 0 {
            dlog("peer.broadcast.drop count=\(droppedCount) surface=\(surfaceID.uuidString.prefix(8))")
        }
        #endif
    }

    func enqueueRawOutput(
        _ source: UnsafePointer<UInt8>?,
        length: Int,
        rawEnd: UInt64
    ) {
        guard length > 0 else {
            consumeRawOutput(Data(), rawEnd: rawEnd)
            return
        }
        guard let source else { return }

        rawDrainLock.lock()
        guard !rawDrainClosed else {
            rawDrainLock.unlock()
            return
        }
        latestRawOutputBoundary = rawEnd
        if !rawDrainBuffer.append(
            source, count: length, rawEnd: rawEnd,
            callback: inputPathTelemetryEnabled
                ? PtyTapCallback(
                    boundary: rawEnd,
                    atNs: DispatchTime.now().uptimeNanoseconds
                )
                : nil,
            recordBoundary: resyncBoundaryTrackers > 0
        ) {
            rawDrainOverflowed = true
        }
        let shouldSchedule = !rawDrainScheduled
        rawDrainScheduled = true
        rawDrainLock.unlock()

        if shouldSchedule {
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.drainRawOutput()
            }
        }
    }

    /// A zero `callbackAtNs` on every chunk is what makes the relay send
    /// path skip its own input-path work, so this flag gates the whole
    /// measurement, not just the timestamp.
    func setInputPathTelemetry(enabled: Bool) {
        rawDrainLock.lock()
        inputPathTelemetryEnabled = enabled
        rawDrainLock.unlock()
    }

    func rawOutputBoundary() -> UInt64 {
        rawDrainLock.lock()
        let boundary = latestRawOutputBoundary
        rawDrainLock.unlock()
        return boundary
    }

    private func drainRawOutput() async {
        while true {
            do {
                try await Task.sleep(nanoseconds: Self.rawDrainBatchWindowNanoseconds)
            } catch {
                return
            }
            rawDrainOrderLock.lock()
            let step = nextRawOutputDrainStep()
            if case .batch(let batch) = step {
                #if DEBUG
                drainBatchTakenHookForTests?()
                #endif
                consumeRawBatch(batch)
            }
            rawDrainOrderLock.unlock()
            switch step {
            case .closed, .idle:
                return
            case .overflowed:
                finishAll()
            case .batch:
                break
            }
        }
    }

    private func consumeRawBatch(_ batch: RawOutputDrainBatch) {
        if batch.events.isEmpty {
            consumeRawOutput(batch.bytes, rawEnd: batch.rawEnd)
            return
        }
        var offset = 0
        for event in batch.events {
            let end = offset + event.byteCount
            let part = batch.bytes.subdata(in: offset..<end)
            consumeRawOutput(
                part,
                rawEnd: event.rawEnd,
                callbackEvents: event.callback.map { [$0] } ?? []
            )
            offset = end
        }
    }

    private func nextRawOutputDrainStep() -> RawOutputDrainStep {
        rawDrainLock.lock()
        defer { rawDrainLock.unlock() }
        if rawDrainClosed {
            rawDrainBuffer.discard()
            rawDrainScheduled = false
            return .closed
        }
        if rawDrainOverflowed {
            rawDrainBuffer.discard()
            rawDrainOverflowed = false
            return .overflowed
        }
        guard let batch = rawDrainBuffer.take() else {
            rawDrainScheduled = false
            return .idle
        }
        return .batch(batch)
    }

    private func consumeRawOutput(
        _ rawBytes: Data,
        rawEnd: UInt64,
        callbackEvents: [PtyTapCallback] = []
    ) {
        filterLock.lock()
        let bytes = queryStripper.strip(rawBytes)
        lock.lock()
        filterLock.unlock()

        if !bytes.isEmpty {
            replay.push(bytes)
            producedChunks &+= 1
            producedBytes &+= UInt64(bytes.count)
            let chunk = PtyTapChunk(
                bytes: bytes,
                seq: tapSeq,
                callbackEvents: callbackEvents
            )
            tapSeq &+= UInt64(bytes.count)
            var droppedCount: UInt64?
            for continuation in continuations.values {
                if case .dropped = continuation.yield(chunk) {
                    hostAggregateDropCount &+= 1
                    hostAggregateDroppedBytes &+= UInt64(bytes.count)
                    droppedCount = hostAggregateDropCount
                }
            }
            rawToFilteredCheckpoints.append(
                rawEnd: rawEnd,
                rawByteCount: rawBytes.count,
                filteredEnd: tapSeq
            )
            lock.unlock()
            #if DEBUG
            if let droppedCount, droppedCount == 1 || droppedCount % 500 == 0 {
                dlog("peer.broadcast.drop count=\(droppedCount) surface=\(surfaceID.uuidString.prefix(8))")
            }
            #endif
            return
        }

        rawToFilteredCheckpoints.append(
            rawEnd: rawEnd,
            rawByteCount: rawBytes.count,
            filteredEnd: tapSeq
        )
        lock.unlock()
    }

    enum CheckpointState {
        case mapped(UInt64)
        case pending
        case skipped
    }

    func checkpointState(forRawEnd rawEnd: UInt64) -> CheckpointState {
        lock.lock()
        defer { lock.unlock() }
        if let filteredEnd = rawToFilteredCheckpoints.filteredEnd(forRawEnd: rawEnd) {
            return .mapped(filteredEnd)
        }
        guard let frontier = rawToFilteredCheckpoints.latestRawEnd, frontier >= rawEnd else {
            return .pending
        }
        return .skipped
    }

    private func setResyncBoundaryTracking(_ on: Bool) {
        rawDrainLock.lock()
        resyncBoundaryTrackers += on ? 1 : -1
        rawDrainLock.unlock()
    }

    typealias RawSnapshot = (bytes: Data, rawEnd: UInt64)

    /// One capture, taken only while the surface is still alive. `liveSurface` is
    /// asked on the main actor for every read: the surface is freed on a main turn
    /// after its panel closes, and this loop can outlive that for up to 12 s.
    static func captureLiveSnapshot(
        liveSurface: @escaping @MainActor @Sendable () -> ghostty_surface_t?,
        read: @escaping @MainActor @Sendable (ghostty_surface_t) -> RawSnapshot?
    ) async -> RawSnapshot? {
        await MainActor.run {
            guard let surface = liveSurface() else { return nil }
            return read(surface)
        }
    }

    func atomicResyncSnapshot(
        liveSurface: @escaping @MainActor @Sendable () -> ghostty_surface_t?
    ) async -> PeerSurfaceResync? {
        let retryPeriod: UInt64 = 5_000_000
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        setResyncBoundaryTracking(true)
        defer { setResyncBoundaryTracking(false) }
        while ProcessInfo.processInfo.systemUptime < deadline {
            let snapshot = await Self.captureLiveSnapshot(
                liveSurface: liveSurface,
                read: { readPaneSnapshotWithRawOutputSequence($0) }
            )
            guard let snapshot else { return nil }
            // Wait for the drain to map this capture. Once the drain has
            // moved past it without a checkpoint it never will be — it fell
            // inside a batch merged before tracking began, on the boundary a
            // checkpoint restart skips, or out of the store's window — so
            // capture again. The pause keeps a stalled boundary from turning
            // into back-to-back grid reads on the main actor.
            while ProcessInfo.processInfo.systemUptime < deadline {
                if case .mapped(let boundary) = checkpointState(forRawEnd: snapshot.rawEnd) {
                    return PeerSurfaceResync(ansi: snapshot.bytes, hostByteSeq: boundary)
                }
                let skipped: Bool
                if case .skipped = checkpointState(forRawEnd: snapshot.rawEnd) {
                    skipped = true
                } else {
                    skipped = false
                }
                do {
                    try await Task.sleep(nanoseconds: retryPeriod)
                } catch {
                    return nil
                }
                if skipped { break }
            }
        }
        return nil
    }

    func relayTelemetrySnapshot() -> RelayTelemetrySnapshot {
        lock.lock()
        let snapshot = RelayTelemetrySnapshot(
            surfaceID: surfaceID,
            producedChunks: producedChunks,
            producedBytes: producedBytes,
            hostAggregateDroppedChunks: hostAggregateDropCount,
            hostAggregateDroppedBytes: hostAggregateDroppedBytes
        )
        lock.unlock()
        return snapshot
    }

    /// Attach-time replay decision (Phase P4): a locked snapshot of the
    /// ring buffer's current state. Takes the same lock `broadcast(_:)`
    /// pushes under, so this never races a concurrent PTY callback on
    /// Ghostty's IO thread — the returned `bytes`/`chunkCount` are a
    /// consistent point-in-time copy, not a torn read.
    func replaySnapshot() -> (bytes: Data, chunkCount: Int, isSafeForCompleteReplay: Bool) {
        lock.lock()
        let bytes = replay.concatenatedBytes()
        let chunkCount = replay.chunkCount
        let safe = replay.isSafeForCompleteReplay
        lock.unlock()
        return (bytes, chunkCount, safe)
    }

    func recordChildExit(exitCode: UInt32) {
        lock.lock()
        childExit = Self.surfaceExit(ghosttyChildExitCode: exitCode)
        lock.unlock()
    }

    /// What a Ghostty `child_exited` report says about the shell.
    ///
    /// On macOS Ghostty starts every shell through `/usr/bin/login -flp`
    /// (`ghostty/src/termio/Exec.zig`), so the process it waits on is
    /// `login`, and `login` exits 0 whatever the shell's status was: a shell
    /// that ran `exit 3` is reported as 0. The code says nothing about the
    /// shell, so it is reported as unknown rather than as a clean exit.
    static func surfaceExit(ghosttyChildExitCode _: UInt32) -> PeerSurfaceExit {
        PeerSurfaceExit(exitCode: 0, signal: 0, reason: "unknown")
    }

    /// `nil` until `shutdown()`: a stream an overflow finished is not an exit.
    func exitStatus() -> PeerSurfaceExit? {
        lock.lock()
        defer { lock.unlock() }
        return exit
    }

    @discardableResult
    func finish(attachID: UUID) -> Bool {
        lock.lock()
        let continuation = continuations.removeValue(forKey: attachID)
        let isEmpty = continuations.isEmpty
        lock.unlock()
        continuation?.finish()
        return isEmpty
    }

    func finishAll() {
        lock.lock()
        let targets = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        for continuation in targets {
            continuation.finish()
        }
    }
}

private final class PtyTapTelemetryRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var hubs: [UUID: PtyTapHub] = [:]

    func insert(_ hub: PtyTapHub) {
        lock.lock(); hubs[hub.surfaceID] = hub; lock.unlock()
    }

    func remove(_ surfaceID: UUID) {
        lock.lock(); hubs.removeValue(forKey: surfaceID); lock.unlock()
    }

    func wireSnapshot() -> Termmesh_Peer_V1_RelayTelemetry {
        lock.lock()
        let values = Array(hubs.values)
        lock.unlock()
        var sample = Termmesh_Peer_V1_RelayTelemetry()
        sample.monotonicTimeNs = DispatchTime.now().uptimeNanoseconds
        sample.surfaces = values.map { hub in
            let source = hub.relayTelemetrySnapshot()
            var surface = Termmesh_Peer_V1_RelaySurfaceTelemetry()
            surface.surfaceID = withUnsafeBytes(of: source.surfaceID.uuid) { Data($0) }
            surface.producedChunks = source.producedChunks
            surface.producedBytes = source.producedBytes
            surface.hostAggregateDroppedChunks = source.hostAggregateDroppedChunks
            surface.hostAggregateDroppedBytes = source.hostAggregateDroppedBytes
            return surface
        }
        return sample
    }
}

// MARK: - GhosttyPaneSurfaceProvider

/// PeerSurfaceProvider backed by the app's live terminal panes.
/// Conformance to PeerSurfaceProvider (which requires Sendable) is valid
/// because @MainActor isolation makes the class's state consistent.
@MainActor
final class GhosttyPaneSurfaceProvider: PeerSurfaceProvider {
    private let publishedRecipientsRPC: @Sendable (String, Int) -> String?

    init(publishedRecipientsRPC: @escaping @Sendable (String, Int) -> String? = { fingerprint, timeout in
        TermMeshDaemon.shared.rpcCallRaw(
            method: "team.mesh.published_for",
            params: ["verified_fingerprint": fingerprint],
            timeout: timeout
        )
    }) {
        self.publishedRecipientsRPC = publishedRecipientsRPC
    }

    private var tapHubs: [UUID: PtyTapHub] = [:]
    private let portOwnerGeneration = withUnsafeBytes(of: UUID().uuid) { Data($0) }
    private struct PortSnapshot {
        var availability: PeerPortAvailability
        var endpoints: [PeerPortEndpoint]
        var revision: UInt64
    }
    private static let portSnapshotLimit = PeerPortInventory.sourceLimit
    private var portSnapshots: [String: PortSnapshot] = [:]
    private var portForwardLeases: [UUID: PeerPortForwardLease] = [:]
    private struct PortForwardLeaseOwner {
        let peerID: Data
        let surfaceID: Data
        let attachmentGeneration: Data
    }
    private var portForwardLeaseOwners: [UUID: PortForwardLeaseOwner] = [:]
    private struct OwnedPortShare {
        let mapping: PeerPortShareMapping
        let lease: PeerPortForwardLease
    }
    private var ownedPortShares: [String: OwnedPortShare] = [:]
    private var ownedShareRefreshTask: Task<Void, Never>?
    private var portShareClient: (any PeerPortShareLocalAPIClient)?
    private let portShareSerialiser = PeerPortSharePortSerialiser()
    private var portShareStopping = false
    private var portShareHostStopped = false
    private var inFlightPortShareRequests = 0
    private var portShareStopWaiters: [CheckedContinuation<Void, Never>] = []
    private lazy var pendingShareCleanup = PeerPortShareCleanupRetrier(
        delays: [.seconds(2), .seconds(5), .seconds(15), .seconds(30), .seconds(60)]
    ) { [weak self] in
        guard let self, !self.portShareHostStopped else { return true }
        return await self.retryPendingPortShareCleanup()
    }
    private let portShareJournal = FilePeerPortShareJournal.forBundle(Bundle.main.bundleIdentifier)
    nonisolated private let telemetryRegistry = PtyTapTelemetryRegistry()
    var onPortInventoryUpdated: (@MainActor @Sendable (_ workspaceID: UUID, _ surfaceID: UUID, _ result: PeerPortScanResult) -> Void)?

    /// Called when a terminal panel closes. Shuts down the hub (finishes all
    /// peer streams + drops TerminalSurface ref) without waiting for peer detach.
    /// Ghostty reported the panel's shell exit; the panel closes next.
    func recordChildExit(forSurfaceId surfaceId: UUID, exitCode: UInt32) {
        tapHubs[surfaceId]?.recordChildExit(exitCode: exitCode)
    }

    func invalidateTapHub(forSurfaceId surfaceId: UUID) {
        Task { await revokePortShares(forSurfaceID: surfaceIDBytes(surfaceId)) }
        guard let hub = tapHubs.removeValue(forKey: surfaceId) else { return }
        telemetryRegistry.remove(surfaceId)
        hub.shutdown()
        #if DEBUG
        dlog("tapHub.invalidate surfaceId=\(surfaceId.uuidString.prefix(8))")
        #endif
    }

    // MARK: PeerSurfaceProvider

    func supportsLivePresentation() async -> Bool { true }
    func supportsAtomicResync() async -> Bool { true }
    func supportsPortObservation() async -> Bool { true }
    func supportsPortForwarding() async -> Bool { true }
    func supportsPortSharing() async -> Bool {
        !portShareStopping
            && UserDefaults.standard.bool(forKey: "peerFederationTailnetPortSharing")
            && localPortShareClient() != nil
    }

    nonisolated func relayTelemetrySnapshot() async -> Termmesh_Peer_V1_RelayTelemetry? {
        telemetryRegistry.wireSnapshot()
    }

    func listSurfaces() async -> [Termmesh_Peer_V1_SurfaceInfo] {
        // Background panes have a lazy `ghostty_surface_t` — newly opened
        // splits / non-active tabs may not have one yet. Kick lazy init
        // for any unready pane and wait briefly so the next collect
        // picks them up. Without this the latest split is silently
        // dropped from the picker.
        await MainActor.run { kickLazySurfaceStarts() }
        for _ in 0..<10 {
            if await MainActor.run(body: { allSurfacesReady() }) { break }
            try? await Task.sleep(nanoseconds: 30_000_000) // 30 ms × 10 = ≤300 ms
        }
        return await MainActor.run {
            collectSurfaces()
        }
    }

    func listWorkspaces() async -> [Termmesh_Peer_V1_Workspace] {
        await MainActor.run { kickLazySurfaceStarts() }
        for _ in 0..<10 {
            if await MainActor.run(body: { allSurfacesReady() }) { break }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        return await MainActor.run { collectWorkspaces() }
    }

    private func refreshPortInventory(
        workspaceID: UUID,
        surfaceID: UUID,
        ttyName: String,
        includeDocker: Bool
    ) async -> PeerPortScanResult? {
        await withCheckedContinuation { continuation in
            PeerPortInventoryScanner.shared.scan(
                workspaceID: workspaceID,
                surfaceID: surfaceID,
                ttyName: ttyName,
                includeDocker: includeDocker
            ) { [weak self] result in
                guard let self else { continuation.resume(returning: nil); return }
                let merged = self.recordPortScan(result, workspaceID: workspaceID, surfaceID: surfaceID)
                self.onPortInventoryUpdated?(workspaceID, surfaceID, merged)
                continuation.resume(returning: merged)
            }
        }
    }

    private func recordPortScan(
        _ result: PeerPortScanResult,
        workspaceID: UUID,
        surfaceID: UUID
    ) -> PeerPortScanResult {
        let key = "\(workspaceID.uuidString):\(surfaceID.uuidString)"
        guard portSnapshots[key] != nil || portSnapshots.count < Self.portSnapshotLimit else {
            return result
        }
        let previous = portSnapshots[key]
        var endpoints = previous?.endpoints.filter { !result.scannedSources.contains($0.source) } ?? []
        endpoints.append(contentsOf: result.endpoints)
        if let previous {
            endpoints.append(contentsOf: previous.endpoints.compactMap { endpoint in
                guard result.failedSources.contains(endpoint.source) else { return nil }
                return PeerPortEndpoint(
                    id: endpoint.id,
                    source: endpoint.source,
                    scope: endpoint.scope,
                    addressFamily: endpoint.addressFamily,
                    bindAddress: endpoint.bindAddress,
                    hostPort: endpoint.hostPort,
                    incarnation: endpoint.incarnation,
                    availability: .stale,
                    loopbackVerified: endpoint.loopbackVerified
                )
            })
        }
        endpoints.sort { $0.id < $1.id }
        let changed = previous?.availability != result.availability || previous?.endpoints != endpoints
        let snapshot = PortSnapshot(
            availability: result.availability,
            endpoints: endpoints,
            revision: (previous?.revision ?? 0) &+ (changed ? 1 : 0)
        )
        portSnapshots[key] = snapshot
        let lostShares = ownedPortShares.values.filter { share in
            share.mapping.workspaceID == workspaceID.uuidString
                && share.mapping.surfaceID == surfaceID.uuidString
                && endpoints.contains(where: {
                    $0.id == share.mapping.endpointID && $0.availability == .available
                }) != true
        }
        for share in lostShares {
            Task { await revokePortShare(shareID: share.mapping.shareID) }
        }
        return PeerPortScanResult(
            availability: snapshot.availability,
            endpoints: snapshot.endpoints,
            scannedSources: result.scannedSources,
            failedSources: result.failedSources
        )
    }

    func observePorts(
        _ request: Termmesh_Peer_V1_PortsObserveRequest,
        attachedSurfaceIDs: Set<Data>
    ) async -> Termmesh_Peer_V1_PortsObserveResponse {
        var response = Termmesh_Peer_V1_PortsObserveResponse()
        response.requestID = request.requestID
        guard let workspaceID = peerUUID(request.workspaceID),
              let surfaceID = peerUUID(request.surfaceID),
              attachedSurfaceIDs.contains(request.surfaceID),
              let workspace = AppDelegate.shared?.tabManagerFor(tabId: workspaceID)?.tabs.first(where: { $0.id == workspaceID }),
              let terminal = workspace.panels.values.compactMap({ $0 as? TerminalPanel }).first(where: {
                  $0.surface.id == surfaceID && !$0.isRemoteOrigin && $0.surface.surface != nil
              }), terminal.surface.controllingTTYName != nil else {
            response.availability = .unavailable
            response.errorCode = "not_owned"
            response.errorMessage = "surface is not an active GUI-owned terminal attachment"
            return response
        }
        response.ownerGeneration = portOwnerGeneration
        let key = "\(workspaceID.uuidString):\(surfaceID.uuidString)"
        guard let ttyName = terminal.surface.controllingTTYName,
              let scan = await refreshPortInventory(
                  workspaceID: workspaceID,
                  surfaceID: surfaceID,
                  ttyName: ttyName,
                  includeDocker: request.includeHostDocker
              ), let snapshot = portSnapshots[key] else {
            response.availability = .unavailable
            return response
        }
        response.revision = snapshot.revision
        response.availability = wireAvailability(snapshot.availability)
        let selected = scan.endpoints.filter { endpoint in
            switch endpoint.scope {
            case .surface(let ownerWorkspace, let ownerSurface):
                return ownerWorkspace == workspaceID && ownerSurface == surfaceID
            case .hostDocker:
                return request.includeHostDocker
            }
        }
        response.endpoints = selected.map { endpoint in
            var wire = Termmesh_Peer_V1_PortEndpoint()
            wire.endpointID = peerDataFromHex(endpoint.id) ?? Data()
            wire.source = endpoint.source == .ttyListener ? .ttyListener : .dockerPublished
            wire.workspaceID = endpoint.scope.workspaceBytes
            wire.surfaceID = endpoint.scope.surfaceBytes
            wire.owner = "gui"
            wire.scope = endpoint.scope.isHostDocker ? "host-docker" : "surface"
            wire.revision = snapshot.revision
            wire.addressFamily = wireAddressFamily(endpoint.addressFamily)
            wire.bindAddress = endpoint.bindAddress
            wire.hostPort = UInt32(endpoint.hostPort)
            wire.listenerIncarnation = Data(endpoint.incarnation.utf8)
            wire.availability = wireAvailability(endpoint.availability)
            wire.loopbackVerified = endpoint.loopbackVerified
            wire.label = endpoint.source == .dockerPublished ? "Docker" : "TCP listener"
            return wire
        }
        return response
    }

    func forwardPort(
        endpointID: Data,
        ownerGeneration: Data,
        revision: UInt64,
        attachedSurfaceIDs: Set<Data>,
        authenticatedPeerID: Data = Data(),
        surfaceID requestedSurfaceID: Data = Data(),
        attachmentGeneration: Data = Data(),
        readinessLeaseID: Data? = nil
    ) async -> Termmesh_Peer_V1_PortsForwardResponse {
        func refusal(_ code: String, _ message: String) -> Termmesh_Peer_V1_PortsForwardResponse {
            var response = Termmesh_Peer_V1_PortsForwardResponse()
            response.ok = false
            response.errorCode = code
            response.errorMessage = message
            return response
        }

        if let readinessLeaseID {
            guard readinessLeaseID.count == 16,
                  authenticatedPeerID.count == 16,
                  requestedSurfaceID.count == 16,
                  attachmentGeneration.count == 16,
                  let uuid = peerUUID(readinessLeaseID),
                  let lease = portForwardLeases[uuid],
                  let owner = portForwardLeaseOwners[uuid],
                  owner.peerID == authenticatedPeerID,
                  owner.surfaceID == requestedSurfaceID,
                  owner.attachmentGeneration == attachmentGeneration,
                  attachedSurfaceIDs.contains(requestedSurfaceID) else {
                return refusal("invalid_lease", "the readiness lease is not valid for this peer attachment")
            }
            var response = Termmesh_Peer_V1_PortsForwardResponse()
            response.ok = true
            response.readinessLeaseID = readinessLeaseID
            response.readinessReached = lease.readinessReached
            return response
        }

        let endpointHex = endpointID.map { String(format: "%02x", $0) }.joined()
        guard ownerGeneration == portOwnerGeneration, endpointID.count == 16 else {
            return refusal("stale_owner", "the port inventory belongs to a different host generation")
        }
        guard let scope = findOwnedPortTarget(endpointID: endpointHex, revision: revision),
              case let .surface(workspaceID, surfaceID) = scope else {
            return refusal("stale_endpoint", "the exact port endpoint is no longer present at this revision")
        }
        guard requestedSurfaceID.isEmpty || requestedSurfaceID == surfaceIDBytes(surfaceID) else {
            return refusal("stale_endpoint", "the endpoint is outside the requested attachment scope")
        }
        guard attachedSurfaceIDs.contains(surfaceIDBytes(surfaceID)),
              let target = portTarget(workspaceID: workspaceID, surfaceID: surfaceID),
              let ttyName = target.terminal.surface.controllingTTYName,
              let snapshot = portSnapshots["\(workspaceID.uuidString):\(surfaceID.uuidString)"],
              snapshot.revision == revision,
              let endpoint = snapshot.endpoints.first(where: { $0.id == endpointHex }),
              endpoint.source == .ttyListener,
              endpoint.scope == .surface(workspaceID: workspaceID, surfaceID: surfaceID),
              endpoint.availability == .available,
              endpoint.addressFamily == .ipv4,
              endpoint.bindAddress == "127.0.0.1",
              endpoint.hostPort > 0 else {
            return refusal("unsupported_endpoint", "only a live GUI pane IPv4 loopback TCP listener can be forwarded")
        }

        let verified = await Task.detached(priority: .utility) {
            PeerPortForwardLease.listenerMatches(endpoint, ttyName: ttyName)
        }.value
        guard !Task.isCancelled else {
            return refusal("cancelled", "the port forwarding request was cancelled")
        }
        guard verified else {
            return refusal("stale_listener", "the exact TTY listener identity could not be revalidated")
        }

        let validAttachment: @Sendable () async -> Bool = { [weak self] in
            await MainActor.run { [weak self] in
                guard let self,
                      attachedSurfaceIDs.contains(surfaceIDBytes(surfaceID)),
                      let current = self.portTarget(workspaceID: workspaceID, surfaceID: surfaceID),
                      current.terminal.surface.controllingTTYName == ttyName,
                      let currentSnapshot = self.portSnapshots["\(workspaceID.uuidString):\(surfaceID.uuidString)"],
                      currentSnapshot.endpoints.contains(where: {
                          $0.id == endpoint.id && $0.incarnation == endpoint.incarnation
                      }) else { return false }
                return true
            }
        }
        let lease: PeerPortForwardLease
        do {
            lease = try PeerPortForwardLease(
                endpoint: endpoint,
                ttyName: ttyName,
                revalidateAttachment: validAttachment,
                onStop: { [weak self] id in
                    Task { @MainActor in
                        self?.portForwardLeases.removeValue(forKey: id)
                        self?.portForwardLeaseOwners.removeValue(forKey: id)
                    }
                }
            )
        } catch {
            return refusal("lease_unavailable", "a private Unix socket lease could not be created")
        }
        guard !Task.isCancelled else {
            lease.stop()
            return refusal("cancelled", "the port forwarding request was cancelled")
        }
        portForwardLeases[lease.id] = lease
        if authenticatedPeerID.count == 16, requestedSurfaceID.count == 16, attachmentGeneration.count == 16 {
            portForwardLeaseOwners[lease.id] = PortForwardLeaseOwner(
                peerID: authenticatedPeerID,
                surfaceID: requestedSurfaceID,
                attachmentGeneration: attachmentGeneration
            )
        }
        var response = Termmesh_Peer_V1_PortsForwardResponse()
        response.ok = true
        response.leaseID = surfaceIDBytes(lease.id)
        if portForwardLeaseOwners[lease.id] != nil { response.readinessLeaseID = surfaceIDBytes(lease.id) }
        response.unixSocketPath = lease.socketPath
        response.expiresAtUnixMillis = UInt64(max(0, lease.expiresAt.timeIntervalSince1970 * 1_000))
        return response
    }

    func cancelPortForward(leaseID: Data) {
        guard leaseID.count == 16,
              let uuid = peerUUID(leaseID) else { return }
        portForwardLeaseOwners.removeValue(forKey: uuid)
        portForwardLeases.removeValue(forKey: uuid)?.stop()
    }

    func servePort(
        _ request: Termmesh_Peer_V1_PortsServeRequest,
        context: PeerPortShareAuthorizationContext
    ) async -> Termmesh_Peer_V1_PortsServeResponse {
        func refusal(_ error: PeerPortShareTransactionError) -> Termmesh_Peer_V1_PortsServeResponse {
            var response = Termmesh_Peer_V1_PortsServeResponse()
            response.requestID = request.requestID
            response.ok = false
            switch error {
            case .hostOptInRequired:
                response.errorCode = "host_opt_in_required"
                response.errorMessage = "Tailnet port sharing is disabled in host settings"
            case .backendUnavailable:
                response.errorCode = "backend_unavailable"
                response.errorMessage = "Tailscale Serve is unavailable or has no foreground lease"
            case .attachmentRequired:
                response.errorCode = "not_attached"
                response.errorMessage = "The exact endpoint must belong to an attached GUI surface"
            case .invalidRequest:
                response.errorCode = "invalid_request"
                response.errorMessage = "A confirmed request with valid identities is required"
            case .staleEndpoint:
                response.errorCode = "stale_endpoint"
                response.errorMessage = "The exact port endpoint is no longer present at this revision"
            case .etagConflict:
                response.errorCode = "etag_conflict"
                response.errorMessage = "Tailscale Serve config changed concurrently"
            case .tailnetPortConflict:
                response.errorCode = "port_conflict"
                response.errorMessage = "The requested tailnet TCP port is already configured"
            case .mappingIdentityMismatch, .unsafeRemoval:
                response.errorCode = "mapping_conflict"
                response.errorMessage = "The owned Serve mapping could not be verified"
            case .idempotencyConflict:
                response.errorCode = "idempotency_conflict"
                response.errorMessage = "The idempotency key belongs to a different request"
            }
            return response
        }

        if !request.revokeShareID.isEmpty {
            guard request.revokeShareID.count == 16,
                  request.confirm,
                  request.ownerGeneration == portOwnerGeneration,
                  let shareID = PeerPortShareWireID.shareID(fromWire: request.revokeShareID),
                  let share = ownedPortShares.values.first(where: {
                      $0.mapping.shareID == shareID
                          && $0.mapping.requesterPeerID == peerDataHex(context.authenticatedPeerID)
                          && $0.mapping.endpointID == peerDataHex(request.endpointID)
                          && $0.mapping.ownerGeneration == peerDataHex(request.ownerGeneration)
                  }),
                  let scope = findOwnedPortTarget(
                      endpointID: share.mapping.endpointID,
                      revision: request.revision
                  ),
                  case let .surface(workspaceID, surfaceID) = scope,
                  context.attachedSurfaceIDs.contains(surfaceIDBytes(surfaceID)),
                  let snapshot = portSnapshots["\(workspaceID.uuidString):\(surfaceID.uuidString)"],
                  snapshot.revision == request.revision,
                  snapshot.endpoints.contains(where: {
                      $0.id == share.mapping.endpointID
                          && $0.availability == .available
                          && $0.source == .ttyListener
                          && $0.scope == .surface(workspaceID: workspaceID, surfaceID: surfaceID)
                  }) else { return refusal(.staleEndpoint) }
            var response = Termmesh_Peer_V1_PortsServeResponse()
            response.requestID = request.requestID
            guard await revokePortShare(shareID: shareID) else {
                response.errorCode = "revoke_failed"
                response.errorMessage = "The owned Tailnet share could not be safely revoked"
                return response
            }
            response.ok = true
            response.shareID = request.revokeShareID
            return response
        }

        guard await supportsPortSharing() else { return refusal(.hostOptInRequired) }
        guard !portShareStopping else { return refusal(.backendUnavailable) }
        inFlightPortShareRequests += 1
        defer {
            inFlightPortShareRequests -= 1
            if inFlightPortShareRequests == 0 {
                let waiters = portShareStopWaiters
                portShareStopWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        guard let client = localPortShareClient() else { return refusal(.backendUnavailable) }
        guard context.authenticatedPeerID.count == 16,
              request.endpointID.count == 16,
              let endpointID = peerDataHex(request.endpointID),
              request.ownerGeneration == portOwnerGeneration,
              let scope = findOwnedPortTarget(endpointID: endpointID, revision: request.revision),
              case let .surface(workspaceID, surfaceID) = scope,
              context.attachedSurfaceIDs.contains(surfaceIDBytes(surfaceID)),
              let target = portTarget(workspaceID: workspaceID, surfaceID: surfaceID),
              let ttyName = target.terminal.surface.controllingTTYName,
              let snapshot = portSnapshots["\(workspaceID.uuidString):\(surfaceID.uuidString)"],
              snapshot.revision == request.revision,
              let endpoint = snapshot.endpoints.first(where: { $0.id == endpointID }),
              endpoint.source == .ttyListener,
              endpoint.scope == .surface(workspaceID: workspaceID, surfaceID: surfaceID),
              endpoint.availability == .available,
              endpoint.addressFamily == .ipv4,
              endpoint.bindAddress == "127.0.0.1",
              endpoint.hostPort > 0 else {
            return refusal(.staleEndpoint)
        }

        let endpointIdentity = PeerPortShareEndpointIdentity(
            endpointID: request.endpointID,
            ownerGeneration: request.ownerGeneration,
            revision: request.revision,
            surfaceID: surfaceIDBytes(surfaceID)
        )
        guard PeerPortShareTransactionPolicy.validateEndpoint(
            request: request, endpoint: endpointIdentity, context: context
        ) == nil else { return refusal(.attachmentRequired) }
        guard PeerPortShareTransactionPolicy.validate(
            request: request,
            context: context,
            hostOptedIn: true,
            runtime: PeerPortShareRuntime(
                nodeIdentity: "pending", foregroundSessionID: "pending",
                tailnetAddress: "pending", etag: "pending",
                runtimeDiscovered: true, backendCompatible: true, authorized: true
            )
        ) == nil else { return refusal(.invalidRequest) }
        guard ownedPortShares.count < PeerPortInventory.sourceLimit else {
            return refusal(.backendUnavailable)
        }

        let listenerVerified = await Task.detached(priority: .utility) {
            PeerPortForwardLease.listenerMatches(endpoint, ttyName: ttyName)
        }.value
        guard listenerVerified else { return refusal(.staleEndpoint) }

        let validAttachment: @Sendable () async -> Bool = { [weak self] in
            await MainActor.run { [weak self] in
                guard let self,
                      !self.portShareStopping,
                      UserDefaults.standard.bool(forKey: "peerFederationTailnetPortSharing"),
                      context.attachedSurfaceIDs.contains(surfaceIDBytes(surfaceID)),
                      let current = self.portTarget(workspaceID: workspaceID, surfaceID: surfaceID),
                      current.terminal.surface.controllingTTYName == ttyName,
                      let currentSnapshot = self.portSnapshots["\(workspaceID.uuidString):\(surfaceID.uuidString)"],
                      currentSnapshot.endpoints.contains(where: {
                          $0.id == endpoint.id && $0.incarnation == endpoint.incarnation
                              && $0.availability == .available
                      }) else { return false }
                return true
            }
        }

        do {
            let foreground = try await client.acquireForegroundLease()
            guard await client.isForegroundLeaseLive(foreground), await validAttachment() else {
                return refusal(.staleEndpoint)
            }
            await recoverJournaledPortShares(client: client, foreground: foreground)
            guard await client.isForegroundLeaseLive(foreground) else { return refusal(.backendUnavailable) }
            let config = try await client.readServeConfig()
            let runtime = PeerPortShareRuntime(
                nodeIdentity: foreground.nodeIdentity,
                foregroundSessionID: foreground.sessionID,
                tailnetAddress: "tcp://\(foreground.tailnetDNSName):\(endpoint.hostPort)",
                etag: config.etag,
                runtimeDiscovered: true,
                backendCompatible: !foreground.tailnetDNSName.isEmpty && !foreground.tailnetAddresses.isEmpty,
                authorized: true
            )
            guard runtime.isUsable else { return refusal(.backendUnavailable) }

            let initialShareID = UUID().uuidString.lowercased()
            let idempotency = peerDataHex(request.idempotencyKey)!
            let requester = peerDataHex(context.authenticatedPeerID)!
            let shareKey = "\(requester):\(idempotency)"

            return await portShareSerialiser.withLock(port: endpoint.hostPort) {
                if let existing = self.ownedPortShares[shareKey] {
                    let mapping = existing.mapping
                    guard mapping.endpointID == endpoint.id,
                          mapping.ownerGeneration == peerDataHex(request.ownerGeneration),
                          mapping.revision == request.revision,
                          mapping.nodeIdentity == foreground.nodeIdentity,
                          mapping.foregroundSessionID == foreground.sessionID,
                          let shareID = UUID(uuidString: mapping.shareID) else {
                        return refusal(.idempotencyConflict)
                    }
                    guard await client.isForegroundLeaseLive(foreground),
                          await validAttachment(),
                          let current = try? await client.readServeConfig(),
                          (try? PeerPortShareServeConfigMutation.removing(
                              from: current.body,
                              sessionID: mapping.foregroundSessionID,
                              listenerPort: mapping.hostPort,
                              proxyPort: mapping.proxyPort,
                              expectedFingerprint: mapping.fingerprint
                          )) != nil else {
                        return refusal(.mappingIdentityMismatch)
                    }
                    var response = Termmesh_Peer_V1_PortsServeResponse()
                    response.requestID = request.requestID
                    response.ok = true
                    response.shareID = surfaceIDBytes(shareID)
                    response.tailnetTcpAddress = runtime.tailnetAddress
                    return response
                }
                do {
                    let lease = try PeerPortForwardLease(
                        endpoint: endpoint,
                        ttyName: ttyName,
                        mode: .ipv4LoopbackTCP,
                        revalidateAttachment: validAttachment,
                        onStop: { [weak self] id in
                            Task { @MainActor in self?.portForwardLeases.removeValue(forKey: id) }
                            Task { @MainActor in await self?.portForwardLeaseStopped(id) }
                        }
                    )
                    guard let proxyPort = lease.localPort else {
                        lease.stop()
                        return refusal(.backendUnavailable)
                    }
                    let pending = PeerPortShareMapping(
                        shareID: initialShareID,
                        idempotencyKey: idempotency,
                        requesterPeerID: requester,
                        workspaceID: workspaceID.uuidString,
                        surfaceID: surfaceID.uuidString,
                        nodeIdentity: foreground.nodeIdentity,
                        foregroundSessionID: foreground.sessionID,
                        endpointID: endpoint.id,
                        ownerGeneration: peerDataHex(endpointIdentity.ownerGeneration)!,
                        revision: request.revision,
                        hostPort: endpoint.hostPort,
                        proxyPort: proxyPort,
                        fingerprint: PeerPortShareServeConfigMutation.fingerprint(
                            sessionID: foreground.sessionID,
                            port: endpoint.hostPort,
                            proxyPort: proxyPort
                        )
                    )
                    do {
                        _ = try PeerPortShareTransactionPolicy.journalPending(pending, store: self.portShareJournal)
                    } catch {
                        lease.stop()
                        return refusal(.backendUnavailable)
                    }
                    do {
                        let fingerprint = try await PeerPortShareLocalAPITransaction.add(
                            client: client,
                            lease: foreground,
                            mapping: pending,
                            listenerPort: endpoint.hostPort,
                            proxyPort: proxyPort
                        )
                        guard fingerprint == pending.fingerprint else {
                            throw PeerPortShareTransactionError.mappingIdentityMismatch
                        }
                        guard await client.isForegroundLeaseLive(foreground),
                              await validAttachment(), await self.supportsPortSharing() else {
                            await self.cleanupPendingShare(pending, client: client, foreground: foreground)
                            lease.stop()
                            return refusal(.staleEndpoint)
                        }
                        try PeerPortShareTransactionPolicy.persistTransition(.active, for: pending, store: self.portShareJournal)
                        self.ownedPortShares[shareKey] = OwnedPortShare(mapping: pending, lease: lease)
                        self.portForwardLeases[lease.id] = lease
                        self.updateOwnedShareRefreshTask()
                        var response = Termmesh_Peer_V1_PortsServeResponse()
                        response.requestID = request.requestID
                        response.ok = true
                        response.shareID = UUID(uuidString: initialShareID).map { surfaceIDBytes($0) } ?? Data()
                        response.tailnetTcpAddress = runtime.tailnetAddress
                        return response
                    } catch let error as PeerPortShareTransactionError {
                        await cleanupPendingShare(pending, client: client, foreground: foreground)
                        lease.stop()
                        return refusal(error)
                    } catch PeerPortShareLocalAPIError.etagConflict {
                        await cleanupPendingShare(pending, client: client, foreground: foreground)
                        lease.stop()
                        return refusal(.etagConflict)
                    } catch PeerPortShareLocalAPIError.rejected(_) {
                        await cleanupPendingShare(pending, client: client, foreground: foreground)
                        lease.stop()
                        return refusal(.backendUnavailable)
                    } catch {
                        await cleanupPendingShare(pending, client: client, foreground: foreground)
                        lease.stop()
                        return refusal(.backendUnavailable)
                    }
                } catch {
                    return refusal(.backendUnavailable)
                }
            }
        } catch {
            return refusal(.backendUnavailable)
        }
    }

    func revokePortShare(shareID: String) async -> Bool {
        guard let key = ownedPortShares.first(where: { $0.value.mapping.shareID == shareID })?.key,
              let share = ownedPortShares[key],
              let client = portShareClient else { return false }
        return await portShareSerialiser.withLock(port: share.mapping.hostPort) {
            guard self.ownedPortShares[key]?.mapping == share.mapping else { return false }
            self.ownedPortShares.removeValue(forKey: key)
            self.updateOwnedShareRefreshTask()
            share.lease.stop()
            do {
                try PeerPortShareTransactionPolicy.persistTransition(
                    .revoking, for: share.mapping, store: self.portShareJournal
                )
                let lease = PeerPortShareForegroundLease(
                    sessionID: share.mapping.foregroundSessionID,
                    nodeIdentity: share.mapping.nodeIdentity,
                    tailnetDNSName: "",
                    tailnetAddresses: []
                )
                guard await client.isForegroundLeaseLive(lease) else {
                    throw PeerPortShareTransactionError.backendUnavailable
                }
                try await PeerPortShareLocalAPITransaction.remove(
                    client: client,
                    lease: lease,
                    mapping: share.mapping,
                    listenerPort: share.mapping.hostPort,
                    proxyPort: share.mapping.proxyPort
                )
                try self.removeJournalEntry(for: share.mapping)
                return true
            } catch {
                try? PeerPortShareTransactionPolicy.persistTransition(
                    .cleanupPending, for: share.mapping, store: self.portShareJournal
                )
                self.schedulePendingPortShareCleanup()
                return false
            }
        }
    }

    private func schedulePendingPortShareCleanup() {
        guard !portShareHostStopped else { return }
        pendingShareCleanup.schedule()
    }

    private func retryPendingPortShareCleanup() async -> Bool {
        guard let client = portShareClient,
              let entries = try? portShareJournal.load() else { return false }
        let pending = entries.filter { entry in
            entry.state == .cleanupPending
                && !ownedPortShares.values.contains(where: { $0.mapping == entry.mapping })
        }
        var allRemoved = true
        for entry in pending {
            let mapping = entry.mapping
            let removed = await portShareSerialiser.withLock(port: mapping.hostPort) {
                let lease = PeerPortShareForegroundLease(
                    sessionID: mapping.foregroundSessionID,
                    nodeIdentity: mapping.nodeIdentity,
                    tailnetDNSName: "",
                    tailnetAddresses: []
                )
                guard await client.isForegroundLeaseLive(lease) else { return false }
                do {
                    try await PeerPortShareLocalAPITransaction.remove(
                        client: client,
                        lease: lease,
                        mapping: mapping,
                        listenerPort: mapping.hostPort,
                        proxyPort: mapping.proxyPort
                    )
                    try self.removeJournalEntry(for: mapping)
                    return true
                } catch {
                    return false
                }
            }
            if !removed { allRemoved = false }
        }
        return allRemoved
    }

    func revokePortShares(forSurfaceID surfaceID: Data) async {
        let ids = ownedPortShares.values.filter { share in
            guard let uuid = UUID(uuidString: share.mapping.surfaceID) else { return false }
            return surfaceIDBytes(uuid) == surfaceID
        }.map { $0.mapping.shareID }
        for id in ids { _ = await revokePortShare(shareID: id) }
    }

    private func updateOwnedShareRefreshTask() {
        guard !ownedPortShares.isEmpty else {
            ownedShareRefreshTask?.cancel()
            ownedShareRefreshTask = nil
            return
        }
        guard ownedShareRefreshTask == nil else { return }
        ownedShareRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.ownedPortShares.isEmpty else { break }
                var uniqueTargets: [String: (UUID, UUID, String)] = [:]
                for share in self.ownedPortShares.values {
                    guard let workspaceID = UUID(uuidString: share.mapping.workspaceID),
                          let surfaceID = UUID(uuidString: share.mapping.surfaceID),
                          let target = self.portTarget(workspaceID: workspaceID, surfaceID: surfaceID),
                          let ttyName = target.terminal.surface.controllingTTYName else { continue }
                    uniqueTargets["\(workspaceID.uuidString):\(surfaceID.uuidString)"] = (workspaceID, surfaceID, ttyName)
                    if uniqueTargets.count == PeerPortInventory.sourceLimit { break }
                }
                let targets = Array(uniqueTargets.values)
                for (workspaceID, surfaceID, ttyName) in targets {
                    guard !Task.isCancelled else { break }
                    _ = await self.refreshPortInventory(
                        workspaceID: workspaceID,
                        surfaceID: surfaceID,
                        ttyName: ttyName,
                        includeDocker: false
                    )
                }
                do { try await Task.sleep(nanoseconds: 5_000_000_000) }
                catch { break }
            }
            if let self, self.ownedPortShares.isEmpty { self.ownedShareRefreshTask = nil }
        }
    }

    func stopPortSharing(permanently: Bool = true) async {
        if permanently {
            portShareHostStopped = true
            pendingShareCleanup.cancel()
        }
        guard !portShareStopping else { return }
        portShareStopping = true
        defer { portShareStopping = portShareHostStopped }
        if inFlightPortShareRequests > 0 {
            await withCheckedContinuation { portShareStopWaiters.append($0) }
        }
        for id in ownedPortShares.values.map({ $0.mapping.shareID }) {
            _ = await revokePortShare(shareID: id)
        }
        await portShareClient?.closeForegroundLease()
    }

    private func localPortShareClient() -> (any PeerPortShareLocalAPIClient)? {
        if let portShareClient { return portShareClient }
        guard let client = try? MacSysPeerPortShareLocalAPIClient(onForegroundLoss: { [weak self] lease in
            Task { @MainActor in self?.losePortShareForegroundLease(lease) }
        }) else { return nil }
        portShareClient = client
        return client
    }

    private func losePortShareForegroundLease(_ lease: PeerPortShareForegroundLease) {
        let lostShares = ownedPortShares.filter {
            $0.value.mapping.nodeIdentity == lease.nodeIdentity
                && $0.value.mapping.foregroundSessionID == lease.sessionID
        }
        for (key, share) in lostShares {
            ownedPortShares.removeValue(forKey: key)
            share.lease.stop()
            try? PeerPortShareTransactionPolicy.persistTransition(
                .cleanupPending, for: share.mapping, store: portShareJournal
            )
        }
        updateOwnedShareRefreshTask()
    }

    private func removeJournalEntry(for mapping: PeerPortShareMapping) throws {
        var entries = try portShareJournal.load()
        entries.removeAll { $0.mapping == mapping }
        try portShareJournal.save(entries)
    }

    private func cleanupPendingShare(
        _ mapping: PeerPortShareMapping,
        client: any PeerPortShareLocalAPIClient,
        foreground: PeerPortShareForegroundLease
    ) async {
        try? PeerPortShareTransactionPolicy.persistTransition(
            .cleanupPending, for: mapping, store: portShareJournal
        )
        guard await client.isForegroundLeaseLive(foreground) else { return }
        do {
            try await PeerPortShareLocalAPITransaction.remove(
                client: client,
                lease: foreground,
                mapping: mapping,
                listenerPort: mapping.hostPort,
                proxyPort: mapping.proxyPort
            )
            try removeJournalEntry(for: mapping)
        } catch {}
    }

    private func recoverJournaledPortShares(
        client: any PeerPortShareLocalAPIClient,
        foreground: PeerPortShareForegroundLease
    ) async {
        guard let entries = try? portShareJournal.load() else { return }
        for entry in entries where !ownedPortShares.values.contains(where: { $0.mapping == entry.mapping }) {
            let mapping = entry.mapping
            guard mapping.nodeIdentity == foreground.nodeIdentity,
                  mapping.foregroundSessionID == foreground.sessionID,
                  await client.isForegroundLeaseLive(foreground) else { continue }
            do {
                if entry.state == .active {
                    try PeerPortShareTransactionPolicy.persistTransition(
                        .revoking, for: mapping, store: portShareJournal
                    )
                }
                try await PeerPortShareLocalAPITransaction.remove(
                    client: client,
                    lease: foreground,
                    mapping: mapping,
                    listenerPort: mapping.hostPort,
                    proxyPort: mapping.proxyPort
                )
                try removeJournalEntry(for: mapping)
            } catch {
                if entry.state == .pending || entry.state == .revoking {
                    try? PeerPortShareTransactionPolicy.persistTransition(
                        .cleanupPending, for: mapping, store: portShareJournal
                    )
                }
            }
        }
    }

    private func portForwardLeaseStopped(_ id: UUID) async {
        guard let shareID = ownedPortShares.values.first(where: { $0.lease.id == id })?.mapping.shareID else { return }
        _ = await revokePortShare(shareID: shareID)
    }

    private func peerDataHex(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    private func findOwnedPortTarget(
        endpointID: String,
        revision: UInt64
    ) -> PeerPortScope? {
        for snapshot in portSnapshots.values where snapshot.revision == revision {
            guard let endpoint = snapshot.endpoints.first(where: { $0.id == endpointID }) else { continue }
            return endpoint.scope
        }
        return nil
    }

    private func portTarget(
        workspaceID: UUID,
        surfaceID: UUID
    ) -> (terminal: TerminalPanel, workspace: Workspace)? {
        for context in allWindowContexts() {
            guard let workspace = context.tabManager.tabs.first(where: { $0.id == workspaceID }) else { continue }
            if let terminal = workspace.panels.values.compactMap({ $0 as? TerminalPanel }).first(where: {
                $0.surface.id == surfaceID && !$0.isRemoteOrigin && $0.surface.surface != nil
            }) {
                return (terminal, workspace)
            }
        }
        return nil
    }

    /// The GUI teams this Mac is running, as a peer client would see them.
    /// A team is invisible in the layout tree, so a client asking where a
    /// project's leader sits has no other way to find out — and on a Mac
    /// host the leader usually IS here, which is what makes the answer
    /// worth carrying.
    func listTeams() async -> [Termmesh_Peer_V1_Team] {
        await MainActor.run {
            TeamOrchestrator.shared.teams.values.map { team in
                var wire = Termmesh_Peer_V1_Team()
                wire.name = team.id
                wire.teamUuid = team.teamUuid ?? ""
                wire.workingDirectory = team.workingDirectory
                // Resolve the repo root here: a client staring at the working
                // directory cannot tell it from one of its subdirectories.
                wire.projectRoot = team.gitRepoRoot ?? ""
                wire.agentNames = team.agents.map(\.name)
                wire.createdAtUnixSecs = UInt64(max(0, team.createdAt.timeIntervalSince1970))
                wire.delegationConfigured = team.delegationState.configured.rawValue
                wire.delegationEffective = team.delegationState.effective.rawValue
                wire.delegationPending = team.delegationState.pending?.rawValue ?? ""
                if case .local = team.leaderEndpoint,
                   !wire.teamUuid.isEmpty,
                   let workspace = AppDelegate.shared?.tabManagerFor(tabId: team.leaderWorkspaceId ?? team.workspaceId)?
                    .tabs.first(where: { $0.id == (team.leaderWorkspaceId ?? team.workspaceId) }),
                   let leader = workspace.panels[team.leaderPanelId] as? TerminalPanel,
                   !leader.isRemoteOrigin {
                    wire.projectID = "team:\(wire.teamUuid)"
                    wire.liveWorkspaceID = withUnsafeBytes(of: workspace.id.uuid) { Data($0) }
                    wire.leaderSurfaceID = surfaceIDBytes(leader.surface.id)
                    wire.leaderCli = team.leaderCli ?? team.leaderMode
                    wire.leaderModel = team.leaderModel
                    wire.presentationRevision = TeamDataStore.shared.projectDelegationRevision(
                        teamName: team.id
                    )
                    wire.members = team.agents.map { agent in
                        var member = Termmesh_Peer_V1_TeamMember()
                        member.name = agent.name
                        member.agentInstanceID = agent.agentInstanceId
                        member.cli = agent.cli
                        member.model = agent.model
                        member.agentType = agent.agentType
                        member.color = agent.color
                        member.workingDirectory = agent.originalAgentWorkDir ?? team.workingDirectory
                        if let id = agent.panelId,
                           let owner = AppDelegate.shared?.tabManagerFor(tabId: agent.workspaceId)?
                            .tabs.first(where: { $0.id == agent.workspaceId }) {
                            if let native = owner.panels[id] as? AgentPanel,
                               !native.session.receivesLivePresentation,
                               owner.remoteAgentPaneSessions[id] == nil {
                                member.surfaceID = surfaceIDBytes(native.id)
                                member.surfaceType = "agent"
                            } else if let terminal = owner.panels[id] as? TerminalPanel,
                                      !terminal.isRemoteOrigin {
                                member.surfaceID = surfaceIDBytes(terminal.surface.id)
                                member.surfaceType = "terminal"
                            }
                        }
                        if member.surfaceID.isEmpty,
                           let location = Self.thirdHostMemberLocation(
                               hostKey: agent.hostKey, remoteSurfaceID: agent.remoteSurfaceID,
                               fingerprints: RemoteHostStore.shared.meshHostFingerprints.byHost
                           ) {
                            member.hostFingerprint = location.fingerprint
                            member.hostDisplayName = RemoteHostStore.shared.hosts[location.hostKey]?.displayName ?? ""
                            member.hostSurfaceID = location.surfaceID
                            member.surfaceType = agent.remoteAgentSurface ? "agent" : "terminal"
                        }
                        return member
                    }
                }
                return wire
            }
        }
    }

    /// Where a member whose pane runs on another host can be reached by a
    /// client that does not share this Mac's SSH aliases: that host's mesh key
    /// fingerprint, and the member's surface on it. nil when this Mac has not
    /// seen the host's key, since no client could resolve the host then.
    nonisolated static func thirdHostMemberLocation(
        hostKey: String?, remoteSurfaceID: Data?, fingerprints: [String: String]
    ) -> (hostKey: String, fingerprint: String, surfaceID: Data)? {
        guard let hostKey, let remoteSurfaceID, !remoteSurfaceID.isEmpty,
              let fingerprint = fingerprints[hostKey], !fingerprint.isEmpty else { return nil }
        return (hostKey, fingerprint, remoteSurfaceID)
    }

    /// A `team.send` that asks for mesh delivery. Only these leave the
    /// synchronous bridge: every other peer team call keeps its path.
    nonisolated static func isMeshSend(method: String, params: [String: Any]) -> Bool {
        method == "team.send" && params["delivery_mode"] != nil
    }

    /// Run an allow-listed `team.*` method for a peer. Routed through the
    /// app's own team dispatcher — the same one the local control socket
    /// uses — so a peer can never reach a method the local caller cannot,
    /// and the two can never drift apart.
    func meshHostPublicKey() async -> Data? {
        await MeshHostProofDaemon.publicKey()
    }

    func hostMachineKey() async -> Data? {
        await MeshHostMachineKeyCache.shared.cachedValue()
    }

    func verifyMeshHostProof(
        _ proof: PeerMeshHostProof, recipient: Data, nonce: Data
    ) async -> PeerMeshHostPrincipal? {
        await MeshHostProofDaemon.verify(proof, recipient: recipient, nonce: nonce)
    }

    func callTeamMethod(
        _ method: String,
        paramsJSON: String
    ) async -> Result<String, PeerTeamCallFailure>? {
        await callTeamMethod(method, paramsJSON: paramsJSON, hostPrincipal: nil)
    }

    func callTeamMethod(
        _ method: String, paramsJSON: String, hostPrincipal: PeerMeshHostPrincipal?
    ) async -> Result<String, PeerTeamCallFailure>? {
        var params: [String: Any] = [:]
        if !paramsJSON.isEmpty {
            guard let data = paramsJSON.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let dictionary = object as? [String: Any] else {
                return .failure(PeerTeamCallFailure(
                    code: PeerTeamCall.ErrorCode.invalidParams,
                    message: "params_json must be a JSON object"
                ))
            }
            params = dictionary
        }

        if method == "team.recipients", params["scope"] as? String == "published" {
            guard let hostPrincipal else { return .success(#"{"recipients":[]}"#) }
            // Only the principal from the peer connection can select a grant.
            // The private daemon socket is not a peer-callable endpoint.
            let fingerprint = hostPrincipal.fingerprint
            let rpc = publishedRecipientsRPC
            guard let response = await Task.detached(operation: { rpc(fingerprint, 2) }).value else {
                return .failure(PeerTeamCallFailure(
                    code: PeerTeamCall.ErrorCode.hostError,
                    message: "published recipients lookup unavailable"
                ))
            }
            return .success(response)
        }

        let response = if method == "team.delegation.configure" {
            await TerminalController.shared.peerHumanDelegationConfigure(params: params)
        } else {
            // Suspends rather than blocking the main actor; a mesh send goes
            // to the same async dispatcher the local socket uses.
            await TerminalController.shared.peerTeamCall(method: method, params: params, hostPrincipal: hostPrincipal)
        }

        // The dispatcher answers in JSON-RPC; unwrap it so the peer sees the
        // method's own result rather than a nested envelope.
        guard let data = response.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.hostError,
                message: "team dispatcher returned a non-JSON response"
            ))
        }
        if let error = object["error"] as? [String: Any] {
            return .failure(PeerTeamCallFailure(
                code: error["code"] as? String ?? PeerTeamCall.ErrorCode.hostError,
                message: error["message"] as? String ?? "team call failed"
            ))
        }
        let result = object["result"] ?? [:]
        guard let resultData = try? JSONSerialization.data(withJSONObject: result),
              let resultJSON = String(data: resultData, encoding: .utf8) else {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.hostError,
                message: "team result was not serializable"
            ))
        }
        return .success(resultJSON)
    }

    func readSurfaceTranscript(
        surfaceID: Data,
        limit: Int
    ) async -> Result<String, PeerTeamCallFailure>? {
        guard uuidFromSurfaceID(surfaceID) != nil else {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.invalidParams,
                message: "surface_id must be a UUID"
            ))
        }
        guard let transcript = await TermMeshDaemon.shared.mobileSurfaceTranscript(
            surfaceID: surfaceID.map { String(format: "%02x", $0) }.joined(),
            limit: limit
        ) else {
            return .failure(PeerTeamCallFailure(
                code: "session_unavailable",
                message: "the CLI session transcript is not available"
            ))
        }
        return .success(transcript)
    }

    func supportsSurfaceBackground() async -> Bool { true }
    /// `callTeamMethod` sends a mesh `team.send` to the app's own async
    /// dispatcher, which delivers it through the recipient's native session
    /// or Claude inbox, or fails without typing into a pane.
    func supportsMeshSend() async -> Bool { true }

    /// A reply reaches the daemon's grant store with the connection's verified
    /// host key; the app delivers the leader board and team agent cases.
    func supportsMeshReply() async -> Bool { true }

    func receiveMeshReply(paramsJSON: String, hostPrincipal: PeerMeshHostPrincipal) async -> String {
        guard let data = paramsJSON.data(using: .utf8),
              let params = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return PeerTeamCall.meshReplyReceipt(paramsJSON: paramsJSON, reason: "invalid_reply") }
        return await TerminalController.shared.peerMeshReply(params: params, hostPrincipal: hostPrincipal)
    }

    func readClaudeBackground(
        surfaceID: Data,
        sessionID: String?,
        offset: UInt64?
    ) async -> Result<String, PeerTeamCallFailure>? {
        guard let surface = uuidFromSurfaceID(surfaceID) else {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.invalidParams,
                message: "surface_id must be a UUID"
            ))
        }
        return await ClaudeBackgroundHostReader.shared.answer(
            surfaceID: surface, sessionID: sessionID, offset: offset
        )
    }

    func supportsAgentBackground() async -> Bool { true }

    func readAgentBackground(surfaceID: Data) async -> Result<String, PeerTeamCallFailure>? {
        guard let surface = uuidFromSurfaceID(surfaceID) else {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.invalidParams,
                message: "surface_id must be a UUID"
            ))
        }
        guard let json = AgentBackgroundHostAnswer.answer(panelID: surface) else {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.hostError, message: "the background jobs were not serializable"
            ))
        }
        return .success(json)
    }

    func readBackgroundLog(
        surfaceID: Data,
        outputPath: String
    ) async -> Result<String, PeerTeamCallFailure>? {
        let tail = await Task.detached(priority: .utility) {
            BackgroundTaskLogTail.readForPeer(
                path: outputPath, allowedRoot: BackgroundTaskLogTail.localRoot(forPath: outputPath)
            )
        }.value
        switch tail {
        case .text(let text, let truncated):
            guard let data = try? JSONSerialization.data(withJSONObject: ["text": text, "truncated": truncated]),
                  let json = String(data: data, encoding: .utf8) else {
                return .failure(PeerTeamCallFailure(
                    code: PeerTeamCall.ErrorCode.hostError, message: "the log tail was not serializable"
                ))
            }
            return .success(json)
        case .unavailable(let reason):
            return .failure(PeerTeamCallFailure(code: "log_unavailable", message: reason))
        }
    }

    /// Resolve only teams already owned by this app. `name:<team>` is the
    /// project identifier emitted by New Project; accepting the stable team
    /// UUID as well makes reconnect restore independent of a display-name
    /// change. Paths are never accepted by the protocol's identifier grammar.
    func resolveTeamLeaderProject(_ projectID: String) async -> String? {
        TeamOrchestrator.shared.teams.values.first { team in
            team.id == projectID
                || "name:\(team.id)" == projectID
                || team.teamUuid == projectID
        }?.teamUuid
    }

    private struct ScopedLeaderTarget: Sendable {
        let teamName: String
        let leaderHostKey: String?
        let leaderDirectory: String?
    }

    nonisolated static func canonicalizeScopedLeaderParameters(
        _ params: [String: Any],
        method: String,
        teamName: String,
        leaderHostKey: String?,
        leaderDirectory: String?
    ) -> [String: Any] {
        var params = params
        params["team"] = teamName
        params["team_name"] = teamName
        if method == "team.add_agent" {
            params["host"] = leaderHostKey
            params["directory"] = leaderDirectory
        }
        return params
    }

    /// Resolve every placement value from the granted project. A remote
    /// leader may choose the new member's role/CLI/model, but it may not use
    /// `team.add_agent` to choose another machine or an arbitrary path.
    nonisolated static func scopedLeaderParameters(
        method: String,
        paramsJSON: String,
        teamUUID: String
    ) async -> Result<[String: Any], PeerTeamCallFailure> {
        guard let data = paramsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let params = object as? [String: Any] else {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.invalidParams,
                message: "params_json must be a JSON object"
            ))
        }
        guard let target = await MainActor.run(body: { () -> ScopedLeaderTarget? in
            guard let team = TeamOrchestrator.shared.teams.values.first(where: {
                $0.teamUuid == teamUUID
            }) else { return nil }
            guard method == "team.add_agent" else {
                return ScopedLeaderTarget(
                    teamName: team.id,
                    leaderHostKey: nil,
                    leaderDirectory: nil
                )
            }
            guard case .peer(let hostKey) = team.leaderEndpoint else {
                return nil
            }
            let directory = ManagedPeerSurfaceStore.shared.leaderRecord(
                hostKey: hostKey,
                teamName: team.id
            )?.workingDirectory
                ?? team.remoteProjectLocations.first(where: {
                    $0.hostKey == hostKey
                })?.path
                ?? team.workingDirectory
            return ScopedLeaderTarget(
                teamName: team.id,
                leaderHostKey: hostKey,
                leaderDirectory: directory
            )
        }) else {
            return .failure(PeerTeamCallFailure(
                code: "team_not_found",
                message: "granted team is not owned by this control plane"
            ))
        }

        return .success(canonicalizeScopedLeaderParameters(
            params,
            method: method,
            teamName: target.teamName,
            leaderHostKey: target.leaderHostKey,
            leaderDirectory: target.leaderDirectory
        ))
    }

    /// The control-plane actor has already parsed and validated this request.
    /// Keep the second JSON parse off MainActor, resolve the authoritative
    /// team name with one minimal hop, and overwrite both accepted spelling
    /// variants so peer-supplied scope can never win.
    nonisolated func callScopedTeamLeaderMethod(
        _ method: String,
        paramsJSON: String,
        teamUUID: String
    ) async -> Result<String, PeerTeamCallFailure>? {
        // PeerServer awaits this inside its serial frame loop; a held long-poll
        // would stall every frame on that connection, so the caller polls.
        if method == TeamEventWakeSignal.method || method == Self.remoteAgentReportMethod {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.methodNotAllowed,
                message: "\(method) is served only on the reverse leader route"
            ))
        }
        let params: [String: Any]
        switch await Self.scopedLeaderParameters(
            method: method,
            paramsJSON: paramsJSON,
            teamUUID: teamUUID
        ) {
        case .success(let resolved): params = resolved
        case .failure(let failure): return .failure(failure)
        }
        let response = await TerminalController.shared.peerTeamCommandAsync(
            method: method,
            params: params
        )
        return Self.unwrapTeamDispatcherResponse(response)
    }

    /// Execute a reverse request received on an attached peer session. The
    /// shared control-plane actor validates the grant, overwrites team scope,
    /// deduplicates request IDs, and only then reaches the local dispatcher.
    nonisolated static func handleRemoteLeaderCommand(
        _ request: Termmesh_Peer_V1_TeamLeaderCommandRequest
    ) async -> Termmesh_Peer_V1_TeamLeaderCommandResponse {
        let encodedBytes = (try? request.serializedData().count)
            ?? (PeerTeamLeader.maxCommandPayloadBytes + 1)
        let grantID = request.grant.grantID
        return await PeerTeamLeaderControlPlane.shared.execute(
            request,
            encodedBytes: encodedBytes,
            audiencePeerID: PeerIdentity.defaultPeerID()
        ) { method, paramsJSON, teamUUID in
            var params: [String: Any]
            switch await scopedLeaderParameters(
                method: method,
                paramsJSON: paramsJSON,
                teamUUID: teamUUID
            ) {
            case .success(let resolved): params = resolved
            case .failure(let failure): return .failure(failure)
            }
            if remoteAgentBoundMethods.contains(method) {
                let author = await MainActor.run {
                    TeamOrchestrator.shared.remoteAgentReportAuthor(grantID: grantID)
                }
                switch bindRemoteAgentRequest(
                    method: method,
                    params,
                    requestedTeamNames: requestedTeamNames(paramsJSON),
                    author: author
                ) {
                case .success(let bound): params = bound
                case .failure(let failure): return .failure(failure)
                }
            }
            if method == TeamEventWakeSignal.method {
                return await TeamEventWakeSignal.shared.respond(params: params)
            }
            let response = await TerminalController.shared.peerTeamCommandAsync(
                method: method,
                params: params
            )
            return unwrapTeamDispatcherResponse(response)
        }
    }

    nonisolated static let remoteAgentReportMethod = "team.report"
    nonisolated static let remoteAgentMessagePostMethod = "team.message.post"
    /// Methods whose author is taken from the remote agent a grant belongs to.
    nonisolated static let remoteAgentBoundMethods: Set<String> = [
        remoteAgentReportMethod, remoteAgentMessagePostMethod,
    ]

    /// The binding a reverse request gets before it reaches the dispatcher.
    ///
    /// `team.message.post` from a leader grant (no remote agent behind it) is
    /// passed on as it is: a remote leader posts for its team, as the local
    /// leader does, and nothing in its grant names one sender to hold it to.
    nonisolated static func bindRemoteAgentRequest(
        method: String,
        _ params: [String: Any],
        requestedTeamNames: [String],
        author: TeamOrchestrator.RemoteAgentReportAuthor?
    ) -> Result<[String: Any], PeerTeamCallFailure> {
        switch method {
        case remoteAgentReportMethod:
            return bindRemoteAgentReport(
                params, requestedTeamNames: requestedTeamNames, author: author
            )
        case remoteAgentMessagePostMethod:
            guard let author else { return .success(params) }
            return bindRemoteAgentMessagePost(
                params, requestedTeamNames: requestedTeamNames, author: author
            )
        default:
            return .success(params)
        }
    }

    /// The sender name `tm-agent` uses when its environment names no agent.
    nonisolated static let defaultAgentSenderName = "anonymous"

    /// A remote agent's `team.message.post`, held to the same rules as its
    /// report: another team is refused, another sender is refused, and a
    /// missing or default sender becomes the agent the grant belongs to.
    /// `result_path` is dropped for the reason `bindRemoteAgentReport` gives.
    nonisolated static func bindRemoteAgentMessagePost(
        _ params: [String: Any],
        requestedTeamNames: [String],
        author: TeamOrchestrator.RemoteAgentReportAuthor
    ) -> Result<[String: Any], PeerTeamCallFailure> {
        guard params["team_name"] as? String == author.teamName,
              requestedTeamNames.allSatisfy({ $0 == author.teamName }) else {
            return .failure(PeerTeamCallFailure(
                code: "forged_team",
                message: "the message names a team its route does not belong to"
            ))
        }
        if let named = params["from"] as? String, !named.isEmpty,
           named != defaultAgentSenderName, named != author.agentName {
            return .failure(PeerTeamCallFailure(
                code: "forged_agent",
                message: "the message names a sender its route does not belong to"
            ))
        }
        var bound = params
        bound["from"] = author.agentName
        bound.removeValue(forKey: "result_path")
        return .success(bound)
    }

    /// A remote worker's `tm-agent reply` files its report through the grant
    /// this app minted for that one agent. The grant names a team, not an
    /// agent, so the author is taken from the agent the grant belongs to:
    /// a request that names another team or another agent is refused rather
    /// than rewritten, and a grant that belongs to no remote agent (a remote
    /// leader's) cannot report at all.
    ///
    /// `result_path` is dropped. It names a file on the worker's machine,
    /// which this Mac cannot open, and keeping it would let a peer choose a
    /// path on this Mac that a later reader of the report might open.
    ///
    /// `requestedTeamNames` are the team names the request itself carried,
    /// read before `scopedLeaderParameters` overwrote them with the granted
    /// team: a report that named another team is refused, not redirected.
    nonisolated static func bindRemoteAgentReport(
        _ params: [String: Any],
        requestedTeamNames: [String],
        author: TeamOrchestrator.RemoteAgentReportAuthor?
    ) -> Result<[String: Any], PeerTeamCallFailure> {
        guard let author else {
            return .failure(PeerTeamCallFailure(
                code: "report_requires_agent_route",
                message: "team.report is served only to a remote agent's own route"
            ))
        }
        guard params["team_name"] as? String == author.teamName,
              requestedTeamNames.allSatisfy({ $0 == author.teamName }) else {
            return .failure(PeerTeamCallFailure(
                code: "forged_team",
                message: "the report names a team its route does not belong to"
            ))
        }
        if let named = params["agent_name"] as? String, !named.isEmpty, named != author.agentName {
            return .failure(PeerTeamCallFailure(
                code: "forged_agent",
                message: "the report names an agent its route does not belong to"
            ))
        }
        if let named = params["agent_instance_id"] as? String, !named.isEmpty,
           named != author.agentInstanceID {
            return .failure(PeerTeamCallFailure(
                code: "forged_agent",
                message: "the report names an agent instance its route does not belong to"
            ))
        }
        var bound = params
        bound["agent_name"] = author.agentName
        bound["agent_instance_id"] = author.agentInstanceID
        bound.removeValue(forKey: "result_path")
        return .success(bound)
    }

    /// The `team_name` and `team` values a request's own JSON carried.
    nonisolated static func requestedTeamNames(_ paramsJSON: String) -> [String] {
        guard let data = paramsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        return ["team_name", "team"].compactMap { object[$0] as? String }
    }

    nonisolated static func unwrapTeamDispatcherResponse(
        _ response: String
    ) -> Result<String, PeerTeamCallFailure> {
        guard let data = response.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.hostError,
                message: "team dispatcher returned a non-JSON response"
            ))
        }
        if let error = object["error"] as? [String: Any] {
            return .failure(PeerTeamCallFailure(
                code: error["code"] as? String ?? PeerTeamCall.ErrorCode.hostError,
                message: error["message"] as? String ?? "team call failed"
            ))
        }
        let result = object["result"] ?? [:]
        guard let resultData = try? JSONSerialization.data(withJSONObject: result),
              let resultJSON = String(data: resultData, encoding: .utf8) else {
            return .failure(PeerTeamCallFailure(
                code: PeerTeamCall.ErrorCode.hostError,
                message: "team result was not serializable"
            ))
        }
        return .success(resultJSON)
    }

    func handleWorkspaceControl(_ control: Termmesh_Peer_V1_WorkspaceControl) async {
        await MainActor.run { applyWorkspaceControl(control) }
    }

    func terminateSurface(
        surfaceID: Data
    ) async -> Termmesh_Peer_V1_TerminateSurfaceResult {
        await MainActor.run { performTerminate(surfaceIDBytes: surfaceID) }
    }

    func createWorkspace(title: String) async -> Data? {
        await MainActor.run { performCreateWorkspace(title: title) }
    }

    func supportsAddOriginPane() async -> Bool { true }

    func addOriginPane(
        _ request: Termmesh_Peer_V1_AddOriginPaneRequest
    ) async -> Termmesh_Peer_V1_AddOriginPaneResponse {
        let response = await AddOriginPaneHost.shared.handle(request)
        RemoteWorkLog.info("A peer asked to add a relay pane here: result=\(response.result)")
        return response
    }

    func renameWorkspace(id workspaceID: Data, title: String) async -> Bool {
        await MainActor.run { performRenameWorkspace(workspaceIDBytes: workspaceID, title: title) }
    }

    func deleteWorkspace(id workspaceID: Data) async -> Bool {
        await MainActor.run { performDeleteWorkspace(workspaceIDBytes: workspaceID) }
    }

    func attach(
        surfaceID: Data,
        clientCols: UInt32,
        clientRows: UInt32,
        resumeFromSeq: UInt64
    ) async -> PeerSurfaceAttachment? {
        await attach(
            surfaceID: surfaceID, clientCols: clientCols, clientRows: clientRows,
            resumeFromSeq: resumeFromSeq, clientCapabilities: PeerCapabilities()
        )
    }

    func attach(
        surfaceID: Data,
        clientCols: UInt32,
        clientRows: UInt32,
        resumeFromSeq: UInt64,
        clientCapabilities: PeerCapabilities
    ) async -> PeerSurfaceAttachment? {
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs {
                if let native = workspace.panels.values.compactMap({ $0 as? AgentPanel }).first(where: {
                    surfaceIDBytes($0.id) == surfaceID && !$0.session.receivesLivePresentation
                        && workspace.remoteAgentPaneSessions[$0.id] == nil
                }) {
                    let (id, states) = native.session.subscribeLivePresentation()
                    let encoder = AgentLiveEncoder(
                        states,
                        supportsAppend: clientCapabilities.has(PeerCapability.agentPresentationAppendV1)
                    )
                    let input = AgentLiveInput(native.session)
                    return PeerSurfaceAttachment(
                        byteStream: AsyncStream(unfolding: { await encoder.next() }),
                        input: { data in input.consume(data) },
                        detach: { [weak session = native.session] in
                            input.stop()
                            await session?.unsubscribeLivePresentation(id)
                        }
                    )
                }
            }
        }
        guard let (sfcPtr, ts) = findSurface(id: surfaceID)
        else { return nil }

        // Hub must exist before its replay buffer can be consulted below —
        // a brand-new hub's buffer is trivially empty, which the mode
        // decision already treats as a snapshot fallback, so creating it
        // early (before computing `snapshot`) is safe.
        let hub: PtyTapHub
        if let existing = tapHubs[ts.id] {
            hub = existing
        } else {
            hub = PtyTapHub(surfaceID: ts.id, surfacePtr: sfcPtr, surfaceRef: ts)
            tapHubs[ts.id] = hub
            telemetryRegistry.insert(hub)
            // Register the C tap under renderer_state.mutex in Ghostty.
            let hubPtr = Unmanaged.passUnretained(hub).toOpaque()
            ghostty_surface_set_pty_data_callback_with_output_sequence(
                sfcPtr, ptyTapCallbackWithRawOutputSequence, hubPtr
            )
        }

        // Phase P4: prefer the hub ring's replay (raw PTY bytes — ANSI/
        // style preserved) over the plain-text viewport snapshot, but ONLY
        // when the ring is certifiably the surface's *complete* output
        // history (non-empty, never evicted anything to stay under the
        // byte cap). A pane opened hours ago (vim/htop/log tail) easily
        // outlives the 64KB cap; replaying an evicted ring risks starting
        // mid-escape-sequence or mid-frame — worse than the fallback.
        //
        // The replay-vs-fallback decision now happens INSIDE `makeStream`
        // under the hub lock, atomically with continuation registration —
        // closing the old seam where a `broadcast()` between the separate
        // `replaySnapshot()` and registration lock holds was neither in
        // the replay copy nor delivered live. Any producer-side drop from
        // here on is visible downstream anyway: chunks carry tap seqs and
        // the pump forwards discontinuities as `byte_seq` holes.
        //
        // The viewport fallback is computed unconditionally up front: it
        // reads Ghostty's live cell grid on MainActor and must never run
        // under the hub lock (contended by Ghostty's IO reader thread).
        // Cost is one grid read per attach — attaches are user-driven and
        // rare. The read keeps cell styling (see `readPaneAttachSnapshot`),
        // so output from programs that never repaint, such as a server
        // printing logs, arrives in color instead of as bare text.
        // Replay mouse-mode state the viewer missed. Apps that enabled
        // mouse reporting before this attach (Claude Code, vim, htop)
        // sent their DECSET sequences long before the PTY tap existed,
        // so the viewer surface never sees them: mouse_captured stays
        // false on the viewer, scroll events scroll the (empty) local
        // scrollback, and nothing reaches the host pty. Prepending the
        // enable sequences puts the viewer in captured mode so wheel and
        // click events are encoded as SGR mouse reports and flow to the
        // host via relay stdin → Input. Best-effort approximation: the
        // C API only exposes captured yes/no, not the exact tracking
        // mode, so use button-event tracking (1002) + SGR encoding
        // (1006). Attach-only on purpose: a later mode change on the
        // host streams through the tap, and the resize-path snapshot
        // re-send must not overwrite an exact mode (e.g. ?1003h) with
        // this guess. Applies uniformly whether the initial bytes come
        // from the buffer replay or the plain-text fallback.
        let fallback = hub.stableSnapshot(capture: { readPaneAttachSnapshot(sfcPtr) })
        let fallbackSnapshotSeq = fallback.seq
        let fallbackSnapshot = fallback.bytes
        var initialPrefix = peerTerminalPalettePrefix(
            foreground: GhosttyApp.shared.defaultForegroundColor,
            background: GhosttyApp.shared.defaultBackgroundColor
        )
        if ghostty_surface_mouse_captured(sfcPtr) {
            initialPrefix.append(Data("\u{1b}[?1002h\u{1b}[?1006h".utf8))
        }

        guard let (attachID, stream, usedBufferReplay, initialByteCount, replayChunkCount, initialSeq) =
            hub.makeStream(
                fallbackSnapshot: fallbackSnapshot,
                fallbackSnapshotSeq: fallbackSnapshotSeq,
                initialPrefix: initialPrefix,
                resumeFromSeq: resumeFromSeq
            ) else {
                return nil
            }
        #if DEBUG
        dlog("peer.replay.attach mode=\(usedBufferReplay ? "buffer" : "snapshot") bytes=\(initialByteCount) chunks=\(replayChunkCount) resumeFromSeq=\(resumeFromSeq) initialSeq=\(initialSeq)")
        #endif

        // Light up the peer-attached ring on the host pane and bump
        // the per-surface ref count so concurrent attaches all share
        // a single visible ring.
        let isFirstAttach = Self.incrementPeerAttach(for: ts)

        // Phase E-6: optional redraw request on attach. The snapshot above
        // already carries cell styling; what it cannot carry is a TUI's own
        // state (cursor, modes), which a repaint from vim / htop / less
        // restores. Disabled by default because the redraw is visible to
        // the host's local viewer too.
        //
        // The request is SIGWINCH, not Ctrl-L: Codex answers Ctrl-L by
        // erasing its screen and redrawing only the banner and composer,
        // and it runs on the alternate screen where no scrollback can bring
        // the conversation back. SIGWINCH makes the same TUIs repaint
        // without that side effect.
        //
        // Gate on the 0→1 transition: clients 2..N attaching to the
        // same surface get the redraw bytes via the existing PTY tap
        // (broadcast from the first attach's redraw), so signalling on
        // every attach would only multiply the host's local flicker.
        if isFirstAttach && PeerFederationSettings.forceRedrawOnAttach {
            // Defer briefly so the snapshot lands first; the redraw
            // bytes that come back through the PTY tap will then
            // cleanly overwrite it.
            Task { @MainActor [weak ts] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let ptr = ts?.surface else { return }
                if let group = PeerAttachRedraw.signalTarget(
                    foregroundProcessGroup: ghostty_surface_foreground_pid(ptr)
                ) {
                    killpg(group, SIGWINCH)
                }
            }
        }

        // Capture weak reference to TerminalSurface for input/resize closures;
        // the strong ref lives in PtyTapContext for the lifetime of the attach.
        let weakTS = WeakRef(ts)
        // FIX A: capture key at attach time so the detach closure can clean up
        // peerPendingInputTail even if the TerminalSurface is already freed.
        let sfcPtrKey = UInt(bitPattern: sfcPtr)
        let inputPathTracker = PeerInputPathLatencyTracker()
        let inputPathEnabled = PeerFederationSettings.inputPathTelemetryEnabled
        inputPathTracker.refresh(enabled: inputPathEnabled)
        hub.setInputPathTelemetry(enabled: inputPathEnabled)

        let inputStallGate = RelayStallLogGateBox()
        let input: @Sendable (Data) async -> Void = { [weakTS] bytes in
            let arrivedAt = DispatchTime.now().uptimeNanoseconds
            inputPathTracker.recordReceived(at: arrivedAt)
            let wrote = await MainActor.run { () -> Bool in
                guard let terminalSurface = weakTS.value,
                      let ptr = terminalSurface.surface else { return false }
                // Somebody is typing in the viewer, so the viewer's size wins
                // the arbitration from here — see `resolvePixelSize`. Without
                // this the viewer can never grow past the host pane's width.
                terminalSurface.noteRemoteInput(viewerKey: attachID)
                // Track a weak surface ref so a deferred lone-Escape tail can be
                // flushed later without capturing the raw (non-Sendable) pointer.
                peerSurfaceRefForKey[UInt(bitPattern: ptr)] = weakTS
                inputPathTracker.recordInjected(
                    afterRawBoundary: hub.rawOutputBoundary(),
                    at: DispatchTime.now().uptimeNanoseconds
                )
                sendPeerInputBytes(ptr, bytes: bytes)
                return true
            }
            // Arrival → PTY-write latency on the HOST side. A viewer whose
            // keys "hang" cannot tell whether they never got here or got here
            // and waited on a busy main thread; this episode record — the
            // only production trace of host-side injection — is what tells
            // those apart when read against the viewer's own stall lines.
            // A drop for an already-freed surface is not an injection and
            // must not be timed as one.
            guard wrote else { return }
            let injectedAt = DispatchTime.now().uptimeNanoseconds
            let record = inputStallGate.recordEpisode(
                durationNanos: injectedAt &- arrivedAt, now: injectedAt
            )
            if record.shouldLog {
                RemoteWorkLog.infoOffMain(
                    "Peer input injection stalled — \((injectedAt &- arrivedAt) / 1_000_000)ms from arrival to PTY write (\(record.episodeCount) stalls, \(record.stalledNanosTotal / 1_000_000)ms total); the host main thread was busy"
                )
            }
        }

        let detach: @Sendable () async -> Void = { [provider = WeakRef(self), weakTS, hub, sfcPtrKey] in
            await MainActor.run {
                let hubEmpty = hub.finish(attachID: attachID)
                if let ts = weakTS.value {
                    GhosttyPaneSurfaceProvider.decrementPeerAttach(for: ts)
                    // This view's size stops counting now, not when the last
                    // view leaves: the views still attached decide the grid
                    // from here, and with none left the local pane takes its
                    // own size back.
                    ts.clearRemoteViewerPixelSize(viewerKey: attachID)
                    if hubEmpty {
                        if let ptr = ts.surface {
                            ghostty_surface_clear_pty_data_callback_with_output_sequence(ptr)
                        }
                        provider.value?.tapHubs.removeValue(forKey: ts.id)
                        provider.value?.telemetryRegistry.remove(ts.id)
                    }
                }
                // FIX A: release pending escape-sequence tail on last client detach
                // to prevent stale bytes prepending to a future session at the same
                // surface pointer address (OS pointer reuse after surface free).
                if hubEmpty {
                    clearPeerPendingInputTail(surfaceKey: sfcPtrKey)
                }
            }
        }

        let meta: PeerWorkspaceMeta? = nil

        return PeerSurfaceAttachment(
            byteStream: stream,
            input: input,
            resize: { [weakTS, hub] request in
                let cols = request.cols
                let rows = request.rows
                await MainActor.run {
                    guard let terminalSurface = weakTS.value,
                          let ptr = terminalSurface.surface else { return }
                    // ghostty_surface_set_size takes the full surface pixel
                    // dimensions, including the pixels outside the terminal
                    // grid. Preserve those live insets when converting the
                    // viewer's logical cols×rows request. Passing only
                    // cols×cell_width and rows×cell_height makes Ghostty
                    // subtract its padding from an already grid-only size,
                    // shrinking (for example) 40×12 to 39×11.
                    let curSz = ghostty_surface_size(ptr)
                    guard curSz.cell_width_px > 0, curSz.cell_height_px > 0 else { return }
                    let safeCols = min(cols, 1000)
                    let safeRows = min(rows, 1000)
                    let (currentGridWidth, currentGridWidthOverflow) =
                        UInt32(curSz.columns).multipliedReportingOverflow(
                            by: UInt32(curSz.cell_width_px))
                    let (currentGridHeight, currentGridHeightOverflow) =
                        UInt32(curSz.rows).multipliedReportingOverflow(
                            by: UInt32(curSz.cell_height_px))
                    guard !currentGridWidthOverflow, !currentGridHeightOverflow,
                          curSz.width_px >= currentGridWidth,
                          curSz.height_px >= currentGridHeight else { return }
                    let horizontalInsets = curSz.width_px - currentGridWidth
                    let verticalInsets = curSz.height_px - currentGridHeight
                    let (gridWidth, gridWidthOverflow) = safeCols.multipliedReportingOverflow(
                        by: UInt32(curSz.cell_width_px))
                    let (gridHeight, gridHeightOverflow) = safeRows.multipliedReportingOverflow(
                        by: UInt32(curSz.cell_height_px))
                    guard !gridWidthOverflow, !gridHeightOverflow else { return }
                    let (w, wOverflow) = gridWidth.addingReportingOverflow(horizontalInsets)
                    let (h, hOverflow) = gridHeight.addingReportingOverflow(verticalInsets)
                    guard !wOverflow, !hOverflow else { return }

                    // The host pane and each remote viewer are two windows onto
                    // one PTY, and a PTY has one size. The viewer's real size
                    // only reaches us here (the attach `clientCols/clientRows`
                    // carry the host-echoed size, not the viewer's). Until it
                    // lands, the viewer renders host-sized PTY bytes into a
                    // differently-sized grid, so absolute-cursor TUIs (Claude
                    // Code, vim, htop) paint spinners/status lines on top of
                    // body text and the screen looks garbled/duplicated.
                    //
                    // `applyRemoteViewerPixelSize` owns the arbitration — while
                    // the local pane is on screen the smaller of the two wins,
                    // otherwise the viewer does — and keeps the local pane's own
                    // size cache honest. Setting the size here directly is what
                    // let the two paths overwrite each other unseen: the local
                    // side went on comparing against a value the surface no
                    // longer had, so it never noticed it had been resized, and
                    // the shell kept wrapping to a width the viewer wasn't
                    // drawing.
                    //
                    // On a real change, wipe the viewer's now-stale grid so the
                    // SIGWINCH-driven repaint lands clean at the new size. The
                    // clear is yielded before the repaint bytes (which arrive
                    // via the PTY tap), so the viewer sees: clear → full
                    // repaint. Skipped on a no-op resize so plain shells don't
                    // lose their view.
                    let columnsBeforeResize = curSz.columns
                    let sizeChanged = terminalSurface.applyRemoteViewerPixelSize(
                        viewerKey: attachID,
                        width: w, height: h, claimsAttention: request.claimsAuthority,
                        viewerName: request.viewerName, viewerID: request.viewerPeerID,
                        prefersSmallestGrid: request.prefersSmallestGrid
                    )
                    if sizeChanged {
                        // ESC[2J (erase screen) + ESC[H (cursor home).
                        hub.broadcast(Data([0x1B, 0x5B, 0x32, 0x4A, 0x1B, 0x5B, 0x48]))
                        // Then re-send the host screen at the new size. The bare
                        // clear above (added in v0.139.0 to stop garbled
                        // absolute-cursor TUI output) assumed a SIGWINCH-driven
                        // repaint would refill the grid, but plain shells
                        // (bash/zsh at a prompt) do NOT repaint on SIGWINCH,
                        // so the viewer stayed blank after every real resize.
                        // The snapshot restores content for plain shells and
                        // keeps its colors; TUIs additionally repaint via the
                        // PTY tap, overwriting it.
                        // The viewer's real size arrives here after attach, so
                        // this runs on every connection.
                        let widthChanged = ghostty_surface_size(ptr).columns != columnsBeforeResize
                        if let snap = readPaneResizeSnapshot(ptr, widthChanged: widthChanged) {
                            hub.broadcast(snap)
                        }
                    }
                }
            },
            workspaceMeta: meta,
            initialByteSeq: initialSeq,
            resync: { [weak hub, weakTS, sfcPtrKey] in
                guard let hub else { return nil }
                // Same surface as at attach, by address: a surface recreated on the same
                // TerminalSurface has its own output-sequence space.
                return await hub.atomicResyncSnapshot(liveSurface: {
                    guard let ptr = weakTS.value?.surface,
                          UInt(bitPattern: ptr) == sfcPtrKey else { return nil }
                    return ptr
                })
            },
            scrollback: { [weakTS, sfcPtrKey] offsetRows in
                await MainActor.run { () -> PeerSurfaceScrollback? in
                    guard let ptr = weakTS.value?.surface,
                          UInt(bitPattern: ptr) == sfcPtrKey else { return nil }
                    return readPaneScrollbackWindow(ptr, offsetRows: offsetRows)
                }
            },
            observeInputPathRawCallback: { boundary, timestamp in
                inputPathTracker.observeRawCallback(boundary: boundary, at: timestamp)
            },
            observeInputPathDelivery: { boundary, timestamp in
                inputPathTracker.observeDelivery(boundary: boundary, at: timestamp)
            },
            invalidateInputPath: {
                inputPathTracker.invalidate()
            },
            inputPathTelemetry: { [weak hub] in
                // The telemetry tick is the refresh point: it already runs
                // per attached surface every couple of seconds, and it is
                // the only place off the hot path that both the tracker and
                // the hub can be reached.
                let enabled = PeerFederationSettings.inputPathTelemetryEnabled
                hub?.setInputPathTelemetry(enabled: enabled)
                inputPathTracker.refresh(enabled: enabled)
                return inputPathTracker.snapshot()
            },
            exitStatus: { [hub] in hub.exitStatus() },
            detach: detach
        )
    }

    // MARK: - Workspace control dispatch

    private func applyWorkspaceControl(_ control: Termmesh_Peer_V1_WorkspaceControl) {
        switch control.kind {
        case .movePane(let req):
            guard let source = uuidFromSurfaceID(req.surfaceID),
                  let target = uuidFromSurfaceID(req.targetSurfaceID),
                  let orientation = SplitOrientation(rawValue: req.orientation),
                  let workspace = workspaceContaining(panelUUID: source) else { return }
            _ = workspace.movePeerPane(source: source, target: target, orientation: orientation, first: req.insertFirst)
        case .splitPane(let req):
            performSplit(paneIDBytes: req.paneID, orientationString: req.orientation)
        case .closePane(let req):
            performClose(paneIDBytes: req.paneID)
        case .focusPane(let req):
            performFocus(paneIDBytes: req.paneID)
        case .setDivider(let req):
            performSetDivider(splitIDBytes: req.splitID, ratio: req.ratio)
        case .newTab(let req):
            performNewTab(paneIDBytes: req.paneID, workspaceIDBytes: req.workspaceID)
        case .activateTab(let req):
            performActivateTab(paneIDBytes: req.paneID, surfaceIDBytes: req.surfaceID)
        case .none:
            break
        }
    }

    /// Phase E-4: switch the active tab inside the bonsplit pane that
    /// hosts `paneIDBytes` to the tab whose surface is
    /// `surfaceIDBytes`. Both arguments are surface_ids; the pane id
    /// is the *current* active surface used as a locator.
    private func performActivateTab(paneIDBytes: Data, surfaceIDBytes: Data) {
        guard let currentSurfaceUUID = uuidFromSurfaceID(paneIDBytes),
              let workspace = workspaceContaining(panelUUID: currentSurfaceUUID),
              let targetSurfaceUUID = uuidFromSurfaceID(surfaceIDBytes),
              let currentTabID = workspace.surfaceIdFromPanelId(currentSurfaceUUID),
              let targetTabID = workspace.surfaceIdFromPanelId(targetSurfaceUUID)
        else { return }
        let targetPaneId = workspace.bonsplitController.allPaneIds.first { paneId in
            workspace.bonsplitController.tabs(inPane: paneId).contains { $0.id == currentTabID }
        }
        guard let targetPaneId,
              workspace.bonsplitController.tabs(inPane: targetPaneId).contains(where: { $0.id == targetTabID })
        else { return }
        workspace.bonsplitController.selectTab(targetTabID)
    }

    /// What a `NewTabRequest` should do, given what its two locators resolve to.
    ///
    /// Split out from `performNewTab` because the bug was in the decision, not
    /// in the doing: `workspace_id` was never consulted, so the empty-workspace
    /// case — the one the field exists for — fell out of the guard and did
    /// nothing at all.
    enum NewTabTarget: Equatable {
        /// `pane_id` named a live pane; open the tab beside it.
        case besidePane
        /// `pane_id` could not be resolved and `workspace_id` names a workspace
        /// with no surfaces yet. This is the seed the leader placement waits on.
        case seedWorkspace
        /// Neither locator is usable, or the workspace already has surfaces —
        /// in which case an unresolvable pane id is a stale locator rather than
        /// a request to add another tab.
        case ignore
    }

    /// `nonisolated` because it decides from four booleans and touches nothing
    /// — the resolving that does needs the main actor stays in `performNewTab`.
    nonisolated static func newTabTarget(
        paneResolved: Bool,
        hasWorkspaceID: Bool,
        workspaceFound: Bool,
        workspaceHasPanels: Bool
    ) -> NewTabTarget {
        if paneResolved { return .besidePane }
        guard hasWorkspaceID, workspaceFound, !workspaceHasPanels else { return .ignore }
        return .seedWorkspace
    }

    /// Open a terminal tab, either beside a pane or in an empty workspace.
    ///
    /// `pane_id` names a pane to open next to, which is the ordinary case. It
    /// is empty when the workspace was just created and has no pane to name yet
    /// — `NewTabRequest.workspace_id` is the proto's answer to exactly that, and
    /// the Rust host has always honoured it.
    ///
    /// This one used to read `pane_id` alone: the empty id failed the guard and
    /// the request returned having done nothing. A project whose leader is
    /// placed on a Mac peer got a fresh workspace and then waited fifteen polls
    /// for a pane that nobody was going to open, which surfaced as "could not
    /// prepare the project workspace" and no leader. Linux peers were unaffected
    /// because the daemon reads both fields.
    private func performNewTab(paneIDBytes: Data, workspaceIDBytes: Data = Data()) {
        // Resolve both locators first, then let `newTabTarget` decide.
        var besidePane: (workspace: Workspace, pane: PaneID)?
        if let panelUUID = uuidFromSurfaceID(paneIDBytes),
           let workspace = workspaceContaining(panelUUID: panelUUID),
           let tabID = workspace.surfaceIdFromPanelId(panelUUID),
           let targetPaneId = workspace.bonsplitController.allPaneIds.first(where: { paneId in
               workspace.bonsplitController.tabs(inPane: paneId).contains { $0.id == tabID }
           }) {
            besidePane = (workspace, targetPaneId)
        }

        // A workspace made by `createWorkspace` has its root pane already; what
        // it has none of is surfaces — which is also why it reports no panes to
        // a peer listing them, since `peerPaneSummaries` walks surfaces.
        // Keep the owning tab manager, not just the workspace: seeding a pane
        // into it also needs the mount that only its own window can grant.
        let named: (workspace: Workspace, tabManager: TabManager)? =
            uuidFromSurfaceID(workspaceIDBytes).flatMap { uuid in
                for ctx in allWindowContexts() {
                    if let workspace = ctx.tabManager.tabs.first(where: { $0.id == uuid }) {
                        return (workspace, ctx.tabManager)
                    }
                }
                return nil
            }
        let namedWorkspace: Workspace? = named?.workspace

        let target = Self.newTabTarget(
            paneResolved: besidePane != nil,
            hasWorkspaceID: !workspaceIDBytes.isEmpty,
            workspaceFound: namedWorkspace != nil,
            workspaceHasPanels: !(namedWorkspace?.panels.isEmpty ?? true)
        )

        switch target {
        case .besidePane:
            guard let besidePane else { return }
            _ = DaemonOwnedPanes.terminalTab(in: besidePane.workspace, pane: besidePane.pane, focus: true)
        case .seedWorkspace:
            guard let named,
                  let seedPane = named.workspace.bonsplitController.focusedPaneId
                      ?? named.workspace.bonsplitController.allPaneIds.first
            else { return }
            _ = DaemonOwnedPanes.terminalTab(in: named.workspace, pane: seedPane, focus: true)
            // A seeded pane is in the same position as a created workspace's
            // root pane: the model exists, the surface does not, and only a
            // mount makes one. Ask for the mount here too, or the caller waits
            // out its poll budget on a pane that will never be reported.
            pinWorkspaceUntilReportable(
                named.workspace,
                on: named.tabManager,
                reason: "newTab.seed"
            )
        case .ignore:
            return
        }
    }

    private func performSetDivider(splitIDBytes: Data, ratio: Double) {
        guard let splitUUID = uuidFromSurfaceID(splitIDBytes) else { return }
        let clamped = CGFloat(max(0.05, min(0.95, ratio)))
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs {
                if workspace.bonsplitController.findSplit(splitUUID) {
                    workspace.bonsplitController.setDividerPosition(
                        clamped,
                        forSplit: splitUUID,
                        fromExternal: false
                    )
                    return
                }
            }
        }
    }

    private func performFocus(paneIDBytes: Data) {
        // A peer client's local focus must not steal keyboard focus on
        // the host app. Split/close/new-tab requests carry their target
        // surface id explicitly, so host-side focus is not needed for
        // correctness.
        _ = paneIDBytes
    }

    /// Split a pane for a peer, and say so when it cannot.
    ///
    /// The request is fire-and-forget, so a refusal here reaches the caller
    /// only as silence: it asks, waits for a new surface that never appears,
    /// and reports `could not create a fresh leader surface` ten seconds later
    /// with nothing to act on. That happened on a host whose surface list
    /// still advertised a pane no workspace held any more — the caller picked
    /// it, this returned at the second `guard`, and neither side recorded why.
    ///
    /// Both logs, because the two readers are different machines: `dlog` for a
    /// DEBUG host being driven from a test, `RemoteWorkLog` for the release
    /// build a person is actually running when their peer goes quiet.
    private func performSplit(paneIDBytes: Data, orientationString: String) {
        guard let panelUUID = uuidFromSurfaceID(paneIDBytes) else {
            reportSplitRefusal(reason: "unreadable surface id", surface: nil)
            return
        }
        guard let (workspace, tabManager) = contextContaining(panelUUID: panelUUID) else {
            // The surface was listed but belongs to no open workspace — the
            // roster and the windows disagree.
            reportSplitRefusal(reason: "no workspace holds this pane", surface: panelUUID)
            return
        }
        let orientation: SplitOrientation = (orientationString == "vertical") ? .vertical : .horizontal
        guard let created = DaemonOwnedPanes.terminalSplit(in: workspace, from: panelUUID, orientation: orientation) else {
            reportSplitRefusal(reason: "the workspace refused the split", surface: panelUUID)
            return
        }
        // Keep the workspace mounted until the pane the peer is waiting for
        // exists. Without this a split into an unselected workspace produces a
        // panel that never realizes, and the caller polls a list it will never
        // enter — see `pinWorkspaceUntilPanelRealized`.
        pinWorkspaceUntilPanelRealized(
            workspace, panelID: created.id, on: tabManager, reason: "splitPane"
        )
    }

    /// `workspaceContaining` plus the manager that owns it — the pin lives on
    /// the TabManager, so the split path needs both.
    private func contextContaining(panelUUID: UUID) -> (Workspace, TabManager)? {
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs where workspace.panels[panelUUID] != nil {
                return (workspace, ctx.tabManager)
            }
        }
        return nil
    }

    private func reportSplitRefusal(reason: String, surface: UUID?) {
        let id = surface.map { String($0.uuidString.prefix(8)) } ?? "unknown"
        #if DEBUG
        dlog("peer.host.splitPane rejected reason=\(reason) surface=\(id)")
        #endif
        RemoteWorkLog.info("A peer asked to split \(id) and this host could not: \(reason)")
    }

    private func performClose(paneIDBytes: Data) {
        let marker = paneIDBytes.prefix(4).map { String(format: "%02x", $0) }.joined()
        let result = performTerminate(surfaceIDBytes: paneIDBytes)
        RemoteWorkLog.info("An attached peer closed pane surface \(marker): \(result)")
    }

    private func performTerminate(
        surfaceIDBytes: Data
    ) -> Termmesh_Peer_V1_TerminateSurfaceResult {
        guard let panelUUID = uuidFromSurfaceID(surfaceIDBytes),
              let workspace = workspaceContaining(panelUUID: panelUUID),
              workspace.panels[panelUUID] != nil
        else { return .notFound }
        // `bonsplitController.closeTab` only updates the split tree. It skips
        // Workspace's panel teardown, leaving the Ghostty surface and its PTY
        // child alive after the peer roster says the pane is gone.
        return workspace.closePanel(panelUUID, force: true) ? .terminated : .failed
    }

    /// Create in the window the host already considers current, but do not
    /// select or raise it. Peer lifecycle commands mutate the roster; they do
    /// not carry focus intent.
    private func performCreateWorkspace(title: String) -> Data? {
        guard let tabManager = AppDelegate.shared?
            .preferredMainWindowContextForServiceWorkspace()?
            .tabManager
        else {
            #if DEBUG
            dlog("peer.host.createWorkspace rejected reason=no_window")
            #endif
            return nil
        }
        let workspace = tabManager.addUserWorkspace(select: false)
        workspace.setCustomTitle(title)
        // Created but not selected, so nothing mounts it, so its root pane
        // never gets a surface and the caller sees an empty workspace forever.
        // The pin closes that gap without granting the focus this command
        // deliberately withholds.
        pinWorkspaceUntilReportable(workspace, on: tabManager, reason: "createWorkspace")
        #if DEBUG
        dlog("peer.host.createWorkspace id=\(workspace.id.uuidString.prefix(8)) title=\(title)")
        #endif
        return withUnsafeBytes(of: workspace.id.uuid) { Data($0) }
    }

    /// How long a realization pin may hold a workspace in the mounted set.
    ///
    /// Generous next to the caller's own budget (fifteen polls, ~3s) because
    /// the pin outliving one caller's patience is harmless, while releasing
    /// early strands the workspace unrealized. It is bounded at all because a
    /// pin that never resolves would keep an invisible workspace mounted for
    /// the rest of the session, paying SwiftUI update cost for nothing.
    static let surfaceRealizationPinTimeout: TimeInterval = 10

    /// Interval between checks of the pin's exit condition.
    static let surfaceRealizationPollInterval: Duration = .milliseconds(100)

    /// Mount `workspace` off-screen until ONE PARTICULAR panel has a surface.
    ///
    /// `pinWorkspaceUntilReportable` asks "does this workspace have any
    /// reportable pane", which a split's source pane already answers yes to —
    /// so the pane the caller is waiting for gets no protection at all, and
    /// the existing pin (if any) drops the moment the first pane realizes.
    ///
    /// That gap is the whole failure: `maxMountedWorkspaces` is 2, so an
    /// unselected workspace can be unmounted as soon as its pin goes, an
    /// unmounted pane never gets a `ghostty_surface_t`
    /// (`requestBackgroundSurfaceStartIfNeeded` requires `view.window != nil`),
    /// and `collectSurfaces` skips panes without one. The peer that asked for
    /// the split then polls a list the new pane will never appear in and times
    /// out with nothing to name. It is timing-dependent — a split that lands
    /// while the earlier pin is still held succeeds — which is why it looked
    /// intermittent and refused to reproduce.
    private func pinWorkspaceUntilPanelRealized(
        _ workspace: Workspace,
        panelID: UUID,
        on tabManager: TabManager,
        reason: String
    ) {
        guard !Self.panelHasSurface(workspace, panelID) else { return }
        // Same single-waiter rule as the reportable pin: two waiters would race
        // to unpin and the loser would pull the mount out from under the other.
        guard !tabManager.surfaceRealizationPins.contains(workspace.id) else { return }

        tabManager.pinWorkspaceForSurfaceRealization(workspace.id)
        let workspaceID = workspace.id
        let deadline = Date().addingTimeInterval(Self.surfaceRealizationPinTimeout)
        Task { @MainActor [weak tabManager, weak workspace] in
            defer { tabManager?.unpinWorkspaceForSurfaceRealization(workspaceID) }
            while Date() < deadline {
                try? await Task.sleep(for: Self.surfaceRealizationPollInterval)
                guard let tabManager, let workspace else { return }
                guard tabManager.tabs.contains(where: { $0.id == workspaceID }) else { return }
                if Self.panelHasSurface(workspace, panelID) { return }
            }
            RemoteWorkLog.info(
                "Pane \(panelID.uuidString.prefix(8)) (\(reason)) never opened a terminal after "
                    + "\(Int(Self.surfaceRealizationPinTimeout))s — the machine that asked for the "
                    + "split will not find it"
            )
        }
    }

    /// The exit condition above: this exact panel owns a live ghostty surface,
    /// which is also what `collectSurfaces` requires before it will report it.
    private static func panelHasSurface(_ workspace: Workspace, _ panelID: UUID) -> Bool {
        guard let terminal = workspace.panels[panelID] as? TerminalPanel else { return false }
        return terminal.surface.surface != nil
    }

    /// Mount `workspace` off-screen until it has a pane the peer protocol will
    /// report, then release it.
    ///
    /// Surfaces outlive the mount — only `panel.close()` frees one — so this
    /// buys realization once and then gets out of the way.
    private func pinWorkspaceUntilReportable(
        _ workspace: Workspace,
        on tabManager: TabManager,
        reason: String
    ) {
        // Already reportable: the pane the caller wants is there, and pinning
        // would only schedule an unmount for later.
        guard !tabManager.workspaceHasReportablePane(workspace.id) else { return }
        // A second request for the same workspace must not start a second
        // waiter — both would race to unpin, and the loser would drop the pin
        // out from under a workspace the first one is still waiting on.
        guard !tabManager.surfaceRealizationPins.contains(workspace.id) else { return }

        tabManager.pinWorkspaceForSurfaceRealization(workspace.id)
        let workspaceID = workspace.id
        let deadline = Date().addingTimeInterval(Self.surfaceRealizationPinTimeout)
        Task { @MainActor [weak tabManager] in
            defer { tabManager?.unpinWorkspaceForSurfaceRealization(workspaceID) }
            while Date() < deadline {
                try? await Task.sleep(for: Self.surfaceRealizationPollInterval)
                guard let tabManager else { return }
                guard tabManager.tabs.contains(where: { $0.id == workspaceID }) else { return }
                if tabManager.workspaceHasReportablePane(workspaceID) { return }
            }
            // Reaching here means a mounted workspace still produced no
            // reportable pane. The machine that asked is about to report
            // "could not prepare the project workspace" with no idea why, and
            // this is the only place that knows.
            RemoteWorkLog.info(
                "Workspace \(workspaceID.uuidString.prefix(8)) (\(reason)) never opened a terminal "
                    + "after \(Int(Self.surfaceRealizationPinTimeout))s — the machine that asked "
                    + "for it will see an empty workspace"
            )
        }
    }

    /// Rename an existing workspace's display name in place; its id
    /// never changes. Returns `false` (no-op) for an empty/unknown
    /// `workspaceIDBytes` — mirrors the Rust host's
    /// `PeerHost::rename_workspace` contract (`connection.rs`'s
    /// `RenameWorkspaceRequest` handler) of never guessing "the
    /// current" or "the default" workspace. Delegates the actual
    /// title update to `Workspace.setCustomTitle(_:)` — the same
    /// entry point the tab-bar's inline rename UI uses — so a
    /// whitespace-only/empty title clears back to the process title
    /// exactly like a host-local rename would, instead of hand-rolling
    /// a second, slightly different empty-title rule here.
    private func performRenameWorkspace(workspaceIDBytes: Data, title: String) -> Bool {
        guard !workspaceIDBytes.isEmpty,
              let target = uuidFromSurfaceID(workspaceIDBytes),
              let (_, workspace) = workspaceForID(target)
        else {
            #if DEBUG
            dlog("peer.host.renameWorkspace ignored id=\(workspaceIDBytes.map { String(format: "%02x", $0) }.joined().prefix(8)) reason=unknown_or_empty")
            #endif
            return false
        }
        workspace.setCustomTitle(title)
        #if DEBUG
        dlog("peer.host.renameWorkspace id=\(target.uuidString.prefix(8)) title=\(title)")
        #endif
        return true
    }

    /// Delete an existing workspace: tears down every pane inside it
    /// via `TabManager.closeWorkspace` and drops it from that window's
    /// roster. Returns `false` (no-op) for an empty/unknown
    /// `workspaceIDBytes` — same "never delete all/current" contract as
    /// `performRenameWorkspace` and the Rust host's
    /// `PeerHost::remove_workspace`.
    ///
    /// Unlike the Rust daemon host (a single flat workspace collection
    /// that refuses to remove its LAST entry — `RemoveWorkspaceError
    /// .LastWorkspace` — because un-namespaced control always needs a
    /// home), term-mesh.app is multi-window: `TabManager.closeWorkspace`
    /// already guarantees each *window* keeps at least one tab by
    /// replacing the closed one with a fresh blank workspace when it
    /// was the window's last tab. That self-heal is the Mac-side
    /// equivalent of the Rust refusal — it never leaves a window with
    /// zero workspaces — so no separate last-workspace guard is needed
    /// here.
    ///
    /// The caller (`PeerServerSession.dispatch`) does not itself
    /// broadcast `WorkspaceRemoved` — `TabManager.closeWorkspace` posts
    /// `.peerWorkspaceDidClose`, which `PeerHostCoordinator` observes
    /// and forwards to `PeerServer.broadcastWorkspaceRemoved`, so a
    /// host-local close (Cmd+W, sidebar) broadcasts through the exact
    /// same path as a peer-initiated `DeleteWorkspaceRequest`.
    private func performDeleteWorkspace(workspaceIDBytes: Data) -> Bool {
        guard !workspaceIDBytes.isEmpty,
              let target = uuidFromSurfaceID(workspaceIDBytes),
              let (tabManager, workspace) = workspaceForID(target)
        else {
            #if DEBUG
            dlog("peer.host.deleteWorkspace ignored id=\(workspaceIDBytes.map { String(format: "%02x", $0) }.joined().prefix(8)) reason=unknown_or_empty")
            #endif
            return false
        }
        #if DEBUG
        dlog("peer.host.deleteWorkspace id=\(target.uuidString.prefix(8)) paneCount=\(workspace.panels.count)")
        #endif
        tabManager.closeWorkspace(workspace)
        return true
    }

    /// Find the live `Workspace` (across every host window) whose id
    /// matches `target`, plus the `TabManager` that owns it. Shared
    /// lookup for rename/delete — both address a workspace by its wire
    /// `workspace_id`, not by a pane inside it (contrast
    /// `workspaceContaining(panelUUID:)` below).
    private func workspaceForID(_ target: UUID) -> (tabManager: TabManager, workspace: Workspace)? {
        for ctx in allWindowContexts() {
            if let workspace = ctx.tabManager.tabs.first(where: { $0.id == target }) {
                return (ctx.tabManager, workspace)
            }
        }
        return nil
    }

    private func uuidFromSurfaceID(_ data: Data) -> UUID? {
        guard data.count == 16 else { return nil }
        let bytes = [UInt8](data)
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private func workspaceContaining(panelUUID: UUID) -> Workspace? {
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs {
                if workspace.panels[panelUUID] != nil {
                    return workspace
                }
            }
        }
        return nil
    }

    // MARK: - Peer attach indicator

    /// Per-surface attach counter. Lives on the @MainActor-isolated
    /// type so reads/writes serialize with the rest of provider state.
    private static var peerAttachCounts: [UUID: Int] = [:]

    /// Bump the attach counter and update the teal ring + count
    /// badge. Returns `true` when this attach transitioned the surface
    /// from 0 → 1 — i.e. it's the first peer attaching, used by the
    /// caller to decide whether to inject Ctrl-L for TUI redraw.
    @discardableResult
    static func incrementPeerAttach(for ts: TerminalSurface) -> Bool {
        let prev = peerAttachCounts[ts.id] ?? 0
        let next = prev + 1
        peerAttachCounts[ts.id] = next
        ts.hostedView.setPeerRing(visible: true, count: next)
        return prev == 0
    }

    static func decrementPeerAttach(for ts: TerminalSurface) {
        let prev = peerAttachCounts[ts.id] ?? 0
        let next = max(0, prev - 1)
        if next == 0 {
            peerAttachCounts.removeValue(forKey: ts.id)
            ts.hostedView.setPeerRing(visible: false, count: 0)
        } else {
            peerAttachCounts[ts.id] = next
            ts.hostedView.setPeerRing(visible: true, count: next)
        }
    }

    // MARK: - Private helpers

    /// All live main-window contexts, in a deterministic order.
    ///
    /// `AppDelegate.mainWindowContexts` is an unordered dictionary, so it is
    /// sorted by `windowId` to keep the workspace roster the host advertises
    /// to peers stable across repeated `listWorkspaces` fetches (a churning
    /// order would reshuffle the client's picker/sidebar on every refresh).
    /// Each entry carries the owning window's id + title so a workspace can
    /// be tagged with the window it belongs to — the host may have several
    /// top-level windows open, each with its own `TabManager`, and a peer
    /// client should see ALL of them, not just the active one.
    private func allWindowContexts()
        -> [(windowId: UUID, windowTitle: String, tabManager: TabManager)] {
        guard let appDelegate = AppDelegate.shared else { return [] }
        return appDelegate.mainWindowContexts.values
            .sorted { $0.windowId.uuidString < $1.windowId.uuidString }
            .map { ctx in (ctx.windowId, windowLabel(for: ctx), ctx.tabManager) }
    }

    /// Best-effort human label for a host window, used by the client to head
    /// the window's section in the workspace picker/sidebar. Derived from the
    /// window's *selected* workspace title rather than `NSWindow.title`,
    /// because the title bar is only kept in sync for the key window — a
    /// background window's `.title` is often empty or stale. Falls back to the
    /// live title, then to "" so the client renders a short window-id suffix.
    /// Snapshot semantics match the other workspace fields: refreshed on each
    /// `listWorkspaces`/layout-change push, not on bare title edits.
    private func windowLabel(for ctx: AppDelegate.MainWindowContext) -> String {
        let mgr = ctx.tabManager
        if let selID = mgr.selectedTabId,
           let ws = mgr.tabs.first(where: { $0.id == selID }) {
            let title = (ws.customTitle ?? ws.title)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return title }
        }
        return (ctx.window?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Wake up any pane whose `ghostty_surface_t` hasn't been created
    /// yet (newly opened splits, background tabs). Non-blocking — caller
    /// polls `allSurfacesReady` to know when init has settled.
    private func kickLazySurfaceStarts() {
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs {
                for (_, panel) in workspace.panels {
                    guard let terminal = panel as? TerminalPanel,
                          !terminal.isRemoteOrigin else { continue }
                    let ts = terminal.surface
                    if ts.surface == nil {
                        ts.requestBackgroundSurfaceStartIfNeeded()
                    }
                }
            }
        }
    }

    /// True when every terminal pane has a non-nil `ghostty_surface_t`.
    private func allSurfacesReady() -> Bool {
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs {
                for (_, panel) in workspace.panels {
                    guard let terminal = panel as? TerminalPanel,
                          !terminal.isRemoteOrigin else { continue }
                    if terminal.surface.surface == nil { return false }
                }
            }
        }
        return true
    }

    private func collectWorkspaces() -> [Termmesh_Peer_V1_Workspace] {
        var result: [Termmesh_Peer_V1_Workspace] = []
        let sessionOwnerAdvertised = !TermMeshDaemon.shared.advertisedSessionHostSocket.isEmpty
        for ctx in allWindowContexts() {
            let windowIDBytes = withUnsafeBytes(of: ctx.windowId.uuid) { Data($0) }
            for workspace in ctx.tabManager.tabs {
                let tree = workspace.bonsplitController.treeSnapshot()
                guard let layout = translateBonsplitNode(
                    tree, workspace: workspace, sessionOwnerAdvertised: sessionOwnerAdvertised
                ) else {
                    continue
                }
                var ws = Termmesh_Peer_V1_Workspace()
                ws.workspaceID = withUnsafeBytes(of: workspace.id.uuid) { Data($0) }
                ws.title = workspace.customTitle ?? workspace.title
                ws.layout = layout
                #if DEBUG
                if let phantom = Self.debugPhantomDaemonPane, phantom.workspaceID == workspace.id {
                    ws.layout = Self.layout(firstListing: phantom, then: layout)
                }
                #endif
                ws.windowID = windowIDBytes
                ws.windowTitle = ctx.windowTitle
                result.append(ws)
            }
        }
        return result
    }

    #if DEBUG
    /// A daemon pane put first in one workspace's layout, naming a surface the
    /// daemon does not have: what a host from before #1421 listed for a pane
    /// whose shell ended with an earlier daemon. Tests only.
    struct PhantomDaemonPane {
        let workspaceID: UUID
        let surfaceID: Data
        let sessionOwnerSurfaceID: Data
    }

    static var debugPhantomDaemonPane: PhantomDaemonPane?

    static func layout(
        firstListing phantom: PhantomDaemonPane,
        then layout: Termmesh_Peer_V1_WorkspaceLayout
    ) -> Termmesh_Peer_V1_WorkspaceLayout {
        var pane = Termmesh_Peer_V1_WorkspacePane()
        pane.surfaceID = phantom.surfaceID
        pane.sessionOwnerSurfaceID = phantom.sessionOwnerSurfaceID
        pane.title = "Terminal"
        pane.cols = 80
        pane.rows = 24
        var leaf = Termmesh_Peer_V1_WorkspaceLayout()
        leaf.pane = pane
        var split = Termmesh_Peer_V1_WorkspaceSplit()
        split.orientation = "horizontal"
        split.dividerPosition = 0.5
        split.splitID = phantom.surfaceID
        split.first = leaf
        split.second = layout
        var result = Termmesh_Peer_V1_WorkspaceLayout()
        result.split = split
        return result
    }
    #endif

    /// The surface id on this Mac's own daemon for a daemon-owned pane, nil
    /// for any other pane. Such a pane renders through a relay like a remote
    /// one, so `isRemoteOrigin` holds for it, but its shell is local: listing
    /// it cannot loop back to another Mac. A client attaches it on the
    /// session-owner daemon (`WorkspacePane.session_owner_surface_id`).
    static func sessionOwnerSurfaceID(of terminal: TerminalPanel, advertised: Bool) -> Data? {
        guard let session = terminal.peerPaneSession else { return nil }
        return sessionOwnerSurfaceID(
            advertised: advertised,
            daemonOwned: terminal.daemonOwnedSurfaceSpec != nil,
            localSessionHost: Workspace.isLocalSessionHost(session.originSpec),
            daemonNoLongerOffersSurface: session.relaySession.hostNoLongerOffersSurface,
            surfaceID: session.originSurface.surfaceID
        )
    }

    /// Without an advertised session-owner socket no client can reach the
    /// daemon, so the pane stays out of the roster as before.
    ///
    /// A surface the daemon no longer has (its shell ended with a previous
    /// daemon process) stays out too. After the 2026-12-18 daemon exit the
    /// host kept listing three such surfaces; a viewer mirroring the
    /// workspace retried them every second, the daemon refused each attach
    /// ("surface not found"), and the mirror stayed degraded with a split
    /// tree that could not take a divider drag.
    nonisolated static func sessionOwnerSurfaceID(
        advertised: Bool,
        daemonOwned: Bool,
        localSessionHost: Bool,
        daemonNoLongerOffersSurface: Bool,
        surfaceID: Data
    ) -> Data? {
        guard advertised, daemonOwned, localSessionHost,
              !daemonNoLongerOffersSurface, !surfaceID.isEmpty
        else { return nil }
        return surfaceID
    }

    /// Whether `terminal` is listed as a relay leaf: a pane another machine
    /// owns, in a workspace the user built here. A mirror of another Mac's
    /// workspace stays out entirely, as before: listing it would publish that
    /// Mac's whole workspace as one of this Mac's.
    static func listsAsRelayLeaf(
        _ terminal: TerminalPanel,
        in workspace: Workspace,
        sessionOwnerSurfaceID: Data?
    ) -> Bool {
        guard terminal.isRemoteOrigin else { return false }
        let facts = terminal.paneOriginFacts()
        return listsAsRelayLeaf(
            isRemoteOrigin: true,
            hasSessionOwnerSurface: sessionOwnerSurfaceID != nil,
            inPeerMirror: workspace.isPeerMirror,
            ownerIsThisMac: facts?.ownerIsThisMac ?? false
                || terminal.daemonOwnedSurfaceSpec != nil,
            everAttached: facts != nil
        )
    }

    /// A pane this Mac owns itself (its daemon, its own peer server) is not
    /// another machine's and stays out, as it did before relay leaves
    /// existed. So does a pane that never had a live session: this Mac knows
    /// nothing about its owner yet.
    nonisolated static func listsAsRelayLeaf(
        isRemoteOrigin: Bool,
        hasSessionOwnerSurface: Bool,
        inPeerMirror: Bool,
        ownerIsThisMac: Bool,
        everAttached: Bool
    ) -> Bool {
        isRemoteOrigin && !hasSessionOwnerSurface && !inPeerMirror && !ownerIsThisMac && everAttached
    }

    /// A viewer attaches a relay leaf or session-owner pane on its owner,
    /// even before this Mac opens the restored workspace. Only panes whose
    /// bytes the app serves need its local rendering surface.
    @MainActor
    static func layoutGridSize(
        of terminal: TerminalPanel, isRelayLeaf: Bool, sessionOwnerSurfaceID: Data?
    ) -> (cols: UInt32, rows: UInt32)? {
        if let pointer = terminal.surface.surface {
            let size = ghostty_surface_size(pointer)
            let grid = (cols: UInt32(size.columns), rows: UInt32(size.rows))
            terminal.lastLayoutGridSize = grid
            return grid
        }
        guard isRelayLeaf || sessionOwnerSurfaceID != nil else { return nil }
        return terminal.lastLayoutGridSize ?? (cols: 0, rows: 0)
    }

    /// Whether a viewer may attach this pane's bytes here. Never for a relay
    /// pane, even one listed with an origin: re-exporting relayed bytes is
    /// what would let A attach B's view of A, and the origin exists so a
    /// viewer goes to the owner instead.
    nonisolated static func servesBytes(isRemoteOrigin: Bool) -> Bool {
        !isRemoteOrigin
    }

    /// Whether a pane is listed as one the app itself serves. A pane waiting
    /// for its daemon shell is not: it is listed under that shell once it is
    /// here (`DaemonOwnedPanes.adopt`).
    nonisolated static func listsAsAppSurface(isRemoteOrigin: Bool, awaitsDaemonShell: Bool) -> Bool {
        !isRemoteOrigin && !awaitsDaemonShell
    }

    /// The tab a pane is served under: the selected one, or else the first tab
    /// that can be served. A selected tab whose daemon shell ended with an
    /// earlier daemon is not served, and taking the pane's live tabs out of
    /// the layout with it left a viewer's split tree short of a pane.
    nonisolated static func representativeTabIndex(
        selectedIndex: Int?, tabCount: Int, isServable: (Int) -> Bool
    ) -> Int? {
        let preferred = selectedIndex.flatMap { (0..<tabCount).contains($0) ? $0 : nil }
        if let preferred, isServable(preferred) { return preferred }
        return (0..<tabCount).first { $0 != preferred && isServable($0) }
    }

    /// Walk a bonsplit `ExternalTreeNode` and produce the corresponding
    /// `WorkspaceLayout` proto. Pane leaves are dereferenced via
    /// `workspace.surfaceIdToPanelId` to find the underlying
    /// TerminalSurface ID — that's the value clients use for
    /// AttachSurface. Non-terminal panes (browsers, panes whose
    /// surface hasn't materialised yet) are dropped; if both children
    /// of a split drop, the split itself is folded out.
    private func translateBonsplitNode(
        _ node: ExternalTreeNode,
        workspace: Workspace,
        sessionOwnerAdvertised: Bool
    ) -> Termmesh_Peer_V1_WorkspaceLayout? {
        func sessionOwnerSurfaceID(_ terminal: TerminalPanel) -> Data? {
            Self.sessionOwnerSurfaceID(of: terminal, advertised: sessionOwnerAdvertised)
        }
        func listable(_ terminal: TerminalPanel) -> Bool {
            Self.listsAsAppSurface(
                isRemoteOrigin: terminal.isRemoteOrigin, awaitsDaemonShell: terminal.awaitsDaemonShell
            )
                || sessionOwnerSurfaceID(terminal) != nil
                || Self.listsAsRelayLeaf(terminal, in: workspace, sessionOwnerSurfaceID: nil)
        }
        func origin(_ terminal: TerminalPanel) -> Termmesh_Peer_V1_PaneOrigin? {
            guard Self.listsAsRelayLeaf(
                terminal, in: workspace, sessionOwnerSurfaceID: sessionOwnerSurfaceID(terminal)
            ) else { return nil }
            return PaneOriginFacts.wire(
                terminal.paneOriginFacts(), exportEnabled: PeerFederationSettings.exportsPaneOrigins()
            )
        }
        func listedGrid(_ terminal: TerminalPanel) -> (cols: UInt32, rows: UInt32)? {
            guard listable(terminal) else { return nil }
            return Self.layoutGridSize(
                of: terminal, isRelayLeaf: origin(terminal) != nil,
                sessionOwnerSurfaceID: sessionOwnerSurfaceID(terminal)
            )
        }
        switch node {
        case .pane(let pane):
            func tabTerminal(_ id: String) -> TerminalPanel? {
                guard let tabUUID = UUID(uuidString: id),
                      let panelUUID = workspace.surfaceIdToPanelId[TabID(uuid: tabUUID)]
                else { return nil }
                return workspace.panels[panelUUID] as? TerminalPanel
            }
            var representative: (terminal: TerminalPanel, grid: (cols: UInt32, rows: UInt32))?
            let selectedIndex = pane.selectedTabId.flatMap { id in pane.tabs.firstIndex { $0.id == id } }
            _ = Self.representativeTabIndex(selectedIndex: selectedIndex, tabCount: pane.tabs.count) { index in
                guard let candidate = tabTerminal(pane.tabs[index].id),
                      let grid = listedGrid(candidate)
                else { return false }
                representative = (candidate, grid)
                return true
            }
            guard let representative else {
                // An unrealized pane is dropped here, which is why a workspace
                // nobody has mounted reads as empty from the other end. That is
                // the whole reason peer-created workspaces get a realization
                // pin — see `TabManager.surfaceRealizationPins`.
                return nil
            }
            let (terminal, grid) = representative
            let ts = terminal.surface
            var paneMsg = Termmesh_Peer_V1_WorkspacePane()
            paneMsg.surfaceID = surfaceIDBytes(ts.id)
            paneMsg.title = workspace.panelTitles[terminal.id] ?? "Terminal"
            if let daemonSurfaceID = sessionOwnerSurfaceID(terminal) {
                paneMsg.sessionOwnerSurfaceID = daemonSurfaceID
            }
            paneMsg.cols = grid.cols
            paneMsg.rows = grid.rows
            if let paneOrigin = origin(terminal) {
                // Facts about another machine's shell are that machine's to
                // report; a cwd this Mac heard over the relay is not one.
                paneMsg.origin = paneOrigin
            } else if let cwd = workspace.panelDirectories[terminal.id] {
                paneMsg.cwd = cwd
            }
            // Phase E-4: include every tab in this bonsplit pane so
            // the relay window can render a tab strip and let the user
            // switch the active tab via WorkspaceControl.activate_tab.
            paneMsg.tabs = pane.tabs.compactMap { tab -> Termmesh_Peer_V1_PaneTab? in
                guard let tUUID = UUID(uuidString: tab.id),
                      let pUUID = workspace.surfaceIdToPanelId[TabID(uuid: tUUID)],
                      let term = workspace.panels[pUUID] as? TerminalPanel,
                      listedGrid(term) != nil
                else { return nil }
                var t = Termmesh_Peer_V1_PaneTab()
                t.surfaceID = surfaceIDBytes(term.surface.id)
                t.title = workspace.panelTitles[term.id] ?? "Terminal"
                if let daemonSurfaceID = sessionOwnerSurfaceID(term) {
                    t.sessionOwnerSurfaceID = daemonSurfaceID
                }
                if let paneOrigin = origin(term) {
                    t.origin = paneOrigin
                }
                return t
            }
            var layout = Termmesh_Peer_V1_WorkspaceLayout()
            layout.pane = paneMsg
            return layout

        case .split(let split):
            let firstChild = translateBonsplitNode(
                split.first, workspace: workspace, sessionOwnerAdvertised: sessionOwnerAdvertised
            )
            let secondChild = translateBonsplitNode(
                split.second, workspace: workspace, sessionOwnerAdvertised: sessionOwnerAdvertised
            )
            // If one side has nothing attachable, fold the split out
            // and surface only the populated child.
            switch (firstChild, secondChild) {
            case (nil, nil):
                return nil
            case (let f?, nil):
                return f
            case (nil, let s?):
                return s
            case (let f?, let s?):
                var splitMsg = Termmesh_Peer_V1_WorkspaceSplit()
                splitMsg.orientation = split.orientation
                splitMsg.dividerPosition = split.dividerPosition
                splitMsg.first = f
                splitMsg.second = s
                if let splitUUID = UUID(uuidString: split.id) {
                    splitMsg.splitID = withUnsafeBytes(of: splitUUID.uuid) { Data($0) }
                }
                var layout = Termmesh_Peer_V1_WorkspaceLayout()
                layout.split = splitMsg
                return layout
            }
        }
    }

    /// Each terminal `collectSurfaces` serves, with the agent CLI this Mac's
    /// daemon last reported in it (`TerminalAgentIconMonitor`).
    func servedTerminalAgents() -> [(surfaceID: UUID, cli: TerminalAgentCLI?)] {
        var result: [(surfaceID: UUID, cli: TerminalAgentCLI?)] = []
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs {
                for (_, panel) in workspace.panels {
                    guard let terminal = panel as? TerminalPanel,
                          !terminal.isRemoteOrigin else { continue }
                    result.append((terminal.surface.id, terminal.agentCLI))
                }
            }
        }
        return result
    }

    private func collectSurfaces() -> [Termmesh_Peer_V1_SurfaceInfo] {
        var result: [Termmesh_Peer_V1_SurfaceInfo] = []
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs {
                for (_, panel) in workspace.panels {
                    if let native = panel as? AgentPanel,
                       !native.session.receivesLivePresentation,
                       workspace.remoteAgentPaneSessions[native.id] == nil {
                        var info = Termmesh_Peer_V1_SurfaceInfo()
                        info.surfaceID = surfaceIDBytes(native.id)
                        info.title = native.title
                        info.surfaceType = "agent"
                        info.agentCli = native.cli
                        info.attachable = true
                        info.cwd = native.workingDirectory
                        result.append(info)
                        continue
                    }
                    guard let terminal = panel as? TerminalPanel,
                          !terminal.isRemoteOrigin else { continue }
                    let ts = terminal.surface
                    guard let sfcPtr = ts.surface else { continue }
                    var info = Termmesh_Peer_V1_SurfaceInfo()
                    info.surfaceID = surfaceIDBytes(ts.id)
                    info.title = workspace.panelTitles[terminal.id] ?? "Terminal"
                    info.surfaceType = "terminal"
                    info.attachable = true
                    let sz = ghostty_surface_size(sfcPtr)
                    info.cols = UInt32(sz.columns)
                    info.rows = UInt32(sz.rows)
                    if let cwd = workspace.panelDirectories[terminal.id] {
                        info.cwd = cwd
                    }
                    result.append(info)
                }
            }
        }
        return result
    }

    struct InboundTarget: Equatable {
        let workspaceTitle: String
        let paneTitle: String
        let sizeOwner: SharedPTYSizeOwner?
    }

    /// Names the pane an inbound viewer attached, for the Peer Connections
    /// window. Nil when the surface has since closed.
    func inboundTarget(surfaceID: Data) -> InboundTarget? {
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs {
                for (_, panel) in workspace.panels {
                    let workspaceTitle = workspace.customTitle ?? workspace.title
                    if let terminal = panel as? TerminalPanel, !terminal.isRemoteOrigin,
                       surfaceIDBytes(terminal.surface.id) == surfaceID {
                        return InboundTarget(
                            workspaceTitle: workspaceTitle,
                            paneTitle: workspace.panelTitles[terminal.id] ?? "Terminal",
                            sizeOwner: terminal.surface.sharedSizeOwner
                        )
                    }
                    if let native = panel as? AgentPanel, surfaceIDBytes(native.id) == surfaceID {
                        return InboundTarget(
                            workspaceTitle: workspaceTitle,
                            paneTitle: native.title,
                            sizeOwner: nil
                        )
                    }
                }
            }
        }
        return nil
    }

    private func findSurface(id: Data) -> (ghostty_surface_t, TerminalSurface)? {
        for ctx in allWindowContexts() {
            for workspace in ctx.tabManager.tabs {
                for (_, panel) in workspace.panels {
                    guard let terminal = panel as? TerminalPanel,
                          Self.servesBytes(isRemoteOrigin: terminal.isRemoteOrigin) else { continue }
                    let ts = terminal.surface
                    guard surfaceIDBytes(ts.id) == id else { continue }
                    guard let ptr = ts.surface else { continue }
                    return (ptr, ts)
                }
            }
        }
        return nil
    }
}

// MARK: - Helpers

/// Per-surface carry buffer for trailing incomplete escape sequences.
/// If a TYPE_KEY_INPUT chunk ends with a lone 0x1b (or partial CSI head),
/// we hold those bytes here and prepend them to the next chunk so the
/// sequence isn't split across frame boundaries.
/// Key = surface pointer identity (UInt(bitPattern:)). @MainActor — all
/// accesses happen on the main thread via sendPeerInputBytes.
/// Bound to ≤32 bytes per surface to prevent unbounded growth on malformed input.
@MainActor private var peerPendingInputTail: [UInt: [UInt8]] = [:]
private let peerPendingInputTailMax = 32

/// Generation token per surface for the deferred-tail flush timer. Bumped
/// whenever the pending tail is set or cleared so a stale timer (fired after
/// the tail was already consumed/replaced) becomes a no-op.
@MainActor private var peerPendingTailFlushGen: [UInt: Int] = [:]
/// Weak surface reference per surface key, so schedulePeerPendingTailFlush()
/// can re-fetch the live surface after its timeout WITHOUT capturing the raw
/// `ghostty_surface_t` (OpaquePointer, not Sendable) across an await. Mirrors
/// the attach-time `weakTS.value?.surface` re-fetch pattern.
@MainActor private var peerSurfaceRefForKey: [UInt: WeakRef<TerminalSurface>] = [:]
/// Deferred-tail flush delay. Mirrors the relay's ESC_FLUSH_TIMEOUT_MS (100 ms)
/// plus a little slack for socket jitter, so a lone Escape that has no
/// follow-up keystroke is still delivered promptly instead of hanging until
/// the next key.
private let peerPendingTailFlushDelayNanos: UInt64 = 120_000_000

/// FIX C: Multi-chunk bracketed paste accumulator. When `\e[200~` arrives
/// without a matching `\e[201~` in the same frame, we stash the body bytes
/// here and keep consuming subsequent frames as paste content until the
/// closing marker is seen. Then we flush the buffered body through
/// `ghostty_surface_text` so Ghostty re-wraps in bracketed paste markers
/// for the destination surface (vim/codex/claude see a real paste instead
/// of a stream of keystrokes that triggers autoindent and command-mode
/// shortcuts mid-paste).
///
/// Key = surface pointer identity (UInt(bitPattern:)). @MainActor.
@MainActor private var peerPendingPasteBody: [UInt: Data] = [:]
/// FIX C v2: timestamp of the last byte appended to `peerPendingPasteBody`.
/// Used to detect a stalled paste accumulator (close marker `\e[201~`
/// never arrived — relay dropped it, SSH stalled, user aborted, etc.).
/// Without this safety valve, every subsequent keystroke gets absorbed
/// as paste body and the destination surface becomes unresponsive: even
/// a bare ESC never reaches the next-hop vim, so the user can't escape
/// INSERT mode and `:q!` shows up as literal text. On a stale entry we
/// flush whatever was buffered and resume normal parsing.
@MainActor private var peerPendingPasteTimestamp: [UInt: Date] = [:]
/// Frame-to-frame idle window. Real pastes arrive as a burst (consecutive
/// frames within milliseconds); a gap of this size means the close
/// marker is gone and we should not keep eating keystrokes.
private let peerPendingPasteIdleTimeout: TimeInterval = 0.75
/// Hard cap on accumulated paste body. Exceeding this flushes whatever
/// has been collected so far and drops the rest of the paste; the
/// destination app sees a truncated paste rather than an unbounded buffer.
/// 8 MiB is well above any realistic clipboard payload.
private let peerPendingPasteBodyMax = 8 * 1024 * 1024

/// FIX A: Release any buffered incomplete-escape tail for a peer surface
/// when the last client detaches. Prevents stale bytes from being prepended
/// to a new session if the OS reuses the same surface pointer address.
@MainActor
private func clearPeerPendingInputTail(surfaceKey: UInt) {
    peerPendingInputTail.removeValue(forKey: surfaceKey)
    peerPendingPasteBody.removeValue(forKey: surfaceKey)
    peerPendingPasteTimestamp.removeValue(forKey: surfaceKey)
    // Drop the deferred-tail flush bookkeeping so nothing accumulates for a
    // torn-down surface. An in-flight timer captured its generation by value,
    // so after this removal its `peerPendingTailFlushGen[surfaceKey]` lookup is
    // nil (≠ the captured gen) and it no-ops; the tail-equality guard covers the
    // rare surface-pointer-reuse case.
    peerPendingTailFlushGen.removeValue(forKey: surfaceKey)
    peerSurfaceRefForKey.removeValue(forKey: surfaceKey)
}

/// Schedule a one-shot flush of a deferred lone-Escape / incomplete-escape
/// tail. If, after the timeout, the buffered bytes are unchanged (no follow-up
/// frame completed or replaced them) the tail is delivered as-is via a final
/// pass through `sendPeerInputBytes`. The surface is re-fetched from the weak
/// registry inside the closure, never captured raw across the await.
@MainActor
private func schedulePeerPendingTailFlush(surfaceKey: UInt, tail: [UInt8]) {
    let gen = (peerPendingTailFlushGen[surfaceKey] ?? 0) + 1
    peerPendingTailFlushGen[surfaceKey] = gen
    Task { @MainActor in
        try? await Task.sleep(nanoseconds: peerPendingTailFlushDelayNanos)
        guard peerPendingTailFlushGen[surfaceKey] == gen,
              peerPendingInputTail[surfaceKey] == tail,
              let ptr = peerSurfaceRefForKey[surfaceKey]?.value?.surface else { return }
        sendPeerInputBytes(ptr, bytes: Data(), finalFlush: true)
    }
}

/// FIX C helper: flush accumulated paste body to the destination surface.
@MainActor
private func flushPeerPasteBody(_ surface: ghostty_surface_t, _ body: Data) {
    guard !body.isEmpty else { return }
    body.withUnsafeBytes { rawBuffer in
        guard let base = rawBuffer.baseAddress?
            .assumingMemoryBound(to: CChar.self) else { return }
        ghostty_surface_text(surface, base, UInt(rawBuffer.count))
    }
}

/// FIX C helper: consume bytes from `arr` while in paste-accumulate mode.
/// Returns the number of bytes consumed. If the close marker `\e[201~`
/// appears in this chunk, flushes the buffered body and returns the
/// position just past the marker; the caller should resume normal parsing
/// on the remainder. If no close marker is found, consumes the entire
/// chunk into the buffer and returns `arr.count`.
@MainActor
private func absorbPasteContinuation(
    surface: ghostty_surface_t,
    surfaceKey: UInt,
    arr: [UInt8]
) -> Int {
    var closeStart: Int? = nil
    var j = 0
    while j + 5 < arr.count {
        if arr[j] == 0x1b,
           arr[j + 1] == 0x5b,
           arr[j + 2] == 0x32,
           arr[j + 3] == 0x30,
           arr[j + 4] == 0x31,
           arr[j + 5] == 0x7e {
            closeStart = j
            break
        }
        j += 1
    }

    if let close = closeStart {
        var body = peerPendingPasteBody.removeValue(forKey: surfaceKey) ?? Data()
        peerPendingPasteTimestamp.removeValue(forKey: surfaceKey)
        if close > 0 {
            body.append(contentsOf: arr[0..<close])
        }
        flushPeerPasteBody(surface, body)
        return close + 6
    }

    // Hold back a trailing incomplete ESC sequence so a close marker
    // (`\e[201~`) that straddles a relay read boundary — e.g. `…\e[20` here
    // and `1~…` in the next frame — can be reassembled. The buffered tail is
    // prepended at the next `sendPeerInputBytes` entry (peerPendingInputTail),
    // so `absorbPasteContinuation` then sees the full marker and closes the
    // paste. Without this the partial marker is appended to the body verbatim,
    // the paste never closes, and subsequent keystrokes are swallowed into the
    // accumulator until the idle timeout. Mirrors the FIX B tail deferral on
    // the non-paste path (and the UTF-8 tail deferral in sendPeerInputBytes).
    let tailLen = trailingIncompleteEscape(arr, bound: peerPendingInputTailMax)
    let bodyEnd = arr.count - tailLen
    if tailLen > 0 {
        let tail = Array(arr[bodyEnd...])
        peerPendingInputTail[surfaceKey] = tail
        schedulePeerPendingTailFlush(surfaceKey: surfaceKey, tail: tail)
    }
    var body = peerPendingPasteBody[surfaceKey] ?? Data()
    if bodyEnd > 0 {
        body.append(contentsOf: arr[0..<bodyEnd])
    }
    if body.count > peerPendingPasteBodyMax {
        flushPeerPasteBody(surface, body)
        peerPendingPasteBody.removeValue(forKey: surfaceKey)
        peerPendingPasteTimestamp.removeValue(forKey: surfaceKey)
    } else {
        peerPendingPasteBody[surfaceKey] = body
        peerPendingPasteTimestamp[surfaceKey] = Date()
    }
    return arr.count
}

/// FIX B: Return the number of trailing bytes in `arr` that form an
/// incomplete ESC-introduced sequence (CSI/OSC/DCS/APC/SS3 head split across a
/// frame boundary). Looks at the last `bound` bytes for the leftmost 0x1b that
/// starts a still-completable prefix and returns the tail length from there —
/// caller should buffer those bytes. Leftmost, because a string sequence cut
/// inside its ST (`\e_Gi=31;OK\e`) ends with an ESC of its own; deferring
/// only that ESC would replay the head as an Escape key plus typed text.
/// Returns 0 when no incomplete tail is detected.
///
/// Scenarios where tail > 0:
///   - Lone ESC at end            ("\e")        → tailLen 1
///   - Partial CSI head           ("\e[")        → tailLen 2
///   - Partial CSI with params    ("\e[<35")     → tailLen 4+
///   - SS3 missing final byte     ("\eO")        → tailLen 2
///   - OSC without BEL/ST         ("\e]0;txt")   → tailLen varies
///   - APC cut inside its ST      ("\e_Gi=31;OK\e") → tailLen varies
///
/// Bound cap: ESC is only searched within the last `bound` bytes, so
/// tailLen ≤ bound. A giant OSC split across >32-byte frames falls through
/// with tailLen = 0 (the leading ESC is beyond the search window) — this
/// matches the pre-FIX-B behavior for that edge case.
private func trailingIncompleteEscape(_ arr: [UInt8], bound: Int) -> Int {
    var i = max(0, arr.count - bound)
    while i < arr.count {
        if arr[i] == 0x1b, peerEscapePrefixCouldComplete(Array(arr[i..<arr.count])) {
            return arr.count - i
        }
        i += 1
    }
    return 0
}

/// True when `tail` (which begins with ESC) is a *prefix* of a still-
/// completable escape sequence — i.e. more bytes could turn it into a valid
/// CSI / OSC / DCS / APC / SS3. This is the crucial distinction `peerEscapeSequenceLength`
/// alone cannot make: that helper returns nil for BOTH a genuinely incomplete
/// head ("\e[" waiting for a final byte) AND a complete ESC keypress followed
/// by literal input ("\e:" = Escape then ':'). Deferring the latter is the bug
/// behind vim ":wq!" after Escape: the host stashes ESC, then mis-reads
/// ESC+':' / ESC+'w' / … as "still incomplete" and buffers the whole string
/// into `peerPendingInputTail` until 32 bytes accumulate — the surface freezes
/// then releases in a burst. Only genuine prefixes may be deferred here.
private func peerEscapePrefixCouldComplete(_ tail: [UInt8]) -> Bool {
    guard tail.first == 0x1b else { return false }
    // Lone trailing ESC: ambiguous (could begin CSI/OSC/SS3, or be a bare
    // Escape key). Defer; schedulePeerPendingTailFlush() releases it after a
    // short timeout — mirroring the relay's ESC_FLUSH_TIMEOUT_MS — so a real
    // Escape never hangs the remote app in e.g. vim INSERT mode.
    guard tail.count >= 2 else { return true }
    switch tail[1] {
    case 0x5b: // '[' — CSI, completable while body bytes stay in 0x20...0x3f
        for k in 2..<tail.count {
            let b = tail[k]
            if (0x40...0x7e).contains(b) { return false }   // already terminated
            if !(0x20...0x3f).contains(b) { return false }  // invalid CSI body byte
        }
        return true                                          // valid, unterminated
    case 0x5d, 0x50, 0x58, 0x5e, 0x5f:
        // OSC, DCS, SOS, PM, APC: completable until ST (ESC '\'), or BEL for
        // OSC. Any other byte after an inner ESC ends the sequence.
        var k = 2
        while k < tail.count {
            if tail[k] == 0x07, tail[1] == 0x5d { return false }
            if tail[k] == 0x1b, k + 1 < tail.count { return false }
            k += 1
        }
        return true
    case 0x4f: // 'O' — SS3, needs exactly one final byte
        return tail.count < 3
    default:
        // ESC + a byte that cannot introduce CSI/OSC/DCS/APC/SS3 ⇒ a complete Escape
        // keypress immediately followed by literal input. Never defer.
        return false
    }
}

/// Route peer Input bytes into Ghostty as key events.
///
/// All bytes flow through `ghostty_surface_key()`; we deliberately avoid
/// `ghostty_surface_text()` because that path wraps content in bracketed
/// paste markers which (a) breaks Enter / Tab / Ctrl-C semantics in
/// readline-style shells and (b) eats some control bytes before they
/// reach the PTY. Mirroring `GhosttyTerminalView.sendSocketStyleText`:
///
/// - Enter (CR/LF), Tab, Backspace, Escape        → key event with keycode
/// - CSI/SS3 navigation keys and function keys    → key event with keycode
/// - Ctrl-letter control bytes (0x01-0x1A)        → key event + Ctrl mod
/// - Anything else                                 → key event (keycode=0)
///   with the Unicode scalar as text. Multi-byte UTF-8 sequences are
///   grouped into a single scalar before dispatch.
///
/// LF→Return mapping is needed because the relay binary's stdin is a PTY
/// slave with default ICRNL, so Ghostty writes CR but the relay reads
/// LF before forwarding over the peer socket.
#if DEBUG
/// Test-only entry point: route raw bytes through the host peer-relay
/// re-encode path exactly as a connected peer client's Input frame would,
/// without needing a live peer server/relay. Backs the
/// `debug.peer.inject_input` socket command used by the ESC-freeze
/// regression test (`tests_v2/test_peer_input_esc_freeze_regression.py`).
@MainActor
func debugInjectPeerInput(_ surface: ghostty_surface_t, bytes: Data) {
    sendPeerInputBytes(surface, bytes: bytes)
}
#endif

#if DEBUG
/// Debug/test-only extension backing `debug.peer.replay_probe` (Phase P4).
/// Exercises the exact `PtyTapHub`/`ReplayBuffer` decision `attach()` uses
/// so socket e2e can assert the buffer-vs-snapshot replay contract against a
/// live surface's real ring-buffer state, without standing up a live 2-node
/// peer session or a full `PeerSurfaceAttachment` (stream/input/resize/detach).
extension GhosttyPaneSurfaceProvider {
    /// Test-scoped singleton, deliberately separate from whatever
    /// `GhosttyPaneSurfaceProvider` instance `PeerServerHost` creates for
    /// real peer hosting (`Sources/PeerServerHost.swift:257`). Its own
    /// `tapHubs` dict is what lets repeated `debug.peer.replay_probe` calls
    /// against the same surface observe the same accumulating buffer across
    /// separate socket round-trips — a fresh instance per call would
    /// re-create (and so reset) the hub every time. No state is shared with
    /// production hosting; this exists purely for the test probe.
    static let debugProbeShared = GhosttyPaneSurfaceProvider()

    /// Ensure a `PtyTapHub` exists for `surfaceID` (creating + wiring the C
    /// PTY tap callback on first call — exactly `attach()`'s hub lookup — so
    /// real PTY output starts accumulating into its replay buffer from that
    /// point on), then report the same buffer-vs-snapshot decision
    /// `attach()` consults via `PtyTapHub.replaySnapshot()`. Returns `nil`
    /// when `surfaceID` doesn't resolve to a live surface (test-visible as
    /// `{ok: false, error: "unknown_surface"}`, not an RPC-level error).
    /// `text` is a best-effort lossy UTF-8 decode of the replayed bytes so a
    /// caller can assert on actual content (e.g. a marker + its raw ANSI
    /// escape survived), not just the byte count.
    func debugReplayProbe(surfaceID: Data) -> (mode: String, bytes: Int, chunks: Int, text: String)? {
        guard let (sfcPtr, ts) = findSurface(id: surfaceID) else { return nil }
        let hub: PtyTapHub
        if let existing = tapHubs[ts.id] {
            hub = existing
        } else {
            hub = PtyTapHub(surfaceID: ts.id, surfacePtr: sfcPtr, surfaceRef: ts)
            tapHubs[ts.id] = hub
            telemetryRegistry.insert(hub)
            let hubPtr = Unmanaged.passUnretained(hub).toOpaque()
            ghostty_surface_set_pty_data_callback_with_output_sequence(
                sfcPtr, ptyTapCallbackWithRawOutputSequence, hubPtr
            )
        }
        let snap = hub.replaySnapshot()
        return (
            mode: snap.isSafeForCompleteReplay ? "buffer" : "snapshot",
            bytes: snap.bytes.count,
            chunks: snap.chunkCount,
            text: String(decoding: snap.bytes, as: UTF8.self)
        )
    }
}
#endif

/// Number of trailing bytes that form an *incomplete* UTF-8 multibyte
/// sequence (a lead byte plus fewer continuation bytes than its length
/// requires). Returns 0 when the buffer ends on a complete character or on
/// invalid data. Used to defer a partial sequence to the next input frame so
/// `String(bytes:encoding:.utf8)` decodes the full character instead of
/// garbling it via the Latin-1 per-byte fallback.
private func trailingIncompleteUTF8(_ arr: [UInt8]) -> Int {
    let n = arr.count
    if n == 0 { return 0 }
    // Walk back over continuation bytes (10xxxxxx). A complete sequence needs
    // at most 3 continuation bytes (4-byte char), so cap the scan.
    var cont = 0
    var idx = n - 1
    while idx >= 0, cont < 3, (arr[idx] & 0xC0) == 0x80 {
        cont += 1
        idx -= 1
    }
    if idx < 0 { return 0 }            // ran off the front — malformed, don't buffer
    let lead = arr[idx]
    let expected: Int
    if lead & 0x80 == 0 { return 0 }   // ASCII byte can't start a multibyte seq
    else if lead & 0xE0 == 0xC0 { expected = 2 }
    else if lead & 0xF0 == 0xE0 { expected = 3 }
    else if lead & 0xF8 == 0xF0 { expected = 4 }
    else { return 0 }                  // not a valid lead byte
    let have = cont + 1                 // lead + continuation bytes present
    return have < expected ? have : 0   // incomplete → buffer; complete → process now
}

@MainActor
private func sendPeerInputBytes(_ surface: ghostty_surface_t, bytes: Data, finalFlush: Bool = false) {
    // Every byte a connected peer client types into this host arrives here.
    // Recorded because it is the only place that can tell "the user typed
    // this" from "a remote viewer's terminal answered our own output back
    // into our PTY" — the two are indistinguishable once the bytes are in
    // the surface. Off unless the marker file exists; see `InputInjectionLog`.
    InputInjectionLog.recordPeerInput(
        site: "sendPeerInputBytes",
        label: String(UInt(bitPattern: surface.hashValue), radix: 16).suffix(8).description,
        bytes: bytes
    )
    // FIX 2 / FIX B: prepend any bytes carried over from the previous chunk,
    // then trim any new incomplete ESC tail before the main parse loop so that
    // split CSI/OSC/SS3 heads ("\e[", "\e[<35", etc.) are also deferred — not
    // just lone trailing ESC (the old FIX 2 scope).
    let surfaceKey = UInt(bitPattern: surface)
    var arr: [UInt8]
    if let pending = peerPendingInputTail.removeValue(forKey: surfaceKey), !pending.isEmpty {
        arr = pending + Array(bytes)
    } else {
        arr = Array(bytes)
    }

    // FIX C: if a previous frame opened a bracketed paste that hasn't been
    // closed yet, this frame's bytes belong to the paste body (until the
    // closing `\e[201~`). Drain those bytes into the accumulator before the
    // normal parser runs. Bytes past the close marker (if any) fall through.
    if let body = peerPendingPasteBody[surfaceKey] {
        // FIX C v2 safety valve: if the previous paste burst ended without
        // ever delivering `\e[201~` and the next frame arrives after a
        // pause, treat the accumulator as stalled. Flush what we have so
        // the user at least gets the leading half of the paste, clear
        // state, and run this frame through the normal parser. Without
        // this, every subsequent keystroke (ESC, `:`, `q`, `!`) gets
        // absorbed into the paste body and the destination surface
        // becomes unresponsive.
        //
        // A `finalFlush` entry forces the same stall handling. The 120ms
        // deferred-tail timer re-enters here with `finalFlush: true` carrying an
        // incomplete close prefix (`\e[20`). Routing that through
        // `absorbPasteContinuation` would re-buffer the same tail and refresh
        // `peerPendingPasteTimestamp` every tick — a livelock that keeps `idle`
        // pinned below the 0.75s safety window forever, so the valve never fires
        // and later keystrokes are swallowed indefinitely. Treat `finalFlush` as
        // "the burst is over": flush the body, clear state, and let the dangling
        // bytes fall through (the prelude's `finalFlush` path runs them without
        // re-deferring a tail).
        let lastTs = peerPendingPasteTimestamp[surfaceKey]
        let idle = lastTs.map { Date().timeIntervalSince($0) } ?? .infinity
        if finalFlush || idle > peerPendingPasteIdleTimeout {
            flushPeerPasteBody(surface, body)
            peerPendingPasteBody.removeValue(forKey: surfaceKey)
            peerPendingPasteTimestamp.removeValue(forKey: surfaceKey)
            // Fall through to normal parser on this frame.
        } else {
            let consumed = absorbPasteContinuation(
                surface: surface, surfaceKey: surfaceKey, arr: arr)
            if consumed >= arr.count {
                return
            }
            arr = Array(arr[consumed...])
        }
    }

    // FIX B prelude: detect any trailing incomplete escape sequence and buffer
    // it now, before the main loop, so the loop never sees a partial head.
    // On a final flush (timer-driven) treat every byte as processable so a
    // deferred lone Escape / stale escape head is delivered instead of being
    // re-buffered forever.
    //
    // Defer two kinds of trailing partials so the main loop never sees a
    // truncated sequence: (1) an incomplete ESC head, and (2) an incomplete
    // UTF-8 multibyte sequence. A paste of multibyte text (e.g. Korean, 3
    // bytes/char) split across protocol frames would otherwise leave a partial
    // UTF-8 sequence at the frame boundary; the printable path's
    // `String(bytes:encoding:.utf8)` then fails and the per-byte fallback
    // decodes each byte as a Latin-1 scalar — turning "결과" into "ê²°ê³¼".
    // Buffering the partial tail and prepending it to the next frame lets the
    // full sequence decode correctly.
    let escTail = finalFlush ? 0 : trailingIncompleteEscape(arr, bound: peerPendingInputTailMax)
    let utf8Tail = finalFlush ? 0 : trailingIncompleteUTF8(arr)
    let tailLen = max(escTail, utf8Tail)
    let processCount = arr.count - tailLen
    if tailLen > 0 {
        let tail = Array(arr[processCount...])
        peerPendingInputTail[surfaceKey] = tail
        schedulePeerPendingTailFlush(surfaceKey: surfaceKey, tail: tail)
    }
    var i = 0
    while i < processCount {
        let byte = arr[i]

        if byte == 0x1b,
           let sequence = peerEscapeKeySequence(arr, start: i) {
            sendPeerKeyEvent(surface, keycode: sequence.keycode, mods: sequence.mods, text: nil)
            i += sequence.consumed
            continue
        }

        // Bracketed-paste passthrough. `\e[200~…\e[201~` brackets paste
        // content from the client. The body must reach the next-hop
        // verbatim: raw `\n` / `\r` / ESC bytes get re-encoded as
        // `\e[13;2u` / `\e[27u` when funneled through the surface_key
        // path (kitty / modifyOtherKeys mode), and vim's paste decoder
        // then writes those bytes into the buffer as invisible
        // characters — the user sees only blank lines. Even sending
        // markers + body as a single surface_key text payload loses the
        // first few bytes of body (observed: `\e[200~⏺ R…` → vim sees
        // only `an…`), because Ghostty's text-key handler tries to
        // parse leading ESC sequences as input encodings.
        //
        // Fix: strip the markers and route the inner content through
        // `ghostty_surface_text`, the same API local paste uses. Ghostty
        // re-wraps with `\e[200~…\e[201~` automatically when the remote
        // surface has bracketed-paste mode enabled (set by the
        // next-hop app), so vim still sees a real paste.
        //
        // Stateless across Input frames: only handle the case where
        // both markers land in this chunk. Multi-chunk pastes fall
        // through to the legacy per-byte path — still imperfect but no
        // worse than before this fix.
        if byte == 0x1b,
           i + 5 < arr.count,
           arr[i + 1] == 0x5b,
           arr[i + 2] == 0x32,
           arr[i + 3] == 0x30,
           arr[i + 4] == 0x30,
           arr[i + 5] == 0x7e {
            var closeStart: Int? = nil
            var j = i + 6
            while j + 5 < arr.count {
                if arr[j] == 0x1b,
                   arr[j + 1] == 0x5b,
                   arr[j + 2] == 0x32,
                   arr[j + 3] == 0x30,
                   arr[j + 4] == 0x31,
                   arr[j + 5] == 0x7e {
                    closeStart = j
                    break
                }
                j += 1
            }
            if let close = closeStart {
                let body = Data(arr[(i + 6)..<close])
                if !body.isEmpty {
                    body.withUnsafeBytes { rawBuffer in
                        guard let base = rawBuffer.baseAddress?
                            .assumingMemoryBound(to: CChar.self) else { return }
                        ghostty_surface_text(surface, base, UInt(rawBuffer.count))
                    }
                }
                i = close + 6
                continue
            }
            // FIX C: no close marker in this frame — open the paste
            // accumulator. Bytes from `i + 6` up to `processCount` become the
            // first slice of the paste body. Any trailing incomplete-UTF-8 /
            // escape tail the FIX B prelude detected (bytes in
            // `processCount..<arr.count`) is ALREADY stashed in
            // `peerPendingInputTail`; it must NOT be appended here too. Slicing
            // to `arr.count` and re-appending the stash would double-count the
            // partial bytes (e.g. the leading 1–2 bytes of a frame-split Korean
            // glyph), corrupting the paste. Leave the tail in
            // `peerPendingInputTail` so the next frame's prelude prepends it
            // (~`peerPendingInputTail` drain at the top of `sendPeerInputBytes`)
            // and `absorbPasteContinuation` absorbs the completed glyph. If no
            // next frame arrives, the scheduled tail flush delivers it.
            //
            // `processCount >= i + 6` holds because the opener's terminating
            // `~` (0x7e, ASCII) stops any trailing-UTF-8/escape tail from
            // reaching into the marker; `max` is a defensive clamp so a future
            // tail-detector change can never invert the slice and trap.
            let bodyEnd = max(i + 6, processCount)
            let body = Data(arr[(i + 6)..<bodyEnd])
            if body.count > peerPendingPasteBodyMax {
                flushPeerPasteBody(surface, body)
            } else {
                peerPendingPasteBody[surfaceKey] = body
                peerPendingPasteTimestamp[surfaceKey] = Date()
            }
            return
        }

        // SGR mouse WHEEL report (`\e[<btn;col;rowM`) from the viewer.
        // The attach-time DECSET replay (48efa7cd) puts the viewer surface
        // in captured mode, so its wheel arrives here as SGR press
        // reports — which the unrecognized-CSI branch below silently
        // dropped: the reason peer viewers still could not scroll
        // Claude Code / vim even after the mode replay fix. There is no
        // verbatim-byte-injection API, so re-dispatch each report through
        // ghostty_surface_mouse_scroll: core then re-encodes for the host
        // pane's REAL mouse state (exact tracking mode + encoding),
        // falls back to alternate-scroll arrow keys, or scrolls the pane
        // viewport — identical to a local wheel tick on the host pane.
        // One report is fed as one non-precision tick so viewer and local
        // scroll speeds match (Surface.zig scrollCallback normalizes a
        // tick to one row before re-encoding). Click/motion reports still
        // fall through to the drop branch below. Report coordinates are
        // not forwarded: ghostty uses its last-known host-side cursor
        // position, which is irrelevant for transcript scrolling and only
        // matters for scrolling a specific split inside a remote TUI.
        if byte == 0x1b, let wheel = peerSgrWheelReport(arr, start: i) {
            // ghostty's SGR encoder drops wheel reports whose host-side
            // mouse position sits outside the pane viewport
            // (mouse_encode.zig posOutOfViewport) — true whenever the
            // host user's real cursor hovers some other window. Warp the
            // surface's cursor to the viewer-reported cell first so the
            // re-encoded report survives that guard AND carries the cell
            // the viewer actually scrolled over.
            guard movePeerMouseToReportedCell(
                surface, col: wheel.col, row: wheel.row) else {
                #if DEBUG
                dlog("peer.input.sgr_wheel dropped=no_grid_metrics cell=\(wheel.col),\(wheel.row)")
                #endif
                i += wheel.consumed
                continue
            }
            // One incoming report must re-encode as exactly ONE outgoing
            // report. The viewer's ghostty already applied
            // mouse-scroll-multiplier when it turned the physical wheel
            // tick into N reports; feeding a non-precision tick here would
            // multiply again (multiplier² ≈ 9 rows per physical tick,
            // observed live). The precision path (scroll_mods bit 0) takes
            // raw pixels with a default multiplier of 1, so one cell's
            // worth of pixels scrolls exactly one row.
            let cellSize = ghostty_surface_size(surface)
            let dy = wheel.dy * Double(max(cellSize.cell_height_px, 1))
            let dx = wheel.dx * Double(max(cellSize.cell_width_px, 1))
            ghostty_surface_mouse_scroll(surface, dx, dy, 1)
            #if DEBUG
            dlog("peer.input.sgr_wheel dx=\(dx) dy=\(dy) cell=\(wheel.col),\(wheel.row)")
            #endif
            i += wheel.consumed
            continue
        }

        // SGR mouse BUTTON / MOTION / RELEASE report (press / drag / release)
        // from the viewer. The wheel branch above already claimed wheel
        // reports; here we re-dispatch button and motion through the host
        // pane's REAL mouse state via ghostty_surface_mouse_button /
        // _mouse_pos — the same APIs the local mouse handlers use. The host
        // core re-encodes for the host app's actual mouse mode (1000/1002/1003
        // + SGR/legacy) or drops it when the app never enabled tracking,
        // identical to a local click/drag on the host pane. Without this,
        // click/motion/release fell through to the drop branch below — the
        // reason peer viewers could scroll but never select/drag in claude/vim.
        if byte == 0x1b, let m = peerSgrButtonReport(arr, start: i) {
            let placed = movePeerMouseToReportedCell(
                surface, col: m.col, row: m.row)
            // Without a placed cursor a press or motion would land on the
            // old position, so it is dropped. A release still goes through:
            // a press forwarded earlier holds the button on the host, and
            // dropping its release would turn every later motion into a drag.
            guard placed || (!m.press && !m.motion) else {
                #if DEBUG
                dlog("peer.input.sgr_button dropped=no_grid_metrics press=\(m.press) motion=\(m.motion) cell=\(m.col),\(m.row)")
                #endif
                i += m.consumed
                continue
            }
            // Motion reports carry no button transition: the pos warp above is
            // enough — with a button still held from an earlier press, the host
            // core emits the drag-motion report itself. Press/release forward a
            // real button event (skip the no-button pure-motion case).
            if !m.motion, let button = m.button {
                _ = ghostty_surface_mouse_button(
                    surface,
                    m.press ? GHOSTTY_MOUSE_PRESS : GHOSTTY_MOUSE_RELEASE,
                    button,
                    m.mods)
            }
            #if DEBUG
            dlog("peer.input.sgr_button press=\(m.press) motion=\(m.motion) cell=\(m.col),\(m.row)")
            #endif
            i += m.consumed
            continue
        }

        // Unrecognized CSI/OSC/DCS/APC/SS3/SS2: DROP silently.
        //
        // Sending via sendPeerKeyEvent(text: ESC…) is broken for two reasons:
        //   1. ghostty_surface_key re-encodes the leading ESC byte (kitty mode
        //      → `\e[27u`, legacy → a separate PTY ESC write), corrupting the
        //      next-hop CSI parser and leaving bracketed-paste markers as
        //      literal visible characters in claude/codex/vim.
        //   2. ghostty_surface_text auto-wraps with bracketed-paste markers
        //      when the destination surface has bracketed-paste mode on —
        //      also wrong for arbitrary escape sequences.
        // Drop is the least-bad option until a verbatim-byte-injection API
        // exists in Ghostty. Bracketed-paste bodies are handled by the
        // peerPendingPasteBody path BEFORE this point and are never dropped.
        if byte == 0x1b,
           let consumed = peerEscapeSequenceLength(arr, start: i),
           consumed > 1 {
            i += consumed
            continue
        }

        if let mapping = peerSingleByteKeyMapping(byte) {
            sendPeerKeyEvent(surface, keycode: mapping.keycode, mods: mapping.mods, text: mapping.text)
            i += 1
            continue
        }

        if let kc = peerCtrlLetterKeycode(byte) {
            sendPeerCtrlLetterKey(surface, keycode: kc, byte: byte)
            i += 1
            continue
        }

        // Printable / UTF-8 path. Batch runs of consecutive printable
        // bytes (no escape, no mapped single byte, no Ctrl+letter)
        // into one ghostty_surface_key call rather than firing one
        // event per scalar. Pasting a 10KB chunk of plain text used
        // to walk the renderer state machine ~10000 times; with the
        // batch path it's ~one call per `tokTypeKeyInput` frame
        // sent by the relay.
        let runStart = i
        while i < processCount {
            let bb = arr[i]
            if bb == 0x1b { break }
            if peerSingleByteKeyMapping(bb) != nil { break }
            if peerCtrlLetterKeycode(bb) != nil { break }
            i += 1
        }
        if i > runStart {
            let chunkBytes = Array(arr[runStart..<i])
            if let str = String(bytes: chunkBytes, encoding: .utf8), !str.isEmpty {
                sendPeerKeyEvent(surface, keycode: 0, text: str)
            } else {
                // UTF-8 decode failed mid-paste (rare for typed input
                // but possible if a continuation byte was split
                // across two protocol frames). Fall back to per-scalar
                // best-effort recovery so partial bytes don't get
                // silently dropped.
                for j in runStart..<i {
                    sendPeerKeyEvent(surface, keycode: 0, text: String(UnicodeScalar(arr[j])))
                }
            }
        } else {
            // Defensive: shouldn't happen because at least one of the
            // earlier branches would have matched. Avoid an infinite
            // loop on a degenerate byte by advancing one position.
            i += 1
        }
    }
}

/// Special single bytes that map to a named macOS keycode.
private func peerSingleByteKeyMapping(_ byte: UInt8) -> (keycode: UInt32, mods: ghostty_input_mods_e, text: String)? {
    switch byte {
    // CR → unmodified Return (submit). The host surface's kitty-mode key
    // encoder turns this into a bare \r.
    case 0x0d:        return (36, GHOSTTY_MODS_NONE, "\r")   // kVK_Return
    // LF → Shift+Return (insert newline). The peer-relay binary translates a
    // kitty `CSI 13;2u` (shift+enter) into a bare LF; replaying it as a plain
    // Return would submit instead of inserting a newline. Synthesizing
    // Shift+Return lets the host's kitty-mode encoder regenerate `CSI 13;2u`,
    // which Claude/codex/jupyter interpret as a literal newline. See
    // term-mesh-peer-relay translate_terminal_csi_input (shift+enter → LF).
    case 0x0a:        return (36, GHOSTTY_MODS_SHIFT, "\r")  // kVK_Return + Shift
    case 0x09:        return (0x30, GHOSTTY_MODS_NONE, "\t")    // kVK_Tab
    case 0x7f, 0x08:  return (0x33, GHOSTTY_MODS_NONE, "\u{7f}")// kVK_Delete (Backspace)
    case 0x1b:        return (0x35, GHOSTTY_MODS_NONE, "\u{1b}")// kVK_Escape
    default:          return nil
    }
}

/// Map a Ctrl+letter control byte (0x01-0x1A, excluding bytes already
/// claimed by `peerSingleByteKeyMapping`) to its `kVK_ANSI_*` keycode.
private func peerCtrlLetterKeycode(_ byte: UInt8) -> UInt32? {
    switch byte {
    case 0x01: return 0x00 // Ctrl-A → kVK_ANSI_A
    case 0x02: return 0x0B // Ctrl-B → kVK_ANSI_B
    case 0x03: return 0x08 // Ctrl-C → kVK_ANSI_C
    case 0x04: return 0x02 // Ctrl-D → kVK_ANSI_D
    case 0x05: return 0x0E // Ctrl-E → kVK_ANSI_E
    case 0x06: return 0x03 // Ctrl-F → kVK_ANSI_F
    case 0x07: return 0x05 // Ctrl-G → kVK_ANSI_G
    // 0x08 BS, 0x09 Tab, 0x0a LF — handled above
    case 0x0B: return 0x28 // Ctrl-K → kVK_ANSI_K
    case 0x0C: return 0x25 // Ctrl-L → kVK_ANSI_L
    // 0x0d CR — handled above
    case 0x0E: return 0x2D // Ctrl-N → kVK_ANSI_N
    case 0x0F: return 0x1F // Ctrl-O → kVK_ANSI_O
    case 0x10: return 0x23 // Ctrl-P → kVK_ANSI_P
    case 0x11: return 0x0C // Ctrl-Q → kVK_ANSI_Q
    case 0x12: return 0x0F // Ctrl-R → kVK_ANSI_R
    case 0x13: return 0x01 // Ctrl-S → kVK_ANSI_S
    case 0x14: return 0x11 // Ctrl-T → kVK_ANSI_T
    case 0x15: return 0x20 // Ctrl-U → kVK_ANSI_U
    case 0x16: return 0x09 // Ctrl-V → kVK_ANSI_V
    case 0x17: return 0x0D // Ctrl-W → kVK_ANSI_W
    case 0x18: return 0x07 // Ctrl-X → kVK_ANSI_X
    case 0x19: return 0x10 // Ctrl-Y → kVK_ANSI_Y
    case 0x1A: return 0x06 // Ctrl-Z → kVK_ANSI_Z
    // 0x1b Esc — handled above
    default:   return nil
    }
}

private func peerEscapeKeySequence(
    _ bytes: [UInt8],
    start: Int
) -> (keycode: UInt32, mods: ghostty_input_mods_e, consumed: Int)? {
    guard start + 2 < bytes.count, bytes[start] == 0x1b else { return nil }
    switch bytes[start + 1] {
    case 0x5b: // '[' — CSI
        return peerCsiKeySequence(bytes, start: start)
    case 0x4f: // 'O' — SS3, commonly F1-F4 and Home/End.
        guard let keycode = peerSs3Keycode(bytes[start + 2]) else { return nil }
        return (keycode, GHOSTTY_MODS_NONE, 3)
    default:
        return nil
    }
}

/// Length in bytes of a well-formed ESC-introduced control sequence that
/// begins at `start`. Returns nil when the sequence is incomplete or
/// malformed. Recognized shapes:
///   * CSI:  `\e[` parameters (0x20-0x3F) terminated by 0x40-0x7E
///   * OSC:  `\e]` body terminated by BEL (0x07) or ESC `\` (ST)
///   * DCS / SOS / PM / APC: `\eP` / `\eX` / `\e^` / `\e_` body terminated
///     by ESC `\` (ST)
///   * SS3:  `\eO` + one final byte (3 bytes total)
/// Used to forward bracketed-paste markers and other unrecognized escape
/// sequences as a single contiguous text payload instead of splitting
/// them across a lone-ESC key event and a printable body.
private func peerEscapeSequenceLength(_ bytes: [UInt8], start: Int) -> Int? {
    guard start + 1 < bytes.count, bytes[start] == 0x1b else { return nil }
    switch bytes[start + 1] {
    case 0x5b: // '[' — CSI
        var i = start + 2
        while i < bytes.count {
            let b = bytes[i]
            if (0x40...0x7e).contains(b) {
                return i - start + 1
            }
            if !(0x20...0x3f).contains(b) {
                return nil
            }
            i += 1
        }
        return nil
    case 0x5d: // ']' — OSC
        var i = start + 2
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x07 {
                return i - start + 1
            }
            if b == 0x1b, i + 1 < bytes.count, bytes[i + 1] == 0x5c {
                return i - start + 2
            }
            i += 1
        }
        return nil
    case 0x50, 0x58, 0x5e, 0x5f: // 'P' DCS, 'X' SOS, '^' PM, '_' APC
        // A viewer's terminal answers these (XTVERSION's DCS, the kitty
        // graphics APC reply). Replayed byte by byte, the ESCs become Escape
        // keys and the body becomes typed text: Claude Code clears its input
        // on the second Escape and keeps the trailing `\`.
        var i = start + 2
        while i + 1 < bytes.count {
            if bytes[i] == 0x1b {
                return bytes[i + 1] == 0x5c ? i - start + 2 : nil
            }
            i += 1
        }
        return nil
    case 0x4f: // 'O' — SS3
        guard start + 2 < bytes.count else { return nil }
        return 3
    default:
        return nil
    }
}

/// Parse an SGR mouse WHEEL report (`\e[<Pb;Px;PyM`, the DECSET 1006
/// encoding the attach-time mode replay advertises) beginning at `start`.
/// Returns the consumed byte count plus one non-precision scroll tick for
/// `ghostty_surface_mouse_scroll` — +y wheel-up / -y wheel-down and ±x for
/// the horizontal pair, mirroring Surface.zig's four/five/six/seven encode
/// directions so a report round-trips through the host at 1:1 speed.
/// Non-wheel reports (click, motion — wheel bit 0x40 clear or motion bit
/// 0x20 set), releases (`m`; wheels are press-only), and malformed or
/// frame-split sequences return nil: the caller's generic unrecognized-CSI
/// drop keeps consuming those, and FIX B's tail deferral reassembles the
/// split heads before this parser ever sees them.
private func peerSgrWheelReport(
    _ bytes: [UInt8],
    start: Int
) -> (dx: Double, dy: Double, col: Int, row: Int, consumed: Int)? {
    guard start + 2 < bytes.count,
          bytes[start] == 0x1b,
          bytes[start + 1] == 0x5b, // '['
          bytes[start + 2] == 0x3c  // '<'
    else { return nil }
    var i = start + 3
    var params: [Int] = []
    var current = 0
    var hasDigit = false
    while i < bytes.count, params.count < 3 {
        let b = bytes[i]
        switch b {
        case 0x30...0x39:
            current = current * 10 + Int(b - 0x30)
            guard current <= 0xFFFF else { return nil }
            hasDigit = true
        case 0x3b: // ';'
            guard hasDigit else { return nil }
            params.append(current)
            current = 0
            hasDigit = false
        case 0x4d: // 'M' — press-type report
            guard hasDigit else { return nil }
            params.append(current)
            guard params.count == 3 else { return nil }
            let btn = params[0]
            guard btn & 0x40 != 0, btn & 0x20 == 0 else { return nil }
            let consumed = i - start + 1
            let col = params[1]
            let row = params[2]
            switch btn & 0x03 {
            case 0:  return (0, 1, col, row, consumed)  // wheel up    (button four)
            case 1:  return (0, -1, col, row, consumed) // wheel down  (button five)
            case 2:  return (1, 0, col, row, consumed)  // wheel left  (button six)
            default: return (-1, 0, col, row, consumed) // wheel right (button seven)
            }
        default:
            return nil
        }
        i += 1
    }
    return nil
}

/// The point, in the surface's top-left-origin points that
/// `ghostty_surface_mouse_pos` takes, at the center of the 1-based cell a
/// viewer's SGR report named. Clamped into the grid so an out-of-range report
/// still lands inside the viewport. Nil when the grid has no size, as while
/// the grid and the screen disagree mid-resize.
///
/// Ghostty maps a mouse point to a cell by subtracting the window padding and
/// flooring by the cell size (renderer/size.zig). This inverts that with the
/// same padding and cell size; leaving the padding out lands one cell left
/// once the horizontal padding passes half a cell.
nonisolated func peerMouseCellPoint(
    col: Int,
    row: Int,
    columns: Int,
    rows: Int,
    cellWidth: Double,
    cellHeight: Double,
    paddingLeft: Double,
    paddingTop: Double
) -> CGPoint? {
    guard columns > 0, rows > 0, cellWidth > 0, cellHeight > 0 else { return nil }
    let clampedCol = min(max(col, 1), columns)
    let clampedRow = min(max(row, 1), rows)
    return CGPoint(
        x: paddingLeft + (Double(clampedCol) - 0.5) * cellWidth,
        y: paddingTop + (Double(clampedRow) - 0.5) * cellHeight
    )
}

/// Warp the host surface's cursor to the cell a viewer's SGR report named.
/// Returns false when Ghostty has no grid metrics, and then the cursor stays
/// where it was. A caller that dispatched the report anyway would have the
/// host encode it at that old position, a different cell of the remote TUI.
/// The metrics come from the surface itself, not the view frame, because a
/// peer-attached pane can be a background tab whose view has no laid-out
/// bounds.
@MainActor
private func movePeerMouseToReportedCell(
    _ surface: ghostty_surface_t,
    col: Int,
    row: Int
) -> Bool {
    var metrics = ghostty_surface_grid_metrics_s()
    guard ghostty_surface_grid_metrics(surface, &metrics),
          let point = peerMouseCellPoint(
              col: col,
              row: row,
              columns: Int(metrics.columns),
              rows: Int(metrics.rows),
              cellWidth: metrics.cell_width,
              cellHeight: metrics.cell_height,
              paddingLeft: metrics.padding_left,
              paddingTop: metrics.padding_top
          ) else { return false }
    ghostty_surface_mouse_pos(surface, point.x, point.y, GHOSTTY_MODS_NONE)
    return true
}

/// Parse an SGR mouse BUTTON / MOTION / RELEASE report (`\e[<Pb;Px;Py` + `M`
/// press-or-motion / `m` release, DECSET 1006). Wheel reports (Pb bit 0x40)
/// are excluded — `peerSgrWheelReport` owns those. Returns the button (nil for
/// a no-button pure-motion report, Pb low bits == 3), whether this is a motion
/// report (Pb bit 0x20), the press/release state, the 1-based cell, decoded key
/// modifiers (Pb bits 0x04/0x08/0x10 → Shift/Alt/Ctrl), and the consumed byte
/// count. Malformed / frame-split sequences return nil (the caller's generic
/// unrecognized-CSI drop consumes those; FIX B reassembles split heads before
/// this parser sees them).
private func peerSgrButtonReport(
    _ bytes: [UInt8],
    start: Int
) -> (press: Bool, motion: Bool, button: ghostty_input_mouse_button_e?,
      col: Int, row: Int, mods: ghostty_input_mods_e, consumed: Int)? {
    guard start + 2 < bytes.count,
          bytes[start] == 0x1b,
          bytes[start + 1] == 0x5b, // '['
          bytes[start + 2] == 0x3c  // '<'
    else { return nil }
    var i = start + 3
    var params: [Int] = []
    var current = 0
    var hasDigit = false
    while i < bytes.count, params.count < 3 {
        let b = bytes[i]
        switch b {
        case 0x30...0x39:
            current = current * 10 + Int(b - 0x30)
            guard current <= 0xFFFF else { return nil }
            hasDigit = true
        case 0x3b: // ';'
            guard hasDigit else { return nil }
            params.append(current)
            current = 0
            hasDigit = false
        case 0x4d, 0x6d: // 'M' press/motion, 'm' release
            guard hasDigit else { return nil }
            params.append(current)
            guard params.count == 3 else { return nil }
            let pb = params[0]
            guard pb & 0x40 == 0 else { return nil } // wheel → peerSgrWheelReport
            let button: ghostty_input_mouse_button_e?
            switch pb & 0x03 {
            case 0:  button = GHOSTTY_MOUSE_LEFT
            case 1:  button = GHOSTTY_MOUSE_MIDDLE
            case 2:  button = GHOSTTY_MOUSE_RIGHT
            default: button = nil // 3 = no button held (pure motion / mode 1003)
            }
            var rawMods = GHOSTTY_MODS_NONE.rawValue
            if (pb & 0x04) != 0 { rawMods |= GHOSTTY_MODS_SHIFT.rawValue }
            if (pb & 0x08) != 0 { rawMods |= GHOSTTY_MODS_ALT.rawValue }
            if (pb & 0x10) != 0 { rawMods |= GHOSTTY_MODS_CTRL.rawValue }
            return (
                press: b == 0x4d,
                motion: (pb & 0x20) != 0,
                button: button,
                col: params[1],
                row: params[2],
                mods: ghostty_input_mods_e(rawValue: rawMods),
                consumed: i - start + 1
            )
        default:
            return nil
        }
        i += 1
    }
    return nil
}

private func peerCsiKeySequence(
    _ bytes: [UInt8],
    start: Int
) -> (keycode: UInt32, mods: ghostty_input_mods_e, consumed: Int)? {
    let bodyStart = start + 2
    var finalIndex = bodyStart
    while finalIndex < bytes.count {
        let byte = bytes[finalIndex]
        if (0x40...0x7e).contains(byte) { break }
        finalIndex += 1
    }
    guard finalIndex < bytes.count else { return nil }

    let final = bytes[finalIndex]
    let params = peerCsiParams(Array(bytes[bodyStart..<finalIndex]))
    let keycode: UInt32?
    let modifierParam: Int?

    switch final {
    case 0x41, 0x42, 0x43, 0x44, 0x48, 0x46: // A/B/C/D/H/F
        keycode = peerCsiFinalKeycode(final)
        modifierParam = params.dropFirst().first
    case 0x5a: // 'Z' — CBT / back-tab (Shift+Tab). Bare `\e[Z` carries an
               // implicit Shift; OR in any explicit `1;mod` param modifier.
        // Without this the sequence fell through to the unrecognized-CSI drop,
        // so Shift+Tab never reached the host pane (menus/vim/claude reverse
        // navigation was dead over the relay).
        let extra = peerCsiModifier(params.dropFirst().first).rawValue
        let mods = ghostty_input_mods_e(rawValue: extra | GHOSTTY_MODS_SHIFT.rawValue)
        return (0x30, mods, finalIndex - start + 1) // kVK_Tab + Shift
    case 0x75: // 'u' — kitty keyboard protocol: CSI codepoint[:alt];mods[:event] u
        // Modified keys the relay leaves untranslated (Alt+<key>, kitty-form
        // Shift+Tab `9;2u`, Shift+<key> in report-all mode) reach here verbatim
        // and used to hit the unrecognized-CSI drop. Map the codepoint to a
        // keycode and the kitty modifier flags to ghostty mods so the host
        // pane's own encoder regenerates the right sequence for its mode.
        // Unmappable codepoints fall through to the drop branch (no regression).
        guard let ev = peerKittyUKeyEvent(bytes, bodyStart: bodyStart, finalIndex: finalIndex) else {
            return nil
        }
        return (ev.keycode, ev.mods, finalIndex - start + 1)
    case 0x7e: // '~'
        guard let first = params.first else { return nil }
        keycode = peerCsiTildeKeycode(first)
        modifierParam = params.dropFirst().first
    default:
        return nil
    }

    guard let keycode else { return nil }
    return (keycode, peerCsiModifier(modifierParam), finalIndex - start + 1)
}

/// Parse a kitty keyboard-protocol key report body (`codepoint[:alt];mods[:event]`)
/// into a (keycode, mods) key event for the subset we can faithfully replay:
/// control keys, ASCII letters, digits, space. The relay already translates the
/// common unmodified control keys and Ctrl+letter to legacy bytes; what reaches
/// here is mainly Alt/Shift-modified keys and kitty-form Shift+Tab. Key-release
/// events (kitty event type 3) and unmappable codepoints return nil (dropped —
/// no worse than the pre-fix behaviour). Release events are already stripped by
/// the relay, but the event-type guard keeps this correct if that ever changes.
private func peerKittyUKeyEvent(
    _ bytes: [UInt8],
    bodyStart: Int,
    finalIndex: Int
) -> (keycode: UInt32, mods: ghostty_input_mods_e)? {
    guard bodyStart < finalIndex else { return nil }
    let body = Array(bytes[bodyStart..<finalIndex])
    let sections = body.split(separator: 0x3b, omittingEmptySubsequences: false).map(Array.init)
    guard let cpSection = sections.first else { return nil }
    // codepoint = digits before an optional `:alternate` sub-parameter.
    let cpDigits = cpSection.split(separator: 0x3a, omittingEmptySubsequences: false)
        .first.map(Array.init) ?? cpSection
    guard let cp = peerParseDigits(cpDigits) else { return nil }
    var modValue = 1
    if sections.count > 1 {
        let sub = sections[1].split(separator: 0x3a, omittingEmptySubsequences: false).map(Array.init)
        if let m = sub.first, let mv = peerParseDigits(m) { modValue = mv }
        if sub.count > 1, peerParseDigits(sub[1]) == 3 {
            return nil // key-release event: not a press
        }
    }
    guard let keycode = peerKittyCodepointKeycode(cp) else { return nil }
    return (keycode, peerCsiModifier(modValue))
}

/// Digits-only parse of a CSI parameter slice. nil for empty / non-digit.
/// Accumulate one ASCII digit into a base-10 value, rejecting overflow.
/// These parsers run on CSI/kitty sequences the remote host controls, so a
/// crafted long-digit field would otherwise trap Swift's checked Int
/// arithmetic and crash the app (untrusted-input DoS). Returns nil on a
/// non-digit byte or on overflow.
private func peerAppendDigit(_ value: Int, _ byte: UInt8) -> Int? {
    guard byte >= 0x30, byte <= 0x39 else { return nil }
    let (product, mulOverflow) = value.multipliedReportingOverflow(by: 10)
    guard !mulOverflow else { return nil }
    let (sum, addOverflow) = product.addingReportingOverflow(Int(byte - 0x30))
    return addOverflow ? nil : sum
}

private func peerParseDigits(_ bytes: [UInt8]) -> Int? {
    guard !bytes.isEmpty else { return nil }
    var value = 0
    for b in bytes {
        guard let next = peerAppendDigit(value, b) else { return nil }
        value = next
    }
    return value
}

/// Map a kitty codepoint to its macOS virtual keycode for the replayable
/// subset (control keys, digits, ASCII letters). Returns nil for anything else.
private func peerKittyCodepointKeycode(_ cp: Int) -> UInt32? {
    switch cp {
    case 9:    return 0x30 // Tab
    case 13:   return 0x24 // Return
    case 27:   return 0x35 // Escape
    case 32:   return 0x31 // Space
    case 127:  return 0x33 // Delete (Backspace)
    case 0x30: return 0x1D // 0
    case 0x31: return 0x12 // 1
    case 0x32: return 0x13 // 2
    case 0x33: return 0x14 // 3
    case 0x34: return 0x15 // 4
    case 0x35: return 0x17 // 5
    case 0x36: return 0x16 // 6
    case 0x37: return 0x1A // 7
    case 0x38: return 0x1C // 8
    case 0x39: return 0x19 // 9
    case 0x41...0x5a: return peerLetterKeycode(cp + 0x20) // A-Z → lowercase
    case 0x61...0x7a: return peerLetterKeycode(cp)        // a-z
    default:   return nil
    }
}

/// ASCII lowercase-letter codepoint → kVK_ANSI_* keycode.
private func peerLetterKeycode(_ cp: Int) -> UInt32? {
    switch cp {
    case 0x61: return 0x00 // a
    case 0x62: return 0x0B // b
    case 0x63: return 0x08 // c
    case 0x64: return 0x02 // d
    case 0x65: return 0x0E // e
    case 0x66: return 0x03 // f
    case 0x67: return 0x05 // g
    case 0x68: return 0x04 // h
    case 0x69: return 0x22 // i
    case 0x6a: return 0x26 // j
    case 0x6b: return 0x28 // k
    case 0x6c: return 0x25 // l
    case 0x6d: return 0x2E // m
    case 0x6e: return 0x2D // n
    case 0x6f: return 0x1F // o
    case 0x70: return 0x23 // p
    case 0x71: return 0x0C // q
    case 0x72: return 0x0F // r
    case 0x73: return 0x01 // s
    case 0x74: return 0x11 // t
    case 0x75: return 0x20 // u
    case 0x76: return 0x09 // v
    case 0x77: return 0x0D // w
    case 0x78: return 0x07 // x
    case 0x79: return 0x10 // y
    case 0x7a: return 0x06 // z
    default:   return nil
    }
}

private func peerCsiParams(_ body: [UInt8]) -> [Int] {
    guard !body.isEmpty else { return [] }
    return body.split(separator: 0x3b, omittingEmptySubsequences: false).compactMap { part in
        guard !part.isEmpty else { return nil }
        var value = 0
        for byte in part {
            guard let next = peerAppendDigit(value, byte) else { return nil }
            value = next
        }
        return value
    }
}

private func peerCsiModifier(_ encoded: Int?) -> ghostty_input_mods_e {
    guard let encoded, encoded > 1 else { return GHOSTTY_MODS_NONE }
    let flags = encoded - 1
    var raw = GHOSTTY_MODS_NONE.rawValue
    if (flags & 0b001) != 0 { raw |= GHOSTTY_MODS_SHIFT.rawValue }
    if (flags & 0b010) != 0 { raw |= GHOSTTY_MODS_ALT.rawValue }
    if (flags & 0b100) != 0 { raw |= GHOSTTY_MODS_CTRL.rawValue }
    return ghostty_input_mods_e(rawValue: raw)
}

private func peerCsiFinalKeycode(_ final: UInt8) -> UInt32? {
    switch final {
    case 0x41: return 0x7e // Up
    case 0x42: return 0x7d // Down
    case 0x43: return 0x7c // Right
    case 0x44: return 0x7b // Left
    case 0x48: return 0x73 // Home
    case 0x46: return 0x77 // End
    default:   return nil
    }
}

private func peerSs3Keycode(_ final: UInt8) -> UInt32? {
    switch final {
    case 0x41: return 0x7e // Up
    case 0x42: return 0x7d // Down
    case 0x43: return 0x7c // Right
    case 0x44: return 0x7b // Left
    case 0x48: return 0x73 // Home
    case 0x46: return 0x77 // End
    case 0x50: return 0x7a // F1
    case 0x51: return 0x78 // F2
    case 0x52: return 0x63 // F3
    case 0x53: return 0x76 // F4
    default:   return nil
    }
}

private func peerCsiTildeKeycode(_ value: Int) -> UInt32? {
    switch value {
    case 1, 7: return 0x73 // Home
    case 2:    return 0x72 // Insert / Help
    case 3:    return 0x75 // Forward Delete
    case 4, 8: return 0x77 // End
    case 5:    return 0x74 // Page Up
    case 6:    return 0x79 // Page Down
    case 11:   return 0x7a // F1
    case 12:   return 0x78 // F2
    case 13:   return 0x63 // F3
    case 14:   return 0x76 // F4
    case 15:   return 0x60 // F5
    case 17:   return 0x61 // F6
    case 18:   return 0x62 // F7
    case 19:   return 0x64 // F8
    case 20:   return 0x65 // F9
    case 21:   return 0x6d // F10
    case 23:   return 0x67 // F11
    case 24:   return 0x6f // F12
    default:   return nil
    }
}

/// Number of bytes in the UTF-8 sequence whose lead byte is `byte`.
/// Returns 1 for ASCII and for stray continuation bytes.
private func peerUtf8Len(_ byte: UInt8) -> Int {
    if byte < 0x80 { return 1 }
    if byte < 0xC0 { return 1 }
    if byte < 0xE0 { return 2 }
    if byte < 0xF0 { return 3 }
    return 4
}

@MainActor
private func sendPeerKeyEvent(
    _ surface: ghostty_surface_t,
    keycode: UInt32,
    mods: ghostty_input_mods_e = GHOSTTY_MODS_NONE,
    text: String?
) {
    var keyEvent = ghostty_input_key_s()
    keyEvent.action = GHOSTTY_ACTION_PRESS
    keyEvent.keycode = keycode
    keyEvent.mods = mods
    keyEvent.consumed_mods = GHOSTTY_MODS_NONE
    keyEvent.unshifted_codepoint = 0
    keyEvent.composing = false
    if let text {
        text.withCString { ptr in
            keyEvent.text = ptr
            _ = ghostty_surface_key(surface, keyEvent)
        }
    } else {
        keyEvent.text = nil
        _ = ghostty_surface_key(surface, keyEvent)
    }
    keyEvent.action = GHOSTTY_ACTION_RELEASE
    keyEvent.text = nil
    _ = ghostty_surface_key(surface, keyEvent)
}

@MainActor
private func sendPeerCtrlLetterKey(_ surface: ghostty_surface_t, keycode: UInt32, byte: UInt8) {
    // Don't send text for Ctrl+key combos — keycode + mods +
    // unshifted_codepoint are enough for Ghostty's KeyEncoder. Adding
    // the raw control byte as text triggers Kitty-protocol double
    // encoding that leaks CSI-u sequences (e.g. "9;5u") as visible
    // text. Mirrors the de5df7d fix in GhosttyTerminalView's Ctrl
    // fast path.
    var keyEvent = ghostty_input_key_s()
    keyEvent.action = GHOSTTY_ACTION_PRESS
    keyEvent.keycode = keycode
    keyEvent.mods = GHOSTTY_MODS_CTRL
    keyEvent.consumed_mods = GHOSTTY_MODS_NONE
    keyEvent.unshifted_codepoint = UInt32(byte) + 0x60 // 0x03 → 'c'
    keyEvent.composing = false
    keyEvent.text = nil
    _ = ghostty_surface_key(surface, keyEvent)

    keyEvent.action = GHOSTTY_ACTION_RELEASE
    _ = ghostty_surface_key(surface, keyEvent)
}

/// Read the current viewport text via ghostty_surface_read_text and
/// wrap it in an ANSI clear+home prefix so the attaching client sees
/// the host's current screen instead of a blank canvas.
@MainActor
private func readPaneSnapshot(_ surface: ghostty_surface_t) -> Data? {
    let topLeft = ghostty_point_s(
        tag: GHOSTTY_POINT_VIEWPORT,
        coord: GHOSTTY_POINT_COORD_TOP_LEFT,
        x: 0, y: 0
    )
    let bottomRight = ghostty_point_s(
        tag: GHOSTTY_POINT_VIEWPORT,
        coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
        x: 0, y: 0
    )
    let selection = ghostty_selection_s(
        top_left: topLeft,
        bottom_right: bottomRight,
        rectangle: true
    )
    var out = ghostty_text_s()
    guard ghostty_surface_read_text(surface, selection, &out) else { return nil }
    defer { ghostty_surface_free_text(surface, &out) }
    let raw: Data
    if let ptr = out.text, out.text_len > 0 {
        raw = Data(bytes: ptr, count: Int(out.text_len))
    } else {
        // A successful read of an empty viewport is a real blank screen. It
        // still needs clear+home so a resume-heal replaces the viewer's old
        // contents instead of treating the surface as absent.
        raw = Data()
    }
    // Convert bare LFs to CR+LF so each line lands on column 0 in the
    // remote terminal emulator. Already-CRLF input is left untouched.
    var body = Data()
    body.reserveCapacity(raw.count + 16)
    var prev: UInt8 = 0
    for b in raw {
        if b == 0x0a && prev != 0x0d {
            body.append(0x0d)
        }
        body.append(b)
        prev = b
    }

    var snapshot = Data()
    snapshot.append(contentsOf: [0x1b, 0x5b, 0x32, 0x4a]) // ESC [ 2 J — clear screen
    snapshot.append(contentsOf: [0x1b, 0x5b, 0x48])       // ESC [ H   — cursor home
    snapshot.append(body)
    return snapshot
}

/// The attach-time screen: the same styled VT reconstruction the resync heal
/// sends, so a viewer opening a pane sees its colors. The plain-text read is
/// kept only for a surface whose VT read fails.
@MainActor
private func readPaneAttachSnapshot(_ surface: ghostty_surface_t) -> Data? {
    readPaneSnapshotWithRawOutputSequence(surface)?.bytes ?? readPaneSnapshot(surface)
}

private let peerTerminalClearHome = Data([0x1B, 0x5B, 0x32, 0x4A, 0x1B, 0x5B, 0x48])

/// The post-resize screen with colors. Trailing blank rows are trimmed because
/// shells and TUIs redraw on SIGWINCH relative to the cursor, which must stay
/// on the last content row as it does in the plain-text snapshot. The row
/// count comes from the terminal grid because grid resizes apply asynchronously
/// on the IO thread, so the surface's target size does not say how many rows
/// the grid has yet.
/// The styled dump breaks soft-wrapped rows while the plain dump joins them.
/// When the width changes and their line structure differs, the plain dump is
/// used because the viewer can re-wrap it at its own width.
@MainActor
private func readPaneResizeSnapshot(_ surface: ghostty_surface_t, widthChanged: Bool) -> Data? {
    var bar = ghostty_surface_scrollbar_s()
    guard ghostty_surface_scrollbar(surface, &bar), bar.len > 0 else {
        return readPaneSnapshot(surface)
    }
    var out = ghostty_text_s()
    guard ghostty_surface_read_screen_tail_vt(surface, UInt(bar.len), 512 * 1_024, &out) else {
        return readPaneSnapshot(surface)
    }
    defer { ghostty_surface_free_text(surface, &out) }
    // An empty read is a real blank screen and still needs clear+home.
    var styledBody = Data()
    if let text = out.text, out.text_len > 0 {
        styledBody = peerTerminalTrimTrailingBlankRows(Data(bytes: text, count: Int(out.text_len)))
    }
    if widthChanged, let plain = readPaneSnapshot(surface) {
        let plainBody = plain.dropFirst(peerTerminalClearHome.count)
        if !peerTerminalDumpsShareLineStructure(styled: styledBody, plain: Data(plainBody)) {
            return plain
        }
    }
    return peerTerminalClearHome + styledBody
}

@MainActor
private func readPaneSnapshotWithRawOutputSequence(
    _ surface: ghostty_surface_t
) -> (bytes: Data, rawEnd: UInt64)? {
    var out = ghostty_text_s()
    var rawEnd: UInt64 = 0
    guard ghostty_surface_read_screen_tail_vt_with_output_sequence(
        surface, 1_024, 512 * 1_024, &out, &rawEnd
    ) else {
        return nil
    }
    defer { ghostty_surface_free_text(surface, &out) }
    var snapshot = Data([0x1B, 0x5B, 0x32, 0x4A, 0x1B, 0x5B, 0x48])
    if let text = out.text, out.text_len > 0 {
        snapshot.append(Data(bytes: text, count: Int(out.text_len)))
    }
    return (snapshot, rawEnd)
}

/// Bytes a scrollback window read may format before Ghostty halves the rows
/// it reads. Large enough for `peerScrollbackMaxRows` rows of plain shell
/// output, so the cap only bites on heavily styled history.
private let peerScrollbackReadMaxBytes = 8 * 1_024 * 1_024

/// History rows a viewer can browse, the daemon's ceiling
/// (`SCROLLBACK_ROWS_MAX`). Each window formats every row below it on the
/// main actor, so this also bounds the cost of the deepest step.
let peerScrollbackMaxRows = 10_000

/// The scrollback window a viewer's `ScrollbackRequest` asks for: one
/// screenful whose bottom sits `offsetRows` above the live screen's bottom,
/// the window the daemon renders from its own screen model
/// (`scrollback_render`). Offset 0 is the live screen, which ends a browse.
@MainActor
private func readPaneScrollbackWindow(_ surface: ghostty_surface_t, offsetRows: UInt32) -> PeerSurfaceScrollback? {
    var bar = ghostty_surface_scrollbar_s()
    guard ghostty_surface_scrollbar(surface, &bar), bar.len > 0 else { return nil }
    let screenRows = Int(bar.len)
    let historyRows = min(bar.total > bar.len ? Int(bar.total - bar.len) : 0, peerScrollbackMaxRows)
    if offsetRows > 0 && historyRows == 0 {
        // No history, as on the alternate screen: the daemon answers the same.
        return PeerSurfaceScrollback(ansi: Data(), effectiveOffset: 0, atTop: true, totalRows: 0)
    }
    let offset = min(Int(offsetRows), historyRows)
    var out = ghostty_text_s()
    guard ghostty_surface_read_screen_tail_vt(
        surface, UInt(offset + screenRows), UInt(peerScrollbackReadMaxBytes), &out
    ) else {
        return nil
    }
    defer { ghostty_surface_free_text(surface, &out) }
    var tail = Data()
    if let text = out.text, out.text_len > 0 {
        tail = Data(bytes: text, count: Int(out.text_len))
    }
    return peerScrollbackWindow(
        tail: tail, screenRows: screenRows, offset: offset,
        requestedOffset: offsetRows, historyRows: historyRows
    )
}

/// Cuts one screenful off the top of a VT tail of `offset + screenRows`
/// rows. Ghostty exports only a tail read, so the window is the first
/// `screenRows` rows of a tail that ends at the live screen's bottom. The
/// untrimmed VT tail separates rows with CR LF and puts none after the last
/// row, so its row count is exact.
///
/// Trailing blank rows are trimmed, as the daemon's render trims them, so the
/// cursor stays on the last content row when the live screen comes back.
///
/// When the byte cap made Ghostty halve the rows it read, no window at this
/// offset fits. The answer then changes nothing on screen and reports the
/// top, so the view does not jump toward the live screen.
func peerScrollbackWindow(
    tail: Data, screenRows: Int, offset: Int, requestedOffset: UInt32, historyRows: Int
) -> PeerSurfaceScrollback {
    var rows: [Data] = []
    var start = tail.startIndex
    var index = tail.startIndex
    while index < tail.endIndex {
        let next = tail.index(after: index)
        if tail[index] == 0x0D, next < tail.endIndex, tail[next] == 0x0A {
            rows.append(tail[start..<index])
            index = tail.index(after: next)
            start = index
        } else {
            index = next
        }
    }
    rows.append(tail[start..<tail.endIndex])
    let total = UInt32(clamping: historyRows)
    guard rows.count >= offset + screenRows else {
        return PeerSurfaceScrollback(
            ansi: Data(), effectiveOffset: UInt32(clamping: offset), atTop: true, totalRows: total
        )
    }
    let body = Data(rows.prefix(screenRows).joined(separator: Data([0x0D, 0x0A])))
    // Home, then erase below, as the daemon's render starts. ED 2 would push
    // the window on screen into the viewer's scrollback, so every browsed
    // window would show up there again after the browse.
    var ansi = Data([0x1B, 0x5B, 0x48, 0x1B, 0x5B, 0x4A])
    ansi.append(peerTerminalTrimTrailingBlankRows(body))
    // The tail carries cell styles across rows; the window cuts them off.
    ansi.append(contentsOf: [0x1B, 0x5B, 0x30, 0x6D])
    return PeerSurfaceScrollback(
        ansi: ansi,
        effectiveOffset: UInt32(clamping: offset),
        atTop: offset >= historyRows || offset < Int(requestedOffset),
        totalRows: total
    )
}

/// Drops only the CR LF pairs at the end of a VT dump. Ghostty can emit blank
/// rows as CR LF; interior blank lines and trailing SGR sequences are content.
func peerTerminalTrimTrailingBlankRows(_ vt: Data) -> Data {
    var end = vt.endIndex
    while end - vt.startIndex >= 2,
          vt[end - 2] == 0x0D, vt[end - 1] == 0x0A {
        end -= 2
    }
    return Data(vt[vt.startIndex..<end])
}

/// Whether two screen dumps have the same number of lines once trailing blank
/// rows are ignored. Inputs are bodies without the clear+home prefix.
func peerTerminalDumpsShareLineStructure(styled: Data, plain: Data) -> Bool {
    func lineCount(_ dump: Data) -> Int {
        let body = peerTerminalTrimTrailingBlankRows(dump)
        return body.isEmpty ? 0 : body.reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) }
    }
    return lineCount(styled) == lineCount(plain)
}

/// Recreates the source pane's default terminal colors before replaying its
/// cells into a relay viewer. Most terminal cells use the default palette,
/// while TUIs such as Codex paint selected surfaces with an explicit color.
/// Without this prefix a dark viewer resolves the default cells locally but
/// preserves the host's explicit light composer color, producing a mixed
/// light/dark screen.
func peerTerminalPalettePrefix(foreground: NSColor, background: NSColor) -> Data {
    func oscRGB(_ color: NSColor) -> String {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        func component(_ value: CGFloat) -> String {
            let byte = min(255, max(0, Int((value * 255).rounded())))
            return String(format: "%02x%02x", byte, byte)
        }

        return "rgb:\(component(rgb.redComponent))/\(component(rgb.greenComponent))/\(component(rgb.blueComponent))"
    }

    let sequence =
        "\u{1b}]10;\(oscRGB(foreground))\u{7}" +
        "\u{1b}]11;\(oscRGB(background))\u{7}"
    return Data(sequence.utf8)
}

private func surfaceIDBytes(_ id: UUID) -> Data {
    withUnsafeBytes(of: id.uuid) { Data($0) }
}

private func peerUUID(_ bytes: Data) -> UUID? {
    guard bytes.count == 16 else { return nil }
    let tuple = bytes.withUnsafeBytes { raw -> uuid_t in
        let b = raw.bindMemory(to: UInt8.self)
        return (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
    }
    return UUID(uuid: tuple)
}

private func peerDataFromHex(_ value: String) -> Data? {
    guard !value.isEmpty, value.count.isMultiple(of: 2) else { return nil }
    var data = Data()
    var index = value.startIndex
    while index < value.endIndex {
        let next = value.index(index, offsetBy: 2)
        guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
        data.append(byte)
        index = next
    }
    return data
}

private func wireAvailability(_ value: PeerPortAvailability) -> Termmesh_Peer_V1_PortAvailability {
    switch value {
    case .available: return .available
    case .stale: return .stale
    case .unavailable: return .unavailable
    }
}

private func wireAddressFamily(_ value: PeerPortAddressFamily) -> Termmesh_Peer_V1_PortAddressFamily {
    switch value {
    case .ipv4: return .ipv4
    case .ipv6: return .ipv6
    case .unknown: return .unspecified
    }
}

private extension PeerPortScope {
    var workspaceBytes: Data {
        if case .surface(let workspaceID, _) = self { return surfaceIDBytes(workspaceID) }
        return Data()
    }

    var surfaceBytes: Data {
        if case .surface(_, let surfaceID) = self { return surfaceIDBytes(surfaceID) }
        return Data()
    }

    var isHostDocker: Bool {
        if case .hostDocker = self { return true }
        return false
    }
}

final class WeakRef<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T? = nil) { self.value = value }
}

/// What this Mac knows about the machine that owns one of its relay panes.
struct PaneOriginFacts: Equatable {
    /// The owner's machine key from the relay's handshake; empty if it sent none.
    let machineKey: Data
    let ownerSurfaceID: Data
    /// The socket on the owner's filesystem, or nil when this Mac reached the
    /// owner through a socket path of its own (a direct spec), which names
    /// nothing on the owner.
    let ownerSocket: String?
    let displayNameHint: String
    /// The relay ends at this Mac (its daemon or its own peer server).
    let ownerIsThisMac: Bool

    @MainActor
    init(session: PeerPaneSession) {
        self.init(
            machineKey: session.relaySession.hostMachineKey,
            ownerSurfaceID: session.originSurface.surfaceID,
            spec: session.originSpec,
            ownerIsThisMac: session.originSpec.targetsThisMac
        )
    }

    init(machineKey: Data, ownerSurfaceID: Data, spec: PeerPaneHostSpec, ownerIsThisMac: Bool = false) {
        self.machineKey = machineKey
        self.ownerSurfaceID = ownerSurfaceID
        self.ownerIsThisMac = ownerIsThisMac
        switch spec {
        case .ssh(_, let remoteSockPath, _, _):
            ownerSocket = remoteSockPath
            displayNameHint = spec.hostKey.shortLabel
        case .direct:
            ownerSocket = nil
            displayNameHint = ""
        }
    }

    /// The wire form for a viewer. A leaf whose owner cannot be located is
    /// still sent, marked unavailable, so the viewer shows it as blocked
    /// instead of losing it.
    static func wire(_ facts: PaneOriginFacts?, exportEnabled: Bool) -> Termmesh_Peer_V1_PaneOrigin {
        var origin = Termmesh_Peer_V1_PaneOrigin()
        guard exportEnabled else {
            origin.unavailable = .exportDisabled
            return origin
        }
        guard let facts else {
            origin.unavailable = .ownerIdentityUnknown
            return origin
        }
        origin.displayNameHint = facts.displayNameHint
        let key = PeerMachineKey.validated(facts.machineKey)
        guard !key.isEmpty,
              !facts.ownerSurfaceID.isEmpty,
              let socket = facts.ownerSocket, socket.hasPrefix("/")
        else {
            origin.unavailable = .ownerIdentityUnknown
            return origin
        }
        origin.machineKey = key
        origin.surfaceID = facts.ownerSurfaceID
        origin.ownerSocket = socket
        return origin
    }
}
