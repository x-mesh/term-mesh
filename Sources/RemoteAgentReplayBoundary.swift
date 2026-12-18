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

    /// The most the new attach can have replayed, or nil when it streams from
    /// another process than the retired attach did.
    ///
    /// When both attaches name their process (`AttachResult.
    /// process_instance_id`), those ids decide: the host respawning a surface
    /// under the same surface id restarts its seqs at 0 with a new id, so a
    /// differing id means the seqs cannot be compared at all. When either
    /// attach lacks one (a host that predates the field), an unchanged host
    /// instance is the best proof left that a whole-ring attach shares the
    /// retired seq space at that distance.
    nonisolated static func replayLimit(
        newAttachReplaysWholeRing: Bool,
        retiredHostInstanceID: Data,
        newHostInstanceID: Data,
        retiredProcessInstanceID: Data = Data(),
        newProcessInstanceID: Data = Data()
    ) -> UInt64? {
        if !retiredProcessInstanceID.isEmpty, !newProcessInstanceID.isEmpty {
            guard newProcessInstanceID == retiredProcessInstanceID else { return nil }
            return newAttachReplaysWholeRing ? wholeRingMaxReplayBytes : maxReplayBytes
        }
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
    /// Accepted residual risk, only against a host that does not report
    /// `AttachResult.process_instance_id` (see `replayLimit`): seqs restart at
    /// 0 each time the host spawns a surface, so a surface ensured again under
    /// the same surface id within the carry deadline, with a new attach
    /// starting between `retiredInitialSeq` and `appliedHostSeq`, passes as one
    /// seq space. The misread stays within `maxReplayBytes` unless the host
    /// instance is unchanged and the new attach replayed the whole ring.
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
