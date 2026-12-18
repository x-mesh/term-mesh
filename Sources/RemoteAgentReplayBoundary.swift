import Foundation

/// Where a rebuilt peer agent pane's replay stops repeating what the retired
/// pane already consumed. All seqs are host-absolute (`PtyChunk.seq` space).
enum RemoteAgentReplayBoundary {
    /// A fresh agent attach replays at most the ring tail the daemon sends a
    /// new consumer (`FRESH_ATTACH_REPLAY_BYTES`, whose chunks never exceed
    /// `READ_BUF_SIZE`, both 64 KiB in `daemon/term-meshd/src/peer/surface.rs`).
    static let maxReplayBytes: UInt64 = 64 * 1024

    /// An agent attach that asks for the whole ring replays at most the
    /// largest ring a daemon accepts (`REPLAY_CAPACITY_MAX_BYTES`, 64 MiB in
    /// `daemon/term-meshd/src/peer/surface.rs`).
    static let wholeRingMaxReplayBytes: UInt64 = 64 * 1024 * 1024

    /// The most the new attach can have replayed. A whole-ring attach can
    /// reach back past the fresh tail, but only an unchanged host instance
    /// proves the two attaches share one seq space at that distance: a
    /// restarted host starts its surfaces at seq 0 again, so a ring that
    /// never wrapped would otherwise read as the same stream.
    nonisolated static func replayLimit(
        newAttachReplaysWholeRing: Bool,
        retiredHostInstanceID: Data,
        newHostInstanceID: Data
    ) -> UInt64 {
        guard newAttachReplaysWholeRing,
              !newHostInstanceID.isEmpty,
              newHostInstanceID == retiredHostInstanceID
        else { return maxReplayBytes }
        return wholeRingMaxReplayBytes
    }

    /// Bytes at the start of the new attach that the retired consumer already
    /// applied. Nil when the two attaches cannot share one seq space: the new
    /// attach starts after the boundary (a gap), before the retired attach's
    /// own start (a fresh tail never moves backwards on a live host, so the
    /// host restarted), or further back than any fresh attach replays.
    ///
    /// Accepted residual risk: seqs restart at 0 each time the host daemon
    /// spawns a surface, and `SurfaceInfo` carries no instance id, so a host
    /// restart that recreates the same surface id within the carry deadline,
    /// with a new attach starting between `retiredInitialSeq` and
    /// `appliedHostSeq`, passes as one seq space. The misread stays within `maxReplayBytes` (a whole-ring
    /// limit needs a matching host instance id), and agent surfaces
    /// use restart policy `.never`, so a restarted host normally reports
    /// them missing instead.
    nonisolated static func historyBytes(
        appliedHostSeq: UInt64,
        retiredInitialSeq: UInt64,
        newInitialSeq: UInt64,
        replayLimit: UInt64 = maxReplayBytes
    ) -> UInt64? {
        guard newInitialSeq >= retiredInitialSeq,
              newInitialSeq <= appliedHostSeq
        else { return nil }
        let history = appliedHostSeq - newInitialSeq
        return history <= replayLimit ? history : nil
    }
}
