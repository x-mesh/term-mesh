//! Host-side surfaces backed by real PTYs (Phase 2.3B).
//!
//! A `PtySurface` wraps a forked child attached to a PTY master fd.
//! PTY output is fan-out to all attached clients via `tokio::broadcast`;
//! client input goes to the master via blocking `write(2)`.
//!
//! `PtyManager` owns the registry of live surfaces. For Phase 2.3B-a
//! we eagerly spawn a single default surface running `$SHELL -l`, with
//! a stable surface_id so clients can list + attach deterministically.
//!
//! Since the peer agent surface work, a `PtySurface` can also front a
//! NON-PTY child ([`SurfaceKind::Agent`]): a `tm-agent-bridge`-shaped
//! process owned through plain stdio pipes, whose stdout is a
//! line-oriented NDJSON event stream. The byte-stream plumbing —
//! broadcast fan-out, replay ring, `byte_seq`, `dead`/`dead_notify` — is
//! shared verbatim; only the PTY-specific state (master fd, query filter,
//! winsize arbitration, screen model) is absent, encapsulated behind
//! [`SurfaceIo`] so callers keep a single `Arc<PtySurface>` type.

use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::os::unix::io::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, PoisonError, RwLock, Weak};
use std::time::Duration;

use peer_proto::v1::SurfaceInfo;
use sha2::{Digest, Sha256};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::sync::{broadcast, watch, Notify};

use super::pty;
use super::query_filter::{LiveQuery, LiveQueryKind, ModeEvent, QueryFilter};

// 64 KiB (was 4096): read the PTY master in larger gulps so an output flood
// produces fewer, larger PtyChunks instead of thousands of tiny ones. Each
// chunk costs a frame + a relay-writer queue slot + a broadcast send, so this
// coalescing removes the per-chunk overhead that made post-interrupt drain
// scale super-linearly (a 3 MB flood took 8–30s to drain after Ctrl+C).
// Measured: 3.4 MB burst drain ~9s → ~1s, 35 MB → ~3.7s. Interactive latency
// is unaffected (read returns only what is already available, no batching
// delay) and peak host RSS rose ~30 MB under a 35 MB flood, reclaimed after.
const READ_BUF_SIZE: usize = 65536;
const BROADCAST_BATCH_MAX_BYTES: usize = READ_BUF_SIZE;
const BROADCAST_BATCH_WINDOW: Duration = Duration::from_millis(50);
/// A batch still waiting for more bytes goes out once the PTY has given
/// nothing for this long. Output that keeps coming refills the PTY within
/// microseconds, so a flood still leaves in 64 KiB batches under the window
/// above; only the tail of a burst stops waiting. Without it the last
/// partial batch of every burst waited out the whole window: measured on a
/// 12.6 MB `cat` in a relay pane, the viewer got its last byte 52 ms after
/// the command ended, 6 ms with a 5 ms window.
const BROADCAST_BATCH_QUIET: Duration = Duration::from_millis(3);
const INTERACTIVE_OUTPUT_EPOCH: Duration = Duration::from_millis(50);
const INTERACTIVE_OUTPUT_BUDGET_BYTES: usize = 4 * 1024;
static MONOTONIC_ORIGIN: OnceLock<std::time::Instant> = OnceLock::new();

fn monotonic_now_nanos() -> u64 {
    MONOTONIC_ORIGIN
        .get_or_init(std::time::Instant::now)
        .elapsed()
        .as_nanos()
        .min(u64::MAX as u128 - 1) as u64
        + 1
}

fn unix_now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_millis() as u64)
}
/// Upper bound on one AGENT-surface chunk. The PTY path is structurally
/// bounded by `READ_BUF_SIZE`; an agent line has no such physics — a single
/// NDJSON event (a huge tool_result) can exceed the wire's
/// `MAX_FRAME_BYTES` (16 MiB), and every downstream path wraps exactly one
/// chunk per `PtyData` frame (live relay, attach replay — the ring's
/// tail/resume cuts never merge chunks). One oversized frame errors at
/// `write_envelope`, which kills the writer and with it EVERY surface on
/// that peer connection; worse, the chunk then sits in the replay ring, so
/// each reattach replays the killer — a reconnect kill-loop that only ends
/// when new output pushes it past the fresh-attach tail budget. Splitting
/// an oversized line into consecutive `<= AGENT_CHUNK_MAX_BYTES` chunks
/// keeps every frame far under the limit. The cost: chunk boundary == line
/// boundary now holds only for lines that fit, so a fresh-attach tail can
/// cut MID-line on an oversized one — which the viewer's decoder already
/// tolerates (it drops unparseable partial lines the same way it skips
/// `[bridge]` noise, and its own oversized-line guard bounds what it will
/// reassemble). Same value as `READ_BUF_SIZE` so both surface kinds make
/// the same structural promise downstream.
const AGENT_CHUNK_MAX_BYTES: usize = READ_BUF_SIZE;
/// Per-agent ordered input backlog. A full queue refuses the input instead of
/// waiting, so socket control traffic stays independent of a child that
/// stopped consuming stdin.
const AGENT_INPUT_QUEUE_CAPACITY: usize = 16;
/// Recent agent stderr retained for the one terminal lifecycle receipt. The
/// live debug stream still receives every chunk; this tail makes the reason
/// visible at info/warn level when stdout closes hours later.
const AGENT_STDERR_TAIL_BYTES: usize = 8 * 1024;
/// Fan-out channel capacity. If a slow subscriber falls behind by this many
/// chunks, it starts getting `RecvError::Lagged` on `recv()`; the connection
/// layer handles that as a gap (eventual reconnect will re-snapshot).
// EXPERIMENT: 64 (was 1024). With READ_BUF now 64 KiB, 1024 chunks let the host
// buffer up to ~64 MB of unrendered output ahead of a viewer, so a Ctrl+C could
// still take ~10s while that backlog drained. Capping at 64 chunks keeps the
// ahead-buffer near the pre-coalescing ~4 MB, bounding post-interrupt drain.
pub(super) const BROADCAST_CAPACITY: usize = 64;
/// The PTY pump hands a burst to the reader in pieces of at least this many
/// bytes, so the reader wakes once per piece rather than once per PTY read.
/// With 32 KiB and the linger below, a 12.8 MB `cat` in a daemon pane took
/// about 122 ms on an Apple M-series Mac, against about 139 ms for a reader
/// thread that processed each PTY read itself.
const PTY_PUMP_FLUSH_BYTES: usize = 32 * 1024;
/// How long the pump waits for more output after a read finds the PTY empty
/// before it hands over a part piece. A child that is still writing refills
/// the PTY within microseconds; one byte of key echo waits this long at most.
const PTY_PUMP_LINGER: Duration = Duration::from_micros(50);
/// How often a reader that stops its pump checks whether the pump is done.
const PTY_PUMP_STOP_POLL: Duration = Duration::from_millis(1);
/// macOS reports EIO between a child's fork and exec as well as at the end,
/// and poll reports such a PTY readable at once: wait this long, not spin.
const PTY_EIO_RETRY: Duration = Duration::from_millis(1);
/// The reader thread feeds the screen engine, so it gets the stack a tokio
/// worker has; the pump only copies bytes.
const PTY_READER_STACK_BYTES: usize = 2 << 20;
const PTY_PUMP_STACK_BYTES: usize = 256 << 10;
/// Default bytes of recent PTY output replayed to a newly attached relay.
/// This covers the common "shell prompt printed before the SSH relay
/// attached" case without turning the daemon into an unbounded terminal
/// scrollback store. Overridable at startup via `TERMMESH_PEER_REPLAY_BYTES`
/// and at runtime via the `peer.replay_capacity` RPC / `tm-agent daemon
/// replay-capacity --set`.
///
/// Raised from 1 MiB to 32 MiB (2026-07-21) after a measured bulk-flood
/// relay run lost ~23 MB of output that had already scrolled out of a 1 MiB
/// ring before the relay could resume/replay it; 32 MiB comfortably covers
/// that flood plus headroom. 64 MiB was rejected as the default — it doubles
/// the standing per-surface cost below for a case 32 MiB already covers.
///
/// Standing memory cost: `ReplayBuffer` (below) does NOT eagerly
/// pre-allocate this many bytes. It is a `VecDeque<PtyChunk>` that grows
/// lazily as PTY output actually arrives via `push`, trimming from the front
/// once buffered bytes exceed the capacity — so an idle or low-output
/// surface costs close to nothing. This constant is a per-surface *upper
/// bound*: a surface that has produced at least this much output pins up to
/// this many bytes (plus `PtyChunk`/`VecDeque` overhead) for as long as it
/// stays attached-replay-eligible, and that cost multiplies by the number of
/// concurrently live surfaces.
const REPLAY_CAPACITY_DEFAULT_BYTES: usize = 32 * 1024 * 1024; // 32 MiB
/// Bytes of recent PTY output a *fresh* attach (one that sends no
/// `resume_from_seq`) is replayed, independent of the ring's capacity above.
///
/// These are deliberately two numbers. The capacity is sized for *resume*:
/// after a bulk-flood gap the client asks for an exact range and the ring must
/// still hold it, hence 32 MiB. A fresh attach has no such range to ask for —
/// it only needs enough trailing output to render a sane screen, the "shell
/// prompt printed before the SSH relay attached" case the capacity doc
/// describes. Handing it the entire ring instead meant re-opening a surface
/// that had once run something noisy re-streamed megabytes, which reads on
/// screen as the old command scrolling past all over again.
///
/// 64 KiB matches the macOS host's own replay ring
/// (`GhosttyPaneSurfaceProvider.swift`'s `replayCapacityBytes`), so the two
/// host implementations hand a fresh viewer a comparable amount of history.
const FRESH_ATTACH_REPLAY_BYTES: usize = 64 * 1024; // 64 KiB
/// Bound the retained metadata for terminals that emit many tiny PTY reads.
const PTY_REPLAY_BLOCK_BYTES: usize = 4 * 1024;
/// How much of each replay ring [`PtyManager::handoff_trial`] carries.
const TRIAL_REPLAY_BYTES: usize = 64 * 1024;
/// Lower bound accepted for the replay capacity (env or RPC/CLI set).
const REPLAY_CAPACITY_MIN_BYTES: usize = 4 * 1024; // 4 KiB
/// Upper bound accepted for the replay capacity (env or RPC/CLI set).
/// Kept above `REPLAY_CAPACITY_DEFAULT_BYTES` so the default is always a
/// valid, non-clamped value for `parse_and_clamp_replay_bytes` /
/// `set_replay_capacity`.
const REPLAY_CAPACITY_MAX_BYTES: usize = 64 * 1024 * 1024; // 64 MiB

/// Grace window a forced terminate (`shutdown_forcibly`) gives a child to
/// honor SIGHUP and exit on its own before escalating to SIGKILL: poll
/// `FORCE_KILL_GRACE_POLLS` times, `FORCE_KILL_GRACE_INTERVAL` apart
/// (≈100 ms total worst case). A cooperative shell exits on the first poll;
/// only a child that ignores/outlives SIGHUP (observed: macOS forkpty
/// session leaders) pays the full window before it is force-killed.
const FORCE_KILL_GRACE_POLLS: u32 = 10;
const FORCE_KILL_GRACE_INTERVAL: std::time::Duration = std::time::Duration::from_millis(10);

/// Bound on the post-SIGKILL reap. Generous next to the pre-kill grace window
/// (a SIGKILLed child normally goes on the first poll) but finite, because the
/// teardown path must never be able to block its caller forever.
const REAP_AFTER_KILL_POLLS: u32 = 50;
const REAP_AFTER_KILL_INTERVAL: std::time::Duration = std::time::Duration::from_millis(20);

/// Process-wide replay buffer capacity, in bytes. Every `PtySurface`'s
/// `ReplayBuffer::push` reads this on each call, so a runtime change via
/// `set_replay_capacity` takes effect for all surfaces on their next PTY
/// write without needing to walk/trim existing buffers up front.
static REPLAY_CAPACITY: AtomicUsize = AtomicUsize::new(REPLAY_CAPACITY_DEFAULT_BYTES);

/// Parse a `TERMMESH_PEER_REPLAY_BYTES`-style value (plain byte count, no
/// suffix) and clamp it to `[REPLAY_CAPACITY_MIN_BYTES,
/// REPLAY_CAPACITY_MAX_BYTES]`. Returns `(clamped_value, was_clamped)` on
/// success. Split out of `init_replay_capacity_from_env` so it's testable
/// without touching process env vars.
fn parse_and_clamp_replay_bytes(raw: &str) -> Result<(usize, bool), String> {
    let n: usize = raw
        .trim()
        .parse()
        .map_err(|e| format!("not a byte count: {e}"))?;
    let clamped = n.clamp(REPLAY_CAPACITY_MIN_BYTES, REPLAY_CAPACITY_MAX_BYTES);
    Ok((clamped, clamped != n))
}

/// Read `TERMMESH_PEER_REPLAY_BYTES` and apply it to the process-wide replay
/// capacity. Called once at daemon startup. Unset keeps the compiled-in
/// default; unparsable or out-of-range values fall back to the default (resp.
/// clamp to range) with a `tracing::warn!`.
pub fn init_replay_capacity_from_env() {
    let Ok(raw) = std::env::var("TERMMESH_PEER_REPLAY_BYTES") else {
        return;
    };
    match parse_and_clamp_replay_bytes(&raw) {
        Ok((clamped, was_clamped)) => {
            if was_clamped {
                tracing::warn!(
                    "TERMMESH_PEER_REPLAY_BYTES={raw:?} out of range [{REPLAY_CAPACITY_MIN_BYTES}, {REPLAY_CAPACITY_MAX_BYTES}], clamped to {clamped}"
                );
            }
            REPLAY_CAPACITY.store(clamped, Ordering::Relaxed);
        }
        Err(e) => {
            tracing::warn!(
                "TERMMESH_PEER_REPLAY_BYTES={raw:?} invalid ({e}), using default {REPLAY_CAPACITY_DEFAULT_BYTES}"
            );
        }
    }
}

/// Current replay buffer capacity, in bytes.
pub fn replay_capacity() -> usize {
    REPLAY_CAPACITY.load(Ordering::Relaxed)
}

/// Set the replay buffer capacity at runtime. Rejects values outside
/// `[REPLAY_CAPACITY_MIN_BYTES, REPLAY_CAPACITY_MAX_BYTES]` with an error
/// message instead of silently clamping, since this is an explicit
/// user-triggered action (RPC/CLI) rather than a background env read.
/// Returns `(old, new)` on success.
pub fn set_replay_capacity(bytes: usize) -> Result<(usize, usize), String> {
    if !(REPLAY_CAPACITY_MIN_BYTES..=REPLAY_CAPACITY_MAX_BYTES).contains(&bytes) {
        return Err(format!(
            "replay capacity must be between {REPLAY_CAPACITY_MIN_BYTES} and {REPLAY_CAPACITY_MAX_BYTES} bytes (got {bytes})"
        ));
    }
    let old = REPLAY_CAPACITY.swap(bytes, Ordering::Relaxed);
    Ok((old, bytes))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PtyChunk {
    pub seq: u64,
    pub bytes: Vec<u8>,
}

#[derive(Debug, PartialEq, Eq)]
enum PtyBroadcastBatchOutput {
    None,
    One(PtyChunk),
    Two(PtyChunk, PtyChunk),
}

#[derive(Default)]
struct PtyBroadcastBatch {
    pending: Option<PtyChunk>,
    deadline: Option<tokio::time::Instant>,
    interactive_until: Option<tokio::time::Instant>,
    interactive_immediate_bytes: usize,
    interactive_bypass_active: bool,
    /// When the pending batch goes out if no more output comes; only
    /// meaningful while `pending` holds bytes.
    quiet_due: Option<tokio::time::Instant>,
}

impl PtyBroadcastBatch {
    /// The next time the reader must flush: the window's end, or earlier
    /// once the pending batch has seen no new output for
    /// [`BROADCAST_BATCH_QUIET`].
    fn deadline(&self) -> Option<tokio::time::Instant> {
        let quiet = self.pending.as_ref().and(self.quiet_due);
        match (self.deadline, quiet) {
            (Some(window), Some(quiet)) => Some(window.min(quiet)),
            (window, quiet) => window.or(quiet),
        }
    }

    fn submit_at(
        &mut self,
        chunk: PtyChunk,
        now: tokio::time::Instant,
        interactive: bool,
    ) -> PtyBroadcastBatchOutput {
        self.quiet_due = Some(now + BROADCAST_BATCH_QUIET);
        let interactive_active = self.interactive_until.is_some_and(|until| now < until);
        if interactive && !interactive_active {
            self.interactive_until = Some(now + INTERACTIVE_OUTPUT_EPOCH);
            self.interactive_immediate_bytes = 0;
            self.interactive_bypass_active = true;
            if self.deadline.is_none() {
                self.deadline = Some(now + BROADCAST_BATCH_WINDOW);
            }
        }
        if self.interactive_until.is_some_and(|until| now < until) && self.interactive_bypass_active
        {
            let immediate_bytes = self.pending.as_ref().map_or(chunk.bytes.len(), |pending| {
                pending.bytes.len().saturating_add(chunk.bytes.len())
            });
            if self
                .interactive_immediate_bytes
                .saturating_add(immediate_bytes)
                <= INTERACTIVE_OUTPUT_BUDGET_BYTES
            {
                self.interactive_immediate_bytes = self
                    .interactive_immediate_bytes
                    .saturating_add(immediate_bytes);
                return match self.pending.take() {
                    None => PtyBroadcastBatchOutput::One(chunk),
                    Some(mut pending)
                        if pending.seq + pending.bytes.len() as u64 == chunk.seq
                            && pending.bytes.len() + chunk.bytes.len()
                                <= BROADCAST_BATCH_MAX_BYTES =>
                    {
                        pending.bytes.extend_from_slice(&chunk.bytes);
                        PtyBroadcastBatchOutput::One(pending)
                    }
                    Some(pending) => PtyBroadcastBatchOutput::Two(pending, chunk),
                };
            }
            self.interactive_bypass_active = false;
        }
        if self.deadline.is_none() {
            self.deadline = Some(now + BROADCAST_BATCH_WINDOW);
            return PtyBroadcastBatchOutput::One(chunk);
        }

        let Some(pending) = self.pending.as_mut() else {
            if chunk.bytes.len() >= BROADCAST_BATCH_MAX_BYTES {
                self.deadline = Some(now + BROADCAST_BATCH_WINDOW);
                return PtyBroadcastBatchOutput::One(chunk);
            }
            self.pending = Some(chunk);
            return PtyBroadcastBatchOutput::None;
        };

        let pending_end = pending.seq + pending.bytes.len() as u64;
        if chunk.seq != pending_end
            || pending.bytes.len() + chunk.bytes.len() > BROADCAST_BATCH_MAX_BYTES
        {
            let flushed = self.pending.replace(chunk).expect("pending exists");
            self.deadline = Some(now + BROADCAST_BATCH_WINDOW);
            return PtyBroadcastBatchOutput::One(flushed);
        }

        pending.bytes.extend_from_slice(&chunk.bytes);
        if pending.bytes.len() < BROADCAST_BATCH_MAX_BYTES {
            return PtyBroadcastBatchOutput::None;
        }

        let flushed = self.pending.take();
        self.deadline = Some(now + BROADCAST_BATCH_WINDOW);
        flushed
            .map(PtyBroadcastBatchOutput::One)
            .unwrap_or(PtyBroadcastBatchOutput::None)
    }

    fn flush_due_at(&mut self, now: tokio::time::Instant) -> PtyBroadcastBatchOutput {
        let flushed = self.pending.take();
        self.deadline = flushed.as_ref().map(|_| now + BROADCAST_BATCH_WINDOW);
        flushed
            .map(PtyBroadcastBatchOutput::One)
            .unwrap_or(PtyBroadcastBatchOutput::None)
    }

    fn flush_remaining(&mut self) -> PtyBroadcastBatchOutput {
        self.deadline = None;
        self.interactive_until = None;
        self.interactive_immediate_bytes = 0;
        self.interactive_bypass_active = false;
        self.pending
            .take()
            .map(PtyBroadcastBatchOutput::One)
            .unwrap_or(PtyBroadcastBatchOutput::None)
    }
}

fn send_broadcast_batch_output(tx: &broadcast::Sender<PtyChunk>, output: PtyBroadcastBatchOutput) {
    match output {
        PtyBroadcastBatchOutput::None => {}
        PtyBroadcastBatchOutput::One(chunk) => {
            #[cfg(all(test, feature = "path-bench"))]
            let end = chunk.seq + chunk.bytes.len() as u64;
            let _ = tx.send(chunk);
            #[cfg(all(test, feature = "path-bench"))]
            super::path_bench::broadcast_end(end);
        }
        PtyBroadcastBatchOutput::Two(first, second) => {
            #[cfg(all(test, feature = "path-bench"))]
            let end = first.seq + first.bytes.len() as u64;
            let _ = tx.send(first);
            #[cfg(all(test, feature = "path-bench"))]
            super::path_bench::broadcast_end(end);
            #[cfg(all(test, feature = "path-bench"))]
            let end = second.seq + second.bytes.len() as u64;
            let _ = tx.send(second);
            #[cfg(all(test, feature = "path-bench"))]
            super::path_bench::broadcast_end(end);
        }
    }
}

#[derive(Debug, Default)]
struct ReplayBuffer {
    chunks: VecDeque<PtyChunk>,
    bytes: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum ResumeReplay {
    /// The requested byte is still in the ring; these bytes are an exact
    /// continuation of what the viewer already rendered.
    Exact(Vec<PtyChunk>),
    /// The requested byte has fallen out of the ring (or belongs to another
    /// seq space). Replaying the ring tail here would visibly re-run old PTY
    /// output. Terminal callers must repaint from the screen model instead.
    Unavailable,
}

impl ReplayBuffer {
    fn push(&mut self, chunk: PtyChunk) {
        if chunk.bytes.is_empty() {
            return;
        }
        self.bytes += chunk.bytes.len();
        self.chunks.push_back(chunk);
        self.trim_to_capacity();
    }

    fn push_pty(&mut self, chunk: &PtyChunk) {
        if chunk.bytes.is_empty() {
            return;
        }
        if let Some(tail) = self.chunks.back_mut().filter(|tail| {
            tail.seq.checked_add(tail.bytes.len() as u64) == Some(chunk.seq)
                && tail.bytes.len().saturating_add(chunk.bytes.len()) <= PTY_REPLAY_BLOCK_BYTES
        }) {
            let next_len = tail.bytes.len() + chunk.bytes.len();
            if next_len > tail.bytes.capacity() {
                let capacity = (tail.bytes.capacity() * 2)
                    .max(next_len)
                    .min(PTY_REPLAY_BLOCK_BYTES);
                tail.bytes.reserve_exact(capacity - tail.bytes.len());
            }
            tail.bytes.extend_from_slice(&chunk.bytes);
            self.bytes += chunk.bytes.len();
            self.trim_to_capacity();
        } else {
            self.push(chunk.clone());
        }
    }

    fn trim_to_capacity(&mut self) {
        // Read the process-wide capacity on every push (not cached) so a
        // runtime `set_replay_capacity` call takes effect immediately for
        // every surface's next write, without needing to walk and trim
        // existing buffers up front.
        let capacity = replay_capacity();
        while self.bytes > capacity {
            let Some(front) = self.chunks.pop_front() else {
                break;
            };
            self.bytes = self.bytes.saturating_sub(front.bytes.len());
        }
    }

    fn snapshot(&self) -> Vec<PtyChunk> {
        self.chunks.iter().cloned().collect()
    }

    /// The newest `max_bytes`-ish of the ring, as whole chunks.
    ///
    /// Exists because the ring's *capacity* and a *fresh attach's* replay
    /// size are two different requirements that used to share one number.
    /// `REPLAY_CAPACITY_DEFAULT_BYTES` is sized for resume (see its doc: 32
    /// MiB so a bulk flood's lost output is still recoverable via
    /// `snapshot_from`), but a fresh attach has nothing to resume — it just
    /// needs enough recent output to land on a sane screen. Replaying the
    /// whole ring there meant every re-open of a surface that had once run
    /// something noisy (a big `find`, a build log) re-streamed megabytes,
    /// which renders as the old command appearing to scroll past again.
    ///
    /// Cuts on retained chunk boundaries, never inside a PTY read. This
    /// avoids slicing an escape sequence that arrived in a single read.
    /// A sequence split across reads can still be clipped at the cut —
    /// the same, already-accepted
    /// tradeoff `snapshot_from` makes for resume, and a repaint fixes it.
    ///
    /// The newest chunk is always included even if it alone exceeds
    /// `max_bytes`: returning nothing would leave the viewer blank, which is
    /// strictly worse than one oversized replay. PTY reads are bounded well
    /// below any sane `max_bytes`, so this is a guard, not a normal path.
    fn snapshot_tail(&self, max_bytes: usize) -> Vec<PtyChunk> {
        let mut selected: Vec<PtyChunk> = Vec::new();
        let mut total: usize = 0;
        for chunk in self.chunks.iter().rev() {
            if !selected.is_empty() && total.saturating_add(chunk.bytes.len()) > max_bytes {
                break;
            }
            total = total.saturating_add(chunk.bytes.len());
            selected.push(chunk.clone());
        }
        selected.reverse();
        selected
    }

    /// `snapshot()`, cut to only the bytes at or after `from_seq`.
    ///
    /// `from_seq` is on the same absolute scale as `PtyChunk::seq`
    /// (host-side monotonic byte offset — see `PtySurface::byte_seq`).
    /// Mapping a wire-side, per-attach-reset seq onto this scale is the
    /// caller's job (see connection.rs's resume handling); this method only
    /// knows how to cut the ring it already holds.
    ///
    /// - `from_seq == 0` is satisfied by every chunk (`chunk.seq >= 0` is
    ///   trivially true for `u64`), so this degenerates to `snapshot()` for a
    ///   fresh attach that has nothing to resume from — callers do not need
    ///   to special-case "first attach" vs "resume".
    /// - When `from_seq` falls inside the currently buffered range
    ///   (`oldest_seq..=end`, where `end` is one past the last buffered
    ///   byte), only bytes at or after it are returned. A chunk that
    ///   straddles the cut point is trimmed rather than kept or dropped
    ///   whole, so no already-seen byte is resent and no buffered byte is
    ///   skipped.
    /// - When `from_seq` is outside that range — older than what the ring
    ///   still holds or newer than anything buffered — exact continuation is
    ///   impossible. The caller must choose a kind-aware recovery: terminals
    ///   repaint from their screen model; agent streams restart their
    ///   consumer before accepting a replay fallback.
    ///
    /// All arithmetic saturates instead of panicking on overflow, so a seq
    /// value near `u64::MAX` (never reached in practice — it would take
    /// exabytes of PTY output — but defended against here) degrades to a
    /// safe fallback instead of a panic.
    fn snapshot_from(&self, from_seq: u64) -> ResumeReplay {
        let (Some(first), Some(last)) = (self.chunks.front(), self.chunks.back()) else {
            return ResumeReplay::Exact(Vec::new());
        };
        let oldest_seq = first.seq;
        let end = last.seq.saturating_add(last.bytes.len() as u64);
        if from_seq < oldest_seq || from_seq > end {
            return ResumeReplay::Unavailable;
        }
        let mut out = Vec::with_capacity(self.chunks.len());
        for chunk in &self.chunks {
            let chunk_end = chunk.seq.saturating_add(chunk.bytes.len() as u64);
            if chunk_end <= from_seq {
                // Entirely before the resume point — already seen.
                continue;
            }
            if chunk.seq >= from_seq {
                out.push(chunk.clone());
            } else {
                // Straddles the cut point: keep only the unseen tail.
                let skip = (from_seq - chunk.seq) as usize;
                out.push(PtyChunk {
                    seq: from_seq,
                    bytes: chunk.bytes[skip..].to_vec(),
                });
            }
        }
        ResumeReplay::Exact(out)
    }
}

/// Per-surface terminal emulator: the host's own model of what the screen
/// looks like *right now*, fed the same filtered bytes every client sees.
///
/// This is what lets a fresh attach receive the current screen instead of a
/// byte-history replay — the tmux model. The replay ring keeps its scrollback
/// role; this struct owns the "visible screen" role the ring used to fake by
/// replaying a tail (`FRESH_ATTACH_REPLAY_BYTES`), which blanked idle TUIs.
///
/// Lives behind one `Mutex` together with `fed_through`, so a reader gets an
/// atomic (screen, seq) pair: a snapshot is meaningless without knowing which
/// byte position it is consistent with (`GridSnapshot.byte_seq` on the wire).
struct ScreenModel {
    screen: Screen,
    /// Host-absolute `byte_seq` position this screen has consumed up to: the
    /// END seq of the last chunk fed (i.e. `chunk.seq + chunk.bytes.len()`).
    /// An attach that dedupes live chunks below this value will never apply
    /// a byte the snapshot already contains, and never miss one it doesn't.
    fed_through: u64,
}

/// The terminal engine behind a [`ScreenModel`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScreenEngine {
    Vt100,
    /// libghostty-vt, the engine the viewer renders with.
    Ghostty,
}

impl ScreenEngine {
    /// The value `TERMMESH_PEER_SCREEN_ENGINE` selects this engine with.
    pub fn name(self) -> &'static str {
        match self {
            ScreenEngine::Vt100 => "vt100",
            ScreenEngine::Ghostty => "ghostty",
        }
    }
}

enum Screen {
    Vt100(vt100::Parser),
    Ghostty(ghostty_vt::Terminal),
}

const SCREEN_ENGINE_ENV: &str = "TERMMESH_PEER_SCREEN_ENGINE";
static SCREEN_ENGINE: OnceLock<ScreenEngine> = OnceLock::new();

/// Surface ids whose [`PtySurface::display_title`] changed, for the host that
/// lists them. Process-wide like the other statics here: every PTY reader
/// reports to it, whichever path created the surface.
static TITLE_CHANGES: OnceLock<broadcast::Sender<Vec<u8>>> = OnceLock::new();

fn title_changes() -> &'static broadcast::Sender<Vec<u8>> {
    TITLE_CHANGES.get_or_init(|| broadcast::channel(256).0)
}

/// Subscribe to surface title changes. A lagged receiver has missed some.
pub fn subscribe_title_changes() -> broadcast::Receiver<Vec<u8>> {
    title_changes().subscribe()
}

fn parse_screen_engine(raw: Option<&str>) -> Result<ScreenEngine, String> {
    match raw.map(str::trim) {
        // libghostty-vt is the default. `vt100` stays selectable so a host
        // can go back to the previous engine without a downgrade.
        None | Some("") | Some("ghostty") => Ok(ScreenEngine::Ghostty),
        Some("vt100") => Ok(ScreenEngine::Vt100),
        Some(other) => Err(format!(
            "{SCREEN_ENGINE_ENV}={other:?} is not a screen engine; use \"vt100\" or \"ghostty\""
        )),
    }
}

/// The engine an environment lookup selects. A value that is not UTF-8 is a
/// wrong value like any other: reading it as "unset" would start the default
/// engine under a name the operator did not write.
fn screen_engine_from_var(
    value: Result<String, std::env::VarError>,
) -> Result<ScreenEngine, String> {
    match value {
        Ok(raw) => parse_screen_engine(Some(&raw)),
        Err(std::env::VarError::NotPresent) => parse_screen_engine(None),
        Err(std::env::VarError::NotUnicode(raw)) => Err(format!(
            "{SCREEN_ENGINE_ENV}={raw:?} is not valid UTF-8; use \"vt100\" or \"ghostty\""
        )),
    }
}

/// Fix the screen engine for this process from `TERMMESH_PEER_SCREEN_ENGINE`.
/// Called once at daemon start, where an unknown value can stop the daemon
/// with a message instead of quietly running the default engine.
pub fn init_screen_engine_from_env() -> Result<ScreenEngine, String> {
    let engine = screen_engine_from_var(std::env::var(SCREEN_ENGINE_ENV))?;
    Ok(*SCREEN_ENGINE.get_or_init(|| engine))
}

/// Whether this test process runs the engine that refuses every handoff
/// (`TERMMESH_PEER_SCREEN_ENGINE=vt100`). Handoff tests check the refusal
/// there instead of what a handoff carries.
#[cfg(test)]
pub(crate) fn engine_refuses_handoff() -> bool {
    screen_engine() == ScreenEngine::Vt100
}

/// Whether the daemon answers live terminal queries itself. Only the Ghostty
/// engine keeps the state; under vt100 a query goes on to the viewer.
#[cfg(test)]
pub(crate) fn engine_answers_live_queries() -> bool {
    screen_engine() == ScreenEngine::Ghostty
}

fn screen_engine() -> ScreenEngine {
    // Unit tests build surfaces without passing through `main`, so the first
    // surface reads the variable here. The daemon has validated it by then.
    *SCREEN_ENGINE.get_or_init(|| {
        screen_engine_from_var(std::env::var(SCREEN_ENGINE_ENV))
            .unwrap_or_else(|message| panic!("{message}"))
    })
}

/// Resize the screen model and the PTY as one step: both end at `new`, or
/// both stay at `old` and the caller gets the error. The published size, the
/// PTY's winsize and the size a snapshot renders at must not drift apart, or
/// a viewer that attaches later paints a grid of the wrong shape.
///
/// The model goes first because it is the half that refuses a size: the
/// libghostty-vt engine rejects zero columns or rows.
fn resize_screen_then_pty(
    mut screen: Option<&mut ScreenModel>,
    old: (u16, u16),
    new: (u16, u16),
    resize_pty: impl FnOnce() -> std::io::Result<()>,
) -> std::io::Result<()> {
    let restore = |screen: &mut ScreenModel| {
        if let Err(error) = screen.resize(old.0, old.1) {
            tracing::warn!(
                "screen model could not return to {}x{}: {error}",
                old.0,
                old.1
            );
        }
    };
    if let Some(screen) = screen.as_deref_mut() {
        if let Err(error) = screen.resize(new.0, new.1) {
            // A resize can fail after it changed the grid, so put it back.
            restore(screen);
            return Err(error);
        }
    }
    if let Err(error) = resize_pty() {
        if let Some(screen) = screen.as_deref_mut() {
            restore(screen);
        }
        return Err(error);
    }
    Ok(())
}

/// Rows of host-side scrollback kept per surface for the on-demand
/// scrollback path (tmux copy-mode model). After a relay pane attaches
/// again (an app restart), these rows are all the history it can show, so
/// the default is the ceiling. With the Ghostty engine at 80 cols, 10,000
/// rows held 7.4 MB uncompressed while output streamed and 0.6 MB (plain
/// text) to 1.1 MB (colored) once compressed after output stopped. The vt100
/// engine (`TERMMESH_PEER_SCREEN_ENGINE=vt100`) never compresses; an older
/// estimate put it at ~2.9 KB per row at 80 cols, ~29 MB for a full surface
/// (not measured).
const SCROLLBACK_ROWS_DEFAULT: usize = 10_000;
/// Hard ceiling for the env override — scrollback is per-surface memory.
const SCROLLBACK_ROWS_MAX: usize = 10_000;

/// `TERMMESH_PEER_SCROLLBACK_ROWS`: rows of scrollback per surface. `0`
/// disables host-side scrollback (requests render nothing). Read at
/// surface spawn — vt100 fixes the scrollback length at parser
/// construction, so unlike the replay-ring capacity this cannot change on
/// a live surface.
fn scrollback_rows_from_env() -> usize {
    scrollback_rows_from(
        std::env::var("TERMMESH_PEER_SCROLLBACK_ROWS")
            .ok()
            .as_deref(),
    )
}

fn scrollback_rows_from(raw: Option<&str>) -> usize {
    match raw.map(|raw| raw.trim().parse::<usize>()) {
        Some(Ok(n)) => n.min(SCROLLBACK_ROWS_MAX),
        _ => SCROLLBACK_ROWS_DEFAULT,
    }
}

/// Bytes of an unfinished escape sequence or codepoint the screen engine
/// keeps, so its state can be encoded at whatever byte a handoff lands on.
/// A sequence that outgrows this cannot be encoded until it ends; the handoff
/// then carries no screen state for that surface and the next image rebuilds
/// the screen from the replay ring.
const SCREEN_CONTINUATION_MAX_BYTES: usize = 1 << 20;

fn ghostty_screen_options() -> ghostty_vt::Options {
    ghostty_vt::Options {
        scrollback_lines: scrollback_rows_from_env(),
        // vt100 keeps no images either; a snapshot carries cells, not Kitty
        // graphics.
        kitty_image_storage_limit: 0,
    }
}

impl ScreenModel {
    /// The engine's whole state for [`ScreenModel::from_state`]. `None` from
    /// vt100, which has no such encoding, and from libghostty-vt when it sits
    /// inside a sequence longer than [`SCREEN_CONTINUATION_MAX_BYTES`].
    fn encode_state(&self) -> Option<Vec<u8>> {
        match &self.screen {
            Screen::Vt100(_) => None,
            Screen::Ghostty(terminal) => terminal.encode_state().ok(),
        }
    }

    fn from_state(state: &[u8], fed_through: u64) -> std::io::Result<Self> {
        let terminal = ghostty_vt::Terminal::decode_state(
            state,
            ghostty_screen_options(),
            SCREEN_CONTINUATION_MAX_BYTES,
        )
        .map_err(std::io::Error::other)?;
        Ok(ScreenModel {
            screen: Screen::Ghostty(terminal),
            fed_through,
        })
    }

    fn new(cols: u16, rows: u16) -> std::io::Result<Self> {
        Self::with_engine(screen_engine(), cols, rows)
    }

    fn with_engine(engine: ScreenEngine, cols: u16, rows: u16) -> std::io::Result<Self> {
        let screen = match engine {
            // vt100's constructor takes (rows, cols, scrollback) — the
            // reverse of this repo's (cols, rows) convention everywhere
            // else. Do not "fix" the argument order.
            ScreenEngine::Vt100 => {
                Screen::Vt100(vt100::Parser::new(rows, cols, scrollback_rows_from_env()))
            }
            ScreenEngine::Ghostty => {
                let terminal = ghostty_vt::Terminal::new(cols, rows, ghostty_screen_options())
                    .map_err(std::io::Error::other)?;
                terminal
                    .track_continuation(SCREEN_CONTINUATION_MAX_BYTES)
                    .map_err(std::io::Error::other)?;
                Screen::Ghostty(terminal)
            }
        };
        Ok(ScreenModel {
            screen,
            fed_through: 0,
        })
    }

    /// Feed one filtered chunk and advance the consistency watermark.
    /// Split out as a method (rather than inlining in the reader loop) so a
    /// future batching layer — accumulate, feed on a tick — can slot in
    /// without touching the attach path.
    fn feed(&mut self, bytes: &[u8], end_seq: u64) {
        match &mut self.screen {
            Screen::Vt100(parser) => parser.process(bytes),
            Screen::Ghostty(terminal) => terminal.write(bytes),
        }
        self.fed_through = end_seq;
    }

    fn feed_and_answer_live_queries(
        &mut self,
        bytes: &[u8],
        seq: u64,
        responses: Vec<u8>,
        queries: &[LiveQuery],
    ) -> Vec<u8> {
        if queries.is_empty() {
            self.feed(bytes, seq + bytes.len() as u64);
            return responses;
        }

        let mut ordered = Vec::with_capacity(responses.len());
        let (mut output_offset, mut reply_offset) = (0, 0);
        for query in queries {
            self.feed(
                &bytes[output_offset..query.output_offset],
                seq + query.output_offset as u64,
            );
            ordered.extend_from_slice(&responses[reply_offset..query.reply_offset]);
            if let Screen::Ghostty(terminal) = &self.screen {
                if let Err(error) = Self::answer_live_query(terminal, query.kind, &mut ordered) {
                    tracing::warn!("live terminal query state unavailable: {error}");
                }
            }
            output_offset = query.output_offset;
            reply_offset = query.reply_offset;
        }
        ordered.extend_from_slice(&responses[reply_offset..]);
        self.feed(&bytes[output_offset..], seq + bytes.len() as u64);
        ordered
    }

    fn answer_live_query(
        terminal: &ghostty_vt::Terminal,
        kind: LiveQueryKind,
        reply: &mut Vec<u8>,
    ) -> Result<(), ghostty_vt::Error> {
        use std::io::Write;
        let (code, rgb) = match kind {
            LiveQueryKind::KittyKeyboard => {
                let flags = terminal.kitty_keyboard_flags()?;
                let _ = write!(reply, "\x1b[?{flags}u");
                return Ok(());
            }
            // Use the same default foreground as the daemon's OSC 10 reply.
            LiveQueryKind::CursorColor => (12, terminal.cursor_color()?.unwrap_or([0xe5; 3])),
            LiveQueryKind::PaletteColor(index) => (4, terminal.palette_color(index)?),
        };
        let [r, g, b] = rgb.map(|channel| u16::from(channel) * 257);
        let _ = write!(reply, "\x1b]{code};");
        if let LiveQueryKind::PaletteColor(index) = kind {
            let _ = write!(reply, "{index};");
        }
        let _ = write!(reply, "rgb:{r:04x}/{g:04x}/{b:04x}\x07");
        Ok(())
    }

    fn resize(&mut self, cols: u16, rows: u16) -> std::io::Result<()> {
        match &mut self.screen {
            // vt100's set_size takes (rows, cols) — the reverse of this
            // function's own signature. Do not swap.
            Screen::Vt100(parser) => {
                parser.screen_mut().set_size(rows, cols);
                Ok(())
            }
            Screen::Ghostty(terminal) => terminal.resize(cols, rows).map_err(std::io::Error::other),
        }
    }

    fn alternate_screen(&self) -> bool {
        match &self.screen {
            Screen::Vt100(parser) => parser.screen().alternate_screen(),
            Screen::Ghostty(terminal) => terminal.alternate_screen(),
        }
    }

    fn application_cursor(&self) -> bool {
        match &self.screen {
            Screen::Vt100(parser) => parser.screen().application_cursor(),
            Screen::Ghostty(terminal) => terminal.application_cursor(),
        }
    }

    /// The visible screen as VT bytes a viewer can apply as-is: the
    /// alternate-screen switch first when that screen is active, then a
    /// self-contained render that clears, paints, restores input modes and
    /// places the cursor. `None` when the engine could not render it.
    fn snapshot(&self) -> Option<Vec<u8>> {
        match &self.screen {
            Screen::Vt100(parser) => {
                let vt = parser.screen();
                let mut out = Vec::new();
                if vt.alternate_screen() {
                    out.extend_from_slice(b"\x1b[?1049h");
                }
                out.extend_from_slice(&vt.state_formatted());
                Some(out)
            }
            Screen::Ghostty(terminal) => terminal.snapshot_ansi().ok(),
        }
    }

    fn text(&self) -> Option<String> {
        match &self.screen {
            Screen::Vt100(parser) => Some(parser.screen().contents()),
            Screen::Ghostty(terminal) => terminal.screen_text().ok(),
        }
    }

    /// One screenful of history starting `offset_rows` above the live
    /// screen, as `(ansi, effective_offset, total_rows)`. The offset is
    /// clamped to the oldest retained row.
    fn scrollback_window(&mut self, offset_rows: u32) -> Option<(Vec<u8>, u32, u32)> {
        match &mut self.screen {
            Screen::Vt100(parser) => {
                // Total retained rows: set_scrollback clamps to the deque's
                // actual length, and `Screen::scrollback()` reads the clamped
                // offset back — the only way the total is observable through
                // vt100's public API.
                parser.screen_mut().set_scrollback(usize::MAX);
                let total = parser.screen().scrollback();
                parser.screen_mut().set_scrollback(offset_rows as usize);
                let effective = parser.screen().scrollback();
                let ansi = parser.screen().contents_formatted();
                // vt100 auto-follows a nonzero offset when live output
                // scrolls, so an offset left dangling would pin every later
                // snapshot to the past. Absolute 0 is immune to that drift.
                parser.screen_mut().set_scrollback(0);
                Some((ansi, effective as u32, total as u32))
            }
            Screen::Ghostty(terminal) => {
                let window = terminal.scrollback_ansi(offset_rows).ok()?;
                Some((window.ansi, window.effective_offset, window.total_rows))
            }
        }
    }

    fn engine(&self) -> ScreenEngine {
        match &self.screen {
            Screen::Vt100(_) => ScreenEngine::Vt100,
            Screen::Ghostty(_) => ScreenEngine::Ghostty,
        }
    }

    /// A token that changes when the screen has new content worth
    /// compressing. `None` for an engine that keeps nothing compressed.
    fn compression_activity(&self) -> Option<u64> {
        match &self.screen {
            Screen::Vt100(_) => None,
            Screen::Ghostty(terminal) => Some(terminal.compression_activity()),
        }
    }

    /// One bounded piece of scrollback compression (about 0.1 ms measured).
    /// `None` for an engine that keeps nothing compressed.
    fn compress_step(&mut self) -> Option<ghostty_vt::CompressStep> {
        match &mut self.screen {
            Screen::Vt100(_) => None,
            Screen::Ghostty(terminal) => Some(terminal.compress_step()),
        }
    }

    /// Rows of scrollback held, and the engine's own account of its memory
    /// where it keeps one.
    fn memory(&mut self) -> (usize, Option<ghostty_vt::MemoryUsage>) {
        match &mut self.screen {
            Screen::Vt100(parser) => {
                // The same read-back `scrollback_window` uses for the total,
                // restored to 0 for the reason given there.
                parser.screen_mut().set_scrollback(usize::MAX);
                let rows = parser.screen().scrollback();
                parser.screen_mut().set_scrollback(0);
                (rows, None)
            }
            Screen::Ghostty(terminal) => {
                (terminal.scrollback_rows(), Some(terminal.memory_usage()))
            }
        }
    }

    /// Grid size as (columns, rows).
    #[cfg(test)]
    fn size(&self) -> (u16, u16) {
        match &self.screen {
            Screen::Vt100(parser) => {
                let (rows, cols) = parser.screen().size();
                (cols, rows)
            }
            Screen::Ghostty(terminal) => (terminal.cols(), terminal.rows()),
        }
    }

    /// Cursor as zero-based (column, row).
    #[cfg(test)]
    fn cursor(&self) -> (u16, u16) {
        match &self.screen {
            Screen::Vt100(parser) => {
                let (row, col) = parser.screen().cursor_position();
                (col, row)
            }
            Screen::Ghostty(terminal) => terminal.cursor_position(),
        }
    }
}

/// What kind of child sits behind a surface.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SurfaceKind {
    /// A forkpty'd terminal child — the only kind that existed before agent
    /// surfaces. Wire spelling: `"terminal"`.
    #[default]
    Pty,
    /// A non-PTY child owned through `Stdio::piped()` pipes whose stdout is
    /// a line-oriented NDJSON event stream (a `tm-agent-bridge` in practice,
    /// though the daemon carries no bridge knowledge — executable and args
    /// come from the request verbatim). Wire spelling: `"agent"`.
    Agent,
}

impl SurfaceKind {
    /// Wire spelling used by `SurfaceInfo.surface_type` and
    /// `EnsureSurfaceRequest.kind`.
    pub fn as_wire_str(self) -> &'static str {
        match self {
            Self::Pty => "terminal",
            Self::Agent => "agent",
        }
    }

    /// Parse the wire spelling. Empty means "terminal" — the only kind that
    /// predates `EnsureSurfaceRequest.kind`, so older senders default
    /// safely. Unknown strings are `None` so the RPC layer can reject them
    /// instead of silently spawning the wrong kind.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn from_wire(value: &str) -> Option<Self> {
        match value {
            "" | "terminal" => Some(Self::Pty),
            "agent" => Some(Self::Agent),
            _ => None,
        }
    }
}

/// The kind-specific half of a surface. Everything byte-stream-shaped
/// (broadcast, replay ring, `byte_seq`, death) lives on [`PtySurface`]
/// itself and is shared by both variants; this enum holds only what one
/// kind has and the other doesn't, so call sites branch in exactly the
/// handful of methods that genuinely differ (`write_all` / `resize` /
/// `is_busy` / `current_cwd` / `info` and the signal paths).
enum SurfaceIo {
    Pty(PtyIo),
    Agent(AgentIo),
}

/// PTY-specific state: the master fd plus the three trackers that only
/// make sense when a terminal grid exists.
/// How long a surface's output has to stop before its reader compresses
/// scrollback.
const IDLE_COMPRESS_AFTER: Duration = Duration::from_millis(250);

/// Decides when the reader task compresses a surface's scrollback.
///
/// Compression runs only from the reader's idle branch, one bounded step per
/// wakeup, so it never sits between a PTY read and its broadcast: output
/// pushes the next step out by [`IDLE_COMPRESS_AFTER`], and a pass that is
/// under way simply stops until the surface is quiet again.
#[derive(Debug, Default)]
struct IdleCompression {
    due: Option<tokio::time::Instant>,
    /// `compression_activity` as of the last completed pass. A step taken
    /// while the token still has this value would find nothing to do, and
    /// the engine answers such a call with `Pending`, not `Complete`.
    done_at: Option<u64>,
    /// The engine keeps nothing compressed, or said it cannot compress.
    off: bool,
}

impl IdleCompression {
    fn for_screen(screen: &ScreenModel) -> Self {
        IdleCompression {
            off: screen.compression_activity().is_none(),
            ..Default::default()
        }
    }

    fn is_on(&self) -> bool {
        !self.off
    }

    fn due(&self) -> Option<tokio::time::Instant> {
        self.due
    }

    /// The screen was just fed.
    fn output_at(&mut self, now: tokio::time::Instant) {
        if !self.off {
            self.due = Some(now + IDLE_COMPRESS_AFTER);
        }
    }

    /// Something other than output touched the screen. A scrollback read
    /// decompresses the pages it renders and leaves the activity token as it
    /// was, so the token alone would call the screen finished.
    fn disturbed_at(&mut self, now: tokio::time::Instant) {
        if !self.off {
            self.done_at = None;
            self.due = Some(now + IDLE_COMPRESS_AFTER);
        }
    }

    /// Take one step if the screen has changed since the last full pass.
    /// Returns what the engine answered, `None` when it was not asked.
    fn step(
        &mut self,
        screen: &mut ScreenModel,
        now: tokio::time::Instant,
    ) -> Option<ghostty_vt::CompressStep> {
        self.due = None;
        if self.off || self.done_at == screen.compression_activity() {
            return None;
        }
        let outcome = screen.compress_step()?;
        match outcome {
            // Continue on the next pass through the reader loop, which
            // checks for output first.
            ghostty_vt::CompressStep::Pending => self.due = Some(now),
            // Read after the step: this is the value the next comparison has
            // to match for the screen to count as unchanged.
            ghostty_vt::CompressStep::Complete => self.done_at = screen.compression_activity(),
            ghostty_vt::CompressStep::Unsupported => self.off = true,
        }
        Some(outcome)
    }
}

/// What one PTY surface holds in memory, for `peer.surface_memory`.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct SurfaceMemory {
    pub surface_id: String,
    pub title: String,
    pub engine: &'static str,
    pub scrollback_rows: u64,
    /// Physical memory of the screen model's pages, compressed pages counted
    /// at their compressed size. `None` for an engine that does not report
    /// it (vt100).
    pub resident_bytes: Option<u64>,
    /// Compressed data held, already part of `resident_bytes`.
    pub compressed_bytes: Option<u64>,
    /// Bytes of PTY output held for replay to a resuming viewer.
    pub replay_bytes: u64,
}

/// Marks the reader's output finished however its task ends, so a relay
/// waiting for it is released by a reader that returned early or panicked
/// instead of only by the grace running out.
/// Marks the surface's output finished when its reader ends. Emptied by a
/// reader that parks for a handoff: its PTY is still open and another reader
/// carries on, so the output has not finished.
struct OutputFinishedGuard(Option<Arc<PtySurface>>);

impl Drop for OutputFinishedGuard {
    fn drop(&mut self) {
        if let Some(surface) = self.0.take() {
            surface.finish_output();
        }
    }
}

struct PtyIo {
    master_fd: RawFd,
    /// DEC private (mouse-tracking) modes currently enabled on this PTY,
    /// mirrored from DECSET/DECRST bytes observed by the reader loop.
    /// Exists for attach-time mode replay: a relay that attaches after the
    /// PTY already toggled mouse reporting on needs to be told so too.
    modes: Mutex<BTreeSet<u16>>,
    /// Per-attacher requested winsize, keyed by an opaque requester id (one
    /// per connection). A PTY has a single winsize, so concurrent viewers
    /// are arbitrated — see [`SizeArbiter::effective`] for the policy
    /// (typist-recency first, per-axis min among the silent). Replaces the
    /// last-writer-wins free-for-all that made two different-sized windows
    /// fight over the grid.
    size_requests: Mutex<SizeArbiter>,
    /// The host-side screen model (see [`ScreenModel`]). Locked briefly by
    /// the reader loop per chunk and by attach-time snapshot reads; never
    /// held across an await.
    screen: Mutex<ScreenModel>,
    /// Requests for the reader thread: `WAKE_COMPRESS` when another task
    /// touched the screen in a way that leaves it worth compressing again
    /// (see [`IdleCompression::disturbed_at`]; the reader owns the timing,
    /// so this only wakes it), and `WAKE_PARK` to stop it between two reads
    /// and leave its filter in `park` (see [`PtySurface::park_reader`]).
    wake: ReaderWake,
    park: Mutex<ReaderPark>,
    parked: Notify,
    input: PtyInput,
}

/// Called with the outcome of one input.
type InputDone = Box<dyn FnOnce(std::io::Result<()>) + Send>;

/// Unwritten input at which a connection stops reading more. Running out of
/// memory would cost every shell.
const PTY_INPUT_LIMIT: usize = 4 * 1024 * 1024;

/// How much of an input its sender's own thread writes. A child that keeps up
/// with a large paste would otherwise hold a runtime thread for all of it.
const PTY_INPUT_INLINE: usize = 16 * 1024;

/// Wait before another attempt at a thread the system refused. The sender may
/// be waiting for room, so no later input can be counted on to try again.
const PTY_INPUT_WRITER_RETRY: Duration = Duration::from_millis(500);

/// Input accepted for a PTY and not written yet, oldest first. Everything
/// that viewers type goes through here, so that bytes reach the child in the
/// order they were read, whichever connection they came from, and a handoff
/// can carry on those the child has not taken.
#[derive(Default)]
struct PtyInput {
    state: Mutex<PtyInputState>,
    /// The queue fell below its limit, or a handoff parked it.
    room: Notify,
    /// How many writer threads the system is to refuse.
    #[cfg(test)]
    refused_writers: AtomicUsize,
}

#[derive(Default)]
struct PtyInputState {
    queue: VecDeque<(Vec<u8>, InputDone)>,
    /// Bytes of the first input that are written.
    written: usize,
    /// Bytes in the queue that are not.
    unwritten: usize,
    /// A handoff holds the queue as it is.
    parked: bool,
    /// A thread is writing the queue out, or is about to be started.
    writer: bool,
}

impl PtyInputState {
    fn push(&mut self, bytes: Vec<u8>, done: InputDone) {
        self.unwritten += bytes.len();
        self.queue.push_back((bytes, done));
    }
}

impl PtyInput {
    /// For the next image: what the previous one left unwritten.
    fn carrying_on(bytes: Vec<u8>) -> Self {
        let input = Self::default();
        if !bytes.is_empty() {
            input.push(
                bytes,
                Box::new(|written| {
                    if let Err(error) = written {
                        tracing::warn!("input left by the previous image: {error}");
                    }
                }),
            );
        }
        input
    }

    fn state(&self) -> MutexGuard<'_, PtyInputState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn push(&self, bytes: Vec<u8>, done: InputDone) {
        self.state().push(bytes, done);
    }

    /// Write until the queue is empty, a handoff parks it, the PTY is full, or
    /// about `limit` bytes are out. True when the PTY is full. Each write
    /// happens under the lock, so a parked queue is exact at once.
    fn write_some(&self, master_fd: RawFd, limit: usize) -> bool {
        let mut total = 0;
        while total < limit {
            let mut state = self.state();
            if state.parked {
                return false;
            }
            let at = state.written;
            let Some((bytes, _)) = state.queue.front() else {
                return false;
            };
            let length = bytes.len();
            let result = if at == length {
                Ok(())
            } else {
                match pty::write_some(master_fd, &bytes[at..]) {
                    Ok(0) => return true,
                    Ok(n) => {
                        total += n;
                        let was_full = state.unwritten >= PTY_INPUT_LIMIT;
                        state.written += n;
                        state.unwritten -= n;
                        if was_full && state.unwritten < PTY_INPUT_LIMIT {
                            self.room.notify_waiters();
                        }
                        if state.written < length {
                            continue;
                        }
                        Ok(())
                    }
                    Err(error) => Err(error),
                }
            };
            self.finish_first(state, result);
        }
        false
    }

    /// Take the first input off the queue and tell its sender.
    fn finish_first(
        &self,
        mut state: MutexGuard<'_, PtyInputState>,
        result: std::io::Result<()>,
    ) -> bool {
        let Some((bytes, done)) = state.queue.pop_front() else {
            return false;
        };
        state.unwritten -= bytes.len() - state.written;
        state.written = 0;
        drop(state);
        self.room.notify_waiters();
        #[cfg(all(test, feature = "path-bench"))]
        if bytes == b"k" {
            super::path_bench::wrote_key();
        }
        done(result);
        true
    }

    /// Resolves when a connection may read more input for this PTY. A handoff
    /// resolves it too: the connection has to reach the point where it stops.
    async fn has_room(&self) {
        loop {
            let room = self.room.notified();
            tokio::pin!(room);
            room.as_mut().enable();
            {
                let state = self.state();
                if state.parked || state.unwritten < PTY_INPUT_LIMIT {
                    return;
                }
            }
            room.await;
        }
    }

    fn park(&self) {
        self.state().parked = true;
        self.room.notify_waiters();
    }

    fn unwritten(&self) -> Vec<u8> {
        let state = self.state();
        let mut bytes = Vec::with_capacity(state.unwritten);
        for (n, (input, _)) in state.queue.iter().enumerate() {
            bytes.extend_from_slice(if n == 0 {
                &input[state.written..]
            } else {
                input
            });
        }
        bytes
    }
}

#[derive(Default)]
struct ReaderPark {
    /// Set while a handoff wants the reader stopped. A reader that reaches
    /// its park point after the handoff was called off finds this cleared
    /// and reads on; without it that reader would stop with nobody left to
    /// start it again.
    wanted: bool,
    /// `QueryFilter::into_parts` of a reader that has stopped.
    filter: Option<(u8, Vec<u8>)>,
}

const WAKE_PARK: u8 = 1;
const WAKE_COMPRESS: u8 = 2;
const WAKE_CANCEL: u8 = 4;

/// Stops a reader thread when the tokio runtime that started it shuts down,
/// as a reader task used to be cancelled. Lives in a task on that runtime;
/// the runtime drops it at shutdown, and the task drops it when the reader
/// ends first.
struct ReaderCancel {
    cancelled: Arc<AtomicBool>,
    surface: std::sync::Weak<PtySurface>,
}

impl Drop for ReaderCancel {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::Release);
        if let Some(pty) = self
            .surface
            .upgrade()
            .as_deref()
            .and_then(PtySurface::pty_io)
        {
            pty.wake.signal(WAKE_CANCEL);
        }
    }
}

/// Requests for a PTY reader thread, and a pipe it polls next to its input
/// so that a request reaches it while it waits. A request takes effect
/// between two reads.
struct ReaderWake {
    flags: std::sync::atomic::AtomicU8,
    read_fd: RawFd,
    write_fd: RawFd,
}

impl ReaderWake {
    fn new() -> std::io::Result<Self> {
        let (read_fd, write_fd) = pty::cloexec_pipe()?;
        let wake = Self {
            flags: std::sync::atomic::AtomicU8::new(0),
            read_fd,
            write_fd,
        };
        pty::set_nonblocking(read_fd)?;
        pty::set_nonblocking(write_fd)?;
        Ok(wake)
    }

    fn signal(&self, request: u8) {
        self.flags.fetch_or(request, Ordering::AcqRel);
        // Safety: one byte into the nonblocking pipe this struct owns. A
        // full pipe already holds a wake, so a failed write loses nothing.
        unsafe { libc::write(self.write_fd, [1u8].as_ptr() as *const _, 1) };
    }

    fn take(&self) -> u8 {
        self.flags.swap(0, Ordering::AcqRel)
    }

    fn drain(&self) {
        let mut sink = [0u8; 64];
        // Safety: reading the nonblocking pipe this struct owns.
        while unsafe { libc::read(self.read_fd, sink.as_mut_ptr() as *mut _, sink.len()) } > 0 {}
    }
}

impl Drop for ReaderWake {
    fn drop(&mut self) {
        // Safety: both ends belong to this struct, and the reader thread
        // holds the surface, so no reader polls them any more.
        unsafe {
            libc::close(self.read_fd);
            libc::close(self.write_fd);
        }
    }
}

/// What the reader thread keeps between two passes over the PTY's output.
struct PtyOutput {
    filter: QueryFilter,
    broadcast_batch: PtyBroadcastBatch,
    /// One debug line per slow burst of output: where the reader's time went
    /// between its input and the broadcast.
    timing: super::burst_timing::BurstTiming<6>,
    idle_compression: IdleCompression,
    answer_live_queries: bool,
    live_queries: Vec<LiveQuery>,
}

impl PtyOutput {
    fn new(pty: &PtyIo, filter: QueryFilter) -> Self {
        let (mut idle_compression, answer_live_queries) = pty
            .screen
            .lock()
            .map(|screen| {
                (
                    IdleCompression::for_screen(&screen),
                    screen.engine() == ScreenEngine::Ghostty,
                )
            })
            .unwrap_or_default();
        // A surface taken over from the previous image starts with its
        // scrollback restored uncompressed, and a quiet one has no output
        // to schedule a pass with.
        idle_compression.disturbed_at(tokio::time::Instant::now());
        Self {
            filter,
            broadcast_batch: PtyBroadcastBatch::default(),
            timing: super::burst_timing::BurstTiming::new([
                "wait",
                "read",
                "filter",
                "feed",
                "replay",
                "broadcast",
            ]),
            idle_compression,
            answer_live_queries,
            live_queries: Vec::new(),
        }
    }

    /// One pass over `raw`, bytes of the PTY in the order the child wrote
    /// them: filter, query answers, screen feed, replay, broadcast.
    fn process(
        &mut self,
        surface: &PtySurface,
        pty: &PtyIo,
        tx: &broadcast::Sender<PtyChunk>,
        raw: &[u8],
        reading: std::time::Instant,
    ) {
        let filtering = std::time::Instant::now();
        self.live_queries.clear();
        let (bytes, responses, mode_events) = self.filter.process_live(
            raw,
            self.answer_live_queries.then_some(&mut self.live_queries),
        );
        if let Some(title) = self.filter.take_title() {
            surface.set_live_title(title);
        }
        if !mode_events.is_empty() {
            // Only take the lock when a mode actually transitioned — most PTY
            // output carries no DECSET/DECRST, so the hot path stays
            // lock-free.
            if let Ok(mut modes) = pty.modes.lock() {
                for event in mode_events {
                    match event {
                        ModeEvent::Set(mode) => {
                            modes.insert(mode);
                        }
                        ModeEvent::Reset(mode) => {
                            modes.remove(&mode);
                        }
                    }
                }
            }
        }
        self.timing.add(2, filtering.elapsed());
        let feeding = std::time::Instant::now();
        let seq = surface
            .byte_seq
            .fetch_add(bytes.len() as u64, Ordering::Relaxed);
        if !bytes.is_empty() {
            surface
                .last_output_unix_ms
                .store(unix_now_ms(), Ordering::Relaxed);
        }
        // Feed the screen model BEFORE the broadcast: the attach handler
        // captures its subscriber and then reads the snapshot, so any chunk a
        // subscriber can observe must already be in the screen — otherwise a
        // snapshot could lag `live_min_seq` and the viewer would apply a
        // stale screen over newer live bytes. Only the FILTERED bytes are
        // fed: `byte_seq` advances by `bytes.len()`, not the raw read size,
        // so feeding raw would desync `fed_through` from the seq space every
        // other consumer lives in.
        let responses = if bytes.is_empty() && self.live_queries.is_empty() {
            responses
        } else {
            match pty.screen.lock() {
                Ok(mut screen) => {
                    screen.feed_and_answer_live_queries(&bytes, seq, responses, &self.live_queries)
                }
                Err(_) => responses,
            }
        };
        // The answers to every query in this pass, in the order the queries
        // came, before the reader reads on.
        if !responses.is_empty() {
            if let Err(e) = pty::write_all(pty.master_fd, &responses) {
                tracing::warn!(
                    "query reply write failed on surface {:?}: {e}",
                    hex_short(&surface.surface_id),
                );
            }
        }
        if bytes.is_empty() {
            return;
        }
        let chunk = PtyChunk { seq, bytes };
        let replaying = std::time::Instant::now();
        self.timing.add(3, replaying - feeding);
        if let Ok(mut replay) = surface.replay.lock() {
            #[cfg(all(test, feature = "path-bench"))]
            super::path_bench::observe(1, replaying.elapsed());
            replay.push_pty(&chunk);
        }
        let broadcasting = std::time::Instant::now();
        self.timing.add(4, broadcasting - replaying);
        let chunk_len = chunk.bytes.len();
        let now = tokio::time::Instant::now();
        self.idle_compression.output_at(now);
        send_broadcast_batch_output(
            tx,
            self.broadcast_batch
                .submit_at(chunk, now, surface.has_recent_interactive_input()),
        );
        let sent = std::time::Instant::now();
        self.timing.add(5, sent - broadcasting);
        #[cfg(all(test, feature = "path-bench"))]
        super::path_bench::observe(0, sent - reading);
        self.timing.event(chunk_len, reading, sent);
    }

    /// Nothing to read: do the idle work that is due, then wait for input,
    /// a wake or the next timer.
    fn wait(&mut self, surface: &PtySurface, pty: &PtyIo, src_fd: RawFd) {
        let now = tokio::time::Instant::now();
        if let Some(line) = self.timing.take_ended(std::time::Instant::now()) {
            tracing::debug!(
                "pty reader burst on surface {}: {line}",
                hex_short(&surface.surface_id)
            );
        }
        if self.idle_compression.due().is_some_and(|due| due <= now) {
            let outcome = pty
                .screen
                .lock()
                .ok()
                .and_then(|mut screen| self.idle_compression.step(&mut screen, now));
            if outcome == Some(ghostty_vt::CompressStep::Unsupported) {
                tracing::warn!(
                    "scrollback compression is not supported here; surface {:?} keeps its scrollback uncompressed",
                    hex_short(&surface.surface_id)
                );
            }
        }
        let due = [
            self.broadcast_batch.deadline(),
            self.idle_compression.due(),
            self.timing.ends_at().map(tokio::time::Instant::from_std),
        ]
        .into_iter()
        .flatten()
        .min();
        let timeout_ms: libc::c_int = match due {
            None => -1,
            // Rounded up, so a timer is due when poll returns.
            Some(due) => due
                .saturating_duration_since(now)
                .as_micros()
                .div_ceil(1000)
                .min(libc::c_int::MAX as u128) as libc::c_int,
        };
        let mut fds = [
            libc::pollfd {
                fd: src_fd,
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: pty.wake.read_fd,
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        let waiting = std::time::Instant::now();
        // Safety: two valid pollfds on the stack.
        unsafe { libc::poll(fds.as_mut_ptr(), 2, timeout_ms) };
        self.timing.add_wait(0, waiting.elapsed());
        if fds[1].revents != 0 {
            pty.wake.drain();
        }
    }
}

/// A thread that reads a PTY into a pipe for the surface's reader thread. It
/// holds what it reads until it has [`PTY_PUMP_FLUSH_BYTES`], or until the
/// PTY stays empty for [`PTY_PUMP_LINGER`], so the reader wakes once per
/// batch and not once per PTY read. The pipe bounds how far it reads ahead:
/// when the reader falls behind, the pump blocks and the child does too.
struct ReadPump {
    /// The nonblocking read end, for the reader thread.
    read_fd: RawFd,
    stop: Arc<AtomicBool>,
    stop_w: RawFd,
    done: std::sync::mpsc::Receiver<()>,
}

impl ReadPump {
    fn start(master_fd: RawFd, surface: &Arc<PtySurface>) -> std::io::Result<Self> {
        let label = hex_short(&surface.surface_id);
        let surface = Arc::downgrade(surface);
        Self::start_on(master_fd, &label, move || {
            surface.upgrade().is_none_or(|s| s.child_has_exited())
        })
    }

    /// `child_exited` tells an EIO at the end of the PTY from the one macOS
    /// gives between fork and exec.
    fn start_on(
        src_fd: RawFd,
        label: &str,
        child_exited: impl Fn() -> bool + Send + 'static,
    ) -> std::io::Result<Self> {
        let close = |fds: &[RawFd]| {
            for fd in fds {
                // Safety: closing fds this function created.
                unsafe { libc::close(*fd) };
            }
        };
        let (read_fd, write_fd) = pty::cloexec_pipe()?;
        let (stop_r, stop_w) = match pty::cloexec_pipe() {
            Ok(pipe) => pipe,
            Err(e) => {
                close(&[read_fd, write_fd]);
                return Err(e);
            }
        };
        let all = [read_fd, write_fd, stop_r, stop_w];
        if let Err(e) = pty::set_nonblocking(read_fd).and(pty::set_nonblocking(stop_r)) {
            close(&all);
            return Err(e);
        }
        let stop = Arc::new(AtomicBool::new(false));
        let (done_tx, done) = std::sync::mpsc::channel();
        let pump_stop = stop.clone();
        let spawned = std::thread::Builder::new()
            .name(format!("pty-pump-{label}"))
            .stack_size(PTY_PUMP_STACK_BYTES)
            .spawn(move || {
                pump_pty(src_fd, write_fd, stop_r, &pump_stop, child_exited);
                // Safety: closing the ends this pump owns. The reader sees
                // the end of the pipe after the last byte the pump read.
                unsafe {
                    libc::close(write_fd);
                    libc::close(stop_r);
                }
                let _ = done_tx.send(());
            });
        if let Err(e) = spawned {
            close(&all);
            return Err(e);
        }
        Ok(Self {
            read_fd,
            stop,
            stop_w,
            done,
        })
    }

    /// Stop the pump and return every byte it read from the PTY that the
    /// reader has not read from the pipe yet.
    fn stop_and_drain(self) -> Vec<Vec<u8>> {
        self.stop.store(true, Ordering::Release);
        // Safety: one byte into the stop pipe wakes the pump's poll.
        unsafe { libc::write(self.stop_w, [1u8].as_ptr() as *const _, 1) };
        let mut chunks = Vec::new();
        let mut buf = vec![0u8; READ_BUF_SIZE];
        let mut pump_done = false;
        loop {
            // Safety: reading the nonblocking pipe end this struct owns.
            let n = unsafe { libc::read(self.read_fd, buf.as_mut_ptr() as *mut _, buf.len()) };
            if n > 0 {
                chunks.push(buf[..n as usize].to_vec());
                continue;
            }
            // The pump closes its end after its last write.
            if n == 0 || pump_done {
                break;
            }
            // Empty for now: the pump may still be writing what it holds,
            // or blocked on a full pipe this loop is draining.
            pump_done = self.done.recv_timeout(PTY_PUMP_STOP_POLL).is_ok();
        }
        // Safety: closing the ends this struct owns.
        unsafe {
            libc::close(self.read_fd);
            libc::close(self.stop_w);
        }
        chunks
    }
}

/// The pump thread's loop: PTY to pipe until the PTY ends, the pipe breaks
/// or `stop` is set. What it holds when it stops goes into the pipe first.
fn pump_pty(
    src_fd: RawFd,
    write_fd: RawFd,
    stop_r: RawFd,
    stop: &AtomicBool,
    child_exited: impl Fn() -> bool,
) {
    let mut buf = vec![0u8; READ_BUF_SIZE];
    let mut pend: Vec<u8> = Vec::with_capacity(PTY_PUMP_FLUSH_BYTES + READ_BUF_SIZE);
    let flush = |pend: &mut Vec<u8>| -> bool {
        let mut rest = &pend[..];
        while !rest.is_empty() {
            // Safety: blocking write to the pipe this pump owns.
            let w = unsafe { libc::write(write_fd, rest.as_ptr() as *const _, rest.len()) };
            if w < 0 {
                if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                    continue;
                }
                return false;
            }
            rest = &rest[w as usize..];
        }
        pend.clear();
        true
    };
    while !stop.load(Ordering::Acquire) {
        // Safety: read on the nonblocking PTY master into `buf`.
        let n = unsafe { libc::read(src_fd, buf.as_mut_ptr() as *mut _, buf.len()) };
        if n > 0 {
            #[cfg(all(test, feature = "path-bench"))]
            super::path_bench::pump_read(src_fd, n as usize);
            pend.extend_from_slice(&buf[..n as usize]);
            if pend.len() >= PTY_PUMP_FLUSH_BYTES && !flush(&mut pend) {
                return;
            }
            continue;
        }
        if n == 0 {
            break;
        }
        match std::io::Error::last_os_error().raw_os_error() {
            Some(libc::EAGAIN) | Some(libc::EINTR) => {}
            // macOS: EIO between fork and exec too, and poll reports such an
            // fd readable at once.
            Some(libc::EIO) if !child_exited() => {
                std::thread::sleep(PTY_EIO_RETRY);
                continue;
            }
            _ => break,
        }
        if !pend.is_empty() {
            // A child that is still writing refills the PTY within
            // microseconds: wait that long before handing over a part batch.
            if wait_readable(src_fd, PTY_PUMP_LINGER) {
                continue;
            }
            if !flush(&mut pend) {
                return;
            }
            continue;
        }
        let mut fds = [
            libc::pollfd {
                fd: src_fd,
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: stop_r,
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        // Safety: two valid pollfds on the stack.
        unsafe { libc::poll(fds.as_mut_ptr(), 2, -1) };
    }
    flush(&mut pend);
}

/// Wait up to `timeout` for `fd` to be readable. `select` takes
/// microseconds where `poll` takes milliseconds, so it is used for an fd
/// that fits an `fd_set`.
fn wait_readable(fd: RawFd, timeout: Duration) -> bool {
    let us = timeout.as_micros().min(i64::MAX as u128) as i64;
    if (0..libc::FD_SETSIZE as RawFd).contains(&fd) {
        // Safety: an fd_set on the stack for one fd below FD_SETSIZE.
        unsafe {
            let mut set: libc::fd_set = std::mem::zeroed();
            libc::FD_ZERO(&mut set);
            libc::FD_SET(fd, &mut set);
            let mut tv = libc::timeval {
                tv_sec: (us / 1_000_000) as _,
                tv_usec: (us % 1_000_000) as _,
            };
            libc::select(
                fd + 1,
                &mut set,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                &mut tv,
            ) > 0
        }
    } else {
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        let ms = (us as u64).div_ceil(1000).min(libc::c_int::MAX as u64) as libc::c_int;
        // Safety: one valid pollfd on the stack.
        unsafe { libc::poll(&mut pfd, 1, ms) > 0 }
    }
}

/// Agent-specific state: the child's stdin write end plus the CLI label
/// surfaced in `SurfaceInfo.agent_cli`. There is no master fd, no query
/// filter, no winsize and no screen model — an agent surface is a byte
/// stream with no terminal behind it.
struct AgentIo {
    /// Which CLI this agent child is bridging ("codex", "kiro", …),
    /// reported verbatim as `SurfaceInfo.agent_cli`.
    agent_cli: String,
    /// Bounded, ordered handoff to the one blocking stdin writer thread.
    input: Arc<AgentInput>,
    stderr_tail: Arc<Mutex<VecDeque<u8>>>,
    /// The child's stdin write end. The writer thread owns it; a handoff
    /// reads the number while the writer is parked and cannot close it.
    stdin_fd: RawFd,
    /// The child's stdout read end. The reader owns it; read as above.
    stdout_fd: RawFd,
    /// A close-on-exec copy of the child's stderr read end, for a handoff.
    /// The drain closes its own at end of file, and a number it closed can
    /// be reused before a handoff passes it on; this one lives as long as
    /// the surface.
    stderr_for_handoff: OwnedFd,
    /// The stdout reader's stop between two reads, as `PtyIo::park`.
    park: Mutex<AgentReaderPark>,
    park_request: Notify,
    parked: Notify,
    /// Wakes a parked reader whose handoff was called off.
    resume: Notify,
}

impl Drop for AgentIo {
    fn drop(&mut self) {
        // The writer then returns and drops stdin, so the child reads EOF.
        self.input.close();
    }
}

#[derive(Default)]
struct AgentReaderPark {
    /// Set while a handoff wants the reader stopped.
    wanted: bool,
    /// The output after the last newline, set once the reader has stopped.
    pending: Option<Vec<u8>>,
}

impl AgentIo {
    /// Hold the stdout reader at its park point while a handoff wants it
    /// there. Returns once the handoff is called off; after an `exec` there
    /// is nothing left to return to.
    async fn hold_reader(&self, pending: &[u8]) {
        {
            let Ok(mut park) = self.park.lock() else {
                return;
            };
            if !park.wanted {
                return;
            }
            park.pending = Some(pending.to_vec());
        }
        self.parked.notify_one();
        loop {
            self.resume.notified().await;
            if self.park.lock().map_or(true, |park| !park.wanted) {
                return;
            }
        }
    }
}

/// Input waiting for an agent child's stdin, and the state of the one thread
/// that writes it. A queue under a lock rather than a channel, so that a
/// handoff can stop the writer between two inputs and carry what is queued.
struct AgentInput {
    state: Mutex<AgentInputState>,
    changed: Condvar,
}

#[derive(Default)]
struct AgentInputState {
    queue: VecDeque<Vec<u8>>,
    /// The writer took an input off the queue and is writing it.
    writing: bool,
    /// A handoff holds the writer between two inputs.
    parked: bool,
    /// No writer: a write failed, or the surface is gone.
    closed: bool,
}

impl AgentInput {
    fn new(queue: VecDeque<Vec<u8>>, closed: bool) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(AgentInputState {
                queue,
                closed,
                ..AgentInputState::default()
            }),
            changed: Condvar::new(),
        })
    }

    fn state(&self) -> MutexGuard<'_, AgentInputState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn push(&self, bytes: Vec<u8>) -> std::io::Result<()> {
        let mut state = self.state();
        if state.closed {
            return Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "agent input writer closed",
            ));
        }
        // While parked, the queue is what the handoff carries: an input
        // taken now would reach neither image, so the sender is told.
        if state.parked || state.queue.len() >= AGENT_INPUT_QUEUE_CAPACITY {
            return Err(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                "agent input queue full",
            ));
        }
        state.queue.push_back(bytes);
        self.changed.notify_all();
        Ok(())
    }

    fn close(&self) {
        self.state().closed = true;
        self.changed.notify_all();
    }

    /// The writer thread: one input at a time, in order, until closed.
    fn run_writer(&self, mut stdin: std::fs::File) {
        use std::io::Write;
        loop {
            let bytes = {
                let mut state = self.state();
                loop {
                    if state.closed {
                        return;
                    }
                    if !state.parked {
                        if let Some(bytes) = state.queue.pop_front() {
                            state.writing = true;
                            break bytes;
                        }
                    }
                    state = self
                        .changed
                        .wait(state)
                        .unwrap_or_else(PoisonError::into_inner);
                }
            };
            let written = stdin.write_all(&bytes).and_then(|_| stdin.flush());
            let mut state = self.state();
            state.writing = false;
            if written.is_err() {
                state.closed = true;
            }
            self.changed.notify_all();
            if state.closed {
                return;
            }
        }
    }

    /// Stop the writer between two inputs. False when it is still inside a
    /// write after `timeout`: a child that stopped reading stdin.
    fn park(&self, timeout: Duration) -> bool {
        let mut state = self.state();
        state.parked = true;
        let (state, _) = self
            .changed
            .wait_timeout_while(state, timeout, |state| state.writing)
            .unwrap_or_else(PoisonError::into_inner);
        !state.writing
    }

    fn resume(&self) {
        self.state().parked = false;
        self.changed.notify_all();
    }

    /// Whether the writer still holds stdin open, and the inputs queued.
    fn snapshot(&self) -> (bool, Vec<Vec<u8>>) {
        let state = self.state();
        (!state.closed, state.queue.iter().cloned().collect())
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SurfaceExitInfo {
    pub exit_code: i32,
    pub signal: i32,
    pub reason: &'static str,
}

pub struct PtySurface {
    pub surface_id: Vec<u8>,
    /// The name the surface was spawned under. `SurfaceInfo.title` reports it,
    /// and clients select surfaces by it (`term-mesh-peer attach <name>`), so it
    /// never changes. Layouts show [`PtySurface::display_title`] instead.
    pub title: String,
    /// The window title the program last set (`OSC 0`/`OSC 2`), `None` until
    /// it sets one or after it clears it.
    live_title: Mutex<Option<String>>,
    /// Set when a title change was announced and the host has not taken it
    /// yet ([`PtySurface::mark_title_seen`]). A spinner retitles several times
    /// a second; this keeps it at one announcement per host pass.
    title_unseen: AtomicBool,
    pub workspace_name: String,
    pub cols: AtomicU32,
    pub rows: AtomicU32,
    /// Directory the child was spawned in (absolute path when resolvable).
    /// Only a fallback for reporting: what a viewer is shown is where the
    /// shell is *now*, via [`PtySurface::current_cwd`].
    pub cwd: String,
    /// Wall clock at spawn, so a reader can tell a surface apart from an
    /// older one that happens to answer to the same id.
    ///
    /// Surface ids are derived, and a derived id can be re-minted over a pane
    /// that is still alive from an earlier daemon run. When that happens the
    /// manifest naming the id looks perfectly healthy — every surface it
    /// references resolves — while pointing at the wrong process. The one
    /// fact that separates the two is age: a surface that predates the
    /// manifest claiming it was never the surface that manifest created.
    /// `process_start_time` cannot answer this; it is boot-relative, kept for
    /// pid-reuse checks, and not comparable to a record's unix timestamp.
    pub spawned_at_unix_secs: u64,
    /// The authoritative broadcast sender. Subscribers are created via
    /// `.subscribe()`; the reader task owns a cloned sender for fan-out.
    pub broadcast_tx: broadcast::Sender<PtyChunk>,
    /// Set true when the PTY reader has observed EOF or the child died.
    /// Subscribers should detach when this flips.
    pub dead: AtomicBool,
    /// Notified when `dead` flips; lets relay tasks exit promptly without
    /// polling the flag.
    pub dead_notify: Notify,
    /// Turns true once the reader task has put this surface's last output in
    /// the ring and the broadcast, or ended without any. `dead` can be set
    /// before that: `child_has_exited()` marks the surface dead as soon as
    /// waitpid sees the exit, while the child's final bytes may still be
    /// unread in the PTY or pipe. A relay waits for this before it drains.
    output_finished: watch::Sender<bool>,
    /// Monotonic byte offset for PTY chunks. Used only to de-duplicate replay
    /// bytes against live broadcast bytes at attach time.
    byte_seq: AtomicU64,
    last_interactive_input_nanos: AtomicU64,
    /// Wall clock of the last output and the last viewer input, 0 for none
    /// since this image started. `tm-agent gc` reads them to tell an idle
    /// shell from one that is working with nobody watching.
    last_output_unix_ms: AtomicU64,
    last_input_unix_ms: AtomicU64,
    /// Viewers that open links this surface's programs ask for.
    pub(crate) link_viewers: super::link_open::LinkViewers,
    replay: Mutex<ReplayBuffer>,
    /// Kind-specific state — see [`SurfaceIo`].
    io: SurfaceIo,
    /// `EnsureSurfaceResponse.instance_id` of the ensure that spawned this
    /// process, unset for a surface that was not ensured. It lives on the
    /// surface, not only in the manager's record, so an attach reads the id of
    /// the exact process it subscribed to even while an ensure replaces it.
    ensure_instance: OnceLock<Vec<u8>>,
    child: Mutex<ChildLifecycle>,
    signal_owners: AtomicUsize,
    reap_owners: AtomicUsize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ChildState {
    Running,
    Signaled,
    Reaped,
    /// SIGKILL was delivered but the child could not be reaped within the
    /// teardown's bounded window — it is stuck mid-exit in the kernel.
    ///
    /// Terminal, and deliberately NOT `Reaped`: the pid was never waited on,
    /// so it may still be recycled, and every signalling path must therefore
    /// leave it alone from here on. Treated as gone for liveness, because a
    /// SIGKILLed process never comes back.
    Abandoned,
}

#[derive(Debug)]
struct ChildLifecycle {
    pid: libc::pid_t,
    /// Captured at spawn. The group can outlive its leader, so resolving it
    /// from `pid` after waitpid is exactly too late for orphan cleanup.
    process_group: libc::pid_t,
    /// Linux `/proc/<pid>/stat` starttime captured at spawn. PID plus this
    /// marker distinguishes the same live process from a recycled number.
    process_start_time: Option<u64>,
    state: ChildState,
    exit: Option<SurfaceExitInfo>,
}

/// The "please exit" signal for this surface's child: SIGHUP for a PTY
/// child (what a real terminal hangup delivers, so a shell's EXIT trap
/// runs), SIGTERM for an agent child (there is no terminal to hang up;
/// SIGTERM is the ordinary polite kill for a piped subprocess, matching
/// the headless manager's discipline).
fn polite_exit_signal(io: &SurfaceIo) -> libc::c_int {
    match io {
        SurfaceIo::Pty(_) => libc::SIGHUP,
        SurfaceIo::Agent(_) => libc::SIGTERM,
    }
}

/// Deliver `signal` to the child behind `io`: a plain `kill` for a PTY
/// child, the whole process group for an agent child — agent spawn calls
/// `setsid`, so pgid == pid and `killpg` reaches the CLI the bridge is
/// driving, not just the bridge (reuses the headless manager's
/// group-signal helper, ESRCH/pid-fallback included).
///
/// Safety: every caller holds the surface's lifecycle mutex, which proves
/// the child has not been reaped — so the pid cannot yet have been
/// recycled to an unrelated process.
fn deliver_signal(
    io: &SurfaceIo,
    pid: libc::pid_t,
    process_group: libc::pid_t,
    signal: libc::c_int,
) -> bool {
    match io {
        SurfaceIo::Pty(_) => unsafe { libc::kill(pid, signal) == 0 },
        SurfaceIo::Agent(_) => unsafe { libc::killpg(process_group, signal) == 0 },
    }
}

fn process_group_exists(process_group: libc::pid_t) -> bool {
    process_group > 1
        && (unsafe { libc::killpg(process_group, 0) } == 0
            || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM))
}

/// Seconds since the epoch, saturating to 0 if the clock is before it.
fn now_unix_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

#[cfg(target_os = "linux")]
fn process_start_time(pid: libc::pid_t) -> Option<u64> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let after_name = stat.rsplit_once(')')?.1.trim();
    // Fields after `comm` begin with field 3 (`state`); starttime is field 22.
    after_name.split_whitespace().nth(19)?.parse().ok()
}

#[cfg(target_os = "macos")]
fn process_start_time(pid: libc::pid_t) -> Option<u64> {
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    let written =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size) };
    if written != size || info.pbi_start_tvsec == 0 {
        return None;
    }
    // Seconds alone can collide for two short-lived processes. Keep the
    // kernel's full timeval identity in one stable integer.
    Some(
        info.pbi_start_tvsec
            .saturating_mul(1_000_000)
            .saturating_add(info.pbi_start_tvusec),
    )
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn process_start_time(_pid: libc::pid_t) -> Option<u64> {
    None
}

fn same_process_is_live(child: &ChildLifecycle) -> bool {
    child.process_start_time.is_some()
        && process_start_time(child.pid) == child.process_start_time
        && unsafe { libc::kill(child.pid, 0) } == 0
}

/// Reap descendants adopted by term-meshd after the tracked shell exits.
/// `waitpid(-pgid, …)` cannot touch another surface because every agent
/// surface starts in its own session/process group.
fn reap_process_group_children(process_group: libc::pid_t) -> usize {
    let mut reaped = 0;
    loop {
        let mut status = 0;
        let result = unsafe { libc::waitpid(-process_group, &mut status, libc::WNOHANG) };
        if result > 0 {
            reaped += 1;
            continue;
        }
        if result < 0 && std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return reaped;
    }
}

#[derive(Debug, Default)]
struct ProcessGroupCleanup {
    alive_before: bool,
    term_delivered: bool,
    kill_delivered: bool,
    reaped: usize,
    alive_after: bool,
}

fn cleanup_process_group(process_group: libc::pid_t) -> ProcessGroupCleanup {
    let mut receipt = ProcessGroupCleanup {
        alive_before: process_group_exists(process_group),
        ..Default::default()
    };
    if !receipt.alive_before {
        return receipt;
    }
    receipt.term_delivered = unsafe { libc::killpg(process_group, libc::SIGTERM) == 0 };
    for _ in 0..FORCE_KILL_GRACE_POLLS {
        receipt.reaped += reap_process_group_children(process_group);
        if !process_group_exists(process_group) {
            return receipt;
        }
        std::thread::sleep(FORCE_KILL_GRACE_INTERVAL);
    }
    receipt.kill_delivered = unsafe { libc::killpg(process_group, libc::SIGKILL) == 0 };
    for _ in 0..REAP_AFTER_KILL_POLLS {
        receipt.reaped += reap_process_group_children(process_group);
        if !process_group_exists(process_group) {
            return receipt;
        }
        std::thread::sleep(REAP_AFTER_KILL_INTERVAL);
    }
    receipt.alive_after = process_group_exists(process_group);
    receipt
}

/// Winsize arbitration state for one PTY (behind `size_requests`).
///
/// An attacher whose user chose the smallest-grid rule
/// (`prefer_smallest_grid`) overrides both policies below while it stays
/// attached: per-axis min across all requests, whoever typed, so every viewer
/// can draw the whole grid (tmux `window-size smallest`).
///
/// Otherwise two policies, picked by whether anyone has typed:
///
/// - Someone attached has sent input → the most recent typist's requested
///   size rules (tmux `window-size latest`). The pane a person is working
///   in must be able to reclaim its grid from a smaller viewer that merely
///   *watches* — under a pure min rule the watcher pins the PTY and the
///   working pane has no counter-move at all.
/// - Nobody has typed → per-axis min across all requests (tmux default),
///   so a workspace mirrored read-only into differently-sized windows
///   renders whole in every one of them.
#[derive(Debug, Default)]
struct SizeArbiter {
    /// Requested winsize per live attacher.
    requests: HashMap<u64, (u16, u16)>,
    /// When each attacher last expressed explicit user activity (typing or a
    /// focused resize), as a per-surface monotonic stamp.
    /// Entries leave with their attacher (`drop_size_request`), so a
    /// departed typist cannot rule from the grave.
    activity_stamps: HashMap<u64, u64>,
    next_stamp: u64,
    /// Attachers that asked for the smallest-grid rule. Leave with their
    /// attacher, like `activity_stamps`.
    prefer_smallest: BTreeSet<u64>,
}

/// Which rule picked the arbitrated size, and for `LatestTypist` whose
/// request it was. Logged with every winsize change the arbiter makes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SizeRule {
    SmallestGrid,
    LatestTypist(u64),
    Minimum,
}

impl SizeArbiter {
    fn decide(&self) -> Option<((u16, u16), SizeRule)> {
        let smallest_rule = self
            .prefer_smallest
            .iter()
            .any(|id| self.requests.contains_key(id));
        let latest_typist = self
            .activity_stamps
            .iter()
            .filter(|(id, _)| self.requests.contains_key(*id))
            .max_by_key(|&(_, stamp)| *stamp)
            .map(|(id, _)| *id);
        if let Some(id) = latest_typist.filter(|_| !smallest_rule) {
            return self
                .requests
                .get(&id)
                .map(|&size| (size, SizeRule::LatestTypist(id)));
        }
        let cols = self.requests.values().map(|&(c, _)| c).min()?;
        let rows = self.requests.values().map(|&(_, r)| r).min()?;
        let rule = if smallest_rule {
            SizeRule::SmallestGrid
        } else {
            SizeRule::Minimum
        };
        Some(((cols, rows), rule))
    }

    fn effective(&self) -> Option<(u16, u16)> {
        self.decide().map(|(size, _)| size)
    }

    /// The arbitration as one log field: the rule, then every live request
    /// in requester order, `*` marking the requests with an activity stamp
    /// and `s` the ones that asked for the smallest grid.
    fn describe(&self) -> String {
        let rule = match self.decide() {
            Some((_, SizeRule::SmallestGrid)) => "smallest_grid".to_string(),
            Some((_, SizeRule::LatestTypist(id))) => format!("latest_typist:{id}"),
            Some((_, SizeRule::Minimum)) => "minimum".to_string(),
            None => "none".to_string(),
        };
        let mut ids: Vec<u64> = self.requests.keys().copied().collect();
        ids.sort_unstable();
        let requests: Vec<String> = ids
            .iter()
            .map(|id| {
                let (cols, rows) = self.requests[id];
                let typed = if self.activity_stamps.contains_key(id) {
                    "*"
                } else {
                    ""
                };
                let smallest = if self.prefer_smallest.contains(id) {
                    "s"
                } else {
                    ""
                };
                format!("{id}:{cols}x{rows}{typed}{smallest}")
            })
            .collect();
        format!("{rule} [{}]", requests.join(" "))
    }
}

fn agent_login_shell() -> String {
    let passwd_shell = passwd_login_shell();
    resolve_agent_login_shell(
        std::env::var("SHELL").ok().as_deref(),
        passwd_shell.as_deref(),
    )
}

fn resolve_agent_login_shell(env_shell: Option<&str>, passwd_shell: Option<&str>) -> String {
    // An agent belongs to the account, not to the daemon service manager.
    // systemd commonly injects SHELL=/bin/sh even when the account is
    // chsh-ed to zsh. Preferring that process value made agents skip
    // ~/.zshenv while an SSH login loaded it, so readiness and launch saw
    // two different environments. Terminal panes keep their historical
    // process-SHELL precedence in `login_shell_cmd`; daemon-owned agents use
    // the account's shell first because that is their documented contract.
    let candidate = resolve_login_shell(passwd_shell, env_shell);
    match candidate.rsplit('/').next().unwrap_or("") {
        "sh" | "bash" | "zsh" | "dash" | "ksh" | "mksh" => candidate,
        // `agent-env` is explicitly a Bourne-compatible fragment. Accounts
        // using fish/csh still get a deterministic compatible loader.
        _ => "/bin/sh".into(),
    }
}

fn agent_environment_failure_action(message: &'static str, code: i32) -> String {
    let event = serde_json::json!({
        "type": "result",
        "subtype": "error",
        "is_error": true,
        "stop_reason": "environment_failed",
        "result": message,
    })
    .to_string();
    format!(
        "printf '%s\\n' {}; exit {code}",
        tm_agent_bridge::location::shell_quote(&event)
    )
}

fn is_agent_env_name(key: &str) -> bool {
    !key.is_empty()
        && key.bytes().enumerate().all(|(index, byte)| {
            byte == b'_' || byte.is_ascii_alphabetic() || (index > 0 && byte.is_ascii_digit())
        })
}

/// Command body run by the account's login shell for a peer-owned agent.
/// The shell has already loaded its normal login profile. This adds the
/// documented literal-profile fallback and agent-env fragment, then overlays
/// requested values and finally unforgeable internal identity.
fn agent_launch_script(
    shell: &str,
    command: &str,
    args: &[&str],
    requested_env: &[(String, String)],
    identity_env: &[(String, String)],
    nonce: &str,
) -> std::io::Result<(String, Vec<(String, String)>)> {
    let profile_failure = agent_environment_failure_action(
        "remote agent could not load ~/.profile",
        tm_agent_bridge::location::PROFILE_LOAD_EXIT,
    );
    let agent_env_failure = agent_environment_failure_action(
        "remote agent could not load ~/.config/term-mesh/agent-env",
        tm_agent_bridge::location::AGENT_ENV_LOAD_EXIT,
    );
    // fd 1/2 were hidden while the login shell automatically loaded its
    // profile; restore the bridge's protocol/stdout and diagnostics/stderr.
    let mut script = format!(
        "exec 1>&3 2>&4 3>&- 4>&-; SHELL={}; export SHELL; ",
        tm_agent_bridge::location::shell_quote(shell)
    );
    script.push_str(&tm_agent_bridge::location::login_environment_prelude(
        &profile_failure,
        &agent_env_failure,
    ));
    script.push_str(&format!(
        r#"export PATH="{}"; "#,
        tm_agent_bridge::location::path_with_extra(
            requested_env
                .iter()
                .find(|(key, _)| key == "PATH")
                .map(|(_, value)| value.as_str())
        )
    ));

    let mut merged: BTreeMap<String, String> = requested_env.iter().cloned().collect();
    merged.extend(identity_env.iter().cloned());
    // Values travel in inherited environment slots rather than the shell's
    // argv, where `ps` would expose API keys. Random names keep profiles from
    // colliding with the saved overlay. `env -u` removes every slot before
    // exec, while quoted shell expansion restores the real key/value only
    // after all sourcing has completed.
    let mut saved_env = Vec::new();
    let mut unset_args = Vec::new();
    let mut exports = Vec::new();
    for (index, (key, value)) in merged
        .into_iter()
        // Same explicit exception as the SSH bridge: PATH is not an assignment
        // here, it is the extra directories folded into the export above.
        .filter(|(key, _)| key != "PATH")
        .enumerate()
    {
        if !is_agent_env_name(&key) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "agent environment contains an invalid key",
            ));
        }
        let saved = format!("TERMMESH_LAUNCH_{nonce}_{index}");
        saved_env.push((saved.clone(), value));
        // `key` was wire-validated as a portable identifier and `saved` is
        // generated from a UUID/index, so only the VALUE needs quoting. The
        // expansion must remain live shell syntax; shell_join would quote the
        // dollar sign itself and pass the placeholder literally.
        unset_args.push(format!("-u {saved}"));
        exports.push(format!(r#"export {key}="${{{saved}}}";"#));
    }
    script.push_str(&exports.join(" "));
    if !exports.is_empty() {
        script.push(' ');
    }
    script.push_str(&tm_agent_bridge::location::environment_diagnostic_event());
    script.push_str("exec env ");
    // BSD env stops parsing options at the first assignment, so every -u
    // must precede every restored KEY=value.
    script.push_str(&unset_args.join(" "));
    if !unset_args.is_empty() {
        script.push(' ');
    }
    let mut command_argv = vec![command.to_string()];
    command_argv.extend(args.iter().map(|arg| (*arg).to_string()));
    script.push_str(&tm_agent_bridge::location::shell_join(&command_argv));
    Ok((script, saved_env))
}

fn agent_shell_wrapper(shell: &str, launch_script: String) -> String {
    let shell_argv = vec![shell.to_string(), "-l".into(), "-c".into(), launch_script];
    format!(
        "exec 3>&1 4>&2; exec {} >/dev/null 2>&1",
        tm_agent_bridge::location::shell_join(&shell_argv)
    )
}

/// The daemon process can carry auth tokens, peer credentials and control
/// sockets that an authenticated peer must not recover by ensuring
/// `/usr/bin/env`. Start from nothing and pass only account identity plus
/// locale inputs needed by a login shell. PATH is deliberately absent here:
/// the shared launch script installs the fixed remote PATH after sourcing.
fn configure_agent_command_environment(
    command: &mut std::process::Command,
    shell: &str,
    saved_env: Vec<(String, String)>,
) {
    const ALLOWLIST: &[&str] = &[
        "HOME",
        "USER",
        "LOGNAME",
        "LANG",
        "LANGUAGE",
        "LC_ALL",
        "LC_CTYPE",
        "LC_COLLATE",
        "LC_MESSAGES",
        "LC_MONETARY",
        "LC_NUMERIC",
        "LC_TIME",
        "TZ",
    ];
    command.env_clear();
    for key in ALLOWLIST {
        if let Some(value) = std::env::var_os(key) {
            command.env(key, value);
        }
    }
    command.env("SHELL", shell);
    command.envs(saved_env);
}

impl PtySurface {
    #[cfg(test)]
    pub fn spawn(
        surface_id: Vec<u8>,
        title: String,
        command: &str,
        args: &[&str],
        cols: u16,
        rows: u16,
        cwd: Option<&str>,
    ) -> std::io::Result<Arc<Self>> {
        Self::spawn_with_env(surface_id, title, command, args, cols, rows, cwd, &[])
    }

    fn spawn_with_env(
        surface_id: Vec<u8>,
        title: String,
        command: &str,
        args: &[&str],
        cols: u16,
        rows: u16,
        cwd: Option<&str>,
        requested_env: &[(String, String)],
    ) -> std::io::Result<Arc<Self>> {
        // Explicit profile env overlays the daemon environment; term-mesh's
        // internal identity is appended last and therefore cannot be forged.
        let mut merged_env: BTreeMap<String, String> = requested_env.iter().cloned().collect();
        if let Some(path) = pane_path(requested_env) {
            merged_env.insert("PATH".to_string(), path);
        }
        let chosen_browser = merged_env
            .get("BROWSER")
            .cloned()
            .or_else(|| std::env::var("BROWSER").ok());
        merged_env.extend(super::link_open::browser_env(chosen_browser.as_deref()));
        let viewed_on_this_machine =
            merged_env.remove(VIEWED_ON_THIS_MACHINE_ENV).as_deref() == Some("1");
        merged_env.extend(pane_environment(&surface_id, viewed_on_this_machine));
        let child_env: Vec<(String, String)> = merged_env.into_iter().collect();
        let child = pty::spawn(command, args, cols, rows, cwd, &child_env)?;
        pty::set_nonblocking(child.master_fd)?;
        let (tx, _rx) = broadcast::channel::<PtyChunk>(BROADCAST_CAPACITY);

        let resolved_cwd = cwd.map(|c| c.to_string()).unwrap_or_else(|| {
            std::env::current_dir()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default()
        });

        let surface = Arc::new(PtySurface {
            surface_id: surface_id.clone(),
            title,
            live_title: Mutex::new(None),
            title_unseen: AtomicBool::new(false),
            workspace_name: "peer-host".into(),
            cols: AtomicU32::new(cols as u32),
            rows: AtomicU32::new(rows as u32),
            cwd: resolved_cwd,
            spawned_at_unix_secs: now_unix_secs(),
            broadcast_tx: tx.clone(),
            dead: AtomicBool::new(false),
            dead_notify: Notify::new(),
            output_finished: watch::channel(false).0,
            byte_seq: AtomicU64::new(0),
            last_interactive_input_nanos: AtomicU64::new(0),
            last_output_unix_ms: AtomicU64::new(0),
            last_input_unix_ms: AtomicU64::new(0),
            link_viewers: Default::default(),
            replay: Mutex::new(ReplayBuffer::default()),
            ensure_instance: OnceLock::new(),
            io: SurfaceIo::Pty(PtyIo {
                master_fd: child.master_fd,
                modes: Mutex::new(BTreeSet::new()),
                size_requests: Mutex::new(SizeArbiter::default()),
                screen: Mutex::new(ScreenModel::new(cols, rows)?),
                wake: ReaderWake::new()?,
                park: Mutex::new(ReaderPark::default()),
                parked: Notify::new(),
                input: PtyInput::default(),
            }),
            child: Mutex::new(ChildLifecycle {
                pid: child.pid,
                process_group: child.pid,
                process_start_time: process_start_time(child.pid),
                state: ChildState::Running,
                exit: None,
            }),
            signal_owners: AtomicUsize::new(0),
            reap_owners: AtomicUsize::new(0),
        });

        Self::start_pty_reader(surface.clone(), tx, QueryFilter::default());

        Ok(surface)
    }

    /// Start the thread that reads this surface's PTY. `filter` is where the
    /// previous reader of the same PTY stopped, or a fresh filter for a new
    /// one.
    ///
    /// A [`ReadPump`] thread drains the PTY into a pipe, and this thread
    /// reads the pipe. The filter, the screen feed and the broadcast then do
    /// not stand between two reads of the PTY, so the child can write on
    /// while the output before it is processed. Neither thread is a runtime
    /// task, so a runtime shutdown does not wait on a blocked `read(2)`.
    fn start_pty_reader(
        reader_surface: Arc<PtySurface>,
        tx: broadcast::Sender<PtyChunk>,
        filter: QueryFilter,
    ) {
        let failed_surface = reader_surface.clone();
        let cancelled = Arc::new(AtomicBool::new(false));
        let (reader_done, reader_ended) = tokio::sync::oneshot::channel::<()>();
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            let cancel = ReaderCancel {
                cancelled: cancelled.clone(),
                surface: Arc::downgrade(&reader_surface),
            };
            runtime.spawn(async move {
                let _cancel = cancel;
                let _ = reader_ended.await;
            });
        }
        let spawned = std::thread::Builder::new()
            .name(format!(
                "pty-reader-{}",
                hex_short(&reader_surface.surface_id)
            ))
            .stack_size(PTY_READER_STACK_BYTES)
            .spawn(move || {
                let _reader_done = reader_done;
                reader_surface.read_pty(tx, filter, &cancelled);
            });
        if let Err(e) = spawned {
            tracing::error!("PTY reader thread spawn failed: {e}");
            failed_surface.hangup();
            failed_surface.mark_dead("pty_reader_thread_spawn_failed");
        }
    }

    /// The body of the reader thread. Ends at the PTY's end of file, when
    /// [`PtySurface::park_reader`] stops it between two reads, or when the
    /// runtime that started it shuts down (`cancelled`).
    fn read_pty(
        self: Arc<Self>,
        tx: broadcast::Sender<PtyChunk>,
        filter: QueryFilter,
        cancelled: &AtomicBool,
    ) {
        let mut output_finished = OutputFinishedGuard(Some(self.clone()));
        let Some(pty) = self.pty_io() else {
            // Structurally impossible: this thread is started only for a
            // PTY surface. Guarded rather than unwrapped so a future refactor
            // cannot turn it into a reader panic.
            tracing::error!("PTY reader spawned on a non-PTY surface");
            return;
        };
        let master_fd = pty.master_fd;
        pty.wake.drain();
        let start_pump = || match ReadPump::start(master_fd, &self) {
            Ok(pump) => Some(pump),
            Err(e) => {
                // Without the pump this thread reads the PTY itself: slower
                // under a flood, the same bytes in the same order.
                tracing::warn!(
                    "PTY pump did not start on surface {}, reading the PTY directly: {e}",
                    hex_short(&self.surface_id)
                );
                None
            }
        };
        #[cfg(all(test, feature = "path-bench"))]
        super::path_bench::READER_FD.set(master_fd);
        let mut pump = start_pump();
        let mut output = PtyOutput::new(pty, filter);
        let mut buf = vec![0u8; READ_BUF_SIZE];
        loop {
            let flags = pty.wake.take();
            if cancelled.load(Ordering::Acquire) {
                // As a cancelled reader task did: stop and let go of the
                // surface, whose Drop then hangs up the child.
                if let Some(pump) = pump.take() {
                    drop(pump.stop_and_drain());
                }
                return;
            }
            if flags & WAKE_PARK != 0 && pty.park.lock().is_ok_and(|park| park.wanted) {
                // Every byte the pump took from the PTY is processed before
                // the park, so what the child writes from here on waits in
                // the PTY and nowhere else.
                if let Some(pump) = pump.take() {
                    for chunk in pump.stop_and_drain() {
                        output.process(&self, pty, &tx, &chunk, std::time::Instant::now());
                    }
                }
                match pty.park.lock() {
                    Ok(mut park) if park.wanted => {
                        // Between two reads: the screen, the ring and the
                        // filter all describe the same byte position.
                        send_broadcast_batch_output(&tx, output.broadcast_batch.flush_remaining());
                        output_finished.0.take();
                        park.filter = Some(output.filter.into_parts());
                        drop(park);
                        pty.parked.notify_one();
                        return;
                    }
                    // Called off while the pump stopped: read on.
                    _ => pump = start_pump(),
                }
            }
            if flags & WAKE_COMPRESS != 0 && output.idle_compression.is_on() {
                output
                    .idle_compression
                    .disturbed_at(tokio::time::Instant::now());
            }
            // In order: a batch that is due goes out, then output is read,
            // and only a surface with neither does idle work.
            let now = tokio::time::Instant::now();
            if output
                .broadcast_batch
                .deadline()
                .is_some_and(|due| due <= now)
            {
                let flushing = std::time::Instant::now();
                send_broadcast_batch_output(&tx, output.broadcast_batch.flush_due_at(now));
                output
                    .timing
                    .add_between(5, flushing, std::time::Instant::now());
            }

            let src_fd = pump.as_ref().map_or(master_fd, |pump| pump.read_fd);
            let reading = std::time::Instant::now();
            // Safety: libc::read on a nonblocking fd this surface owns, into
            // a buffer of `buf.len()` bytes.
            let n = unsafe { libc::read(src_fd, buf.as_mut_ptr() as *mut _, buf.len()) };
            output.timing.add(1, reading.elapsed());
            if n > 0 {
                output.process(&self, pty, &tx, &buf[..n as usize], reading);
                continue;
            }
            if n == 0 {
                tracing::info!(
                    "PTY reader EOF on surface {:?}",
                    hex_short(&self.surface_id)
                );
                break;
            }
            let err = std::io::Error::last_os_error();
            match err.raw_os_error() {
                Some(libc::EAGAIN) | Some(libc::EINTR) => {}
                // macOS reports EIO both for "child has exited" AND
                // transiently between fork and exec. Only the PTY itself
                // gives EIO; the pump handles it the same way.
                Some(libc::EIO) if pump.is_none() => {
                    if self.child_has_exited() {
                        tracing::info!(
                            "PTY reader EOF on surface {:?}",
                            hex_short(&self.surface_id)
                        );
                        break;
                    }
                    // poll reports such an fd readable at once.
                    std::thread::sleep(PTY_EIO_RETRY);
                    continue;
                }
                _ => {
                    tracing::warn!(
                        "PTY read error on surface {:?}: {err}",
                        hex_short(&self.surface_id)
                    );
                    break;
                }
            }
            output.wait(&self, pty, src_fd);
        }
        if let Some(pump) = pump.take() {
            // After an end of file the pump has stopped and this is empty;
            // after a read error it is what the pump still held.
            for chunk in pump.stop_and_drain() {
                output.process(&self, pty, &tx, &chunk, std::time::Instant::now());
            }
        }
        send_broadcast_batch_output(&tx, output.broadcast_batch.flush_remaining());
        // The final bytes are in replay+broadcast. Say so before reaping: a
        // relay may already have seen the surface die through
        // `child_has_exited()` and be waiting for them.
        self.finish_output();
        self.finish_after_eof("pty_eof");
        self.mark_dead("pty_eof");
    }

    /// Spawn a non-PTY agent child owned through three anonymous pipes.
    ///
    /// The executable and args are used verbatim — a `tm-agent-bridge`
    /// invocation in practice, but the daemon carries no bridge knowledge.
    /// Its stdout is consumed as raw bytes and re-broadcast as
    /// newline-terminated chunks (chunk boundary == line boundary for every
    /// line up to [`AGENT_CHUNK_MAX_BYTES`], so a reconnect cut can never
    /// split an ordinary NDJSON event in half; a longer run of bytes is
    /// flushed in bounded mid-line chunks so it can never breach the wire
    /// frame limit — see the constant's doc). Bytes pass through undecoded:
    /// non-JSON diagnostic lines (`[bridge] …`) and even non-UTF-8 output
    /// reach the viewer as-is (its decoder is the tolerant party). stderr
    /// is drained and discarded. stdin receives viewer turn input via
    /// [`PtySurface::write_all`].
    ///
    /// Lifecycle is the same [`ChildLifecycle`] state machine the PTY path
    /// uses: `std::process::Child` neither kills nor reaps on drop, so the
    /// surface's own kill/waitpid-under-mutex machinery is the pid's only
    /// owner. `setsid` in the child gives it its own process group (pgid ==
    /// pid) so teardown can `killpg` the bridge AND the CLI it is driving —
    /// the same discipline as the daemon's headless agents.
    fn spawn_agent(
        surface_id: Vec<u8>,
        title: String,
        command: &str,
        args: &[&str],
        cwd: Option<&str>,
        agent_cli: String,
        requested_env: &[(String, String)],
    ) -> std::io::Result<Arc<Self>> {
        use std::os::unix::process::CommandExt;

        let shell = agent_login_shell();
        let nonce = uuid::Uuid::new_v4().simple().to_string();
        let (requested_env, identity) = agent_identity_environment(&surface_id, requested_env);
        let (launch_script, saved_env) =
            agent_launch_script(&shell, command, args, &requested_env, &identity, &nonce)?;
        // Preserve the child's real stdout/stderr on fd 3/4, but hide output
        // from the shell's automatic login profile. The inner script restores
        // them before loading the explicit fallback files and launching the
        // bridge, so only fixed, value-free load errors reach the protocol.
        let outer = agent_shell_wrapper(&shell, launch_script);
        let mut cmd = std::process::Command::new("/bin/sh");
        cmd.args(["-c", &outer])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped());
        configure_agent_command_environment(&mut cmd, &shell, saved_env);
        if let Some(dir) = cwd {
            cmd.current_dir(dir);
        }
        let original_nofile = super::fd_limit::ensure_raised();
        // Safety: setsid and setrlimit are single system calls; nothing else
        // runs pre-exec.
        unsafe {
            cmd.pre_exec(move || {
                super::fd_limit::restore_in_child(original_nofile.as_ref());
                if libc::setsid() == -1 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }

        let mut child = cmd.spawn()?;
        let pid = child.id() as libc::pid_t;
        let stdin = child.stdin.take().ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::Other, "agent child stdin missing")
        })?;
        let stdout = child.stdout.take().ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::Other, "agent child stdout missing")
        })?;
        let stderr = child.stderr.take().ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::Other, "agent child stderr missing")
        })?;
        // From here the ChildLifecycle below is the pid's only owner —
        // `std::process::Child::drop` is a no-op for process lifetime.
        drop(child);
        let stdin = OwnedFd::from(stdin);
        let stdout = OwnedFd::from(stdout);
        let stderr = OwnedFd::from(stderr);
        let stdin_fd = stdin.as_raw_fd();
        let stdout_fd = stdout.as_raw_fd();
        let stderr_for_handoff = stderr.try_clone()?;

        let input = AgentInput::new(VecDeque::new(), false);
        Self::spawn_agent_writer(&surface_id, Arc::clone(&input), stdin)?;

        let (tx, _rx) = broadcast::channel::<PtyChunk>(BROADCAST_CAPACITY);
        let resolved_cwd = cwd.map(|c| c.to_string()).unwrap_or_else(|| {
            std::env::current_dir()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default()
        });

        let stderr_tail = Arc::new(Mutex::new(VecDeque::new()));
        tracing::info!(
            surface_id = %hex_id(&surface_id),
            owner_pid = pid,
            process_group = pid,
            agent_cli = %agent_cli,
            cwd = %resolved_cwd,
            "agent surface process started"
        );
        let surface = Arc::new(PtySurface {
            surface_id,
            title,
            live_title: Mutex::new(None),
            title_unseen: AtomicBool::new(false),
            workspace_name: "peer-host".into(),
            // No grid behind an agent surface; reported as 0×0 and Resize
            // is accepted-and-ignored (see `resize`).
            cols: AtomicU32::new(0),
            rows: AtomicU32::new(0),
            cwd: resolved_cwd,
            spawned_at_unix_secs: now_unix_secs(),
            broadcast_tx: tx.clone(),
            dead: AtomicBool::new(false),
            dead_notify: Notify::new(),
            output_finished: watch::channel(false).0,
            byte_seq: AtomicU64::new(0),
            last_interactive_input_nanos: AtomicU64::new(0),
            last_output_unix_ms: AtomicU64::new(0),
            last_input_unix_ms: AtomicU64::new(0),
            link_viewers: Default::default(),
            replay: Mutex::new(ReplayBuffer::default()),
            ensure_instance: OnceLock::new(),
            io: SurfaceIo::Agent(AgentIo {
                agent_cli,
                input,
                stderr_tail,
                stdin_fd,
                stdout_fd,
                stderr_for_handoff,
                park: Mutex::new(AgentReaderPark::default()),
                park_request: Notify::new(),
                parked: Notify::new(),
                resume: Notify::new(),
            }),
            child: Mutex::new(ChildLifecycle {
                pid,
                process_group: pid,
                process_start_time: process_start_time(pid),
                state: ChildState::Running,
                exit: None,
            }),
            signal_owners: AtomicUsize::new(0),
            reap_owners: AtomicUsize::new(0),
        });

        Self::start_agent_readers(surface.clone(), stdout, stderr, Vec::new());
        Ok(surface)
    }

    fn spawn_agent_writer(
        surface_id: &[u8],
        input: Arc<AgentInput>,
        stdin: OwnedFd,
    ) -> std::io::Result<()> {
        std::thread::Builder::new()
            .name(format!("term-mesh-agent-input-{}", hex_short(surface_id)))
            .spawn(move || input.run_writer(std::fs::File::from(stdin)))?;
        Ok(())
    }

    /// Start reading an agent child's stdout and draining its stderr.
    /// `pending` is output after the last newline that a previous image of
    /// this process read but did not send.
    fn start_agent_readers(surface: Arc<Self>, stdout: OwnedFd, stderr: OwnedFd, pending: Vec<u8>) {
        // stdout reader: bounded raw-byte framing instead of the headless
        // manager's `BufReader::lines()` pattern (adversarial findings,
        // peer agent surface). `lines()` had two structural failures here:
        // it demands UTF-8 (one invalid byte in a bridge's output killed
        // the reader — and with it the surface), and it accumulates a
        // newline-less stream in full before yielding anything (unbounded
        // host memory against a broken or hostile child). This loop scans
        // the raw pipe bytes for '\n' instead: a complete line is emitted
        // as one chunk WITH its newline (the viewer's decoder cuts on
        // '\n', so a chunk without it would glue two events together), a
        // partial line that reaches `AGENT_CHUNK_MAX_BYTES` is flushed as
        // a bounded mid-line chunk — the same split contract as an
        // oversized line, see the constant's doc for the kill-loop it
        // prevents — and bytes travel undecoded. Memory is bounded by one
        // pending chunk plus the BufReader's fixed buffer. EOF flushes a
        // trailing newline-less line with '\n' appended, the same shape
        // `lines()` gave a final unterminated line.
        let reader_surface = surface.clone();
        let tx = surface.broadcast_tx.clone();
        tokio::spawn(async move {
            let _output_finished = OutputFinishedGuard(Some(reader_surface.clone()));
            let SurfaceIo::Agent(agent) = &reader_surface.io else {
                return;
            };
            let receiver = match tokio::net::unix::pipe::Receiver::from_owned_fd(stdout) {
                Ok(receiver) => receiver,
                Err(e) => {
                    tracing::error!(
                        surface_id = %hex_id(&reader_surface.surface_id),
                        owner_pid = reader_surface.pid(),
                        error = %e,
                        "agent stdout pipe registration failed"
                    );
                    reader_surface.shutdown_forcibly();
                    reader_surface.mark_dead("stdout_pipe_registration_failed");
                    return;
                }
            };
            // Same ordering contract as the PTY reader: claim the seq,
            // then the ring, then the broadcast, so an attach that
            // snapshots the ring before subscribing can never observe a
            // chunk missing from both. QueryFilter and the screen model
            // are PTY concerns and are deliberately skipped.
            let emit = |bytes: Vec<u8>| {
                let seq = reader_surface
                    .byte_seq
                    .fetch_add(bytes.len() as u64, Ordering::Relaxed);
                reader_surface
                    .last_output_unix_ms
                    .store(unix_now_ms(), Ordering::Relaxed);
                let chunk = PtyChunk { seq, bytes };
                if let Ok(mut replay) = reader_surface.replay.lock() {
                    replay.push(chunk.clone());
                }
                // Err only means "no subscribers", which is fine.
                let _ = tx.send(chunk);
            };
            let mut reader = BufReader::new(receiver);
            // Invariant: `pending.len() < AGENT_CHUNK_MAX_BYTES` at the
            // top of every iteration — both arms below emit the moment it
            // reaches the cap, so this is the whole memory bound.
            let mut pending: Vec<u8> = pending;
            let mut stream_end = "stdout_eof";
            loop {
                // `fill_buf` is cancel safe, and every byte it returns is
                // consumed below before the loop comes back here, so a
                // reader parked here has nothing in hand but `pending`.
                let filled = tokio::select! {
                    biased;
                    _ = agent.park_request.notified() => {
                        agent.hold_reader(&pending).await;
                        continue;
                    }
                    filled = reader.fill_buf() => filled,
                };
                let consumed = match filled {
                    Ok([]) => {
                        tracing::info!(
                            "agent stdout EOF on surface {:?}",
                            hex_short(&reader_surface.surface_id)
                        );
                        break;
                    }
                    Ok(buf) => {
                        let mut consumed = 0;
                        while consumed < buf.len() {
                            let room = AGENT_CHUNK_MAX_BYTES - pending.len();
                            let slice = &buf[consumed..];
                            match slice.iter().take(room).position(|&b| b == b'\n') {
                                Some(pos) => {
                                    // Complete line, newline included —
                                    // `pos < room` keeps it under the cap.
                                    pending.extend_from_slice(&slice[..=pos]);
                                    consumed += pos + 1;
                                    emit(std::mem::take(&mut pending));
                                }
                                None => {
                                    let take = room.min(slice.len());
                                    pending.extend_from_slice(&slice[..take]);
                                    consumed += take;
                                    if pending.len() >= AGENT_CHUNK_MAX_BYTES {
                                        // Mid-line flush at the cap: keeps
                                        // memory and every downstream wire
                                        // frame bounded. Only a final piece
                                        // ever carries the newline.
                                        emit(std::mem::take(&mut pending));
                                    }
                                }
                            }
                        }
                        consumed
                    }
                    Err(e) => {
                        tracing::warn!(
                            "agent stdout read error on surface {:?}: {e}",
                            hex_short(&reader_surface.surface_id)
                        );
                        // Parity with the previous line reader: a partial
                        // line interrupted by a read error is dropped, not
                        // emitted as a fragment.
                        pending.clear();
                        stream_end = "stdout_read_error";
                        break;
                    }
                };
                reader.consume(consumed);
            }
            if !pending.is_empty() {
                // EOF cut a line short: emit it newline-terminated so the
                // viewer's '\n'-cutting decoder still sees a whole event.
                pending.push(b'\n');
                emit(pending);
            }
            // As in the PTY reader: the last line is out before reaping.
            reader_surface.finish_output();
            let reap_surface = reader_surface.clone();
            let _ = tokio::task::spawn_blocking(move || {
                reap_surface.finish_after_eof(stream_end);
                reap_surface.mark_dead(stream_end);
            })
            .await;
        });

        // stderr drain: discarded (the event contract lives on stdout), but
        // MUST be consumed to EOF — an undrained pipe would stall the child
        // once the kernel buffer fills. Raw bounded reads, not `lines()`:
        // stderr is arbitrary diagnostic output, so a newline-less flood
        // must not accumulate and a non-UTF-8 byte must not stop the drain
        // (a stopped drain IS the stall above). Content is logged lossily
        // at debug, one read per entry, purely for diagnosis.
        let stderr_id = hex_short(&surface.surface_id);
        let SurfaceIo::Agent(agent) = &surface.io else {
            return;
        };
        let stderr_tail = Arc::clone(&agent.stderr_tail);
        tokio::spawn(async move {
            let mut receiver = match tokio::net::unix::pipe::Receiver::from_owned_fd(stderr) {
                Ok(receiver) => receiver,
                Err(error) => {
                    tracing::warn!(
                        surface_id = %stderr_id,
                        error = %error,
                        "agent stderr pipe registration failed; lifecycle receipt will have no stderr tail"
                    );
                    return;
                }
            };
            let mut buf = vec![0u8; READ_BUF_SIZE];
            loop {
                match receiver.read(&mut buf).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if let Ok(mut tail) = stderr_tail.lock() {
                            tail.extend(&buf[..n]);
                            while tail.len() > AGENT_STDERR_TAIL_BYTES {
                                tail.pop_front();
                            }
                        }
                        tracing::debug!(
                            "agent stderr [{stderr_id}]: {}",
                            String::from_utf8_lossy(&buf[..n]).trim_end_matches('\n')
                        );
                    }
                }
            }
        });
    }

    /// Which kind of child sits behind this surface. The connection layer
    /// uses this to route attach/ensure behavior (GridSnapshot / resize /
    /// capability gating are terminal-only concerns).
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn kind(&self) -> SurfaceKind {
        match &self.io {
            SurfaceIo::Pty(_) => SurfaceKind::Pty,
            SurfaceIo::Agent(_) => SurfaceKind::Agent,
        }
    }

    /// The PTY-only state, when this surface fronts a PTY child.
    fn pty_io(&self) -> Option<&PtyIo> {
        match &self.io {
            SurfaceIo::Pty(pty) => Some(pty),
            SurfaceIo::Agent(_) => None,
        }
    }

    fn agent_io(&self) -> Option<&AgentIo> {
        match &self.io {
            SurfaceIo::Pty(_) => None,
            SurfaceIo::Agent(agent) => Some(agent),
        }
    }

    /// Ask the child to exit now (SIGHUP for a PTY child — what it would
    /// get on a real terminal hangup; SIGTERM to the process group for an
    /// agent child). fd/reap cleanup still happens in `Drop`; this only
    /// decouples "the child dies" from "the last viewer detaches".
    ///
    /// Signal ownership and waitpid/reap ownership share one mutex state.
    /// Once another path observes/reaps exit, no later caller can signal the
    /// numeric pid after the OS has made it reusable.
    pub fn hangup(&self) {
        let Ok(mut child) = self.child.lock() else {
            return;
        };
        if child.state != ChildState::Running {
            return;
        }
        // Safety: the mutex proves this child has not been reaped, so its pid
        // cannot yet have been recycled to an unrelated process.
        if deliver_signal(
            &self.io,
            child.pid,
            child.process_group,
            polite_exit_signal(&self.io),
        ) {
            self.signal_owners.fetch_add(1, Ordering::Relaxed);
        }
        child.state = ChildState::Signaled;
    }

    /// Destructive teardown for an explicit `terminate`: the polite signal
    /// first (SIGHUP for a PTY child — a shell still gets the signal a real
    /// hangup delivers, so its EXIT trap runs; SIGTERM to the process group
    /// for an agent child), then, if the child is still alive after a brief
    /// grace window, SIGKILL and reap. Unlike `hangup()`, this GUARANTEES
    /// the process is gone before it returns.
    ///
    /// `hangup()` alone is not enough for a terminate: it relies on the
    /// child honoring SIGHUP so the reader hits EOF and the reader's Arc →
    /// `Drop` → reap chain unwinds. A child that ignores or outlives SIGHUP
    /// (a macOS forkpty session leader was observed surviving it) then leaks
    /// as an orphan while the still-blocked reader keeps the surface Arc
    /// alive forever — so a terminate that reported success left a live
    /// process behind. SIGKILL cannot be caught or ignored, so escalating to
    /// it is the platform-independent guarantee (the same
    /// SIGHUP-then-SIGKILL shape the daemon's own shutdown fix uses).
    ///
    /// The lifecycle lock is held for the whole grace window on purpose: it
    /// is what proves the pid has not been reaped, so no concurrent path can
    /// reap-and-recycle it out from under the SIGKILL. The window is bounded
    /// (`FORCE_KILL_GRACE_POLLS` × `FORCE_KILL_GRACE_INTERVAL`) and only the
    /// terminate path takes it, so contention is a non-issue.
    pub fn shutdown_forcibly(&self) {
        let Ok(mut child) = self.child.lock() else {
            return;
        };
        if matches!(child.state, ChildState::Reaped | ChildState::Abandoned) {
            // A process-group number can be reused after the original group
            // is gone. Only the EOF/exit transition may clean descendants; a
            // later idempotent terminate must not signal a stale numeric id.
            return;
        }
        if child.state == ChildState::Running {
            // Safety: the mutex proves this child has not been reaped, so its
            // pid cannot yet have been recycled to an unrelated process.
            if deliver_signal(
                &self.io,
                child.pid,
                child.process_group,
                polite_exit_signal(&self.io),
            ) {
                self.signal_owners.fetch_add(1, Ordering::Relaxed);
            }
            child.state = ChildState::Signaled;
        }
        for _ in 0..FORCE_KILL_GRACE_POLLS {
            if Self::observe_exit_locked(&mut child, &self.reap_owners) {
                if matches!(self.io, SurfaceIo::Agent(_)) {
                    let cleanup = cleanup_process_group(child.process_group);
                    if cleanup.alive_before {
                        tracing::warn!(
                            surface_id = %hex_id(&self.surface_id),
                            owner_pid = child.pid, process_group = child.process_group,
                            ?cleanup,
                            "agent surface terminate cleaned descendants after owner exit"
                        );
                    }
                }
                return;
            }
            std::thread::sleep(FORCE_KILL_GRACE_INTERVAL);
        }
        // Still running after the grace window — force it. Group SIGKILL
        // for an agent child, so the bridge's own CLI child dies with it.
        // Safety: still holding the lifecycle lock, so the pid is not yet
        // reaped/recycled.
        deliver_signal(&self.io, child.pid, child.process_group, libc::SIGKILL);
        Self::reap_after_kill_locked(&mut child, &self.reap_owners);
        if matches!(self.io, SurfaceIo::Agent(_)) {
            let cleanup = cleanup_process_group(child.process_group);
            if cleanup.alive_before || cleanup.reaped > 0 {
                tracing::warn!(
                    surface_id = %hex_id(&self.surface_id),
                    owner_pid = child.pid, process_group = child.process_group,
                    ?cleanup,
                    "agent surface terminate finalized its process group"
                );
            }
        }
    }

    /// Finish ownership after the output pipe reaches EOF. A normal child
    /// commonly closes stdout a few scheduler ticks before `waitpid(WNOHANG)`
    /// can observe its exit. Signalling immediately in that window rewrites a
    /// clean exit into SIGTERM, so first give it the same bounded grace used
    /// by polite shutdown without delivering any signal. Only a process that
    /// remains alive after that grace is forcefully torn down.
    fn finish_after_eof(&self, stream_end: &'static str) {
        let Ok(mut child) = self.child.lock() else {
            return;
        };
        let owner_pid = child.pid;
        let process_group = child.process_group;
        for _ in 0..FORCE_KILL_GRACE_POLLS {
            if Self::observe_exit_locked(&mut child, &self.reap_owners) {
                break;
            }
            std::thread::sleep(FORCE_KILL_GRACE_INTERVAL);
        }
        if matches!(self.io, SurfaceIo::Pty(_)) {
            if child.state != ChildState::Reaped {
                drop(child);
                self.shutdown_forcibly();
            }
            return;
        }
        let exit = child.exit.clone().unwrap_or(SurfaceExitInfo {
            reason: "unknown",
            ..Default::default()
        });
        let cleanup = cleanup_process_group(process_group);
        let SurfaceIo::Agent(agent) = &self.io else {
            unreachable!("PTY returned above")
        };
        let (stderr_bytes, stderr_sha256) =
            agent.stderr_tail.lock().map_or((0, String::new()), |tail| {
                let bytes: Vec<u8> = tail.iter().copied().collect();
                (bytes.len(), format!("{:x}", Sha256::digest(&bytes)))
            });
        tracing::warn!(
            surface_id = %hex_id(&self.surface_id),
            owner_pid, process_group, stream_end,
            exit_code = exit.exit_code, exit_signal = exit.signal, exit_reason = exit.reason,
            group_alive_after_grace = cleanup.alive_before,
            term_delivered = cleanup.term_delivered, kill_delivered = cleanup.kill_delivered,
            group_children_reaped = cleanup.reaped,
            group_alive_after_cleanup = cleanup.alive_after,
            stderr_bytes, stderr_sha256 = %stderr_sha256,
            "agent surface lifecycle ended"
        );
    }

    /// Reap the child after a SIGKILL, giving up after a bounded window.
    ///
    /// This used to be a plain blocking `waitpid` (no `WNOHANG`), on the
    /// premise that a SIGKILLed child exits promptly. It does not always: a
    /// PTY child stuck mid-exit in the kernel — output buffered on a master
    /// nobody is draining — stays unreapable for as long as the drain is
    /// starved. `shutdown_forcibly` runs on the caller's thread, so on a
    /// current-thread runtime that caller can BE the drain, and the wait then
    /// never ends. `remove()` is the pane-close and workspace-delete path, so
    /// that hung the daemon, not just a test.
    ///
    /// Polling with `WNOHANG` against a deadline keeps the pid-recycling
    /// guarantee where it matters and drops only the unbounded wait: either
    /// the child is reaped here, or it is marked [`ChildState::Abandoned`] and
    /// no path signals that pid again. SIGKILL is already delivered, so the
    /// process is gone as soon as the kernel lets it finish; init reaps it.
    fn reap_after_kill_locked(child: &mut ChildLifecycle, reap_owners: &AtomicUsize) {
        if matches!(child.state, ChildState::Reaped | ChildState::Abandoned) {
            return;
        }
        for _ in 0..REAP_AFTER_KILL_POLLS {
            if Self::observe_exit_locked(child, reap_owners) {
                return;
            }
            std::thread::sleep(REAP_AFTER_KILL_INTERVAL);
        }
        tracing::warn!(
            pid = child.pid,
            "SIGKILLed child not reapable within the teardown window; abandoning its pid"
        );
        child.exit = Some(SurfaceExitInfo {
            exit_code: 0,
            signal: libc::SIGKILL,
            reason: "signaled",
        });
        child.state = ChildState::Abandoned;
    }

    fn child_has_exited(&self) -> bool {
        let Ok(mut child) = self.child.lock() else {
            self.mark_dead("child_mutex_poisoned");
            return true;
        };
        let exited = Self::observe_exit_locked(&mut child, &self.reap_owners);
        // `mark_dead` records lifecycle details by taking `child` again. Drop
        // this guard first: std::sync::Mutex is not reentrant, and calling it
        // while still locked deadlocks the Tokio worker running ListSurfaces
        // or ListWorkspaces. Enough concurrent peer probes then park every
        // runtime worker, including the accept loop and SIGTERM handler.
        drop(child);
        if exited {
            self.mark_dead("child_exit_observed");
        }
        exited
    }

    fn observe_exit_locked(child: &mut ChildLifecycle, reap_owners: &AtomicUsize) -> bool {
        // Abandoned is terminal too: SIGKILL was delivered, so the child is
        // never coming back, and its pid must not be waited on again.
        if matches!(child.state, ChildState::Reaped | ChildState::Abandoned) {
            return true;
        }
        loop {
            let mut status = 0;
            // Safety: all waitpid calls for this surface are serialized by
            // `child`; no second owner can reap or signal concurrently.
            let result = unsafe { libc::waitpid(child.pid, &mut status, libc::WNOHANG) };
            if result == child.pid {
                child.exit = Some(if libc::WIFEXITED(status) {
                    SurfaceExitInfo {
                        exit_code: libc::WEXITSTATUS(status),
                        signal: 0,
                        reason: "exited",
                    }
                } else if libc::WIFSIGNALED(status) {
                    SurfaceExitInfo {
                        exit_code: 0,
                        signal: libc::WTERMSIG(status),
                        reason: "signaled",
                    }
                } else {
                    SurfaceExitInfo {
                        reason: "unknown",
                        ..Default::default()
                    }
                });
                child.state = ChildState::Reaped;
                reap_owners.fetch_add(1, Ordering::Relaxed);
                return true;
            }
            if result < 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ECHILD) {
                if same_process_is_live(child) {
                    tracing::warn!(
                        owner_pid = child.pid,
                        process_group = child.process_group,
                        process_start_time = ?child.process_start_time,
                        "waitpid returned ECHILD for the same live surface process; preserving liveness"
                    );
                    return false;
                }
                child.exit = Some(SurfaceExitInfo {
                    reason: "unknown",
                    ..Default::default()
                });
                child.state = ChildState::Reaped;
                reap_owners.fetch_add(1, Ordering::Relaxed);
                return true;
            }
            if result == 0 {
                return false;
            }
            if std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
                return false;
            }
        }
    }

    pub(crate) fn pid(&self) -> libc::pid_t {
        self.child.lock().map(|child| child.pid).unwrap_or(-1)
    }

    pub(crate) fn is_live(&self) -> bool {
        !self.dead.load(Ordering::Acquire) && !self.child_has_exited()
    }

    fn mark_dead(&self, reason: &'static str) {
        if !self.dead.swap(true, Ordering::AcqRel) {
            let child = self.child.lock().ok();
            tracing::warn!(
                surface_id = %hex_id(&self.surface_id),
                surface_type = self.kind().as_wire_str(),
                reason,
                owner_pid = child.as_ref().map(|value| value.pid).unwrap_or(-1),
                process_group = child.as_ref().map(|value| value.process_group).unwrap_or(-1),
                child_state = ?child.as_ref().map(|value| value.state),
                exit = ?child.as_ref().and_then(|value| value.exit.clone()),
                "surface marked dead"
            );
            self.dead_notify.notify_waiters();
        }
    }

    /// The reader has put this surface's last output in the ring and the
    /// broadcast, or ended without any.
    fn finish_output(&self) {
        self.output_finished.send_replace(true);
    }

    /// Wait until the reader has put this surface's last output in the
    /// broadcast, or until `deadline`. False when the deadline came first:
    /// a process the child left behind can keep the PTY or pipe open, and
    /// then the reader does not reach EOF.
    pub(super) async fn output_finished_by(&self, deadline: tokio::time::Instant) -> bool {
        let mut finished = self.output_finished.subscribe();
        tokio::time::timeout_at(deadline, finished.wait_for(|done| *done))
            .await
            .is_ok_and(|result| result.is_ok())
    }

    /// What `child_has_exited()` does when its waitpid sees the exit before
    /// the reader has drained the child's output.
    #[cfg(test)]
    pub(crate) fn mark_dead_before_output_finished(&self) {
        self.mark_dead("child_exit_observed");
    }

    pub fn subscribe(&self) -> broadcast::Receiver<PtyChunk> {
        self.broadcast_tx.subscribe()
    }

    /// The ring in full. No production attach path uses this any more —
    /// resume goes through `replay_snapshot_from` and a fresh attach through
    /// `replay_snapshot_fresh` — but it stays as the plain "everything
    /// buffered" accessor the tests assert against, and as the obvious
    /// counterpart to the two bounded readers below.
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn replay_snapshot(&self) -> Vec<PtyChunk> {
        self.replay
            .lock()
            .map(|replay| replay.snapshot())
            .unwrap_or_default()
    }

    /// `replay_snapshot()`, cut to the tail starting at `from_seq`. Reports
    /// `Unavailable` when an exact continuation has fallen outside the ring,
    /// allowing the connection layer to choose screen repaint for terminals
    /// or consumer restart + replay for agent streams.
    pub(super) fn replay_snapshot_from(&self, from_seq: u64) -> ResumeReplay {
        let Ok(replay) = self.replay.lock() else {
            return ResumeReplay::Unavailable;
        };
        // A position this surface has not reached is another seq space. The
        // ring checks that against its own end, but an empty ring has no end
        // and answers every position as an exact continuation; the attach
        // then reported that position as `initial_seq` and dropped every
        // later byte as already seen. A fresh agent surface attached at
        // `u64::MAX` before its first write lost all of its output that way.
        // The seq is claimed before the ring push, so it is never behind.
        if replay.chunks.is_empty() && from_seq > self.current_byte_seq() {
            return ResumeReplay::Unavailable;
        }
        replay.snapshot_from(from_seq)
    }

    /// `replay_snapshot()`, bounded to the newest `FRESH_ATTACH_REPLAY_BYTES`.
    /// The byte-replay fallback for a fresh attach — used when the screen
    /// model is unavailable (poisoned lock) or explicitly forced via
    /// `TERMMESH_PEER_FRESH_ATTACH_MODE=bytes`. The primary fresh-attach
    /// path is [`PtySurface::screen_snapshot`].
    pub fn replay_snapshot_fresh(&self) -> Vec<PtyChunk> {
        self.replay
            .lock()
            .map(|replay| replay.snapshot_tail(FRESH_ATTACH_REPLAY_BYTES))
            .unwrap_or_default()
    }

    /// Render the current screen as ANSI bytes, atomically paired with the
    /// host-absolute `byte_seq` the render is consistent with.
    ///
    /// This is the tmux model: a fresh attach gets the ONE current screen —
    /// cursor, styles, input modes — instead of a replay of recent history
    /// that either re-streams old output (full ring) or blanks an idle TUI
    /// (bounded tail). `state_formatted()` covers contents + cursor + input
    /// modes + title.
    ///
    /// Two deliberate additions around vt100's own output:
    /// - `ESC[?1049h` is prepended when the surface is on the alternate
    ///   screen. `state_formatted()` renders whichever grid is active but
    ///   never emits the mode switch itself; without it the viewer would
    ///   paint a TUI into its primary screen, and the app's eventual
    ///   `?1049l` would no-op — leaving the TUI on screen forever.
    /// - The caller still prepends `mode_replay_bytes()` (mouse DECSET):
    ///   vt100 tracks most input modes but not 1015/1016, which the host's
    ///   own tracker does. Overlapping DECSETs are idempotent; the
    ///   snapshot's version wins where both speak.
    ///
    /// Returns `None` on a poisoned lock — callers fall back to the byte
    /// replay path, matching the `.unwrap_or_default()` convention of the
    /// other snapshot readers.
    pub fn screen_snapshot(&self) -> Option<(Vec<u8>, u64)> {
        // An agent surface has no screen model: `None` routes the attach
        // handler onto the byte-replay path, which is exactly what an
        // NDJSON stream wants.
        let screen = self.pty_io()?.screen.lock().ok()?;
        Some((screen.snapshot()?, screen.fed_through))
    }

    /// Plain-text render of the visible screen.
    ///
    /// The attach path sends the ANSI stream; a reader that wants text has no
    /// way to get it from that. The mobile listener needs text for a surface
    /// this daemon owns itself, where there is no app to ask
    /// (`surface.read_text`).
    ///
    /// Only the live view: scrollback stays out of it, so the offset this
    /// reads at is always absolute 0 and cannot drift the way
    /// [`PtySurface::scrollback_render`] documents. `None` on an agent
    /// surface (no screen model) or a poisoned lock, matching the other
    /// snapshot readers.
    pub fn screen_text(&self) -> Option<String> {
        self.pty_io()?.screen.lock().ok()?.text()
    }

    /// Whether the program on this surface asked for application cursor keys
    /// (DECCKM). An arrow key is `ESC O A` while it is set and `ESC [ A` while
    /// it is not, so a writer that ignores it moves the cursor in some TUIs
    /// and types a letter in others.
    pub fn application_cursor(&self) -> Option<bool> {
        let screen = self.pty_io()?.screen.lock().ok()?;
        Some(screen.application_cursor())
    }

    /// Render the scrollback window whose bottom sits `offset_rows` above
    /// the live view's bottom, as a full-screen replacement (clear+home
    /// first) — what a `ScrollbackRequest` gets back.
    ///
    /// Returns `(ansi, effective_offset, at_top, total_rows)`. The offset is
    /// clamped to what the scrollback actually holds; `at_top` reports that
    /// the render hit (or was clamped to) the oldest retained row. On the
    /// alternate screen the browse is meaningless (vt100's offset is a
    /// no-op against the alt grid, which never accumulates scrollback — the
    /// same rule tmux applies), so the render comes back empty with
    /// `at_top` set.
    ///
    /// The offset dance is atomic under the screen lock, and MUST be:
    /// vt100 auto-follows a nonzero offset when live output scrolls
    /// (`scrollback_offset + 1` per scrolled line), so an offset left
    /// dangling would silently pin every later snapshot to the past. The
    /// restore is to absolute 0, which is immune to that drift. `None` on a
    /// poisoned lock, like [`PtySurface::screen_snapshot`].
    pub fn scrollback_render(&self, offset_rows: u32) -> Option<(Vec<u8>, u32, bool, u32)> {
        let pty = self.pty_io()?;
        let mut screen = pty.screen.lock().ok()?;
        if screen.alternate_screen() {
            return Some((Vec::new(), 0, true, 0));
        }
        let (ansi, effective, total) = screen.scrollback_window(offset_rows)?;
        // Rendering history decompressed the pages it read.
        pty.wake.signal(WAKE_COMPRESS);
        let at_top = effective >= total || effective < offset_rows;
        Some((ansi, effective, at_top, total))
    }

    /// What this surface holds in memory right now. `None` for an agent
    /// surface, which has no screen model, and on a poisoned lock.
    pub fn memory(&self) -> Option<SurfaceMemory> {
        let pty = self.pty_io()?;
        let (engine, scrollback_rows, usage) = {
            let mut screen = pty.screen.lock().ok()?;
            let (rows, usage) = screen.memory();
            (screen.engine(), rows, usage)
        };
        let replay_bytes = self.replay.lock().ok()?.bytes;
        Some(SurfaceMemory {
            surface_id: hex_id(&self.surface_id),
            title: self.title.clone(),
            engine: engine.name(),
            scrollback_rows: scrollback_rows as u64,
            resident_bytes: usage.map(|usage| usage.resident_bytes),
            compressed_bytes: usage.map(|usage| usage.compressed_bytes),
            replay_bytes: replay_bytes as u64,
        })
    }

    /// Current value of the surface's monotonic PTY byte-seq counter — the
    /// absolute `PtyChunk::seq` the NEXT produced chunk will start at.
    ///
    /// Used at attach time (`connection.rs`'s AttachSurface handler) to
    /// compute `AttachResult.initial_seq` when nothing is buffered in the
    /// replay ring yet: a brand-new surface, or one whose ring capacity was
    /// set low enough that it's currently empty. In that case the ring has
    /// no chunk to read a boundary seq off of, but the wire stream's first
    /// real byte (once one arrives) will be exactly this value — see that
    /// handler's doc comment for the full wire↔host seq mapping this feeds.
    pub fn current_byte_seq(&self) -> u64 {
        self.byte_seq.load(Ordering::Relaxed)
    }

    /// Serializes currently-active tracked modes (mouse-tracking DECSET) as
    /// `ESC[?{mode}h` sequences in ascending numeric order — free thanks to
    /// `BTreeSet`'s ordering. Used for attach-time mode replay so a relay
    /// that attaches after the PTY already toggled a mode on isn't left
    /// out of sync. Empty when no tracked mode is currently active.
    pub fn mode_replay_bytes(&self) -> Vec<u8> {
        // Agent surfaces track no DEC modes — nothing to replay.
        let Some(pty) = self.pty_io() else {
            return Vec::new();
        };
        let modes = match pty.modes.lock() {
            Ok(modes) => modes,
            Err(_) => return Vec::new(),
        };
        let mut out = Vec::with_capacity(modes.len() * 8);
        for mode in modes.iter() {
            out.extend_from_slice(format!("\x1B[?{mode}h").as_bytes());
        }
        out
    }

    /// Hand `bytes` to the child after all input accepted before. Does not wait
    /// for a child that takes none; `done` hears how it went.
    pub(super) fn send_input(
        self: &Arc<Self>,
        bytes: Vec<u8>,
        done: impl FnOnce(std::io::Result<()>) + Send + 'static,
    ) {
        match &self.io {
            SurfaceIo::Pty(pty) => {
                pty.input.push(bytes, Box::new(done));
                self.write_input(pty);
            }
            SurfaceIo::Agent(agent) => done(agent.input.push(bytes)),
        }
    }

    /// [`PtySurface::send_input`] for a sender that waits for an answer: an
    /// error when the input is not going to reach the child, so that it can be
    /// sent again. A handoff refuses it, because the queue may already be
    /// recorded for the next image.
    pub fn accept_input(self: &Arc<Self>, bytes: &[u8]) -> std::io::Result<()> {
        let (tx, rx) = std::sync::mpsc::channel();
        let done = move |written| {
            let _ = tx.send(written);
        };
        match &self.io {
            SurfaceIo::Pty(pty) => {
                {
                    let mut state = pty.input.state();
                    if state.parked || state.unwritten >= PTY_INPUT_LIMIT {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::WouldBlock,
                            "the terminal takes no input now",
                        ));
                    }
                    state.push(bytes.to_vec(), Box::new(done));
                }
                self.write_input(pty);
            }
            SurfaceIo::Agent(agent) => done(agent.input.push(bytes.to_vec())),
        }
        rx.try_recv().unwrap_or(Ok(()))
    }

    fn write_input(self: &Arc<Self>, pty: &PtyIo) {
        if !pty.input.state().writer {
            pty.input.write_some(pty.master_fd, PTY_INPUT_INLINE);
            self.start_input_writer();
        }
    }

    /// Resolves when this surface may be sent more input.
    pub(super) async fn has_input_room(&self) {
        if let Some(pty) = self.pty_io() {
            pty.input.has_room().await;
        }
    }

    /// Write out what is queued for the PTY on a thread of its own, unless one
    /// does already.
    fn start_input_writer(self: &Arc<Self>) {
        let Some(pty) = self.pty_io() else {
            return;
        };
        {
            let mut state = pty.input.state();
            if state.writer || state.parked || state.queue.is_empty() {
                return;
            }
            state.writer = true;
        }
        let Err(error) = self.spawn_input_writer(pty) else {
            return;
        };
        tracing::error!("no thread to write PTY input, trying again: {error}");
        let surface = Arc::clone(self);
        let retry = async move {
            tokio::time::sleep(PTY_INPUT_WRITER_RETRY).await;
            if let Some(pty) = surface.pty_io() {
                pty.input.state().writer = false;
                surface.start_input_writer();
            }
        };
        match tokio::runtime::Handle::try_current() {
            Ok(runtime) => drop(runtime.spawn(retry)),
            Err(_) => pty.input.state().writer = false,
        }
    }

    fn spawn_input_writer(self: &Arc<Self>, pty: &PtyIo) -> std::io::Result<()> {
        #[cfg(test)]
        if pty.input.refused_writers.load(Ordering::Acquire) > 0 {
            pty.input.refused_writers.fetch_sub(1, Ordering::AcqRel);
            return Err(std::io::ErrorKind::WouldBlock.into());
        }
        #[cfg(not(test))]
        let _ = pty;
        let surface = Arc::clone(self);
        std::thread::Builder::new()
            .name("pty-input".into())
            .spawn(move || surface.run_input_writer())
            .map(drop)
    }

    fn run_input_writer(&self) {
        let Some(pty) = self.pty_io() else {
            return;
        };
        loop {
            if pty.input.write_some(pty.master_fd, usize::MAX) {
                if self.dead.load(Ordering::Acquire) {
                    // Nothing reads the other side any more.
                    while pty.input.finish_first(
                        pty.input.state(),
                        Err(std::io::ErrorKind::BrokenPipe.into()),
                    ) {}
                } else {
                    pty::wait_writable(pty.master_fd);
                }
                continue;
            }
            let mut state = pty.input.state();
            if state.parked || state.queue.is_empty() {
                state.writer = false;
                return;
            }
        }
    }

    #[cfg(test)]
    pub fn write_all(self: &Arc<Self>, bytes: &[u8]) -> std::io::Result<()> {
        let (tx, rx) = std::sync::mpsc::channel();
        self.send_input(bytes.to_vec(), move |written| {
            let _ = tx.send(written);
        });
        rx.recv().expect("the outcome of an input")
    }

    pub fn exit_info(&self) -> SurfaceExitInfo {
        self.child
            .lock()
            .ok()
            .and_then(|child| child.exit.clone())
            .unwrap_or(SurfaceExitInfo {
                reason: "unknown",
                ..Default::default()
            })
    }

    pub fn resize(&self, cols: u16, rows: u16) -> std::io::Result<()> {
        // An agent surface has no grid: Resize is accepted-and-ignored
        // (the proto note on SurfaceInfo.surface_type spells this out) and
        // the reported size stays 0×0.
        let Some(pty) = self.pty_io() else {
            return Ok(());
        };
        let old = (
            self.cols.load(Ordering::Relaxed) as u16,
            self.rows.load(Ordering::Relaxed) as u16,
        );
        // The lock is held across the ioctl so the reader cannot feed the
        // model between the two halves. A poisoned lock leaves only the PTY
        // to resize, as before.
        let mut screen = pty.screen.lock().ok();
        resize_screen_then_pty(screen.as_deref_mut(), old, (cols, rows), || {
            // Publish before the ioctl. The ioctl delivers SIGWINCH, and the
            // redraw the child answers with is tagged with this size when an
            // attach relay forwards it (PtyData.pty_cols/pty_rows). Storing
            // afterwards leaves a window in which that redraw goes out
            // carrying the old grid, and a viewer would render it there.
            self.cols.store(cols as u32, Ordering::Relaxed);
            self.rows.store(rows as u32, Ordering::Relaxed);
            pty::resize(pty.master_fd, cols, rows).inspect_err(|_| {
                self.cols.store(old.0 as u32, Ordering::Relaxed);
                self.rows.store(old.1 as u32, Ordering::Relaxed);
            })
        })?;
        // A resize reflows the scrollback, which leaves it uncompressed.
        pty.wake.signal(WAKE_COMPRESS);
        Ok(())
    }

    /// Record `requester`'s desired winsize and apply the arbitrated size
    /// (see [`SizeArbiter::effective`]). Callers pair this with
    /// [`drop_size_request`] on detach; a raw [`resize`] bypasses
    /// arbitration and is reserved for single-writer paths (spawn).
    pub fn request_size(
        &self,
        requester: u64,
        cols: u16,
        rows: u16,
        claim_authority: bool,
        prefer_smallest: bool,
    ) -> std::io::Result<()> {
        // No grid, no arbitration: an agent surface accepts and ignores.
        let Some(pty) = self.pty_io() else {
            return Ok(());
        };
        let effective = {
            let mut arbiter = pty.size_requests.lock().unwrap();
            arbiter.requests.insert(requester, (cols, rows));
            if prefer_smallest {
                arbiter.prefer_smallest.insert(requester);
            } else {
                arbiter.prefer_smallest.remove(&requester);
            }
            if claim_authority {
                arbiter.next_stamp += 1;
                let stamp = arbiter.next_stamp;
                arbiter.activity_stamps.insert(requester, stamp);
            }
            self.arbitrated(&arbiter)
        };
        let cause = if claim_authority {
            "resize_claim"
        } else {
            "resize"
        };
        self.apply_arbitrated(effective, cause, requester)
    }

    /// Mark `requester` as the attacher most recently typing into this PTY,
    /// and re-arbitrate. This is what lets the pane someone is actually
    /// working in reclaim its grid from a smaller passive viewer: the min
    /// rule alone locks the PTY at the smallest attacher's size with nothing
    /// the working pane can do about it — resizing it just re-loses the min.
    /// Called per input frame, so it resizes only on an actual change.
    pub fn note_input(&self, requester: u64) {
        let Some(pty) = self.pty_io() else {
            return;
        };
        let effective = {
            let mut arbiter = pty.size_requests.lock().unwrap();
            arbiter.next_stamp += 1;
            let stamp = arbiter.next_stamp;
            arbiter.activity_stamps.insert(requester, stamp);
            self.arbitrated(&arbiter)
        };
        if let Err(e) = self.apply_arbitrated(effective, "input", requester) {
            tracing::warn!("post-input resize failed: {e}");
        }
    }

    /// The attached viewer that typed or clicked last, or the only one when
    /// nobody has yet.
    pub(crate) fn latest_viewer(&self) -> Option<u64> {
        let arbiter = self.pty_io()?.size_requests.lock().unwrap();
        arbiter
            .activity_stamps
            .iter()
            .max_by_key(|(_, stamp)| **stamp)
            .map(|(id, _)| *id)
            .or_else(|| match arbiter.requests.len() {
                1 => arbiter.requests.keys().next().copied(),
                _ => None,
            })
    }

    pub fn note_interactive_input(&self) {
        self.last_interactive_input_nanos
            .store(monotonic_now_nanos(), Ordering::Release);
        self.last_input_unix_ms
            .store(unix_now_ms(), Ordering::Relaxed);
    }

    pub fn is_agent(&self) -> bool {
        matches!(self.io, SurfaceIo::Agent(_))
    }

    /// Wall clock of the last output, `None` when there was none since this
    /// image started.
    pub fn last_output_unix_ms(&self) -> Option<u64> {
        Some(self.last_output_unix_ms.load(Ordering::Relaxed)).filter(|ms| *ms != 0)
    }

    /// Input that reached the surface some other way than a peer viewer's
    /// keys, as the mobile page's text and keys do. It makes the surface a
    /// used one. Output pacing stays with `note_interactive_input`, which
    /// speaks for a viewer that is attached and reading.
    pub fn note_sent_input(&self) {
        self.last_input_unix_ms
            .store(unix_now_ms(), Ordering::Relaxed);
    }

    /// Wall clock of the last input a viewer typed or the mobile page sent,
    /// `None` when there was none since this image started or since the
    /// handoff it came in.
    pub fn last_input_unix_ms(&self) -> Option<u64> {
        Some(self.last_input_unix_ms.load(Ordering::Relaxed)).filter(|ms| *ms != 0)
    }

    /// Carry the previous image's last input over a handoff.
    pub(crate) fn restore_last_input_unix_ms(&self, ms: u64) {
        self.last_input_unix_ms.store(ms, Ordering::Relaxed);
    }

    fn has_recent_interactive_input(&self) -> bool {
        let last = self.last_interactive_input_nanos.load(Ordering::Acquire);
        last != 0
            && monotonic_now_nanos().saturating_sub(last)
                <= INTERACTIVE_OUTPUT_EPOCH.as_nanos() as u64
    }

    /// Forget `requester`'s size request and re-arbitrate among the
    /// survivors, so closing a small viewer gives the remaining ones their
    /// full grid back. No-op on the PTY when no requests remain — the last
    /// applied size simply persists.
    pub fn drop_size_request(&self, requester: u64) {
        let Some(pty) = self.pty_io() else {
            return;
        };
        let effective = {
            let mut arbiter = pty.size_requests.lock().unwrap();
            arbiter.activity_stamps.remove(&requester);
            arbiter.prefer_smallest.remove(&requester);
            if arbiter.requests.remove(&requester).is_none() {
                return;
            }
            self.arbitrated(&arbiter)
        };
        if let Err(e) = self.apply_arbitrated(effective, "detach", requester) {
            tracing::warn!("post-detach resize failed: {e}");
        }
    }

    /// Resize to the arbitrated size iff it differs from the PTY's current
    /// one. The guard is what makes `note_input`'s per-keystroke call
    /// affordable; TIOCSWINSZ with an unchanged size would not SIGWINCH
    /// anyway, so nothing is lost by skipping it.
    ///
    /// Every change is logged with the request that caused it and the whole
    /// arbitration, so a pane drawn at the wrong size can be traced to the
    /// attacher whose request won (`size_requester` in the attach log).
    fn apply_arbitrated(
        &self,
        (effective, arbitration): (Option<(u16, u16)>, Option<String>),
        cause: &'static str,
        requester: u64,
    ) -> std::io::Result<()> {
        let Some((c, r)) = effective else {
            return Ok(());
        };
        let current = self.current_size();
        if current == (c, r) {
            return Ok(());
        }
        let from = format!("{}x{}", current.0, current.1);
        let to = format!("{c}x{r}");
        // Absent only when another resize landed between the arbitration and
        // this call, so the size differs now but did not then.
        let arbitration = arbitration.as_deref().unwrap_or("not recorded");
        // After the resize: a failed ioctl must not read as a change.
        match self.resize(c, r) {
            Ok(()) => {
                tracing::info!(
                    surface = %hex_short(&self.surface_id),
                    from = %from,
                    to = %to,
                    cause,
                    requester,
                    arbitration = %arbitration,
                    "pty winsize changed"
                );
                Ok(())
            }
            Err(e) => {
                tracing::warn!(
                    surface = %hex_short(&self.surface_id),
                    from = %from,
                    to = %to,
                    cause,
                    requester,
                    arbitration = %arbitration,
                    "pty winsize change failed: {e}"
                );
                Err(e)
            }
        }
    }

    fn current_size(&self) -> (u16, u16) {
        (
            self.cols.load(Ordering::Relaxed) as u16,
            self.rows.load(Ordering::Relaxed) as u16,
        )
    }

    /// The arbitrated size, with the arbitration described only when that
    /// size differs from the PTY's. `note_input` runs per input frame, and
    /// describing sorts and formats every request.
    fn arbitrated(&self, arbiter: &SizeArbiter) -> (Option<(u16, u16)>, Option<String>) {
        let effective = arbiter.effective();
        let description = effective
            .filter(|size| *size != self.current_size())
            .map(|_| arbiter.describe());
        (effective, description)
    }

    /// True when the shell has handed the terminal's foreground process
    /// group to a child — i.e. a command is running — and false when the
    /// shell sits at its prompt (idle) or the child is gone.
    ///
    /// `forkpty` makes our child a session leader, so its pgid == its pid;
    /// a foreground command runs in a different pgrp that the shell
    /// `tcsetpgrp`s onto the master. So `tcgetpgrp(master) != shell_pid`
    /// means "busy". One syscall, no stored state, evaluated at snapshot
    /// time only (ListWorkspaces / layout push) — never polled.
    pub fn is_busy(&self) -> bool {
        #[cfg(test)]
        probe_metadata_read(&self.surface_id, "busy");
        // Busy-ness is a foreground-process-group question, and an agent
        // surface has no terminal for one to run on.
        let Some(pty) = self.pty_io() else {
            return false;
        };
        let shell_pgid = match self.child.lock() {
            Ok(child) if child.state == ChildState::Running => child.pid,
            _ => return false,
        };
        let fg = unsafe { libc::tcgetpgrp(pty.master_fd) };
        fg > 0 && fg != shell_pgid
    }

    /// Process-level evidence for a durable Project leader. Unlike `is_busy`,
    /// this also handles an `exec` that replaces the login shell without
    /// changing its process group. Unknown is kept distinct from false so an
    /// older/unsupported host never authorizes destructive recovery.
    pub fn foreground_workload_active(&self) -> Option<bool> {
        let pty = self.pty_io()?;
        let owner_pid = match self.child.lock() {
            Ok(child) if child.state == ChildState::Running => child.pid,
            _ => return Some(false),
        };
        let fg = unsafe { libc::tcgetpgrp(pty.master_fd) };
        if fg <= 0 {
            return None;
        }
        if fg != owner_pid {
            return Some(true);
        }
        let executable = process_executable(owner_pid)?;
        let name = Path::new(&executable)
            .file_name()
            .and_then(|value| value.to_str())?;
        Some(!matches!(
            name,
            "sh" | "bash" | "dash" | "zsh" | "fish" | "ksh" | "csh" | "tcsh"
        ))
    }

    /// The executable name of the job in the terminal's foreground, the shell
    /// itself when nothing else runs. `None` for an agent surface, a dead
    /// child, or a lookup the platform refuses.
    pub fn foreground_command(&self) -> Option<String> {
        let pty = self.pty_io()?;
        match self.child.lock() {
            Ok(child) if child.state == ChildState::Running => {}
            _ => return None,
        }
        let fg = unsafe { libc::tcgetpgrp(pty.master_fd) };
        if fg <= 0 {
            return None;
        }
        let executable = process_executable(fg)?;
        Path::new(&executable)
            .file_name()
            .and_then(|value| value.to_str())
            .map(str::to_string)
    }

    /// Where the shell sits *now*, not where it was spawned.
    ///
    /// A terminal normally learns this from the shell's own OSC 7 report, but
    /// that channel is closed to us by design: a pane hosted here is drawn on
    /// another machine, and a terminal refuses an OSC 7 whose hostname is not
    /// local — otherwise any SSH session could tell your terminal what its
    /// working directory is. Asking the OS instead sidesteps the terminal byte
    /// stream entirely, which also means it works for any shell with no shell
    /// integration installed and survives a shell restart.
    ///
    /// Best-effort by construction: a dead child, a platform without a lookup,
    /// or a permission failure all fall back to the spawn directory, so callers
    /// always get a usable path rather than an empty one.
    ///
    /// The lookup runs while the lifecycle lock is held, which is what makes a
    /// bare pid safe to use: reaping takes the same lock, so the child cannot
    /// be waited on — and its pid therefore cannot be recycled onto some
    /// unrelated process — between the state check and the read. The cost is a
    /// single filesystem-ish syscall under the lock, and this is only ever
    /// called when a snapshot is taken, never in a loop.
    pub fn current_cwd(&self) -> String {
        #[cfg(test)]
        probe_metadata_read(&self.surface_id, "cwd");
        // An agent surface reports its spawn directory: there is no shell
        // whose "current" directory could drift, and the agent child's own
        // cwd is an implementation detail.
        if self.pty_io().is_none() {
            return self.cwd.clone();
        }
        let Ok(child) = self.child.lock() else {
            return self.cwd.clone();
        };
        if child.state != ChildState::Running {
            return self.cwd.clone();
        }
        process_cwd(child.pid).unwrap_or_else(|| self.cwd.clone())
    }

    /// The name a layout shows for this surface: the window title its program
    /// set, or the name it was spawned under when it set none.
    pub fn display_title(&self) -> String {
        #[cfg(test)]
        probe_metadata_read(&self.surface_id, "title");
        self.live_title().unwrap_or_else(|| self.title.clone())
    }

    /// Only the title the program set, `None` while it has set none.
    pub fn live_title(&self) -> Option<String> {
        self.live_title.lock().ok().and_then(|title| title.clone())
    }

    /// Record a window title from the output. An empty one clears it.
    /// Announces the surface on [`subscribe_title_changes`] when what a layout
    /// shows changes and no earlier announcement is still unseen.
    pub(super) fn set_live_title(&self, title: String) {
        let next = (!title.is_empty()).then_some(title);
        let Ok(mut current) = self.live_title.lock() else {
            return;
        };
        if *current == next {
            return;
        }
        let before = current.clone().unwrap_or_else(|| self.title.clone());
        let after = next.clone().unwrap_or_else(|| self.title.clone());
        *current = next;
        drop(current);
        if before != after && !self.title_unseen.swap(true, Ordering::AcqRel) {
            // Err means no host is listening, as in most tests. Nobody will
            // mark the change seen then, so drop the mark here or every later
            // change stays unannounced.
            if title_changes().send(self.surface_id.clone()).is_err() {
                self.title_unseen.store(false, Ordering::Release);
            }
        }
    }

    /// The host took the announced change; the next one is announced again.
    /// Call it before reading [`PtySurface::display_title`] for a push, so a
    /// change that lands after the read is never left unannounced.
    pub fn mark_title_seen(&self) {
        self.title_unseen.store(false, Ordering::Release);
    }

    /// See [`PtySurface::ensure_instance`]'s field. Empty when not ensured.
    pub fn ensure_instance(&self) -> &[u8] {
        self.ensure_instance.get().map_or(&[], Vec::as_slice)
    }

    fn set_ensure_instance(&self, instance_id: &[u8]) {
        // Set once, before the surface is published; a second call would mean
        // two ensures claimed one process.
        let _ = self.ensure_instance.set(instance_id.to_vec());
    }

    pub fn info(&self) -> SurfaceInfo {
        // Both are derived live. A branch pinned at spawn time would contradict
        // a cwd that has since moved into a different repository, and a viewer
        // showing that pair has no way to tell which of the two is stale.
        let cwd = self.current_cwd();
        let branch = resolve_git_branch(&cwd);
        let (surface_type, agent_cli) = match &self.io {
            SurfaceIo::Pty(_) => ("terminal".to_string(), String::new()),
            SurfaceIo::Agent(agent) => ("agent".to_string(), agent.agent_cli.clone()),
        };
        let foreground_workload = self.foreground_workload_active();
        SurfaceInfo {
            surface_id: self.surface_id.clone(),
            workspace_name: self.workspace_name.clone(),
            title: self.title.clone(),
            // 0×0 for an agent surface — there is no grid.
            cols: self.cols.load(Ordering::Relaxed),
            rows: self.rows.load(Ordering::Relaxed),
            surface_type,
            attachable: self.is_live(),
            cwd,
            branch,
            agent_cli,
            foreground_busy: foreground_workload.unwrap_or(false),
            foreground_busy_known: foreground_workload.is_some(),
        }
    }
}

#[cfg(target_os = "linux")]
fn process_executable(pid: libc::pid_t) -> Option<String> {
    std::fs::read_link(format!("/proc/{pid}/exe"))
        .ok()
        .map(|path| path.to_string_lossy().into_owned())
}

#[cfg(target_os = "macos")]
fn process_executable(pid: libc::pid_t) -> Option<String> {
    let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let length = unsafe {
        libc::proc_pidpath(
            pid,
            buffer.as_mut_ptr().cast::<libc::c_void>(),
            buffer.len() as u32,
        )
    };
    if length <= 0 {
        return None;
    }
    buffer.truncate(length as usize);
    String::from_utf8(buffer).ok()
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn process_executable(_pid: libc::pid_t) -> Option<String> {
    None
}

/// The working directory of `pid`, or `None` when it cannot be determined.
#[cfg(target_os = "linux")]
fn process_cwd(pid: libc::pid_t) -> Option<String> {
    std::fs::read_link(format!("/proc/{pid}/cwd"))
        .ok()
        .map(|path| path.to_string_lossy().into_owned())
}

/// The working directory of `pid`, or `None` when it cannot be determined.
///
/// macOS has no `/proc`, so this asks the kernel directly. `proc_pidinfo`
/// returns the count of bytes it filled in, and rejecting a short write keeps
/// a partially-populated struct from being read as a real path.
#[cfg(target_os = "macos")]
fn process_cwd(pid: libc::pid_t) -> Option<String> {
    let mut info: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_vnodepathinfo>() as libc::c_int;
    let written = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDVNODEPATHINFO,
            0,
            (&raw mut info).cast(),
            size,
        )
    };
    if written != size {
        return None;
    }
    // `vip_path` is MAXPATHLEN laid out as chunked rows, so flatten before
    // looking for the NUL that ends the path.
    let bytes: Vec<u8> = info
        .pvi_cdir
        .vip_path
        .iter()
        .flatten()
        .take_while(|&&c| c != 0)
        .map(|&c| c as u8)
        .collect();
    if bytes.is_empty() {
        return None;
    }
    String::from_utf8(bytes).ok()
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn process_cwd(_pid: libc::pid_t) -> Option<String> {
    None
}

/// Terminal this host claims to be when a better answer is unavailable.
/// Every system with terminfo at all has it, so it is a safe floor.
const FALLBACK_TERM: &str = "xterm-256color";
/// What panes are told they are talking to, when the machine can describe it.
const PREFERRED_TERM: &str = "xterm-ghostty";

/// What a pane's shell is told about the terminal it is attached to.
///
/// A pane started by the daemon inherits the daemon's own environment, which
/// under systemd contains no `TERM` whatsoever. A shell with no `TERM` cannot
/// tell what its terminal supports, so programs fall back to their dumbest
/// behaviour — and an agent deciding how to raise a notification concludes the
/// terminal supports none, which is why a remote pane stayed silent while an
/// identical local one did not.
///
/// Only what remains true on this machine is set. The viewer's own pane
/// environment carries paths into the Mac's app bundle (terminfo, shell
/// integration, its control socket); copying those here would point a remote
/// shell at directories that do not exist.
/// `PATH` for a terminal pane, or `None` to leave the login shell's own.
///
/// Agent surfaces get [`REMOTE_PATH`], a fixed baseline that guarantees the
/// CLIs are reachable. A pane got nothing, so it inherited whatever the login
/// profile happened to build — and on a Debian-family host that is a profile
/// which never adds `~/.local/bin`, because the line that does lives in
/// `.bashrc` and a login shell does not read it. Measured on a host whose
/// `~/.local/bin` held claude, codex and git-kit: none of them were on the
/// pane's `PATH`, while the agent beside it found all three.
///
/// Prepending rather than replacing, and only when the directory exists: the
/// profile still runs afterwards and keeps whatever it adds. Measured on the
/// same host, an injected `PATH` survives the login shell — the profile
/// prepends pyenv and appends snap around it rather than overwriting.
///
/// A `PATH` saved for the host is *added* here, exactly as it is for an agent
/// launch — the same value must not mean one thing in this pane and something
/// else in the one beside it. `~/.local/bin` comes first (it is part of the
/// launch baseline agents get), then what the daemon inherited, then the
/// host's configured directories last, for the same reason the agent path
/// appends them: a host setting must not shadow a system binary. The login
/// profile still runs afterwards and keeps whatever it adds.
fn pane_path(requested_env: &[(String, String)]) -> Option<String> {
    let mut leading: Vec<String> = super::link_open::opener_dir().into_iter().collect();
    if let Ok(home) = std::env::var("HOME") {
        let local_bin = format!("{}/.local/bin", home.trim_end_matches('/'));
        if std::path::Path::new(&local_bin).is_dir() {
            leading.push(local_bin);
        }
    }
    let trailing: Vec<String> = requested_env
        .iter()
        .find(|(key, _)| key == "PATH")
        .map(|(_, value)| value.as_str())
        .unwrap_or_default()
        .split(':')
        .map(|entry| entry.trim().to_string())
        .filter(|entry| !entry.is_empty())
        .collect();
    if leading.is_empty() && trailing.is_empty() {
        return None;
    }

    let inherited = std::env::var("PATH").unwrap_or_default();
    let already: Vec<&str> = inherited.split(':').collect();
    let mut ordered: Vec<String> = Vec::new();
    ordered.extend(leading);
    if !inherited.is_empty() {
        ordered.push(inherited.clone());
    }
    ordered.extend(
        trailing
            .into_iter()
            .filter(|entry| !already.contains(&entry.as_str())),
    );
    let joined = ordered.join(":");
    if joined == inherited {
        return None;
    }
    Some(joined)
}

/// Set to "1" in a spawn's environment for a pane shown on this machine: a
/// shell the Mac app's user opened (`ensure_spawn_env`). It gets no remote-pane
/// marker, which made prompts and tools treat a local shell as an SSH session.
/// Another Mac can still show the pane; see `CODEX_ATTACHABLE_ENV`. Taken out
/// of the environment the shell sees.
const VIEWED_ON_THIS_MACHINE_ENV: &str = "TERMMESH_VIEWED_ON_THIS_MACHINE";

fn is_user_shell_key(key: &str) -> bool {
    key.starts_with(super::layout::USER_SHELL_KEY_PREFIX)
}

/// The environment an ensured surface spawns with.
fn ensure_spawn_env(key: &str, env: &[(String, String)]) -> Vec<(String, String)> {
    let mut env = env.to_vec();
    if is_user_shell_key(key) {
        env.push((VIEWED_ON_THIS_MACHINE_ENV.to_string(), "1".to_string()));
    }
    env
}

/// The identity an agent surface is launched with, and the requested values
/// left after the marker is taken out. An agent the app on this machine shows
/// (it passes `TERMMESH_VIEWED_ON_THIS_MACHINE=1`) keeps the app socket it was
/// given as `TERMMESH_SOCKET`, so its `tm-agent` reaches the app's team
/// methods; the daemon answers none. Every other agent gets the daemon socket,
/// the first hop of a remote leader's reverse route.
fn agent_identity_environment(
    surface_id: &[u8],
    requested_env: &[(String, String)],
) -> (Vec<(String, String)>, Vec<(String, String)>) {
    let viewed_on_this_machine = requested_env
        .iter()
        .any(|(name, value)| name == VIEWED_ON_THIS_MACHINE_ENV && value == "1");
    let requested = requested_env
        .iter()
        .filter(|(name, _)| name != VIEWED_ON_THIS_MACHINE_ENV)
        .cloned()
        .collect();
    let mut identity = identity_environment(surface_id);
    if viewed_on_this_machine {
        identity.retain(|(name, _)| name != "TERMMESH_SOCKET");
    }
    (requested, identity)
}

fn pane_environment(surface_id: &[u8], viewed_on_this_machine: bool) -> Vec<(String, String)> {
    let mut env = pane_environment_for(
        surface_id,
        viewed_on_this_machine || std::env::var_os("SSH_CONNECTION").is_some(),
    );
    if viewed_on_this_machine {
        // `tm-agent` tries TERMMESH_SOCKET first, and the daemon answers no
        // team methods, so in a pane the app shows it must find the app's
        // socket (TERMMESH_SOCKET_PATH) the way it does in the app's own
        // panes, which have no TERMMESH_SOCKET.
        env.retain(|(name, _)| name != "TERMMESH_SOCKET");
        // Another Mac can show this pane too, and it has no SSH_CONNECTION to
        // make Codex copy through the terminal.
        env.push((CODEX_ATTACHABLE_ENV.to_string(), hex_id(surface_id)));
    }
    env
}

fn pane_environment_for(
    surface_id: &[u8],
    daemon_has_ssh_connection: bool,
) -> Vec<(String, String)> {
    let mut env = vec![
        ("TERM".to_string(), resolve_term()),
        ("TERM_PROGRAM".to_string(), "ghostty".to_string()),
        (
            "TERM_PROGRAM_VERSION".to_string(),
            env!("CARGO_PKG_VERSION").to_string(),
        ),
        ("COLORTERM".to_string(), "truecolor".to_string()),
    ];
    // A pane's screen is shown on another machine, so a CLI must copy through
    // the terminal (OSC 52) to reach the viewer's clipboard. Codex decides that
    // from SSH_CONNECTION; without it, it writes this host's own clipboard and
    // reports success while the viewer keeps its old contents.
    env.extend(remote_pane_marker(daemon_has_ssh_connection));
    env.extend(identity_environment(surface_id));
    env
}

/// An inherited value already marks the pane as remote, so it is left alone.
fn remote_pane_marker(daemon_has_ssh_connection: bool) -> Option<(String, String)> {
    (!daemon_has_ssh_connection).then(|| {
        (
            "SSH_CONNECTION".to_string(),
            REMOTE_PANE_SSH_CONNECTION.to_string(),
        )
    })
}

const REMOTE_PANE_SSH_CONNECTION: &str = "127.0.0.1 0 127.0.0.1 0";

/// Codex reads this name (set by the `hc` terminal server) as "another viewer
/// can attach later", and then sends copies through the terminal as well as to
/// this host's clipboard. Prompts do not read it, unlike SSH_CONNECTION.
const CODEX_ATTACHABLE_ENV: &str = "HC_TERMINAL_ID";

/// The terminal-agnostic slice of [`pane_environment`]: who this surface is
/// and how to reach this host's daemon. Shared with agent surfaces, which
/// take these but none of the terminal variables (there is no terminal
/// behind an agent surface to describe).
fn identity_environment(surface_id: &[u8]) -> Vec<(String, String)> {
    let mut env = Vec::new();
    // The pane's own identity, so anything running inside it can name the
    // surface it belongs to. Both spellings, matching what a local pane gets.
    let id = hex_id(surface_id);
    env.push(("TERMMESH_SURFACE_ID".to_string(), id.clone()));
    env.push(("CMUX_SURFACE_ID".to_string(), id.clone()));
    // `pane_tracker` keys on this name alone, so without it this host cannot
    // tell which pane a Claude or Codex process belongs to, and the mobile
    // page offers no Chat for a CLI someone started by hand in this pane. A
    // local pane gets both names with the same value; a remote one used to
    // get only the surface spelling.
    env.push(("TERMMESH_PANEL_ID".to_string(), id));
    // This is the daemon socket on THIS host, never the viewer app's socket.
    // A remote leader with a scoped grant uses it as the first hop of the
    // reverse team.leader.v1 route.
    env.push((
        "TERMMESH_SOCKET".to_string(),
        crate::socket::default_socket_path()
            .to_string_lossy()
            .into_owned(),
    ));
    // A root daemon's panes are where term-mesh types agent launches, and
    // Claude Code refuses `--dangerously-skip-permissions` as root unless
    // IS_SANDBOX says the environment is disposable — its own container
    // escape hatch. Every root peer needed a hand-made systemd drop-in for
    // this (jw-server had one, jwserver68/69 did not, and their agents died
    // at the CLI's refusal); the daemon knows it is root, so it can say so
    // itself. Non-root daemons add nothing.
    if unsafe { libc::geteuid() } == 0 {
        env.push(("IS_SANDBOX".to_string(), "1".to_string()));
    }
    env
}

/// `PREFERRED_TERM` when this machine can describe it, else the floor.
///
/// Naming a terminal the machine has no terminfo entry for is worse than
/// naming a plainer one: every curses program fails to start rather than
/// merely losing a capability.
fn resolve_term() -> String {
    if terminfo_entry_exists(PREFERRED_TERM) {
        PREFERRED_TERM.to_string()
    } else {
        FALLBACK_TERM.to_string()
    }
}

/// Whether a compiled terminfo entry for `name` is installed.
///
/// Checks the directories terminfo is conventionally read from rather than
/// linking ncurses for one lookup. Both layouts are searched: `x/xterm-...`
/// on most systems, and the hashed `78/xterm-...` used on macOS.
fn terminfo_entry_exists(name: &str) -> bool {
    let Some(first) = name.chars().next() else {
        return false;
    };
    let mut roots: Vec<PathBuf> = Vec::new();
    if let Ok(dir) = std::env::var("TERMINFO") {
        roots.push(PathBuf::from(dir));
    }
    if let Ok(home) = std::env::var("HOME") {
        roots.push(PathBuf::from(home).join(".terminfo"));
    }
    roots.extend(
        [
            "/usr/share/terminfo",
            "/lib/terminfo",
            "/etc/terminfo",
            "/usr/lib/terminfo",
            "/usr/local/share/terminfo",
        ]
        .iter()
        .map(PathBuf::from),
    );

    let letter = first.to_string();
    let hashed = format!("{:x}", first as u32);
    roots.iter().any(|root| {
        root.join(&letter).join(name).exists() || root.join(&hashed).join(name).exists()
    })
}

pub(crate) fn hex_id(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Best-effort current-branch lookup via `git2`. Returns empty string when
/// `cwd` is not inside a git repo, the repo is in detached-HEAD state, or
/// any other error occurs — never panics or propagates.
fn resolve_git_branch(cwd: &str) -> String {
    #[cfg(test)]
    GIT_BRANCH_LOOKUPS.with(|count| count.set(count.get() + 1));
    let Ok(repo) = git2::Repository::discover(cwd) else {
        return String::new();
    };
    let Ok(head) = repo.head() else {
        return String::new();
    };
    head.shorthand().map(String::from).unwrap_or_default()
}

#[cfg(test)]
thread_local! {
    static GIT_BRANCH_LOOKUPS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

#[cfg(test)]
type MetadataProbe = Box<dyn Fn(&[u8], &'static str)>;

#[cfg(test)]
thread_local! {
    static METADATA_PROBE: std::cell::RefCell<Option<MetadataProbe>> = const { std::cell::RefCell::new(None) };
}

/// Calls `probe` with the surface and the field (`title`, `cwd` or `busy`)
/// before each such read this thread makes, until replaced.
#[cfg(test)]
pub(crate) fn set_metadata_probe(probe: Option<MetadataProbe>) {
    METADATA_PROBE.with(|slot| *slot.borrow_mut() = probe);
}

#[cfg(test)]
fn probe_metadata_read(surface_id: &[u8], field: &'static str) {
    METADATA_PROBE.with(|slot| {
        if let Some(probe) = slot.borrow().as_ref() {
            probe(surface_id, field);
        }
    });
}

/// How many git branch lookups this thread has run, for a test that holds a
/// path to none.
#[cfg(test)]
pub(crate) fn git_branch_lookups() -> usize {
    GIT_BRANCH_LOOKUPS.with(|count| count.get())
}

/// Why this daemon cannot hand its surfaces to a new image right now. Each
/// one names something an `exec` would lose, so the caller keeps the old
/// image instead.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HandoffRefusal {
    /// The vt100 engine has no state encoding.
    Vt100Screen,
    /// A live surface whose reader did not stop in time, or for an agent
    /// surface, whose stdin writer was still inside a write.
    ReaderDidNotPark(Vec<u8>),
    /// The daemon is already on its way down.
    ShuttingDown,
}

impl std::fmt::Display for HandoffRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            HandoffRefusal::Vt100Screen => {
                write!(f, "the vt100 screen engine cannot hand its state over")
            }
            HandoffRefusal::ReaderDidNotPark(id) => {
                write!(f, "surface {} did not stop reading in time", hex_short(id))
            }
            HandoffRefusal::ShuttingDown => write!(f, "the daemon is shutting down"),
        }
    }
}

/// How long a reader gets to reach the gap between two reads. It only ever
/// waits on the PTY or a timer there, so this is far more than it needs.
const READER_PARK_TIMEOUT: Duration = Duration::from_secs(2);

impl PtySurface {
    /// Stop this surface's reader between two reads, leaving the PTY open.
    /// From then on the ring, the screen and the reader's filter all describe
    /// one byte position, and what the child writes waits in the kernel.
    /// False when the reader did not stop: it has ended, or it is stuck.
    async fn park_reader(&self) -> bool {
        if let Some(agent) = self.agent_io() {
            return Self::park_agent(agent).await;
        }
        let Some(pty) = self.pty_io() else {
            return false;
        };
        let is_parked = || pty.park.lock().is_ok_and(|park| park.filter.is_some());
        match pty.park.lock() {
            Ok(park) if park.filter.is_some() => return true,
            Ok(mut park) => park.wanted = true,
            Err(_) => return false,
        }
        pty.wake.signal(WAKE_PARK);
        let _ = tokio::time::timeout(READER_PARK_TIMEOUT, pty.parked.notified()).await;
        is_parked()
    }

    /// Stop an agent surface's stdin writer between two inputs, then its
    /// stdout reader between two reads. From then on the queue and the
    /// unsent output are exact, and what the child writes waits in the pipe.
    async fn park_agent(agent: &AgentIo) -> bool {
        let input = Arc::clone(&agent.input);
        let writer_parked = tokio::task::spawn_blocking(move || input.park(READER_PARK_TIMEOUT))
            .await
            .unwrap_or(false);
        if !writer_parked {
            return false;
        }
        let is_parked = || agent.park.lock().is_ok_and(|park| park.pending.is_some());
        match agent.park.lock() {
            Ok(park) if park.pending.is_some() => return true,
            Ok(mut park) => park.wanted = true,
            Err(_) => return false,
        }
        agent.park_request.notify_one();
        let _ = tokio::time::timeout(READER_PARK_TIMEOUT, agent.parked.notified()).await;
        is_parked()
    }

    /// Start reading again where a parked reader stopped. Does nothing for a
    /// surface whose reader is not parked.
    fn resume_reader(self: &Arc<Self>) {
        if let Some(agent) = self.agent_io() {
            agent.input.resume();
            if let Ok(mut park) = agent.park.lock() {
                park.wanted = false;
                park.pending = None;
            }
            // A reader that has not parked yet finds `wanted` cleared and
            // reads on; the permit this leaves is ignored by its next park.
            agent.resume.notify_one();
            return;
        }
        let Some(pty) = self.pty_io() else {
            return;
        };
        // Under the lock the reader parks under: it has either parked by
        // now, and is restarted here, or finds `wanted` cleared and reads on.
        let parked = pty.park.lock().ok().and_then(|mut park| {
            park.wanted = false;
            park.filter.take()
        });
        let Some((state, pending)) = parked else {
            return;
        };
        let filter = QueryFilter::from_parts(state, pending).unwrap_or_default();
        Self::start_pty_reader(self.clone(), self.broadcast_tx.clone(), filter);
    }

    /// Everything the next image needs to carry this surface on. `None` for
    /// an agent surface and for one whose child is no longer running.
    ///
    /// Consistent only while the reader is parked. With the reader running
    /// the parts are read one after another and may be a few chunks apart,
    /// which is enough for a trial copy the next image only has to parse.
    fn handoff(
        &self,
        spec: Option<SpawnSpec>,
        lifetime: Option<SurfaceLifetime>,
        replay_limit: usize,
    ) -> Option<super::handoff::SurfaceHandoff> {
        let pty = self.pty_io()?;
        let (pid, process_group, process_start_time) = self.running_child()?;
        let screen = pty.screen.lock().ok().and_then(|screen| {
            Some(super::handoff::ScreenHandoff {
                state: screen.encode_state()?,
                fed_through: screen.fed_through,
            })
        });
        if screen.is_none() {
            tracing::warn!(
                "surface {} has no encodable screen state; the next image rebuilds it from the replay ring",
                hex_short(&self.surface_id)
            );
        }
        let (filter_state, filter_pending) = pty
            .park
            .lock()
            .ok()
            .and_then(|park| park.filter.clone())
            .unwrap_or_default();
        Some(super::handoff::SurfaceHandoff {
            surface_id: self.surface_id.clone(),
            title: self.title.clone(),
            workspace_name: self.workspace_name.clone(),
            cols: self.cols.load(Ordering::Relaxed) as u16,
            rows: self.rows.load(Ordering::Relaxed) as u16,
            cwd: self.cwd.clone(),
            spawned_at_unix_secs: self.spawned_at_unix_secs,
            byte_seq: self.byte_seq.load(Ordering::Relaxed),
            master_fd: pty.master_fd,
            pid,
            process_group,
            process_start_time,
            modes: pty
                .modes
                .lock()
                .map(|modes| modes.iter().copied().collect())
                .unwrap_or_default(),
            replay: self.replay_pairs(replay_limit),
            screen,
            filter_state,
            filter_pending,
            spec,
            lifetime,
        })
    }

    fn running_child(&self) -> Option<(libc::pid_t, libc::pid_t, Option<u64>)> {
        let child = self.child.lock().ok()?;
        (child.state == ChildState::Running).then_some((
            child.pid,
            child.process_group,
            child.process_start_time,
        ))
    }

    /// The replay ring as a handoff carries it; see
    /// [`ReplayBuffer::snapshot_tail`] for what `limit` cuts.
    fn replay_pairs(&self, limit: usize) -> Vec<(u64, Vec<u8>)> {
        self.replay
            .lock()
            .map(|replay| {
                replay
                    .snapshot_tail(limit)
                    .into_iter()
                    .map(|chunk| (chunk.seq, chunk.bytes))
                    .collect()
            })
            .unwrap_or_default()
    }

    /// [`PtySurface::handoff`] for an agent surface. Exact while the writer
    /// and the reader are parked.
    fn agent_handoff(
        &self,
        spec: Option<SpawnSpec>,
        lifetime: Option<SurfaceLifetime>,
        replay_limit: usize,
    ) -> Option<super::handoff::AgentSurfaceHandoff> {
        let agent = self.agent_io()?;
        let (pid, process_group, process_start_time) = self.running_child()?;
        let (writer_open, pending_inputs) = agent.input.snapshot();
        Some(super::handoff::AgentSurfaceHandoff {
            surface_id: self.surface_id.clone(),
            title: self.title.clone(),
            workspace_name: self.workspace_name.clone(),
            cwd: self.cwd.clone(),
            spawned_at_unix_secs: self.spawned_at_unix_secs,
            byte_seq: self.byte_seq.load(Ordering::Relaxed),
            stdin_fd: if writer_open { agent.stdin_fd } else { -1 },
            stdout_fd: agent.stdout_fd,
            stderr_fd: agent.stderr_for_handoff.as_raw_fd(),
            pid,
            process_group,
            process_start_time,
            agent_cli: agent.agent_cli.clone(),
            replay: self.replay_pairs(replay_limit),
            stdout_pending: agent
                .park
                .lock()
                .ok()
                .and_then(|park| park.pending.clone())
                .unwrap_or_default(),
            pending_inputs,
            stderr_tail: agent
                .stderr_tail
                .lock()
                .map(|tail| tail.iter().copied().collect())
                .unwrap_or_default(),
            spec,
            lifetime,
        })
    }

    /// Take over an agent child and the three pipes the previous image of
    /// this process left in `handoff`, as [`PtySurface::adopt`] does a PTY.
    fn adopt_agent(handoff: super::handoff::AgentSurfaceHandoff) -> std::io::Result<Arc<Self>> {
        tracing::info!(
            "agent surface {} carries {} queued input(s) and {} unsent output byte(s) into this image",
            hex_short(&handoff.surface_id),
            handoff.pending_inputs.len(),
            handoff.stdout_pending.len()
        );
        let mut fds = vec![handoff.stdout_fd, handoff.stderr_fd];
        if handoff.stdin_fd >= 0 {
            fds.push(handoff.stdin_fd);
        }
        // Every number is checked before any is owned, so an error leaves
        // them all open, for the reason `PtyManager::adopt` gives.
        for &fd in &fds {
            inherited_pipe(fd)?;
        }
        // Safety: fcntl on a number just checked to be an open pipe.
        let stderr_copy = unsafe { libc::fcntl(handoff.stderr_fd, libc::F_DUPFD_CLOEXEC, 0) };
        if stderr_copy < 0 {
            return Err(std::io::Error::last_os_error());
        }
        for &fd in &fds {
            // The previous image cleared close-on-exec to get the fd across.
            // Safety: as above.
            unsafe {
                let flags = libc::fcntl(fd, libc::F_GETFD, 0);
                libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
            }
        }
        // Safety: each is an open pipe that the previous image handed over
        // for this surface alone, and nothing else in this image owns it.
        let (stdout, stderr, stderr_for_handoff, stdin) = unsafe {
            (
                OwnedFd::from_raw_fd(handoff.stdout_fd),
                OwnedFd::from_raw_fd(handoff.stderr_fd),
                OwnedFd::from_raw_fd(stderr_copy),
                (handoff.stdin_fd >= 0).then(|| OwnedFd::from_raw_fd(handoff.stdin_fd)),
            )
        };

        let input = AgentInput::new(
            handoff.pending_inputs.into_iter().collect(),
            stdin.is_none(),
        );
        let mut replay = ReplayBuffer::default();
        for (seq, bytes) in handoff.replay {
            replay.bytes += bytes.len();
            replay.chunks.push_back(PtyChunk { seq, bytes });
        }
        let (tx, _rx) = broadcast::channel::<PtyChunk>(BROADCAST_CAPACITY);
        let surface = Arc::new(PtySurface {
            surface_id: handoff.surface_id,
            title: handoff.title,
            live_title: Mutex::new(None),
            title_unseen: AtomicBool::new(false),
            workspace_name: handoff.workspace_name,
            cols: AtomicU32::new(0),
            rows: AtomicU32::new(0),
            cwd: handoff.cwd,
            spawned_at_unix_secs: handoff.spawned_at_unix_secs,
            broadcast_tx: tx,
            dead: AtomicBool::new(false),
            dead_notify: Notify::new(),
            output_finished: watch::channel(false).0,
            byte_seq: AtomicU64::new(handoff.byte_seq),
            last_interactive_input_nanos: AtomicU64::new(0),
            last_output_unix_ms: AtomicU64::new(0),
            last_input_unix_ms: AtomicU64::new(0),
            link_viewers: Default::default(),
            replay: Mutex::new(replay),
            ensure_instance: OnceLock::new(),
            io: SurfaceIo::Agent(AgentIo {
                agent_cli: handoff.agent_cli,
                input: Arc::clone(&input),
                stderr_tail: Arc::new(Mutex::new(handoff.stderr_tail.into_iter().collect())),
                stdin_fd: handoff.stdin_fd,
                stdout_fd: handoff.stdout_fd,
                stderr_for_handoff,
                park: Mutex::new(AgentReaderPark::default()),
                park_request: Notify::new(),
                parked: Notify::new(),
                resume: Notify::new(),
            }),
            child: Mutex::new(ChildLifecycle {
                pid: handoff.pid,
                process_group: handoff.process_group,
                process_start_time: handoff.process_start_time,
                state: ChildState::Running,
                exit: None,
            }),
            signal_owners: AtomicUsize::new(0),
            reap_owners: AtomicUsize::new(0),
        });
        if let Some(stdin) = stdin {
            Self::spawn_agent_writer(&surface.surface_id, input, stdin)?;
        }
        Self::start_agent_readers(surface.clone(), stdout, stderr, handoff.stdout_pending);
        Ok(surface)
    }

    /// The screen model a handed over surface goes on with.
    fn adopted_screen(handoff: &super::handoff::SurfaceHandoff) -> std::io::Result<ScreenModel> {
        let screen = handoff
            .screen
            .as_ref()
            .and_then(
                |screen| match ScreenModel::from_state(&screen.state, screen.fed_through) {
                    Ok(model) => Some(model),
                    Err(error) => {
                        tracing::warn!(
                            "surface {}: screen state not readable ({error}); rebuilding from the replay ring",
                            hex_short(&handoff.surface_id)
                        );
                        None
                    }
                },
            );
        match screen {
            Some(screen) => Ok(screen),
            None => {
                // Approximate: the ring may have dropped its oldest bytes,
                // and it does not record resizes.
                let mut model = ScreenModel::new(handoff.cols, handoff.rows)?;
                for (seq, bytes) in &handoff.replay {
                    model.feed(bytes, seq + bytes.len() as u64);
                }
                model.fed_through = handoff.byte_seq;
                Ok(model)
            }
        }
    }

    /// Take over a PTY and child the previous image of this process left in
    /// `handoff`. The master fd is open in this process and the child is this
    /// process's child, because `exec` keeps both.
    ///
    /// Viewer-side state starts empty: no size requests, no subscribers.
    /// Viewers reconnect and resume from the sequence number they hold.
    /// `unwritten` is input that the previous image accepted and the child has
    /// yet to take; it goes ahead of any other.
    fn adopt(
        handoff: super::handoff::SurfaceHandoff,
        screen: std::io::Result<ScreenModel>,
        unwritten: Vec<u8>,
    ) -> std::io::Result<Arc<Self>> {
        let fd = handoff.master_fd;
        // Safety: fcntl on an integer; a stale or reused number fails here or
        // at the tty check instead of being read as a PTY.
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFD, 0) };
        if flags < 0 || unsafe { libc::isatty(fd) } != 1 {
            return Err(std::io::Error::other(format!(
                "fd {fd} is not an open PTY master"
            )));
        }
        // The previous image cleared close-on-exec to get the fd across.
        // Safety: as above.
        unsafe { libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) };
        pty::set_nonblocking(fd)?;

        let screen = screen?;
        let mut replay = ReplayBuffer::default();
        for (seq, bytes) in handoff.replay {
            replay.bytes += bytes.len();
            replay.chunks.push_back(PtyChunk { seq, bytes });
        }
        let filter = QueryFilter::from_parts(handoff.filter_state, handoff.filter_pending)
            .unwrap_or_default();
        let (tx, _rx) = broadcast::channel::<PtyChunk>(BROADCAST_CAPACITY);
        let surface = Arc::new(PtySurface {
            surface_id: handoff.surface_id,
            title: handoff.title,
            live_title: Mutex::new(None),
            title_unseen: AtomicBool::new(false),
            workspace_name: handoff.workspace_name,
            cols: AtomicU32::new(handoff.cols.into()),
            rows: AtomicU32::new(handoff.rows.into()),
            cwd: handoff.cwd,
            spawned_at_unix_secs: handoff.spawned_at_unix_secs,
            broadcast_tx: tx.clone(),
            dead: AtomicBool::new(false),
            dead_notify: Notify::new(),
            output_finished: watch::channel(false).0,
            byte_seq: AtomicU64::new(handoff.byte_seq),
            last_interactive_input_nanos: AtomicU64::new(0),
            last_output_unix_ms: AtomicU64::new(0),
            last_input_unix_ms: AtomicU64::new(0),
            link_viewers: Default::default(),
            replay: Mutex::new(replay),
            ensure_instance: OnceLock::new(),
            io: SurfaceIo::Pty(PtyIo {
                master_fd: fd,
                modes: Mutex::new(handoff.modes.into_iter().collect()),
                size_requests: Mutex::new(SizeArbiter::default()),
                screen: Mutex::new(screen),
                wake: ReaderWake::new()?,
                park: Mutex::new(ReaderPark::default()),
                parked: Notify::new(),
                input: PtyInput::carrying_on(unwritten),
            }),
            child: Mutex::new(ChildLifecycle {
                pid: handoff.pid,
                process_group: handoff.process_group,
                process_start_time: handoff.process_start_time,
                state: ChildState::Running,
                exit: None,
            }),
            signal_owners: AtomicUsize::new(0),
            reap_owners: AtomicUsize::new(0),
        });
        Self::start_pty_reader(surface.clone(), tx, filter);
        surface.start_input_writer();
        Ok(surface)
    }
}

/// `work` on each of `items`, in their order. The shells print nothing while
/// a replacement saves and restores their screens, so that runs on every core.
fn in_parallel<T: Sync, R: Send>(items: &[T], work: impl Fn(&T) -> R + Sync) -> Vec<R> {
    let next = AtomicUsize::new(0);
    let run = || {
        let mut done = Vec::new();
        while let Some((index, item)) = {
            let index = next.fetch_add(1, Ordering::Relaxed);
            items.get(index).map(|item| (index, item))
        } {
            done.push((index, work(item)));
        }
        done
    };
    let helpers = std::thread::available_parallelism()
        .map_or(1, usize::from)
        .min(items.len())
        .saturating_sub(1);
    let mut done = std::thread::scope(|scope| {
        // A thread the system refuses only leaves more for the others.
        let helpers: Vec<_> = (0..helpers)
            .map_while(|_| std::thread::Builder::new().spawn_scoped(scope, run).ok())
            .collect();
        let mut done = run();
        for helper in helpers {
            match helper.join() {
                Ok(results) => done.extend(results),
                Err(panic) => std::panic::resume_unwind(panic),
            }
        }
        done
    });
    done.sort_unstable_by_key(|(index, _)| *index);
    done.into_iter().map(|(_, result)| result).collect()
}

impl PtyManager {
    /// What a new image would be handed, read while every reader keeps
    /// running. For a trial copy the new binary parses before this image
    /// gives anything up.
    ///
    /// It carries only the newest [`TRIAL_REPLAY_BYTES`] of each replay ring.
    /// A full set of rings is hundreds of megabytes, and the new binary reads
    /// a short ring with the same code.
    pub fn handoff_trial(&self) -> Result<super::handoff::ManagerHandoff, HandoffRefusal> {
        self.handoff(TRIAL_REPLAY_BYTES)
    }

    /// Stop every live surface's reader and return the handoff those stopped
    /// readers make exact. On a refusal the readers are running again when
    /// this returns. After `Ok`, either `exec` follows or the caller calls
    /// [`PtyManager::resume_after_handoff`].
    pub async fn park_for_handoff(&self) -> Result<super::handoff::ManagerHandoff, HandoffRefusal> {
        let live: Vec<Arc<PtySurface>> = self
            .list()
            .into_iter()
            .filter(|surface| surface.is_live())
            .collect();
        let mut refusal = None;
        for surface in &live {
            if !surface.park_reader().await && surface.is_live() {
                refusal = Some(HandoffRefusal::ReaderDidNotPark(surface.surface_id.clone()));
                break;
            }
        }
        let result = match refusal {
            Some(refusal) => Err(refusal),
            None => self.handoff(usize::MAX),
        };
        if result.is_err() {
            self.resume_after_handoff();
        }
        result
    }

    /// Stop writing to every PTY and keep what is accepted from here on, so
    /// that no connection waits for a child. [`PtyManager::unwritten_input`]
    /// is exact once the connections have stopped.
    pub fn park_input(&self) {
        for surface in self.list() {
            if let Some(pty) = surface.pty_io() {
                pty.input.park();
            }
        }
    }

    /// Per surface, the input that its child has not taken.
    pub fn unwritten_input(&self) -> Vec<(Vec<u8>, Vec<u8>)> {
        self.list()
            .into_iter()
            .filter(|surface| surface.is_live())
            .filter_map(|surface| {
                let bytes = surface.pty_io()?.input.unwritten();
                (!bytes.is_empty()).then(|| (surface.surface_id.clone(), bytes))
            })
            .collect()
    }

    /// Start every parked reader and input queue again. For a handoff that did
    /// not happen.
    pub fn resume_after_handoff(&self) {
        for surface in self.list() {
            surface.resume_reader();
            if let Some(pty) = surface.pty_io() {
                pty.input.state().parked = false;
                surface.start_input_writer();
            }
        }
    }

    fn handoff(
        &self,
        replay_limit: usize,
    ) -> Result<super::handoff::ManagerHandoff, HandoffRefusal> {
        let mut shells = Vec::new();
        let mut agents = Vec::new();
        for surface in self.list() {
            if !surface.is_live() {
                // Its child is gone; there is nothing to carry on.
                continue;
            }
            let spec = self.specs.read().unwrap().get(&surface.surface_id).cloned();
            let lifetime = self.lifetime(&surface.surface_id);
            if surface.kind() == SurfaceKind::Agent {
                if let Some(handoff) = surface.agent_handoff(spec, lifetime, replay_limit) {
                    agents.push(handoff);
                }
                continue;
            }
            if screen_engine() == ScreenEngine::Vt100 {
                return Err(HandoffRefusal::Vt100Screen);
            }
            shells.push((surface, spec, lifetime));
        }
        let surfaces: Vec<_> = in_parallel(&shells, |(surface, spec, lifetime)| {
            surface.handoff(spec.clone(), *lifetime, replay_limit)
        })
        .into_iter()
        .flatten()
        .collect();
        let carried: BTreeSet<&Vec<u8>> = surfaces
            .iter()
            .map(|s| &s.surface_id)
            .chain(agents.iter().map(|a| &a.surface_id))
            .collect();
        let exited = self
            .specs
            .read()
            .unwrap()
            .iter()
            .filter(|(surface_id, _)| !carried.contains(surface_id))
            .map(|(surface_id, spec)| (surface_id.clone(), spec.clone(), self.lifetime(surface_id)))
            .collect();
        let ensured = self
            .ensured
            .read()
            .unwrap()
            .iter()
            .map(|(surface_id, record)| super::handoff::EnsuredHandoff {
                surface_id: surface_id.clone(),
                key: record.key.clone(),
                spec_hash: record.spec_hash,
                instance_id: record.instance_id.clone(),
                generation: record.generation,
                restored: record.restored,
            })
            .collect();
        let activity = self
            .list()
            .into_iter()
            .filter(|surface| carried.contains(&surface.surface_id))
            .filter_map(|surface| {
                let detached_at_ms = self.detached_at_ms(&surface.surface_id);
                let last_input_unix_ms = surface.last_input_unix_ms();
                (detached_at_ms.is_some() || last_input_unix_ms.is_some()).then(|| {
                    super::handoff::SurfaceActivityHandoff {
                        surface_id: surface.surface_id.clone(),
                        detached_at_ms,
                        last_input_unix_ms,
                    }
                })
            })
            .collect();
        Ok(super::handoff::ManagerHandoff {
            instance_id: self.instance_id.clone(),
            surfaces,
            exited,
            ensured,
            agents,
            activity,
            // Known once the connections have stopped.
            unwritten_input: Vec::new(),
            viewer_unread: Vec::new(),
        })
    }

    /// What each surface holds, for a caller that wants to see a handoff
    /// kept it: the child, the sequence range of the ring with a hash of
    /// its bytes, and the screen.
    pub fn probe(&self) -> Vec<serde_json::Value> {
        self.list()
            .into_iter()
            .map(|surface| {
                let ring = surface.replay_snapshot();
                let ring_start = ring.first().map_or(surface.current_byte_seq(), |c| c.seq);
                let exit = (!surface.is_live()).then(|| surface.exit_info().exit_code);
                let mut ring_hash = blake3::Hasher::new();
                for chunk in &ring {
                    ring_hash.update(&chunk.bytes);
                }
                serde_json::json!({
                    "surface_id": hex::encode(&surface.surface_id),
                    "title": surface.title,
                    "pid": surface.pid(),
                    "live": surface.is_live(),
                    "exit_code": exit,
                    "byte_seq": surface.current_byte_seq(),
                    "ring_start": ring_start,
                    "ring_blake3": ring_hash.finalize().to_hex().to_string(),
                    "screen_text": surface.screen_text(),
                })
            })
            .collect()
    }

    /// Whether this binary can carry on from `handoff`: every screen state in
    /// it has to decode here. Run by the next image against a trial copy,
    /// while the image that wrote it can still say no.
    pub fn check_handoff(handoff: &super::handoff::ManagerHandoff) -> Result<(), String> {
        if screen_engine() == ScreenEngine::Vt100 {
            return Err(HandoffRefusal::Vt100Screen.to_string());
        }
        for surface in &handoff.surfaces {
            if let Some(screen) = &surface.screen {
                ScreenModel::from_state(&screen.state, screen.fed_through).map_err(|error| {
                    format!(
                        "surface {}: screen state not readable: {error}",
                        hex_short(&surface.surface_id)
                    )
                })?;
            }
            QueryFilter::from_parts(surface.filter_state, surface.filter_pending.clone())
                .ok_or_else(|| {
                    format!(
                        "surface {}: unknown reader state {}",
                        hex_short(&surface.surface_id),
                        surface.filter_state
                    )
                })?;
        }
        Ok(())
    }

    /// A manager that carries on from the previous image of this process:
    /// same instance id, same surfaces, same children.
    ///
    /// A surface that cannot be adopted is logged and left out. Its fds stay
    /// open, because closing a number that might not be what the handoff says
    /// it is would be worse. A shell keeps running until this daemon exits;
    /// an agent child, which nothing could reach again, is ended.
    /// Must be called inside the runtime: each surface starts its reader.
    pub fn adopt(handoff: super::handoff::ManagerHandoff) -> Self {
        let mut manager = Self::new();
        if !handoff.instance_id.is_empty() {
            manager.instance_id = handoff.instance_id;
        }
        let mut unwritten: HashMap<_, _> = handoff.unwritten_input.into_iter().collect();
        let screens = in_parallel(&handoff.surfaces, PtySurface::adopted_screen);
        let pty = handoff
            .surfaces
            .into_iter()
            .zip(screens)
            .map(|(surface, screen)| {
                let unwritten = unwritten.remove(&surface.surface_id).unwrap_or_default();
                (
                    surface.surface_id.clone(),
                    surface.spec.clone(),
                    surface.lifetime,
                    None,
                    PtySurface::adopt(surface, screen, unwritten),
                )
            });
        let agents = handoff.agents.into_iter().map(|agent| {
            (
                agent.surface_id.clone(),
                agent.spec.clone(),
                agent.lifetime,
                Some((agent.pid, agent.process_group)),
                PtySurface::adopt_agent(agent),
            )
        });
        for (surface_id, spec, lifetime, agent_child, adopted) in pty.chain(agents) {
            match adopted {
                Ok(adopted) => {
                    manager
                        .surfaces
                        .write()
                        .unwrap()
                        .insert(surface_id.clone(), adopted);
                    if let Some(spec) = spec {
                        manager
                            .specs
                            .write()
                            .unwrap()
                            .insert(surface_id.clone(), spec);
                    }
                    if let Some(lifetime) = lifetime {
                        manager
                            .lifetimes
                            .write()
                            .unwrap()
                            .insert(surface_id, lifetime);
                    }
                }
                Err(error) => {
                    tracing::error!(
                        "surface {} was not adopted from the previous daemon image: {error}",
                        hex_short(&surface_id)
                    );
                    // An agent child is this process's child either way,
                    // so ending it needs none of the numbers in doubt.
                    if let Some(child) = agent_child {
                        crate::live_upgrade::end_orphaned_agents(&[child]);
                    }
                }
            }
        }
        for (surface_id, spec, lifetime) in handoff.exited {
            manager
                .specs
                .write()
                .unwrap()
                .insert(surface_id.clone(), spec);
            if let Some(lifetime) = lifetime {
                manager
                    .lifetimes
                    .write()
                    .unwrap()
                    .insert(surface_id, lifetime);
            }
        }
        let mut ensured = manager.ensured.write().unwrap();
        for record in handoff.ensured {
            // The adopted process is the one this record spawned: a live
            // upgrade keeps its seq space, so it keeps its id too.
            if let Some(surface) = manager.surfaces.read().unwrap().get(&record.surface_id) {
                surface.set_ensure_instance(&record.instance_id);
            }
            ensured.insert(
                record.surface_id,
                EnsuredRecord {
                    key: record.key,
                    spec_hash: record.spec_hash,
                    instance_id: record.instance_id,
                    generation: record.generation,
                    restored: record.restored,
                },
            );
        }
        drop(ensured);
        // Only for a surface adopted above: a time for one that is gone
        // would make a later surface under the same id read as used.
        for record in handoff.activity {
            let Some(surface) = manager
                .surfaces
                .read()
                .unwrap()
                .get(&record.surface_id)
                .cloned()
            else {
                continue;
            };
            if let Some(ms) = record.last_input_unix_ms {
                surface.restore_last_input_unix_ms(ms);
            }
            if let Some(ms) = record.detached_at_ms {
                if let Ok(mut detached) = manager.detached_at_ms.lock() {
                    detached.insert(record.surface_id, ms);
                }
            }
        }
        manager
    }
}

impl Drop for PtySurface {
    fn drop(&mut self) {
        // Reader owns an Arc, so normal Drop follows reader exit/reap. Runtime
        // shutdown can abort the reader first; in that case signal once while
        // holding the same lifecycle lock, close the fd, and attempt WNOHANG.
        if let Ok(child) = self.child.get_mut() {
            if child.state == ChildState::Running {
                if deliver_signal(
                    &self.io,
                    child.pid,
                    child.process_group,
                    polite_exit_signal(&self.io),
                ) {
                    self.signal_owners.fetch_add(1, Ordering::Relaxed);
                }
                child.state = ChildState::Signaled;
            }
            let _ = Self::observe_exit_locked(child, &self.reap_owners);
        }
        if let SurfaceIo::Pty(pty) = &self.io {
            // Safety: this surface uniquely owns the PTY master fd at Drop.
            // (An agent surface's pipe fds are owned fds/handles that close
            // themselves when the io field drops.)
            unsafe {
                libc::close(pty.master_fd);
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpawnSpec {
    pub title: String,
    pub command: String,
    pub args: Vec<String>,
    pub cols: u16,
    pub rows: u16,
    /// Child's working directory before exec. `None` inherits the daemon's
    /// current dir at spawn time.
    pub cwd: Option<String>,
    /// Which kind of child to spawn: `Pty` forks onto a fresh PTY (the
    /// default everywhere a terminal pane is meant); `Agent` owns the child
    /// through plain pipes (`cols`/`rows` are ignored — an agent surface
    /// has no grid).
    pub kind: SurfaceKind,
    /// Which CLI an agent child is bridging, surfaced verbatim as
    /// `SurfaceInfo.agent_cli`. Empty for `Pty`.
    pub agent_cli: String,
}

/// Deterministic desired state for an ensured surface. The logical `key` is
/// deliberately not part of this value: it selects the stable surface id,
/// while this structure answers whether an existing surface is compatible.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SurfaceSpec {
    pub cwd: String,
    pub executable: String,
    pub args: Vec<String>,
    pub restart_policy: EnsureRestartPolicy,
    /// Which kind of surface this key names. Part of the spec's identity: a
    /// terminal<->agent change on the same key is a SPEC_CONFLICT (via
    /// [`SurfaceSpec::canonical_hash`]), never a silent conversion.
    pub kind: SurfaceKind,
    /// Which CLI an agent surface is bridging (`SurfaceInfo.agent_cli`).
    /// Empty for terminal specs; hashed for agent specs, so relabeling the
    /// CLI behind a key conflicts instead of silently reusing a surface
    /// that reports the old label.
    pub agent_cli: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EnsureRestartPolicy {
    Never,
    OnDaemonRestart,
}

impl EnsureRestartPolicy {
    fn canonical_byte(self) -> u8 {
        match self {
            Self::Never => 0,
            Self::OnDaemonRestart => 1,
        }
    }
}

impl SurfaceSpec {
    /// Hash a length-delimited, versioned encoding instead of JSON or joined
    /// strings. This is stable across process runs and cannot confuse field or
    /// argument boundaries (`["a", "bc"]` and `["ab", "c"]` differ).
    #[cfg(test)]
    pub fn canonical_hash(&self) -> [u8; 32] {
        self.canonical_hash_with_env(&[])
    }

    pub fn canonical_hash_with_env(&self, env: &[(String, String)]) -> [u8; 32] {
        fn field(hasher: &mut Sha256, bytes: &[u8]) {
            hasher.update((bytes.len() as u64).to_be_bytes());
            hasher.update(bytes);
        }

        let mut hasher = Sha256::new();
        hasher.update(b"term-mesh.surface-spec.v1\0");
        field(&mut hasher, self.cwd.as_bytes());
        field(&mut hasher, self.executable.as_bytes());
        hasher.update((self.args.len() as u64).to_be_bytes());
        for arg in &self.args {
            field(&mut hasher, arg.as_bytes());
        }
        hasher.update([self.restart_policy.canonical_byte()]);
        if !env.is_empty() {
            hasher.update(b"term-mesh.surface-env.v1\0");
            let mut env = env.to_vec();
            env.sort_by(|a, b| a.0.cmp(&b.0));
            hasher.update((env.len() as u64).to_be_bytes());
            for (key, value) in env {
                field(&mut hasher, key.as_bytes());
                field(&mut hasher, value.as_bytes());
            }
        }
        // Appended ONLY for a non-terminal kind: a terminal spec must keep
        // hashing byte-identically to the pre-kind encoding, because
        // `peer-ensured-surfaces.json` persists only the hash — a changed
        // terminal encoding would resurface every restored surface as a
        // SPEC_CONFLICT after a daemon upgrade.
        if self.kind != SurfaceKind::Pty {
            hasher.update(b"term-mesh.surface-kind.v1\0");
            field(&mut hasher, self.kind.as_wire_str().as_bytes());
            field(&mut hasher, self.agent_cli.as_bytes());
        }
        hasher.finalize().into()
    }

    fn spawn_spec(&self, key: &str) -> SpawnSpec {
        SpawnSpec {
            title: key.to_string(),
            command: self.executable.clone(),
            args: self.args.clone(),
            cols: 80,
            rows: 24,
            cwd: Some(self.cwd.clone()),
            kind: self.kind,
            agent_cli: self.agent_cli.clone(),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EnsureDisposition {
    Created,
    Reused,
    Recreated,
}

#[derive(Clone)]
pub struct EnsureOutcome {
    pub disposition: EnsureDisposition,
    // Only tests read this field.
    #[cfg_attr(not(test), allow(dead_code))]
    pub surface: Arc<PtySurface>,
    pub surface_id: Vec<u8>,
    pub instance_id: Vec<u8>,
    pub generation: u64,
    pub pid: i64,
    pub spec_hash: [u8; 32],
}

#[derive(Debug)]
pub enum EnsureError {
    InvalidKey(&'static str),
    SpecConflict {
        surface_id: Vec<u8>,
        // Only tests read this field.
        #[cfg_attr(not(test), allow(dead_code))]
        existing_spec_hash: [u8; 32],
        requested_spec_hash: [u8; 32],
    },
    NotRunning(Vec<u8>),
    Spawn(std::io::Error),
    Persistence(std::io::Error),
    /// The daemon stopped admitting surfaces: it is shutting down or being
    /// replaced in place. Reported apart from `Internal` so a client retries
    /// against the daemon that comes up next.
    Closing,
    Internal(&'static str),
}

impl std::fmt::Display for EnsureError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidKey(reason) => write!(f, "INVALID_KEY: {reason}"),
            Self::SpecConflict { .. } => f.write_str("SPEC_CONFLICT"),
            Self::NotRunning(_) => f.write_str("SURFACE_NOT_RUNNING"),
            Self::Spawn(error) => write!(f, "{error}"),
            Self::Persistence(error) => write!(f, "PERSISTENCE_ERROR: {error}"),
            Self::Closing => f.write_str("INTERNAL: daemon shutdown is committed"),
            Self::Internal(message) => write!(f, "INTERNAL: {message}"),
        }
    }
}

impl std::error::Error for EnsureError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Spawn(error) | Self::Persistence(error) => Some(error),
            _ => None,
        }
    }
}

#[derive(Clone)]
struct EnsuredRecord {
    key: String,
    spec_hash: [u8; 32],
    instance_id: Vec<u8>,
    generation: u64,
    restored: bool,
}

pub struct PtyManager {
    surfaces: RwLock<HashMap<Vec<u8>, Arc<PtySurface>>>,
    /// Registered "how to respawn this surface" specs keyed by surface_id.
    /// `insert_surface` (test-only path) does not populate this; production
    /// surfaces registered via `spawn_default` do.
    specs: RwLock<HashMap<Vec<u8>, SpawnSpec>>,
    /// Lifetime classification for every managed surface. The classification
    /// determines whether a detached surface is reclaimed and whether its
    /// respawn spec survives explicit removal.
    lifetimes: RwLock<HashMap<Vec<u8>, SurfaceLifetime>>,
    /// How many peers are currently attached to each surface.
    ///
    /// A surface this host spawned on request exists for whoever asked for it.
    /// When they all go — cleanly, or because their app died — nothing else
    /// refers to it, and the shell inside would otherwise run until the daemon
    /// does. Machines were found carrying login shells eleven days old this
    /// way, one per client crash, each still holding whatever had been started
    /// in it.
    ///
    /// Declared surfaces are not counted against: the operator published those
    /// for anyone to attach to, and an empty one is simply idle.
    attachers: Mutex<HashMap<Vec<u8>, usize>>,
    /// When the last viewer of a surface left, by surface. Absent while one
    /// is attached and for a surface nobody attached to since this image
    /// started.
    detached_at_ms: Mutex<HashMap<Vec<u8>, u64>>,
    /// Desired-state metadata for surfaces created by `ensure`. Lifecycle
    /// persistence/registration is intentionally left to the next layer.
    ensured: RwLock<HashMap<Vec<u8>, EnsuredRecord>>,
    ensured_persist_path: RwLock<Option<PathBuf>>,
    ensured_persist_lock: Mutex<()>,
    /// All mutations for a surface id share one boundary. Weak entries plus
    /// identity-aware cleanup prevent invalid/one-shot keys growing this map.
    surface_reservations: Mutex<HashMap<Vec<u8>, Weak<Mutex<()>>>>,
    /// Set before `remove` waits for a reservation. An ensure that reaches the
    /// boundary after close intent is visible must never return a dying PID.
    closing: Mutex<HashMap<Vec<u8>, usize>>,
    /// `Hello.host_instance_id`. Every PTY this manager spawns is its child
    /// and ends with it, so a new manager is exactly "your shells are gone".
    instance_id: Vec<u8>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SurfaceLifetime {
    Declared,
    Session,
    Temporary,
}

/// Namespace UUID used to derive stable 16-byte `surface_id`s from
/// user-friendly names. Deterministic across runs so a client can
/// reconnect to the same logical surface after a daemon restart.
const SURFACE_NAMESPACE: uuid::Uuid = uuid::Uuid::from_bytes([
    0xf5, 0x75, 0x6e, 0x86, 0xa7, 0xde, 0x49, 0x3b, 0x9d, 0x43, 0x12, 0x95, 0xed, 0xc8, 0x2a, 0xd0,
]);

/// Stable 16-byte id derived from a human name via UUIDv5.
/// Collision-resistant regardless of name length.
pub fn surface_id_from_name(name: &str) -> Vec<u8> {
    uuid::Uuid::new_v5(&SURFACE_NAMESPACE, name.as_bytes())
        .as_bytes()
        .to_vec()
}

/// Parse `TERMMESH_PEER_SURFACES` into (name, shell-command) pairs.
///
/// Format: one `name=cmd` entry per line. Newline as the separator lets
/// commands use `;` freely (for `while :; do …; done` style loops). Each
/// command string is executed via `/bin/sh -c <cmd>` so quoting and
/// expansion work naturally. Empty / malformed lines are silently skipped.
/// Returns `None` when the env var is unset or parses to nothing.
///
/// Example (bash / zsh):
///
/// ```text
/// export TERMMESH_PEER_SURFACES='shell=/bin/zsh -l
/// clock=while :; do date; sleep 1; done
/// uptime=while :; do uptime; sleep 2; done'
/// ```
pub fn parse_surfaces_env() -> Option<Vec<(String, String)>> {
    let raw = std::env::var("TERMMESH_PEER_SURFACES").ok()?;
    let mut out = Vec::new();
    for entry in raw.split('\n') {
        let entry = entry.trim();
        if entry.is_empty() {
            continue;
        }
        let Some((name, cmd)) = entry.split_once('=') else {
            continue;
        };
        let (name, cmd) = (name.trim(), cmd.trim());
        if name.is_empty() || cmd.is_empty() {
            continue;
        }
        out.push((name.to_string(), cmd.to_string()));
    }
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
}

/// A shell candidate is usable when it is an absolute path to an
/// executable regular file whose name isn't a deliberate login blocker.
/// The blockers matter on servers: a systemd unit often has no SHELL at
/// all, and service accounts carry /usr/sbin/nologin or /bin/false —
/// spawning either gives an instantly-exiting pane that looks like a
/// daemon bug.
fn is_usable_shell(path: &str) -> bool {
    use std::os::unix::fs::PermissionsExt;
    if !path.starts_with('/') {
        return false;
    }
    let base = path.rsplit('/').next().unwrap_or("");
    if matches!(base, "nologin" | "false") {
        return false;
    }
    match std::fs::metadata(path) {
        Ok(md) => md.is_file() && md.permissions().mode() & 0o111 != 0,
        Err(_) => false,
    }
}

/// Pick the login shell for a new pane, most-specific first: the process
/// `$SHELL` (`env_shell`) when usable, then the account's `/etc/passwd`
/// login shell (`passwd_shell`), then `/bin/bash`, then `/bin/sh`. The
/// final `/bin/sh` fallthrough is unconditional — POSIX guarantees its
/// presence, and a broken pane beats a spawn that never happens.
///
/// The passwd fallback matters when the daemon inherited no usable `$SHELL`
/// — systemd units and non-login SSH often carry no `SHELL` at all — but the
/// account is `chsh`-ed to a real shell (zsh/fish). Without it such hosts
/// silently drop to `/bin/bash` or `/bin/sh` even though the login shell is
/// zsh. Both candidates are still gated by `is_usable_shell`, so a
/// nologin/false passwd entry is skipped like any other blocker.
pub(crate) fn resolve_login_shell(env_shell: Option<&str>, passwd_shell: Option<&str>) -> String {
    for candidate in [env_shell, passwd_shell].into_iter().flatten() {
        if is_usable_shell(candidate) {
            return candidate.to_string();
        }
    }
    if is_usable_shell("/bin/bash") {
        return "/bin/bash".to_string();
    }
    "/bin/sh".to_string()
}

/// The current user's login shell from the passwd database (`pw_shell`),
/// used as a fallback when the daemon process inherited no usable `$SHELL`.
/// Returns `None` on any lookup failure or an empty shell field. Uses the
/// thread-safe `getpwuid_r` since the daemon spawns panes off many threads.
fn passwd_login_shell() -> Option<String> {
    use std::ffi::CStr;
    // Safety: standard getpwuid_r idiom — a zeroed `passwd` out-param plus a
    // caller-owned byte buffer that backs its string fields. We copy
    // `pw_shell` into an owned String before `buf` is dropped, so no pointer
    // outlives its backing storage.
    unsafe {
        let uid = libc::getuid();
        let mut buf_len = match libc::sysconf(libc::_SC_GETPW_R_SIZE_MAX) {
            n if n > 0 => n as usize,
            _ => 1024,
        };
        let mut pwd: libc::passwd = std::mem::zeroed();
        loop {
            let mut buf = vec![0u8; buf_len];
            let mut result: *mut libc::passwd = std::ptr::null_mut();
            let rc = libc::getpwuid_r(
                uid,
                &mut pwd,
                buf.as_mut_ptr() as *mut libc::c_char,
                buf.len(),
                &mut result,
            );
            // ERANGE = buffer too small; grow and retry up to a sane ceiling.
            if rc == libc::ERANGE && buf_len < (1 << 20) {
                buf_len *= 2;
                continue;
            }
            if rc != 0 || result.is_null() || pwd.pw_shell.is_null() {
                return None;
            }
            let shell = CStr::from_ptr(pwd.pw_shell).to_str().ok()?.to_string();
            return if shell.is_empty() { None } else { Some(shell) };
        }
    }
}

/// `<shell> -l` command line for a new pane, shared by the startup
/// fallback surface and split/new-tab spawns.
/// The login shell, phrased so that `sh -c` replaces itself with it instead of
/// staying alive as a parent.
///
/// Without `exec` a pane is two processes — the `sh` that was asked to start a
/// shell, and the shell — and the one we hold the pid of is the wrapper, which
/// never leaves the directory it started in. Anything asking the OS where this
/// pane is (see [`PtySurface::current_cwd`]) would read the wrapper and always
/// answer with the spawn directory.
pub(crate) fn login_shell_cmd() -> String {
    #[cfg(test)]
    if let Some(command) = TEST_SHELL_CMD.with(|command| command.borrow().clone()) {
        return command;
    }
    let passwd_shell = passwd_login_shell();
    let shell = resolve_login_shell(
        std::env::var("SHELL").ok().as_deref(),
        passwd_shell.as_deref(),
    );
    format!("exec {shell} -l")
}

fn default_shell_cmd() -> String {
    login_shell_cmd()
}

#[cfg(test)]
thread_local! {
    static TEST_SHELL_CMD: std::cell::RefCell<Option<String>> = const { std::cell::RefCell::new(None) };
}

/// Makes panes this thread spawns run `command` instead of the developer's
/// login shell until dropped. A login shell runs the user's startup files,
/// whose prompt hooks briefly hold the terminal's foreground and make
/// busy/idle checks on a fresh pane depend on the machine running the test.
#[cfg(test)]
pub(crate) struct TestShellCmd(Option<String>);

#[cfg(test)]
impl TestShellCmd {
    pub(crate) fn set(command: &str) -> Self {
        Self(TEST_SHELL_CMD.with(|slot| slot.replace(Some(command.to_string()))))
    }
}

#[cfg(test)]
impl Drop for TestShellCmd {
    fn drop(&mut self) {
        let previous = self.0.take();
        TEST_SHELL_CMD.with(|slot| *slot.borrow_mut() = previous);
    }
}

impl PtyManager {
    /// The surfaces ensured under a key that starts with `prefix`.
    pub(crate) fn ensured_ids_with_key_prefix(&self, prefix: &str) -> Vec<Vec<u8>> {
        self.ensured_keys_with_prefix(prefix)
            .into_iter()
            .map(|(surface_id, _)| surface_id)
            .collect()
    }

    /// `(surface_id, key)` of every ensured surface whose key starts with
    /// `prefix`.
    pub(crate) fn ensured_keys_with_prefix(&self, prefix: &str) -> Vec<(Vec<u8>, String)> {
        self.ensured
            .read()
            .unwrap()
            .iter()
            .filter(|(_, record)| record.key.starts_with(prefix))
            .map(|(surface_id, record)| (surface_id.clone(), record.key.clone()))
            .collect()
    }

    pub fn new() -> Self {
        Self {
            surfaces: RwLock::new(HashMap::new()),
            specs: RwLock::new(HashMap::new()),
            lifetimes: RwLock::new(HashMap::new()),
            attachers: Mutex::new(HashMap::new()),
            detached_at_ms: Mutex::new(HashMap::new()),
            ensured: RwLock::new(HashMap::new()),
            ensured_persist_path: RwLock::new(None),
            ensured_persist_lock: Mutex::new(()),
            surface_reservations: Mutex::new(HashMap::new()),
            closing: Mutex::new(HashMap::new()),
            instance_id: uuid::Uuid::new_v4().as_bytes().to_vec(),
        }
    }

    pub fn instance_id(&self) -> &[u8] {
        &self.instance_id
    }

    fn surface_reservation(&self, surface_id: &[u8]) -> Result<Arc<Mutex<()>>, EnsureError> {
        let mut reservations = self
            .surface_reservations
            .lock()
            .map_err(|_| EnsureError::Internal("ensure reservation registry poisoned"))?;
        reservations.retain(|_, reservation| reservation.strong_count() > 0);
        if let Some(reservation) = reservations.get(surface_id).and_then(Weak::upgrade) {
            return Ok(reservation);
        }
        let reservation = Arc::new(Mutex::new(()));
        reservations.insert(surface_id.to_vec(), Arc::downgrade(&reservation));
        Ok(reservation)
    }

    fn release_surface_reservation(&self, surface_id: &[u8], reservation: &Arc<Mutex<()>>) {
        let Ok(mut reservations) = self.surface_reservations.lock() else {
            return;
        };
        let remove = reservations
            .get(surface_id)
            .and_then(Weak::upgrade)
            .is_some_and(|current| {
                Arc::ptr_eq(&current, reservation) && Arc::strong_count(reservation) == 2
            });
        if remove {
            reservations.remove(surface_id);
        }
    }

    fn is_closing(&self, surface_id: &[u8]) -> Result<bool, EnsureError> {
        self.closing
            .lock()
            .map(|closing| closing.get(surface_id).copied().unwrap_or(0) > 0)
            .map_err(|_| EnsureError::Internal("closing registry poisoned"))
    }

    fn begin_close(&self, surface_id: &[u8]) -> bool {
        let Ok(mut closing) = self.closing.lock() else {
            return false;
        };
        *closing.entry(surface_id.to_vec()).or_insert(0) += 1;
        true
    }

    fn end_close(&self, surface_id: &[u8]) {
        let Ok(mut closing) = self.closing.lock() else {
            return;
        };
        if let Some(count) = closing.get_mut(surface_id) {
            *count -= 1;
            if *count == 0 {
                closing.remove(surface_id);
            }
        }
    }

    fn validate_ensure_key(key: &str) -> Result<(), EnsureError> {
        if key.is_empty() {
            return Err(EnsureError::InvalidKey("key must not be empty"));
        }
        if key.len() > 256 {
            return Err(EnsureError::InvalidKey("key exceeds 256 UTF-8 bytes"));
        }
        Ok(())
    }

    /// Load the independent ensured-surface namespace. Production wires this
    /// once before accepting peers; tests pass an isolated path directly.
    pub fn set_ensured_persist_path(&self, path: PathBuf) {
        let _persist_guard = self.ensured_persist_lock.lock().unwrap();
        let records = super::persist::load_ensured_surfaces(&path);
        let mut ensured = self.ensured.write().unwrap();
        for record in records {
            ensured.entry(record.surface_id).or_insert(EnsuredRecord {
                key: record.key,
                spec_hash: record.spec_hash,
                instance_id: Vec::new(),
                generation: record.generation,
                restored: true,
            });
        }
        *self.ensured_persist_path.write().unwrap() = Some(path);
    }

    fn persist_ensured_locked(&self) -> std::io::Result<()> {
        let Some(path) = self.ensured_persist_path.read().unwrap().clone() else {
            return Ok(());
        };
        let records = self
            .ensured
            .read()
            .unwrap()
            .iter()
            .map(
                |(surface_id, record)| super::persist::PersistedEnsuredSurface {
                    key: record.key.clone(),
                    surface_id: surface_id.clone(),
                    spec_hash: record.spec_hash,
                    generation: record.generation,
                },
            )
            .collect::<Vec<_>>();
        super::persist::save_ensured_surfaces(&path, &records)
    }

    /// Create or reuse the one live process identified by `key`.
    ///
    /// The compatibility check happens while holding a key-local reservation
    /// and before any registry or process mutation. A different spec can
    /// therefore never replace the existing process as a side effect.
    #[cfg(test)]
    pub fn ensure(&self, key: &str, spec: &SurfaceSpec) -> Result<EnsureOutcome, EnsureError> {
        self.ensure_with_env(key, spec, &[])
    }

    pub fn ensure_with_env(
        &self,
        key: &str,
        spec: &SurfaceSpec,
        env: &[(String, String)],
    ) -> Result<EnsureOutcome, EnsureError> {
        Self::validate_ensure_key(key)?;
        let surface_id = surface_id_from_name(key);
        // A user's shell is reattached by every later app session, each
        // passing its own workspace and socket: that env describes who is
        // looking, not what runs, so it is no part of the shell's identity.
        let identity_env = if is_user_shell_key(key) { &[][..] } else { env };
        let requested_spec_hash = spec.canonical_hash_with_env(identity_env);
        let reservation = self.surface_reservation(&surface_id)?;
        let result = {
            let _guard = reservation
                .lock()
                .map_err(|_| EnsureError::Internal("surface reservation poisoned"))?;
            self.ensure_locked(&surface_id, key, spec, env, requested_spec_hash)
        };
        self.release_surface_reservation(&surface_id, &reservation);
        result
    }

    fn ensure_locked(
        &self,
        surface_id: &[u8],
        key: &str,
        spec: &SurfaceSpec,
        env: &[(String, String)],
        requested_spec_hash: [u8; 32],
    ) -> Result<EnsureOutcome, EnsureError> {
        if self.is_closing(surface_id)? {
            return Err(EnsureError::NotRunning(surface_id.to_vec()));
        }

        // Bind the snapshot in its own scope. An `if let` directly over the
        // RwLock temporary extends the read guard through the whole branch,
        // deadlocking restored-record recreation when it later takes write().
        let existing_record = {
            let ensured = self
                .ensured
                .read()
                .map_err(|_| EnsureError::Internal("ensured registry poisoned"))?;
            ensured.get(surface_id).cloned()
        };
        if let Some(record) = existing_record {
            // A user's shell is named by its key alone, a fresh UUID the app
            // made for it. The app that reopens one it lost its pane for
            // knows the key but not the directory the shell started in, and
            // the daemon does not keep it, so the rest of the spec is not
            // compared.
            if record.spec_hash != requested_spec_hash && !is_user_shell_key(key) {
                return Err(EnsureError::SpecConflict {
                    surface_id: surface_id.to_vec(),
                    existing_spec_hash: record.spec_hash,
                    requested_spec_hash,
                });
            }

            if !record.restored {
                let surface = self
                    .surfaces
                    .read()
                    .map_err(|_| EnsureError::Internal("surface registry poisoned"))?
                    .get(surface_id)
                    .cloned()
                    .ok_or_else(|| EnsureError::NotRunning(surface_id.to_vec()))?;
                if !surface.is_live() || self.is_closing(surface_id)? {
                    return Err(EnsureError::NotRunning(surface_id.to_vec()));
                }
                return Ok(EnsureOutcome {
                    disposition: EnsureDisposition::Reused,
                    pid: surface.pid() as i64,
                    surface,
                    surface_id: surface_id.to_vec(),
                    instance_id: record.instance_id,
                    generation: record.generation,
                    spec_hash: record.spec_hash,
                });
            }

            if spec.restart_policy == EnsureRestartPolicy::Never {
                return Err(EnsureError::NotRunning(surface_id.to_vec()));
            }
            if self
                .surfaces
                .read()
                .map_err(|_| EnsureError::Internal("surface registry poisoned"))?
                .contains_key(surface_id)
            {
                return Err(EnsureError::SpecConflict {
                    surface_id: surface_id.to_vec(),
                    existing_spec_hash: [0; 32],
                    requested_spec_hash,
                });
            }
            let surface = spawn_from_spec_with_env(
                surface_id,
                &spec.spawn_spec(key),
                &ensure_spawn_env(key, env),
            )
            .map_err(EnsureError::Spawn)?;
            let instance_id = uuid::Uuid::new_v4().as_bytes().to_vec();
            surface.set_ensure_instance(&instance_id);
            let generation = record
                .generation
                .checked_add(1)
                .ok_or(EnsureError::Internal("ensured generation exhausted"))?;
            let _persist_guard = self
                .ensured_persist_lock
                .lock()
                .map_err(|_| EnsureError::Internal("ensured persistence lock poisoned"))?;
            self.surfaces
                .write()
                .map_err(|_| EnsureError::Internal("surface registry poisoned"))?
                .insert(surface_id.to_vec(), surface.clone());
            self.ensured
                .write()
                .map_err(|_| EnsureError::Internal("ensured registry poisoned"))?
                .insert(
                    surface_id.to_vec(),
                    EnsuredRecord {
                        key: key.to_string(),
                        spec_hash: requested_spec_hash,
                        instance_id: instance_id.clone(),
                        generation,
                        restored: false,
                    },
                );
            if let Err(error) = self.persist_ensured_locked() {
                self.surfaces.write().unwrap().remove(surface_id);
                self.ensured
                    .write()
                    .unwrap()
                    .insert(surface_id.to_vec(), record);
                surface.hangup();
                return Err(EnsureError::Persistence(error));
            }
            return Ok(EnsureOutcome {
                disposition: EnsureDisposition::Recreated,
                pid: surface.pid() as i64,
                surface,
                surface_id: surface_id.to_vec(),
                instance_id,
                generation,
                spec_hash: requested_spec_hash,
            });
        }

        // A key-derived id already owned by a declared/ephemeral surface must
        // not be overwritten. Treat it as incompatible desired state.
        if self
            .surfaces
            .read()
            .map_err(|_| EnsureError::Internal("surface registry poisoned"))?
            .contains_key(surface_id)
        {
            return Err(EnsureError::SpecConflict {
                surface_id: surface_id.to_vec(),
                existing_spec_hash: [0; 32],
                requested_spec_hash,
            });
        }

        let surface = spawn_from_spec_with_env(
            surface_id,
            &spec.spawn_spec(key),
            &ensure_spawn_env(key, env),
        )
        .map_err(EnsureError::Spawn)?;
        let instance_id = uuid::Uuid::new_v4().as_bytes().to_vec();
        surface.set_ensure_instance(&instance_id);
        let record = EnsuredRecord {
            key: key.to_string(),
            spec_hash: requested_spec_hash,
            instance_id: instance_id.clone(),
            generation: 1,
            restored: false,
        };
        let _persist_guard = self
            .ensured_persist_lock
            .lock()
            .map_err(|_| EnsureError::Internal("ensured persistence lock poisoned"))?;
        self.surfaces
            .write()
            .map_err(|_| EnsureError::Internal("surface registry poisoned"))?
            .insert(surface_id.to_vec(), surface.clone());
        self.ensured
            .write()
            .map_err(|_| EnsureError::Internal("ensured registry poisoned"))?
            .insert(surface_id.to_vec(), record);
        if let Err(error) = self.persist_ensured_locked() {
            self.surfaces.write().unwrap().remove(surface_id);
            self.ensured.write().unwrap().remove(surface_id);
            surface.hangup();
            return Err(EnsureError::Persistence(error));
        }

        Ok(EnsureOutcome {
            disposition: EnsureDisposition::Created,
            pid: surface.pid() as i64,
            surface,
            surface_id: surface_id.to_vec(),
            instance_id,
            generation: 1,
            spec_hash: requested_spec_hash,
        })
    }

    /// Spawn every surface declared by `TERMMESH_PEER_SURFACES`, falling
    /// back to a single "shell" surface running `$SHELL -l`. Called once
    /// at server startup. Each registered spec is eligible for auto-respawn
    /// via `get_or_respawn`.
    pub fn spawn_from_config(self: &Arc<Self>) {
        let entries = parse_surfaces_env()
            .unwrap_or_else(|| vec![("shell".to_string(), default_shell_cmd())]);
        for (name, cmd) in entries {
            let surface_id = surface_id_from_name(&name);
            if self.surfaces.read().unwrap().contains_key(&surface_id) {
                continue;
            }
            let spec = SpawnSpec {
                title: name,
                command: "/bin/sh".into(),
                args: vec!["-c".into(), cmd],
                cols: 80,
                rows: 24,
                cwd: None,
                kind: SurfaceKind::Pty,
                agent_cli: String::new(),
            };
            self.register_and_spawn(surface_id, spec);
        }
    }

    /// Register a respawn spec under `surface_id` and spawn its first
    /// instance. Errors are logged; the server runs on regardless. The
    /// spec (and therefore respawn-via-`get_or_respawn`) survives a
    /// `remove()` — this is the declared-surface path
    /// (`TERMMESH_PEER_SURFACES`), where "closed" means "gone until the
    /// next restart brings the config back", not "gone forever".
    pub fn register_and_spawn(&self, surface_id: Vec<u8>, spec: SpawnSpec) {
        self.register_and_spawn_inner(surface_id, spec, SurfaceLifetime::Declared);
    }

    /// Same as `register_and_spawn`, but the spec is dropped along with
    /// the surface on `remove()` (explicit `ClosePane` or the ephemeral
    /// dead-watcher) — so a `split`/`new_tab`-spawned pane cannot be
    /// resurrected by a raw `AttachSurface` for the same id after it was
    /// closed. Use for panes created outside `TERMMESH_PEER_SURFACES`.
    /// Whether this surface was created on a peer's request rather than
    /// declared by the operator.
    pub fn lifetime(&self, surface_id: &[u8]) -> Option<SurfaceLifetime> {
        self.lifetimes
            .read()
            .ok()
            .and_then(|map| map.get(surface_id).copied())
    }

    /// Whether the manager still holds `surface_id`; false once `remove` ran.
    pub fn contains(&self, surface_id: &[u8]) -> bool {
        self.surfaces
            .read()
            .map(|surfaces| surfaces.contains_key(surface_id))
            .unwrap_or(false)
    }

    /// The surface held under `surface_id`, dead or alive. Unlike
    /// [`PtyManager::get_or_respawn`] this never starts a process.
    pub(crate) fn peek(&self, surface_id: &[u8]) -> Option<Arc<PtySurface>> {
        self.surfaces
            .read()
            .ok()
            .and_then(|surfaces| surfaces.get(surface_id).cloned())
    }

    pub fn is_temporary(&self, surface_id: &[u8]) -> bool {
        self.lifetime(surface_id) == Some(SurfaceLifetime::Temporary)
    }

    /// Record that a peer attached.
    pub fn note_attached(&self, surface_id: &[u8]) {
        if let Ok(mut map) = self.attachers.lock() {
            *map.entry(surface_id.to_vec()).or_insert(0) += 1;
        }
        if let Ok(mut map) = self.detached_at_ms.lock() {
            map.remove(surface_id);
        }
    }

    /// Record that a peer detached, and report how many remain. Saturating at
    /// zero: a detach without a matching attach is a bug worth surviving, not
    /// one worth panicking over.
    pub fn note_detached(&self, surface_id: &[u8]) -> usize {
        let Ok(mut map) = self.attachers.lock() else {
            return usize::MAX;
        };
        let remaining = map.get(surface_id).copied().unwrap_or(0).saturating_sub(1);
        if remaining == 0 {
            map.remove(surface_id);
            if let Ok(mut detached) = self.detached_at_ms.lock() {
                detached.insert(surface_id.to_vec(), unix_now_ms());
            }
        } else {
            map.insert(surface_id.to_vec(), remaining);
        }
        remaining
    }

    /// When the last viewer left `surface_id`, while none is attached.
    pub fn detached_at_ms(&self, surface_id: &[u8]) -> Option<u64> {
        self.detached_at_ms
            .lock()
            .ok()
            .and_then(|map| map.get(surface_id).copied())
    }

    /// Forget detach times of surfaces that are gone.
    pub fn prune_detach_times(&self, live: &std::collections::HashSet<Vec<u8>>) {
        if let Ok(mut map) = self.detached_at_ms.lock() {
            map.retain(|surface_id, _| live.contains(surface_id));
        }
    }

    /// How many peers are attached right now.
    pub fn attacher_count(&self, surface_id: &[u8]) -> usize {
        self.attachers
            .lock()
            .map(|map| map.get(surface_id).copied().unwrap_or(0))
            .unwrap_or(0)
    }

    pub fn register_and_spawn_managed(
        &self,
        surface_id: Vec<u8>,
        spec: SpawnSpec,
        lifetime: SurfaceLifetime,
    ) {
        self.register_and_spawn_inner(surface_id, spec, lifetime);
    }

    #[cfg(test)]
    pub fn register_and_spawn_ephemeral(&self, surface_id: Vec<u8>, spec: SpawnSpec) {
        self.register_and_spawn_managed(surface_id, spec, SurfaceLifetime::Temporary);
    }

    fn register_and_spawn_inner(
        &self,
        surface_id: Vec<u8>,
        spec: SpawnSpec,
        lifetime: SurfaceLifetime,
    ) {
        let Ok(reservation) = self.surface_reservation(&surface_id) else {
            tracing::error!("failed to reserve PTY surface {}", hex_short(&surface_id));
            return;
        };
        {
            let Ok(_guard) = reservation.lock() else {
                tracing::error!("PTY surface reservation poisoned");
                return;
            };
            if self.surfaces.read().unwrap().contains_key(&surface_id)
                || self.ensured.read().unwrap().contains_key(&surface_id)
            {
                tracing::warn!(
                    "refusing to overwrite occupied PTY surface {}",
                    hex_short(&surface_id)
                );
            } else {
                match spawn_from_spec(&surface_id, &spec) {
                    Ok(surface) => {
                        self.surfaces
                            .write()
                            .unwrap()
                            .insert(surface_id.clone(), surface);
                        self.specs.write().unwrap().insert(surface_id.clone(), spec);
                        self.lifetimes
                            .write()
                            .unwrap()
                            .insert(surface_id.clone(), lifetime);
                        tracing::info!("spawned default PTY surface");
                    }
                    Err(e) => {
                        tracing::error!("failed to spawn default PTY surface: {e}");
                    }
                }
            }
        }
        self.release_surface_reservation(&surface_id, &reservation);
    }

    pub fn list(&self) -> Vec<Arc<PtySurface>> {
        let mut v: Vec<Arc<PtySurface>> = self.surfaces.read().unwrap().values().cloned().collect();
        // Stable ordering for UI/CLI display.
        v.sort_by(|a, b| a.title.cmp(&b.title));
        v
    }

    /// Close a pane's surface: hang the child up and drop it from the
    /// roster. Declared specs remain available for a later daemon restart;
    /// session and temporary specs are retired with their surface.
    ///
    /// The SIGHUP is explicit rather than left to `Drop` because attach
    /// relays hold `Arc` clones: waiting for the last clone would keep
    /// the shell running until every viewer detaches, which is not what
    /// "close" means.
    pub fn remove(&self, surface_id: &[u8]) -> bool {
        match self.remove_inner(surface_id, false, false, false) {
            Ok(removed) => removed,
            Err(error) => {
                tracing::error!(
                    "failed to remove PTY surface {}: {error}",
                    hex_short(surface_id)
                );
                false
            }
        }
    }

    /// Explicit ensured-runner termination is transactional with its durable
    /// logical record. A failed save leaves the live process and registries
    /// intact and returns the persistence error to the RPC layer.
    #[cfg(test)]
    pub fn terminate_ensured(&self, surface_id: &[u8]) -> Result<bool, EnsureError> {
        self.remove_inner(surface_id, true, false, true)
    }

    /// Explicit destructive termination for any registered surface. Cleanup
    /// uses this for ordinary PTY panes too: unlike interactive ClosePane, an
    /// explicit terminate is allowed to remove the final pane in a workspace.
    /// Ensured state is still removed transactionally when it exists.
    pub fn terminate(&self, surface_id: &[u8]) -> Result<bool, EnsureError> {
        self.remove_inner(surface_id, false, false, true)
    }

    /// Remove a surface only while it is still dead.
    ///
    /// A caller that decided to drop a surface *because* nothing was live
    /// must not act on that decision after an attach revived it. Its check
    /// and this removal are separated by real work — a manifest write and a
    /// file save — and `closing` only bars a respawn once a removal is
    /// already under way, so it cannot cover that gap. Nor can the caller
    /// close it from outside: `PeerHost`'s per-surface lifecycle lock and
    /// this manager's per-surface reservation are unrelated mutexes, and
    /// `get_or_respawn` takes only the latter. The re-check therefore has to
    /// happen here, under the reservation the respawn also needs.
    ///
    /// `Ok(false)` means the surface was live and nothing changed.
    pub fn terminate_if_dead(&self, surface_id: &[u8]) -> Result<bool, EnsureError> {
        self.remove_inner(surface_id, false, true, false)
    }

    fn remove_inner(
        &self,
        surface_id: &[u8],
        require_ensured: bool,
        only_if_dead: bool,
        purge_spec: bool,
    ) -> Result<bool, EnsureError> {
        if !self.begin_close(surface_id) {
            return Err(EnsureError::Internal("closing registry poisoned"));
        }

        let reservation = match self.surface_reservation(surface_id) {
            Ok(reservation) => reservation,
            Err(error) => {
                self.end_close(surface_id);
                return Err(error);
            }
        };
        let result = (|| -> Result<bool, EnsureError> {
            let _guard = reservation
                .lock()
                .map_err(|_| EnsureError::Internal("surface reservation poisoned"))?;
            if require_ensured && !self.ensured.read().unwrap().contains_key(surface_id) {
                return Ok(false);
            }
            if only_if_dead
                && self
                    .surfaces
                    .read()
                    .unwrap()
                    .get(surface_id)
                    .is_some_and(|surface| surface.is_live())
            {
                return Ok(false);
            }
            let removed = self.surfaces.write().unwrap().remove(surface_id);
            let lifetime = self.lifetimes.write().unwrap().remove(surface_id);
            let removable_spec = purge_spec
                || matches!(
                    lifetime,
                    Some(SurfaceLifetime::Session | SurfaceLifetime::Temporary)
                );
            let ephemeral_spec = if removable_spec {
                self.specs.write().unwrap().remove(surface_id)
            } else {
                None
            };
            let persist_guard = match self.ensured_persist_lock.lock() {
                Ok(guard) => guard,
                Err(_) => {
                    if let Some(surface) = removed {
                        self.surfaces
                            .write()
                            .unwrap()
                            .insert(surface_id.to_vec(), surface);
                    }
                    if let Some(lifetime) = lifetime {
                        self.lifetimes
                            .write()
                            .unwrap()
                            .insert(surface_id.to_vec(), lifetime);
                    }
                    if let Some(spec) = ephemeral_spec {
                        self.specs
                            .write()
                            .unwrap()
                            .insert(surface_id.to_vec(), spec);
                    }
                    return Err(EnsureError::Internal("ensured persistence lock poisoned"));
                }
            };
            let logical_removed = self.ensured.write().unwrap().remove(surface_id);
            if logical_removed.is_some() {
                if let Err(error) = self.persist_ensured_locked() {
                    if let Some(logical_record) = logical_removed {
                        self.ensured
                            .write()
                            .unwrap()
                            .insert(surface_id.to_vec(), logical_record);
                    }
                    if let Some(surface) = removed {
                        self.surfaces
                            .write()
                            .unwrap()
                            .insert(surface_id.to_vec(), surface);
                    }
                    if let Some(lifetime) = lifetime {
                        self.lifetimes
                            .write()
                            .unwrap()
                            .insert(surface_id.to_vec(), lifetime);
                    }
                    if let Some(spec) = ephemeral_spec {
                        self.specs
                            .write()
                            .unwrap()
                            .insert(surface_id.to_vec(), spec);
                    }
                    drop(persist_guard);
                    return Err(EnsureError::Persistence(error));
                }
            }
            drop(persist_guard);
            if let Some(surface) = &removed {
                // Destructive terminate: guarantee the process is gone (SIGHUP
                // → grace → SIGKILL → reap), not just signaled. `hangup()`
                // alone let a SIGHUP-ignoring child (macOS forkpty session
                // leader) survive as an orphan while its reader kept the
                // surface Arc — and never Drop — alive.
                surface.shutdown_forcibly();
            }
            Ok(removed.is_some() || logical_removed.is_some())
        })();
        self.end_close(surface_id);
        self.release_surface_reservation(surface_id, &reservation);
        result
    }

    /// The [`SurfaceKind`] registered for `surface_id`, resolved WITHOUT
    /// spawning anything: the current instance (live or dead) answers
    /// first, falling back to the respawn spec when the instance is gone.
    /// `None` for ids this manager has never seen. The attach handler
    /// consults this BEFORE `get_or_respawn`, so a capability-refused
    /// attach can never revive a dead declared agent surface as a side
    /// effect (an orphan child the refused client could never reach). The
    /// kind is spec identity — a terminal<->agent change on the same key
    /// is a SPEC_CONFLICT, never a silent conversion — so the answer here
    /// cannot diverge from what a subsequent respawn would produce.
    pub fn registered_kind(&self, surface_id: &[u8]) -> Option<SurfaceKind> {
        if let Some(kind) = self
            .surfaces
            .read()
            .ok()
            .and_then(|surfaces| surfaces.get(surface_id).map(|s| s.kind()))
        {
            return Some(kind);
        }
        self.specs
            .read()
            .ok()
            .and_then(|specs| specs.get(surface_id).map(|spec| spec.kind))
    }

    /// Return a live surface for `surface_id`, respawning if the
    /// previously-registered instance has exited. Returns `None` when the
    /// id is unknown (no surface ever registered) or when respawn fails.
    pub fn get_or_respawn(&self, surface_id: &[u8]) -> Option<Arc<PtySurface>> {
        let reservation = self.surface_reservation(surface_id).ok()?;
        let result = {
            let _guard = reservation.lock().ok()?;
            self.get_or_respawn_locked(surface_id)
        };
        self.release_surface_reservation(surface_id, &reservation);
        result
    }

    fn get_or_respawn_locked(&self, surface_id: &[u8]) -> Option<Arc<PtySurface>> {
        if self
            .closing
            .lock()
            .ok()?
            .get(surface_id)
            .copied()
            .unwrap_or(0)
            > 0
        {
            return None;
        }
        if let Some(s) = self.surfaces.read().unwrap().get(surface_id) {
            if s.is_live() {
                return Some(s.clone());
            }
        }

        let spec = self.specs.read().unwrap().get(surface_id).cloned()?;

        let mut surfaces = self.surfaces.write().unwrap();
        // Re-check under the write lock: another caller may have just
        // respawned between our read-lock check and now.
        if let Some(s) = surfaces.get(surface_id) {
            if s.is_live() {
                return Some(s.clone());
            }
        }
        surfaces.remove(surface_id);

        match spawn_from_spec(surface_id, &spec) {
            Ok(surface) => {
                surfaces.insert(surface_id.to_vec(), surface.clone());
                tracing::info!("respawned surface after exit: {}", hex_short(surface_id));
                Some(surface)
            }
            Err(e) => {
                tracing::error!("respawn failed for {}: {e}", hex_short(surface_id));
                None
            }
        }
    }

    /// Register a pre-built surface. Used by tests to install deterministic
    /// commands (`/bin/cat` instead of a login shell) without racing env vars.
    /// Does NOT register a respawn spec; tests that need respawn must use
    /// `register_and_spawn`.
    #[allow(dead_code)]
    pub fn insert_surface(&self, surface: Arc<PtySurface>) {
        let surface_id = surface.surface_id.clone();
        let Ok(reservation) = self.surface_reservation(&surface_id) else {
            surface.hangup();
            return;
        };
        {
            let Ok(_guard) = reservation.lock() else {
                surface.hangup();
                return;
            };
            let mut surfaces = self.surfaces.write().unwrap();
            if surfaces.contains_key(&surface_id) {
                drop(surfaces);
                surface.hangup();
            } else {
                surfaces.insert(surface_id.clone(), surface);
            }
        }
        self.release_surface_reservation(&surface_id, &reservation);
    }
}

fn spawn_from_spec(surface_id: &[u8], spec: &SpawnSpec) -> std::io::Result<Arc<PtySurface>> {
    spawn_from_spec_with_env(surface_id, spec, &[])
}

fn spawn_from_spec_with_env(
    surface_id: &[u8],
    spec: &SpawnSpec,
    env: &[(String, String)],
) -> std::io::Result<Arc<PtySurface>> {
    let arg_refs: Vec<&str> = spec.args.iter().map(String::as_str).collect();
    match spec.kind {
        SurfaceKind::Pty => PtySurface::spawn_with_env(
            surface_id.to_vec(),
            spec.title.clone(),
            &spec.command,
            &arg_refs,
            spec.cols,
            spec.rows,
            spec.cwd.as_deref(),
            env,
        ),
        SurfaceKind::Agent => PtySurface::spawn_agent(
            surface_id.to_vec(),
            spec.title.clone(),
            &spec.command,
            &arg_refs,
            spec.cwd.as_deref(),
            spec.agent_cli.clone(),
            env,
        ),
    }
}

/// Whether `fd`, named by a handoff, is an open pipe in this process.
pub(crate) fn inherited_pipe(fd: RawFd) -> std::io::Result<()> {
    // Safety: fstat on an integer into a local; a closed number fails.
    let mut stat: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(fd, &mut stat) } != 0 || stat.st_mode & libc::S_IFMT != libc::S_IFIFO {
        return Err(std::io::Error::other(format!(
            "fd {fd} is not an open pipe"
        )));
    }
    Ok(())
}

pub(super) fn hex_short(bytes: &[u8]) -> String {
    let n = bytes.len().min(4);
    bytes[..n].iter().map(|b| format!("{b:02x}")).collect()
}

#[cfg(test)]
mod tests {

    #[test]
    fn size_arbiter_names_the_rule_and_every_request() {
        let mut arbiter = SizeArbiter::default();
        assert_eq!(arbiter.describe(), "none []");

        arbiter.requests.insert(2, (80, 24));
        arbiter.requests.insert(1, (120, 40));
        assert_eq!(arbiter.decide(), Some(((80, 24), SizeRule::Minimum)));
        assert_eq!(arbiter.describe(), "minimum [1:120x40 2:80x24]");

        // The pane someone typed into wins over the smaller watcher.
        arbiter.next_stamp += 1;
        arbiter.activity_stamps.insert(1, arbiter.next_stamp);
        assert_eq!(
            arbiter.decide(),
            Some(((120, 40), SizeRule::LatestTypist(1)))
        );
        assert_eq!(arbiter.describe(), "latest_typist:1 [1:120x40* 2:80x24]");

        // An attacher that asked for the smallest grid overrides the typist.
        arbiter.prefer_smallest.insert(2);
        assert_eq!(arbiter.decide(), Some(((80, 24), SizeRule::SmallestGrid)));
        assert_eq!(arbiter.describe(), "smallest_grid [1:120x40* 2:80x24s]");
        assert_eq!(arbiter.effective(), Some((80, 24)));
    }
    #[test]
    fn screen_model_survives_resize_clipping_a_wide_character() {
        let mut model = super::ScreenModel::new(70, 3).unwrap();
        let initial = "\x1b[1;69H한".as_bytes();
        model.feed(initial, initial.len() as u64);
        model.resize(69, 3).unwrap();
        let redraw = b"\x1b[1;69H\x1b[X\x1b[2;1Halive";
        let end_seq = (initial.len() + redraw.len()) as u64;
        model.feed(redraw, end_seq);
        assert_eq!(model.fed_through, end_seq);
        assert!(model.text().unwrap().contains("alive"));
    }

    use super::*;

    #[test]
    fn scrollback_rows_default_to_the_ceiling_and_clamp_overrides() {
        assert_eq!(scrollback_rows_from(None), 10_000);
        assert_eq!(scrollback_rows_from(Some("not a number")), 10_000);
        assert_eq!(scrollback_rows_from(Some(" 2000 ")), 2_000);
        assert_eq!(scrollback_rows_from(Some("0")), 0);
        assert_eq!(scrollback_rows_from(Some("50000")), SCROLLBACK_ROWS_MAX);
    }

    fn batch_output(output: PtyBroadcastBatchOutput) -> Vec<PtyChunk> {
        match output {
            PtyBroadcastBatchOutput::None => Vec::new(),
            PtyBroadcastBatchOutput::One(chunk) => vec![chunk],
            PtyBroadcastBatchOutput::Two(first, second) => vec![first, second],
        }
    }

    #[test]
    fn pty_broadcast_batch_keeps_idle_leading_edge_and_merges_background_burst() {
        let mut batch = PtyBroadcastBatch::default();
        let now = tokio::time::Instant::now();
        assert_eq!(
            batch_output(batch.submit_at(
                PtyChunk {
                    seq: 0,
                    bytes: b"a".to_vec()
                },
                now,
                false
            )),
            vec![PtyChunk {
                seq: 0,
                bytes: b"a".to_vec()
            }]
        );
        assert!(batch_output(batch.submit_at(
            PtyChunk {
                seq: 1,
                bytes: b"b".to_vec()
            },
            now,
            false
        ))
        .is_empty());
        assert!(batch_output(batch.submit_at(
            PtyChunk {
                seq: 2,
                bytes: b"c".to_vec()
            },
            now,
            false
        ))
        .is_empty());
        assert_eq!(
            batch_output(batch.flush_due_at(now + BROADCAST_BATCH_WINDOW)),
            vec![PtyChunk {
                seq: 1,
                bytes: b"bc".to_vec()
            }]
        );
    }

    #[test]
    fn pty_broadcast_batch_flushes_second_chunk_during_interactive_epoch() {
        let mut batch = PtyBroadcastBatch::default();
        let now = tokio::time::Instant::now();
        let _ = batch.submit_at(
            PtyChunk {
                seq: 0,
                bytes: b"a".to_vec(),
            },
            now,
            false,
        );
        assert!(
            batch.submit_at(
                PtyChunk {
                    seq: 1,
                    bytes: b"b".to_vec()
                },
                now,
                false
            ) == PtyBroadcastBatchOutput::None
        );
        assert_eq!(
            batch_output(batch.submit_at(
                PtyChunk {
                    seq: 2,
                    bytes: b"c".to_vec()
                },
                now,
                true
            )),
            vec![PtyChunk {
                seq: 1,
                bytes: b"bc".to_vec()
            }]
        );
    }

    #[test]
    fn pty_broadcast_batch_preserves_order_across_gap_during_interactive_epoch() {
        let mut batch = PtyBroadcastBatch::default();
        let now = tokio::time::Instant::now();
        let _ = batch.submit_at(
            PtyChunk {
                seq: 0,
                bytes: b"a".to_vec(),
            },
            now,
            false,
        );
        let _ = batch.submit_at(
            PtyChunk {
                seq: 1,
                bytes: b"b".to_vec(),
            },
            now,
            false,
        );
        assert_eq!(
            batch_output(batch.submit_at(
                PtyChunk {
                    seq: 3,
                    bytes: b"d".to_vec()
                },
                now,
                true
            )),
            vec![
                PtyChunk {
                    seq: 1,
                    bytes: b"b".to_vec()
                },
                PtyChunk {
                    seq: 3,
                    bytes: b"d".to_vec()
                },
            ]
        );
    }

    #[test]
    fn pty_broadcast_batch_returns_to_background_mode_after_epoch() {
        let mut batch = PtyBroadcastBatch::default();
        let now = tokio::time::Instant::now();
        assert_eq!(
            batch_output(batch.submit_at(
                PtyChunk {
                    seq: 0,
                    bytes: b"a".to_vec()
                },
                now,
                true
            )),
            vec![PtyChunk {
                seq: 0,
                bytes: b"a".to_vec()
            }]
        );
        let after_epoch = now + INTERACTIVE_OUTPUT_EPOCH + Duration::from_nanos(1);
        assert_eq!(
            batch_output(batch.flush_due_at(now + INTERACTIVE_OUTPUT_EPOCH)),
            Vec::<PtyChunk>::new()
        );
        assert_eq!(
            batch_output(batch.submit_at(
                PtyChunk {
                    seq: 1,
                    bytes: b"b".to_vec()
                },
                after_epoch,
                false
            )),
            vec![PtyChunk {
                seq: 1,
                bytes: b"b".to_vec()
            }]
        );
        assert!(batch_output(batch.submit_at(
            PtyChunk {
                seq: 2,
                bytes: b"c".to_vec()
            },
            after_epoch,
            false
        ))
        .is_empty());
        assert_eq!(
            batch_output(batch.flush_due_at(after_epoch + BROADCAST_BATCH_WINDOW)),
            vec![PtyChunk {
                seq: 2,
                bytes: b"c".to_vec()
            }]
        );
    }

    #[test]
    fn pty_broadcast_batch_keeps_size_limit_during_flood() {
        let mut batch = PtyBroadcastBatch::default();
        let now = tokio::time::Instant::now();
        let _ = batch.submit_at(
            PtyChunk {
                seq: 0,
                bytes: b"a".to_vec(),
            },
            now,
            false,
        );
        let _ = batch.submit_at(
            PtyChunk {
                seq: 1,
                bytes: vec![b'b'; BROADCAST_BATCH_MAX_BYTES - 1],
            },
            now,
            false,
        );
        let output = batch.submit_at(
            PtyChunk {
                seq: BROADCAST_BATCH_MAX_BYTES as u64,
                bytes: vec![b'c'; 1],
            },
            now,
            false,
        );
        assert_eq!(batch_output(output).len(), 1);
        assert_eq!(batch_output(batch.flush_remaining()).len(), 0);
    }

    #[test]
    fn paste_does_not_open_interactive_output_epoch() {
        let mut batch = PtyBroadcastBatch::default();
        let now = tokio::time::Instant::now();
        let _ = batch.submit_at(
            PtyChunk {
                seq: 0,
                bytes: b"a".to_vec(),
            },
            now,
            false,
        );
        assert!(batch_output(batch.submit_at(
            PtyChunk {
                seq: 1,
                bytes: b"b".to_vec()
            },
            now,
            false
        ))
        .is_empty());
    }

    #[test]
    fn pty_broadcast_batch_interactive_budget_falls_back_to_batching_for_flood() {
        let mut batch = PtyBroadcastBatch::default();
        let now = tokio::time::Instant::now();
        let mut output = batch_output(batch.submit_at(
            PtyChunk {
                seq: 0,
                bytes: b"k".to_vec(),
            },
            now,
            true,
        ));
        let mut next_seq = 1u64;
        let small = vec![b's'; INTERACTIVE_OUTPUT_BUDGET_BYTES / 2 - 1];
        output.extend(batch_output(batch.submit_at(
            PtyChunk {
                seq: next_seq,
                bytes: small.clone(),
            },
            now,
            true,
        )));
        next_seq += small.len() as u64;
        let over_budget = vec![b'o'; INTERACTIVE_OUTPUT_BUDGET_BYTES / 2];
        output.extend(batch_output(batch.submit_at(
            PtyChunk {
                seq: next_seq,
                bytes: over_budget.clone(),
            },
            now,
            true,
        )));
        next_seq += over_budget.len() as u64;

        let flood_chunk = vec![b'f'; 16 * 1024];
        for _ in 0..8 {
            let chunk = PtyChunk {
                seq: next_seq,
                bytes: flood_chunk.clone(),
            };
            next_seq += chunk.bytes.len() as u64;
            output.extend(batch_output(batch.submit_at(chunk, now, true)));
        }
        output.extend(batch_output(
            batch.flush_due_at(now + BROADCAST_BATCH_WINDOW),
        ));

        assert!(
            output.len() <= 6,
            "flood produced too many frames: {}",
            output.len()
        );
        assert!(output
            .iter()
            .all(|chunk| chunk.bytes.len() <= BROADCAST_BATCH_MAX_BYTES));
        assert_eq!(
            output.iter().map(|chunk| chunk.bytes.len()).sum::<usize>(),
            1 + small.len() + over_budget.len() + 8 * flood_chunk.len()
        );
        assert_eq!(output.first().map(|chunk| chunk.seq), Some(0));
        assert!(output
            .windows(2)
            .all(|chunks| { chunks[0].seq + chunks[0].bytes.len() as u64 == chunks[1].seq }));
    }

    #[test]
    fn pty_broadcast_batch_interactive_branch_respects_max_bytes() {
        let now = tokio::time::Instant::now();
        let mut batch = PtyBroadcastBatch {
            pending: Some(PtyChunk {
                seq: 0,
                bytes: vec![b'p'; BROADCAST_BATCH_MAX_BYTES - 1],
            }),
            deadline: Some(now + BROADCAST_BATCH_WINDOW),
            interactive_until: Some(now + INTERACTIVE_OUTPUT_EPOCH),
            interactive_immediate_bytes: 0,
            interactive_bypass_active: true,
            quiet_due: None,
        };
        let output = batch_output(batch.submit_at(
            PtyChunk {
                seq: (BROADCAST_BATCH_MAX_BYTES - 1) as u64,
                bytes: vec![b'q'; 2],
            },
            now,
            true,
        ));
        let tail = batch_output(batch.flush_due_at(now + BROADCAST_BATCH_WINDOW));
        assert!(output
            .iter()
            .all(|chunk| chunk.bytes.len() <= BROADCAST_BATCH_MAX_BYTES));
        assert!(tail
            .iter()
            .all(|chunk| chunk.bytes.len() <= BROADCAST_BATCH_MAX_BYTES));
        assert_eq!(
            output
                .iter()
                .chain(tail.iter())
                .map(|chunk| chunk.bytes.len())
                .sum::<usize>(),
            BROADCAST_BATCH_MAX_BYTES + 1
        );
    }

    #[test]
    fn pty_broadcast_batch_sends_the_tail_once_output_pauses() {
        let start = tokio::time::Instant::now();
        let at = |micros| start + Duration::from_micros(micros);
        let mut batch = PtyBroadcastBatch::default();
        let first = PtyChunk {
            seq: 0,
            bytes: b"a".to_vec(),
        };
        assert_eq!(
            batch.submit_at(first.clone(), at(0), false),
            PtyBroadcastBatchOutput::One(first)
        );
        let tail = PtyChunk {
            seq: 1,
            bytes: b"tail".to_vec(),
        };
        assert_eq!(
            batch.submit_at(tail.clone(), at(1_000), false),
            PtyBroadcastBatchOutput::None
        );
        // The tail waits for the quiet time after its own arrival, not for
        // the window that began with the first chunk.
        let due = batch.deadline().expect("pending tail has a deadline");
        assert_eq!(due, at(1_000) + BROADCAST_BATCH_QUIET);
        assert!(due < at(0) + BROADCAST_BATCH_WINDOW);
        assert_eq!(batch.flush_due_at(due), PtyBroadcastBatchOutput::One(tail));
        // Nothing is pending, so only the window remains.
        assert_eq!(batch.deadline(), Some(due + BROADCAST_BATCH_WINDOW));
    }

    #[test]
    fn pty_broadcast_batch_flood_keeps_full_batches_and_the_window_cap() {
        let start = tokio::time::Instant::now();
        let at = |micros| start + Duration::from_micros(micros);
        let mut batch = PtyBroadcastBatch::default();
        let mut sent = Vec::new();
        let mut seq = 0u64;
        // A flood: 1 KiB reads 20 us apart. The quiet time never passes
        // between two reads, so batches leave only when full.
        for step in 0..(4 * BROADCAST_BATCH_MAX_BYTES / 1024) as u64 {
            let now = at(step * 20);
            if let Some(due) = batch.deadline() {
                assert!(due > now, "flushed mid-flood at step {step}");
            }
            let chunk = PtyChunk {
                seq,
                bytes: vec![b'f'; 1024],
            };
            seq += 1024;
            sent.extend(batch_output(batch.submit_at(chunk, now, false)));
        }
        assert_eq!(sent[0].bytes.len(), 1024, "first chunk goes out at once");
        assert!(sent[1..]
            .iter()
            .all(|chunk| chunk.bytes.len() == BROADCAST_BATCH_MAX_BYTES));

        // Small output that never pauses for the quiet time still leaves by
        // the window's end.
        let mut batch = PtyBroadcastBatch::default();
        let first = PtyChunk {
            seq: 0,
            bytes: b"x".to_vec(),
        };
        batch.submit_at(first, at(0), false);
        for step in 1..=60u64 {
            let now = at(step * 1_000);
            if batch.deadline().is_some_and(|due| due <= now) {
                break;
            }
            batch.submit_at(
                PtyChunk {
                    seq: step,
                    bytes: b"x".to_vec(),
                },
                now,
                false,
            );
        }
        assert_eq!(batch.deadline(), Some(at(0) + BROADCAST_BATCH_WINDOW));
    }

    #[test]
    fn pty_broadcast_batch_budget_fallback_keeps_base_deadline() {
        let start = tokio::time::Instant::now();
        let at = |millis| start + Duration::from_millis(millis);
        let mut interactive_batch = PtyBroadcastBatch::default();
        let mut base_batch = PtyBroadcastBatch::default();

        let first = PtyChunk {
            seq: 0,
            bytes: b"k".to_vec(),
        };
        assert_eq!(
            interactive_batch.submit_at(first.clone(), at(0), true),
            PtyBroadcastBatchOutput::One(first.clone())
        );
        assert_eq!(
            base_batch.submit_at(first, at(0), false),
            PtyBroadcastBatchOutput::One(PtyChunk {
                seq: 0,
                bytes: b"k".to_vec(),
            })
        );

        let within_budget = PtyChunk {
            seq: 1,
            bytes: vec![b's'; INTERACTIVE_OUTPUT_BUDGET_BYTES / 2 - 1],
        };
        let within_budget_len = within_budget.bytes.len() as u64;
        assert!(matches!(
            interactive_batch.submit_at(within_budget.clone(), at(1), true),
            PtyBroadcastBatchOutput::One(_)
        ));
        assert!(matches!(
            base_batch.submit_at(within_budget, at(1), false),
            PtyBroadcastBatchOutput::None
        ));

        let over_budget = PtyChunk {
            seq: 1 + within_budget_len,
            bytes: vec![b'o'; INTERACTIVE_OUTPUT_BUDGET_BYTES / 2 + 1],
        };
        assert!(matches!(
            interactive_batch.submit_at(over_budget.clone(), at(2), true),
            PtyBroadcastBatchOutput::None
        ));
        assert!(matches!(
            base_batch.submit_at(over_budget, at(2), false),
            PtyBroadcastBatchOutput::None
        ));

        let interactive_deadline = interactive_batch.deadline().expect("deadline");
        let base_deadline = base_batch.deadline().expect("deadline");
        assert!(interactive_deadline <= base_deadline);
        assert_eq!(interactive_deadline, base_deadline);
    }

    #[test]
    fn first_interactive_input_after_start_opens_epoch() {
        assert_ne!(monotonic_now_nanos(), 0);
        let now = tokio::time::Instant::now();
        let mut batch = PtyBroadcastBatch::default();
        let output = batch.submit_at(
            PtyChunk {
                seq: 0,
                bytes: b"k".to_vec(),
            },
            now,
            true,
        );
        assert_eq!(
            output,
            PtyBroadcastBatchOutput::One(PtyChunk {
                seq: 0,
                bytes: b"k".to_vec(),
            })
        );
        assert!(batch.interactive_until.is_some_and(|until| until > now));
    }

    #[tokio::test]
    async fn pty_reader_batches_a_small_chunk_flood_before_broadcast() {
        const TOTAL_BYTES: usize = 4 * 1024 * 1024;
        let surface = PtySurface::spawn(
            surface_id_from_name("broadcast-batch-flood"),
            "broadcast-batch-flood".into(),
            "/bin/sh",
            &["-c", "stty raw -echo; exec cat"],
            80,
            24,
            None,
        )
        .expect("spawn PTY flood source");
        let mut receiver = surface.subscribe();
        let (outgoing_tx, mut outgoing_rx) = tokio::sync::mpsc::channel(128);
        let forwarder = tokio::spawn(async move {
            loop {
                let chunk = match receiver.recv().await {
                    Ok(chunk) => chunk,
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(missed)) => {
                        return Err(missed);
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => return Ok(()),
                };
                if outgoing_tx.send(chunk).await.is_err() {
                    return Ok(());
                }
            }
        });

        tokio::time::sleep(Duration::from_millis(100)).await;
        let input = vec![b'x'; TOTAL_BYTES];
        let writer = surface.clone();
        tokio::task::spawn_blocking(move || writer.write_all(&input))
            .await
            .expect("writer task completes")
            .expect("write flood to PTY");

        let mut bytes = Vec::with_capacity(TOTAL_BYTES);
        let mut frames = 0;
        while bytes.len() < TOTAL_BYTES {
            let chunk = match tokio::time::timeout(Duration::from_secs(5), outgoing_rx.recv()).await
            {
                Ok(Some(chunk)) => chunk,
                Ok(None) => match forwarder.await.expect("forwarder task completes") {
                    Err(missed) => panic!(
                        "broadcast lagged by {missed} chunks after {} bytes in {frames} frames",
                        bytes.len()
                    ),
                    Ok(()) => panic!(
                        "forwarder closed after {} bytes in {frames} frames",
                        bytes.len()
                    ),
                },
                Err(_) => panic!(
                    "outgoing queue timed out after {} bytes in {frames} frames",
                    bytes.len()
                ),
            };
            bytes.extend_from_slice(&chunk.bytes);
            frames += 1;
        }
        forwarder.abort();
        assert_eq!(bytes.len(), TOTAL_BYTES);
        assert!(bytes.iter().all(|byte| *byte == b'x'));
        assert!(
            frames < 128,
            "{frames} frames exceed the outgoing queue budget"
        );
        surface.hangup();
    }

    // Linux hands a 4 MB flood to the reader in a few milliseconds, and the
    // reader sends 65+ chunks without waiting. A spawned subscriber (as a
    // relay is) must still drain them before BROADCAST_CAPACITY queue up. The
    // reader runs on its own thread, so it no longer holds a runtime worker
    // the subscriber needs; this checks the observed schedule, not a bound.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_spawned_subscriber_does_not_lag_behind_a_flood() {
        const TOTAL_BYTES: usize = 4 * 1024 * 1024;
        let surface = PtySurface::spawn(
            surface_id_from_name("broadcast-flood-spawned"),
            "broadcast-flood-spawned".into(),
            "/bin/sh",
            &["-c", "stty raw -echo; exec cat"],
            80,
            24,
            None,
        )
        .expect("spawn");
        let mut receiver = surface.subscribe();
        tokio::time::sleep(Duration::from_millis(100)).await;
        let subscriber = tokio::spawn(async move {
            let (mut total, mut lagged) = (0usize, 0u64);
            while total < TOTAL_BYTES {
                match tokio::time::timeout(Duration::from_secs(10), receiver.recv()).await {
                    Ok(Ok(chunk)) => total += chunk.bytes.len(),
                    Ok(Err(broadcast::error::RecvError::Lagged(n))) => lagged += n,
                    Ok(Err(broadcast::error::RecvError::Closed)) | Err(_) => break,
                }
            }
            (total, lagged)
        });
        let writer = surface.clone();
        let input = vec![b'x'; TOTAL_BYTES];
        tokio::task::spawn_blocking(move || writer.write_all(&input))
            .await
            .expect("writer task")
            .expect("write flood");
        let (total, lagged) = subscriber.await.expect("subscriber task");
        surface.hangup();
        assert_eq!(
            lagged, 0,
            "a spawned subscriber lagged by {lagged} chunks after {total} bytes"
        );
        assert_eq!(total, TOTAL_BYTES);
    }

    /// Kills the child when a test returns or panics, so that a writer that
    /// a parked reader left blocked on a full PTY returns too. A child
    /// blocked on that full PTY can outlive SIGHUP, so this ends it with
    /// `shutdown_forcibly`, which escalates to SIGKILL.
    struct HangUpOnDrop(Arc<PtySurface>);

    impl Drop for HangUpOnDrop {
        fn drop(&mut self) {
            self.0.shutdown_forcibly();
        }
    }

    /// `write_all` for a test flood: it gives up once the child is gone, so
    /// a test that fails while the reader is parked still ends.
    fn flood(surface: &PtySurface, bytes: &[u8]) -> std::io::Result<()> {
        let fd = surface.pty_io().expect("a PTY surface").master_fd;
        let mut rest = bytes;
        while !rest.is_empty() {
            // Safety: a write from a live slice to the surface's master fd.
            let n = unsafe { libc::write(fd, rest.as_ptr() as *const _, rest.len()) };
            if n > 0 {
                rest = &rest[n as usize..];
                continue;
            }
            let err = std::io::Error::last_os_error();
            match err.raw_os_error() {
                Some(libc::EAGAIN) | Some(libc::EINTR) if surface.is_live() => {
                    std::thread::sleep(Duration::from_millis(1));
                }
                _ => return Err(err),
            }
        }
        Ok(())
    }

    fn raw_cat(name: &str) -> Arc<PtySurface> {
        PtySurface::spawn(
            surface_id_from_name(name),
            name.into(),
            "/bin/sh",
            &["-c", "stty raw -echo; exec cat"],
            80,
            24,
            None,
        )
        .expect("spawn cat")
    }

    fn is_close_on_exec(fd: RawFd) -> bool {
        // Safety: F_GETFD on an fd the caller holds open.
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
        flags >= 0 && flags & libc::FD_CLOEXEC != 0
    }

    /// A source pipe whose read end is nonblocking, as a PTY master is.
    fn pump_source() -> (RawFd, RawFd) {
        let (read_fd, write_fd) = pty::cloexec_pipe().expect("source pipe");
        pty::set_nonblocking(read_fd).expect("nonblocking source");
        (read_fd, write_fd)
    }

    fn close_fds(fds: &[RawFd]) {
        for fd in fds {
            // Safety: closing fds the test created.
            unsafe { libc::close(*fd) };
        }
    }

    /// Read `want` bytes from a nonblocking fd, waiting while it is empty.
    fn read_exactly(fd: RawFd, want: usize) -> Vec<u8> {
        let mut out = Vec::with_capacity(want);
        let mut buf = vec![0u8; READ_BUF_SIZE];
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while out.len() < want {
            let room = buf.len().min(want - out.len());
            // Safety: read into a buffer of at least `room` bytes.
            let n = unsafe { libc::read(fd, buf.as_mut_ptr() as *mut _, room) };
            if n > 0 {
                out.extend_from_slice(&buf[..n as usize]);
                continue;
            }
            assert!(n != 0, "source ended after {} of {want} bytes", out.len());
            assert!(
                std::time::Instant::now() < deadline,
                "timed out after {} of {want} bytes",
                out.len()
            );
            std::thread::sleep(Duration::from_millis(1));
        }
        out
    }

    /// I4 at the pump: what the pump took from its source is either in what
    /// `stop_and_drain` returns or still in the source, in order, wherever
    /// the pump was when it was stopped (reading, lingering, or blocked on a
    /// full pipe while it held a batch).
    #[test]
    fn a_stopped_pump_hands_back_every_byte_it_read() {
        const TOTAL: usize = 512 * 1024;
        let data: Vec<u8> = (0..TOTAL).map(|i| (i % 251) as u8).collect();
        let mut held_some = false;
        for round in 0..12u64 {
            let (src_r, src_w) = pump_source();
            let input = data.clone();
            let writer = std::thread::spawn(move || pty::write_all(src_w, &input));
            let pump = ReadPump::start_on(src_r, "stop-test", || false).expect("pump");
            std::thread::sleep(Duration::from_millis(round * round));
            let drained = pump.stop_and_drain().concat();
            held_some |= !drained.is_empty() && drained.len() < TOTAL;
            let rest = read_exactly(src_r, TOTAL - drained.len());
            writer.join().expect("writer").expect("write source");
            close_fds(&[src_r, src_w]);
            assert_eq!([drained, rest].concat(), data, "round {round}");
        }
        assert!(held_some, "no round stopped the pump while it held bytes");
    }

    /// I6 at the pump: at the end of its source the pump writes what it holds
    /// and closes the pipe, so the reader reads every byte, then the end.
    #[test]
    fn a_pump_passes_on_the_end_of_its_source_after_the_last_byte() {
        // A source that has ended before the pump starts, smaller than one
        // batch, so the pump meets the end while it holds every byte; and a
        // source that is still written while the pump reads it.
        for (total, ended_first) in [(20_000, true), (300 * 1024 + 7, false)] {
            pump_to_the_end(total, ended_first);
        }
    }

    fn pump_to_the_end(total: usize, ended_first: bool) {
        let data: Vec<u8> = (0..total).map(|i| (i % 253) as u8).collect();
        let (src_r, src_w) = pump_source();
        let input = data.clone();
        let write = move || {
            let written = pty::write_all(src_w, &input);
            close_fds(&[src_w]);
            written
        };
        let writer = if ended_first {
            write().expect("write source");
            None
        } else {
            Some(std::thread::spawn(write))
        };
        let pump = ReadPump::start_on(src_r, "eof-test", || true).expect("pump");
        let got = read_exactly(pump.read_fd, total);
        if let Some(writer) = writer {
            writer.join().expect("writer").expect("write source");
        }
        let mut probe = [0u8; 1];
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        loop {
            // Safety: one-byte read from the pump's nonblocking read end.
            let n = unsafe { libc::read(pump.read_fd, probe.as_mut_ptr() as *mut _, 1) };
            assert!(n <= 0, "the pump wrote past the end of its source");
            if n == 0 {
                break;
            }
            assert!(std::time::Instant::now() < deadline, "pump never ended");
            std::thread::sleep(Duration::from_millis(1));
        }
        assert!(pump.stop_and_drain().is_empty());
        close_fds(&[src_r]);
        assert_eq!(got, data);
    }

    /// A handoff `exec` must not pass the reader's pipes to the new image,
    /// and no child may inherit them.
    #[test]
    fn the_reader_pipes_are_close_on_exec() {
        let wake = ReaderWake::new().expect("wake pipe");
        assert!(is_close_on_exec(wake.read_fd));
        assert!(is_close_on_exec(wake.write_fd));
        let (src_r, src_w) = pump_source();
        let pump = ReadPump::start_on(src_r, "cloexec-test", || false).expect("pump");
        assert!(is_close_on_exec(pump.read_fd));
        assert!(is_close_on_exec(pump.stop_w));
        assert!(pump.stop_and_drain().is_empty());
        close_fds(&[src_r, src_w]);
    }

    /// I1: a chunk reaches subscribers only after the screen holds it.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_subscriber_never_sees_a_chunk_the_screen_lacks() {
        const TOTAL: u64 = 1024 * 1024;
        let surface = raw_cat("feed-before-broadcast");
        let _hang_up = HangUpOnDrop(surface.clone());
        let mut receiver = surface.subscribe();
        tokio::time::sleep(Duration::from_millis(100)).await;
        let writer = surface.clone();
        let input: Vec<u8> = (0..TOTAL).map(|i| b'a' + (i % 26) as u8).collect();
        tokio::task::spawn_blocking(move || flood(&writer, &input))
            .await
            .expect("writer task")
            .expect("write");
        let (mut checked, mut end) = (0, 0);
        while end < TOTAL {
            match tokio::time::timeout(Duration::from_secs(10), receiver.recv()).await {
                Ok(Ok(chunk)) => {
                    end = chunk.seq + chunk.bytes.len() as u64;
                    let (_, fed_through) = surface.screen_snapshot().expect("snapshot");
                    assert!(
                        fed_through >= end,
                        "chunk ending at {end} broadcast before the screen held it ({fed_through})"
                    );
                    checked += 1;
                }
                // Missing chunks do not matter here; the order of the rest does.
                Ok(Err(broadcast::error::RecvError::Lagged(_))) => {}
                other => panic!("after byte {end}: {other:?}"),
            }
        }
        assert!(checked > 0);
    }

    /// I3: the answers to queries go to the child in the order of the
    /// queries, also when output the pump hands over in several pieces lies
    /// between them.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn query_answers_follow_the_order_of_the_queries() {
        let out = std::env::temp_dir().join(format!(
            "tm-query-order-{}-{}",
            std::process::id(),
            unix_now_ms()
        ));
        let script = format!(
            "stty raw -echo; \
             head -c 40000 /dev/zero | tr '\\0' x; printf '\\033[c'; \
             head -c 40000 /dev/zero | tr '\\0' y; printf '\\033[5n'; \
             head -c 40000 /dev/zero | tr '\\0' z; printf '\\033[>c'; \
             head -c 21 > '{}'; sleep 5",
            out.display()
        );
        let surface = PtySurface::spawn(
            surface_id_from_name("query-order"),
            "query-order".into(),
            "/bin/sh",
            &["-c", &script],
            80,
            24,
            None,
        )
        .expect("spawn");
        handoff_wait("the child's copy of the answers", || {
            std::fs::metadata(&out).is_ok_and(|meta| meta.len() == 21)
        })
        .await;
        let answers = std::fs::read(&out).expect("answers");
        let _ = std::fs::remove_file(&out);
        surface.hangup();
        assert_eq!(answers, b"\x1b[?1;2c\x1b[0n\x1b[>1;95;0c");
    }

    /// I4 and I5 on a live surface: a park mid-flood stops the reader only
    /// after it has broadcast every byte it counted, and across parks no
    /// byte is lost, doubled or reordered.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn parks_in_a_flood_keep_every_byte_and_broadcast_it_first() {
        const TOTAL: usize = 4 * 1024 * 1024;
        const PARKS: usize = 8;
        let surface = raw_cat("park-in-flood");
        let _hang_up = HangUpOnDrop(surface.clone());
        let mut receiver = surface.subscribe();
        tokio::time::sleep(Duration::from_millis(100)).await;
        let input: Vec<u8> = (0..TOTAL).map(|i| b'a' + (i % 23) as u8).collect();
        let writer = surface.clone();
        let sent = input.clone();
        let writing = tokio::task::spawn_blocking(move || flood(&writer, &sent));
        let mut got = Vec::with_capacity(TOTAL);
        let take = |chunk: PtyChunk, got: &mut Vec<u8>| {
            assert_eq!(chunk.seq, got.len() as u64, "a gap or an overlap");
            got.extend_from_slice(&chunk.bytes);
        };
        let mut parks = 0;
        while got.len() < TOTAL {
            let chunk = match tokio::time::timeout(Duration::from_secs(10), receiver.recv()).await {
                Ok(Ok(chunk)) => chunk,
                other => panic!("after {} bytes: {other:?}", got.len()),
            };
            take(chunk, &mut got);
            if parks < PARKS && got.len() > (parks + 1) * TOTAL / (PARKS + 2) {
                assert!(surface.park_reader().await, "the reader parks");
                let parked_at = surface.current_byte_seq();
                loop {
                    match receiver.try_recv() {
                        Ok(chunk) => take(chunk, &mut got),
                        Err(broadcast::error::TryRecvError::Empty) => break,
                        Err(e) => panic!("after {} bytes: {e:?}", got.len()),
                    }
                }
                assert_eq!(
                    got.len() as u64,
                    parked_at,
                    "a parked reader has broadcast every byte it counted"
                );
                surface.resume_reader();
                parks += 1;
            }
        }
        writing.await.expect("writer task").expect("write");
        assert_eq!(parks, PARKS);
        assert!(got == input, "the bytes differ from what the child wrote");
    }

    /// I5 and I6: at the end of file the last bytes, also those the pump
    /// still held, are in the ring before the surface reports its output
    /// finished, and the surface then dies.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn the_end_of_file_delivers_every_byte_then_ends_the_surface() {
        let surface = PtySurface::spawn(
            surface_id_from_name("pump-eof"),
            "pump-eof".into(),
            "/bin/sh",
            &["-c", "head -c 300000 /dev/zero | tr '\\0' x; printf END"],
            80,
            24,
            None,
        )
        .expect("spawn");
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        assert!(surface.output_finished_by(deadline).await);
        let mut expected = vec![b'x'; 300_000];
        expected.extend_from_slice(b"END");
        assert!(ring_bytes(&surface) == expected, "the ring misses bytes");
        handoff_wait("the surface's end", || !surface.is_live()).await;
    }

    /// A reader thread lets go of its surface when the runtime that started
    /// it shuts down, as a cancelled reader task did. Without this, every
    /// test runtime left a reader with its PTY and pipes open, and the test
    /// process ran out of fds on Linux.
    #[test]
    fn a_reader_stops_when_its_runtime_shuts_down() {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .build()
            .expect("runtime");
        let surface = runtime.block_on(async { raw_cat("reader-runtime-end") });
        let weak = Arc::downgrade(&surface);
        drop(surface);
        assert!(weak.upgrade().is_some(), "the reader holds its surface");
        drop(runtime);
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while weak.upgrade().is_some() {
            assert!(
                std::time::Instant::now() < deadline,
                "the reader let go of its surface after the runtime ended"
            );
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    /// I7: with nobody subscribed the reader reads on, and a later
    /// subscriber gets the output from where the surface is.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_reader_with_no_subscriber_reads_on() {
        const TOTAL: u64 = 1024 * 1024;
        let surface = raw_cat("no-subscriber");
        let _hang_up = HangUpOnDrop(surface.clone());
        tokio::time::sleep(Duration::from_millis(100)).await;
        let writer = surface.clone();
        tokio::task::spawn_blocking(move || flood(&writer, &vec![b'q'; TOTAL as usize]))
            .await
            .expect("writer task")
            .expect("write");
        handoff_wait("the whole flood", || surface.current_byte_seq() == TOTAL).await;
        let mut receiver = surface.subscribe();
        surface.write_all(b"after").expect("write");
        // The tail of the flood can still wait in the broadcast batch, and
        // the new bytes can join it.
        let mut tail = Vec::new();
        let mut end = 0;
        while end < TOTAL + 5 {
            let chunk = tokio::time::timeout(Duration::from_secs(5), receiver.recv())
                .await
                .expect("a chunk in time")
                .expect("a chunk");
            end = chunk.seq + chunk.bytes.len() as u64;
            tail.extend_from_slice(&chunk.bytes);
        }
        assert_eq!(end, TOTAL + 5);
        assert!(tail.ends_with(b"after"));
    }

    fn ensure_spec() -> SurfaceSpec {
        SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: EnsureRestartPolicy::OnDaemonRestart,
            kind: SurfaceKind::Pty,
            agent_cli: String::new(),
        }
    }

    fn alternate_ensure_spec() -> SurfaceSpec {
        SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/sh".into(),
            args: vec!["-c".into(), "exec cat".into()],
            restart_policy: EnsureRestartPolicy::OnDaemonRestart,
            kind: SurfaceKind::Pty,
            agent_cli: String::new(),
        }
    }

    /// An agent-kind ensure spec running `/bin/sh -c <script>` as the
    /// stand-in for a bridge: the daemon owns executable+args verbatim, so
    /// a shell that prints NDJSON-shaped lines exercises exactly the same
    /// spawn/reader path a real `tm-agent-bridge` would.
    /// Every agent surface opens with the launcher's environment event —
    /// one NDJSON line — before the child's own output. Tests that assert on
    /// that output have to step past it, and checking the shape here keeps
    /// them honest about what they are stepping past. Only the envelope is
    /// asserted: the contents are host specific (which shell, which keys are
    /// present), so pinning them would fail on someone else's machine.
    fn assert_environment_preamble(chunk: &PtyChunk) {
        let text = String::from_utf8_lossy(&chunk.bytes);
        let event: serde_json::Value = serde_json::from_str(text.trim_end())
            .unwrap_or_else(|e| panic!("agent preamble must be one NDJSON line: {e}: {text:?}"));
        // The same predicate the relay and the bridge transport use, so the
        // shape has one owner rather than a hand-rolled copy per test.
        assert!(
            tm_agent_bridge::location::is_environment_diagnostic(&event),
            "agent preamble must be the environment diagnostic: {event}"
        );
    }

    async fn recv_environment_preamble(
        rx: &mut tokio::sync::broadcast::Receiver<PtyChunk>,
    ) -> PtyChunk {
        let chunk = tokio::time::timeout(std::time::Duration::from_secs(10), rx.recv())
            .await
            .expect("environment preamble within timeout")
            .expect("agent broadcast open");
        assert_environment_preamble(&chunk);
        chunk
    }

    fn agent_ensure_spec(script: &str) -> SurfaceSpec {
        SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/sh".into(),
            args: vec!["-c".into(), script.into()],
            restart_policy: EnsureRestartPolicy::OnDaemonRestart,
            kind: SurfaceKind::Agent,
            agent_cli: "codex".into(),
        }
    }

    fn run_agent_launch_script(
        home: &std::path::Path,
        requested_env: &[(String, String)],
        identity_env: &[(String, String)],
    ) -> std::process::Output {
        let (script, saved_env) = agent_launch_script(
            "/bin/bash",
            "/usr/bin/env",
            &[],
            requested_env,
            identity_env,
            "testnonce",
        )
        .expect("valid launch environment");
        let mut command = std::process::Command::new("/bin/sh");
        command.args(["-c", &agent_shell_wrapper("/bin/bash", script)]);
        configure_agent_command_environment(&mut command, "/bin/bash", saved_env);
        command
            .env("HOME", home)
            .output()
            .expect("login wrapper runs")
    }

    #[test]
    fn peer_agent_loads_profiles_then_requested_env_then_internal_identity() {
        let home = tempfile::tempdir().expect("temp home");
        std::fs::write(
            home.path().join(".bash_profile"),
            "export LOGIN_ONLY=login\nexport ORDER=login\nprintf 'login-noise\\n'\nprintf 'login-secret\\n' >&2\n",
        )
        .unwrap();
        std::fs::write(
            home.path().join(".profile"),
            "export PROFILE_ONLY=profile\nexport ORDER=profile\n",
        )
        .unwrap();
        let agent_env = home.path().join(".config/term-mesh/agent-env");
        std::fs::create_dir_all(agent_env.parent().unwrap()).unwrap();
        std::fs::write(
            agent_env,
            "AGENT_ONLY=agent\nORDER=agent\nTERMMESH_SURFACE_ID=from-file\n",
        )
        .unwrap();

        let output = run_agent_launch_script(
            home.path(),
            &[
                ("REQUESTED_ONLY".into(), "requested".into()),
                ("ORDER".into(), "requested".into()),
                ("PATH".into(), "/forged".into()),
                ("TERMMESH_SURFACE_ID".into(), "forged".into()),
            ],
            &[("TERMMESH_SURFACE_ID".into(), "internal".into())],
        );
        assert!(output.status.success(), "{:?}", output.status);
        let stdout = String::from_utf8(output.stdout).unwrap();
        let values: BTreeMap<&str, &str> = stdout
            .lines()
            .filter_map(|line| line.split_once('='))
            .collect();
        assert_eq!(values.get("LOGIN_ONLY"), Some(&"login"));
        assert_eq!(values.get("PROFILE_ONLY"), Some(&"profile"));
        assert_eq!(values.get("AGENT_ONLY"), Some(&"agent"));
        assert_eq!(values.get("REQUESTED_ONLY"), Some(&"requested"));
        assert_eq!(values.get("ORDER"), Some(&"requested"));
        assert_eq!(values.get("TERMMESH_SURFACE_ID"), Some(&"internal"));
        // PATH is additive, and additive at the end: a configured directory is
        // reachable but cannot answer ahead of the baseline. Neither replacing
        // the baseline nor preceding it is allowed — the first would strand
        // the CLIs term-mesh installs, the second would let a host setting
        // shadow them with a same-named file.
        assert_ne!(values.get("PATH"), Some(&"/forged"));
        assert!(
            values.get("PATH").is_some_and(
                |path| path.starts_with(home.path().join(".local/bin").to_str().unwrap())
            )
        );
        assert!(values
            .get("PATH")
            .is_some_and(|path| path.ends_with(":/forged")));
        assert!(!stdout.contains("login-noise"));
        assert!(!String::from_utf8_lossy(&output.stderr).contains("login-secret"));
    }

    #[test]
    fn peer_agent_reports_only_environment_key_presence() {
        let home = tempfile::tempdir().expect("temp home");
        std::fs::write(home.path().join(".bash_profile"), "").unwrap();
        let secret = "do-not-print-this-value";
        let output = run_agent_launch_script(
            home.path(),
            &[("AI_MESH_API_KEY".into(), secret.into())],
            &[],
        );
        assert!(output.status.success(), "{:?}", output.status);
        let stdout = String::from_utf8(output.stdout).unwrap();
        let first = stdout.lines().next().expect("environment event");
        let event: serde_json::Value = serde_json::from_str(first).expect("safe NDJSON");
        assert_eq!(event["subtype"], "environment");
        assert_eq!(event["interactive"], false);
        assert_eq!(
            event["present_keys"],
            serde_json::json!(["AI_MESH_API_KEY"])
        );
        assert!(!first.contains(secret));
    }

    #[test]
    fn peer_agent_profile_failure_is_value_free_and_actionable() {
        let home = tempfile::tempdir().expect("temp home");
        std::fs::write(home.path().join(".bash_profile"), "").unwrap();
        std::fs::write(
            home.path().join(".profile"),
            "printf 'TOP_SECRET_VALUE\\n'\nprintf 'TOP_SECRET_ERROR\\n' >&2\nfalse\n",
        )
        .unwrap();

        let output = run_agent_launch_script(home.path(), &[], &[]);
        assert_eq!(
            output.status.code(),
            Some(tm_agent_bridge::location::PROFILE_LOAD_EXIT)
        );
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(!stdout.contains("TOP_SECRET"));
        assert!(!String::from_utf8_lossy(&output.stderr).contains("TOP_SECRET"));
        let event: serde_json::Value = serde_json::from_str(stdout.trim()).expect("safe NDJSON");
        assert_eq!(event["type"], "result");
        assert_eq!(event["is_error"], true);
        assert_eq!(event["stop_reason"], "environment_failed");
        assert_eq!(event["result"], "remote agent could not load ~/.profile");
    }

    #[test]
    fn peer_agent_requested_values_do_not_leak_into_process_argv() {
        let secret = "api-key-with spaces ' quotes $ dollars";
        let (script, saved_env) = agent_launch_script(
            "/bin/bash",
            "/usr/bin/true",
            &[],
            &[("API_KEY".into(), secret.into())],
            &[("TERMMESH_SURFACE_ID".into(), "internal-id".into())],
            "fixednonce",
        )
        .expect("valid launch environment");
        let wrapper = agent_shell_wrapper("/bin/bash", script);
        assert!(!wrapper.contains(secret));
        assert!(!wrapper.contains("internal-id"));
        assert!(saved_env.iter().any(|(_, value)| value == secret));
        assert!(saved_env.iter().any(|(_, value)| value == "internal-id"));
    }

    #[test]
    fn peer_agent_child_cannot_read_daemon_only_environment() {
        let home = tempfile::tempdir().expect("temp home");
        std::fs::write(home.path().join(".bash_profile"), "").unwrap();
        let (script, saved_env) = agent_launch_script(
            "/bin/bash",
            "/usr/bin/env",
            &[],
            &[],
            &[("TERMMESH_SURFACE_ID".into(), "internal-id".into())],
            "fixednonce",
        )
        .expect("valid launch environment");
        let mut command = std::process::Command::new("/bin/sh");
        command
            .args(["-c", &agent_shell_wrapper("/bin/bash", script)])
            // Model secrets already attached to the daemon's Command
            // environment before the peer-owned spawn is configured.
            .env("DAEMON_ONLY_SECRET", "must-not-cross-boundary")
            .env("TERMMESH_SOCKET", "/private/control.sock")
            .env("SSH_AUTH_SOCK", "/private/agent.sock");
        configure_agent_command_environment(&mut command, "/bin/bash", saved_env);
        command.env("HOME", home.path());
        let output = command.output().expect("sanitized agent launch");
        assert!(output.status.success(), "{:?}", output.status);
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(!stdout.contains("DAEMON_ONLY_SECRET"));
        assert!(!stdout.contains("must-not-cross-boundary"));
        assert!(!stdout.contains("TERMMESH_SOCKET"));
        assert!(!stdout.contains("/private/control.sock"));
        assert!(!stdout.contains("SSH_AUTH_SOCK"));
        assert!(!stdout.contains("/private/agent.sock"));
        assert!(stdout
            .lines()
            .any(|line| line == "TERMMESH_SURFACE_ID=internal-id"));
        assert!(stdout.lines().any(|line| line.starts_with("PATH=")));
        assert!(!stdout
            .lines()
            .any(|line| line.starts_with("TERMMESH_LAUNCH_")));
    }

    #[test]
    fn remote_pane_marker_is_added_only_when_the_daemon_has_none() {
        assert_eq!(
            remote_pane_marker(false),
            Some((
                "SSH_CONNECTION".to_string(),
                REMOTE_PANE_SSH_CONNECTION.to_string()
            ))
        );
        assert_eq!(remote_pane_marker(true), None);
    }

    #[test]
    fn pane_environment_carries_the_marker_only_when_the_daemon_has_none() {
        let has_marker = |env: &[(String, String)]| {
            env.iter().any(|(name, value)| {
                name == "SSH_CONNECTION" && value == REMOTE_PANE_SSH_CONNECTION
            })
        };
        assert!(has_marker(&pane_environment_for(&[0xab], false)));
        assert!(!has_marker(&pane_environment_for(&[0xab], true)));
    }

    #[test]
    fn only_a_shell_the_app_user_opened_is_shown_on_this_machine() {
        let flagged = |key: &str| {
            ensure_spawn_env(key, &[])
                .iter()
                .any(|(name, value)| name == VIEWED_ON_THIS_MACHINE_ENV && value == "1")
        };
        assert!(flagged(&format!(
            "{}abc",
            super::super::layout::USER_SHELL_KEY_PREFIX
        )));
        assert!(!flagged("workspace-runner"));
        assert!(!flagged("project/leader"));
    }

    #[test]
    fn a_pane_shown_on_this_machine_reaches_the_app_not_the_daemon() {
        let names =
            |env: Vec<(String, String)>| env.into_iter().map(|(name, _)| name).collect::<Vec<_>>();
        let socket = "TERMMESH_SOCKET".to_string();
        assert!(!names(pane_environment(&[0xab], true)).contains(&socket));
        assert!(names(pane_environment(&[0xab], false)).contains(&socket));
    }

    #[test]
    fn a_pane_shown_on_this_machine_is_not_marked_remote() {
        let marked =
            |env: &[(String, String)]| env.iter().any(|(name, _)| name == "SSH_CONNECTION");
        assert!(!marked(&pane_environment(&[0xab], true)));
    }

    #[test]
    fn every_pane_tells_codex_to_copy_through_the_terminal() {
        let copies = |env: &[(String, String)]| {
            env.iter()
                .any(|(name, _)| name == "SSH_CONNECTION" || name == CODEX_ATTACHABLE_ENV)
        };
        assert!(copies(&pane_environment(&[0xab], true)));
        assert!(
            copies(&pane_environment(&[0xab], false))
                || std::env::var_os("SSH_CONNECTION").is_some()
        );
    }

    #[tokio::test]
    async fn the_this_machine_flag_stays_out_of_the_shell() {
        let dir = tempfile::tempdir().unwrap();
        let out = dir.path().join("env");
        let script = format!("env | grep -c TERMMESH_VIEWED > {}; sleep 5", out.display());
        let _shell = PtySurface::spawn_with_env(
            vec![0x5a; 16],
            "t".into(),
            "/bin/sh",
            &["-c", &script],
            80,
            24,
            None,
            &[(VIEWED_ON_THIS_MACHINE_ENV.to_string(), "1".to_string())],
        )
        .expect("spawn");
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
        let mut text = String::new();
        while std::time::Instant::now() < deadline && !text.ends_with('\n') {
            text = std::fs::read_to_string(&out).unwrap_or_default();
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(text, "0\n");
    }

    #[test]
    fn an_agent_viewed_on_this_machine_keeps_the_app_socket() {
        let socket = |env: &[(String, String)]| {
            env.iter()
                .find(|(name, _)| name == "TERMMESH_SOCKET")
                .map(|(_, value)| value.clone())
        };
        let requested = vec![
            ("TERMMESH_SOCKET".to_string(), "/tmp/app.sock".to_string()),
            (VIEWED_ON_THIS_MACHINE_ENV.to_string(), "1".to_string()),
        ];
        let (requested, identity) = agent_identity_environment(&[0xab], &requested);
        assert_eq!(socket(&identity), None);
        assert_eq!(socket(&requested).as_deref(), Some("/tmp/app.sock"));
        assert!(!requested
            .iter()
            .any(|(name, _)| name == VIEWED_ON_THIS_MACHINE_ENV));
        assert!(identity.iter().any(|(name, _)| name == "TERMMESH_PANEL_ID"));

        let remote = vec![("TERMMESH_SOCKET".to_string(), "/tmp/app.sock".to_string())];
        let (_, identity) = agent_identity_environment(&[0xab], &remote);
        assert!(socket(&identity).is_some_and(|value| value != "/tmp/app.sock"));
    }

    #[test]
    fn identity_environment_names_the_pane_for_the_session_resolver() {
        let env = identity_environment(&[0xab, 0xcd]);
        let get = |key: &str| {
            env.iter()
                .find(|(name, _)| name == key)
                .map(|(_, value)| value.clone())
        };
        let surface = get("TERMMESH_SURFACE_ID").expect("surface id");
        // `pane_tracker` reads TERMMESH_PANEL_ID and nothing else. Without it
        // this host cannot map a Claude or Codex process to the pane that runs
        // it, so the mobile page offers no Chat for a hand-started CLI.
        assert_eq!(get("TERMMESH_PANEL_ID"), Some(surface.clone()));
        assert_eq!(get("CMUX_SURFACE_ID"), Some(surface));
    }

    #[test]
    fn peer_agent_shell_wrapper_rejects_invalid_env_keys() {
        let error = agent_launch_script(
            "/bin/bash",
            "/usr/bin/true",
            &[],
            &[("BAD; touch /tmp/injected".into(), "value".into())],
            &[],
            "fixednonce",
        )
        .expect_err("invalid key must not reach shell syntax");
        assert_eq!(error.kind(), std::io::ErrorKind::InvalidInput);
        assert!(!error.to_string().contains("BAD;"));
        assert!(!error.to_string().contains("value"));
    }

    fn stop_ensured(manager: &PtyManager, outcome: &EnsureOutcome) {
        manager.remove(&outcome.surface_id);
    }

    /// `/bin/cat` is a lightweight, deterministic long-lived child — same
    /// pattern used by `peer::server`'s `cat_manager()` test helper. We
    /// only need a real `PtySurface` to exercise `modes`/`mode_replay_bytes`;
    /// no PTY I/O is involved in these tests.
    fn cat_surface() -> Arc<PtySurface> {
        PtySurface::spawn(
            surface_id_from_name("mode-replay-test"),
            "cat".into(),
            "/bin/cat",
            &[],
            80,
            24,
            None,
        )
        .expect("spawn /bin/cat")
    }

    /// Winsize arbitration, no-typist half: with several attachers and no
    /// input on record the PTY is sized to the per-axis minimum (tmux
    /// default), and a departing attacher's request is dropped so the
    /// survivors get their grid back. Requester 1 asks for a wide-short grid
    /// and requester 2 for a narrow-tall one, so the min is a mix of both
    /// axes — proving cols and rows arbitrate independently.
    #[tokio::test]
    async fn winsize_arbitrates_min_across_attachers() {
        let surface = cat_surface();
        let size = |s: &PtySurface| {
            (
                s.cols.load(Ordering::Relaxed) as u16,
                s.rows.load(Ordering::Relaxed) as u16,
            )
        };

        surface
            .request_size(1, 120, 30, false, false)
            .expect("first request");
        assert_eq!(size(&surface), (120, 30), "sole attacher gets its size");

        surface
            .request_size(2, 80, 40, false, false)
            .expect("second request");
        assert_eq!(size(&surface), (80, 30), "per-axis min of both requests");

        // The smaller-column attacher leaves → survivor gets its grid back.
        surface.drop_size_request(2);
        assert_eq!(size(&surface), (120, 30), "survivor size restored");

        // Unknown requester is a no-op; last attacher leaving keeps the size.
        surface.drop_size_request(99);
        surface.drop_size_request(1);
        assert_eq!(size(&surface), (120, 30), "last size persists when empty");
    }

    /// Winsize arbitration, typist half: input recency overrides the min.
    /// This is the "small passive viewer pins my working pane at 80×24 and
    /// resizing it does nothing" fix — under min-only rules the working pane
    /// has no counter-move while the watcher stays attached; with recency,
    /// typing IS the counter-move.
    #[tokio::test]
    async fn winsize_follows_the_attacher_typing_last() {
        let surface = cat_surface();
        let size = |s: &PtySurface| {
            (
                s.cols.load(Ordering::Relaxed) as u16,
                s.rows.load(Ordering::Relaxed) as u16,
            )
        };

        surface
            .request_size(1, 120, 30, false, false)
            .expect("first request");
        surface
            .request_size(2, 80, 40, false, false)
            .expect("second request");
        assert_eq!(size(&surface), (80, 30), "nobody typed yet → min");

        surface.note_input(1);
        assert_eq!(size(&surface), (120, 30), "typist's own size wins the min");

        surface.note_input(2);
        assert_eq!(size(&surface), (80, 40), "latest typist takes over");

        // A silent third viewer attaching smaller cannot steal the grid…
        surface
            .request_size(3, 60, 20, false, false)
            .expect("third request");
        assert_eq!(size(&surface), (80, 40), "watcher can't shrink the typist");

        // …and the ruling typist leaving falls back to the previous one,
        // not to the watcher's min.
        surface.drop_size_request(2);
        assert_eq!(size(&surface), (120, 30), "earlier typist inherits rule");

        // A typist updating its request keeps ruling at the new size.
        surface
            .request_size(1, 100, 50, false, false)
            .expect("typist resize");
        assert_eq!(size(&surface), (100, 50), "ruling typist may resize freely");

        // Every typist gone → min across the survivors again.
        surface.drop_size_request(1);
        assert_eq!(size(&surface), (60, 20), "no typist left → back to min");
    }

    #[tokio::test]
    async fn the_arbitration_is_described_only_when_the_size_would_change() {
        let surface = cat_surface();
        surface
            .request_size(1, 120, 30, false, false)
            .expect("first request");
        let pty = surface.pty_io().expect("a PTY surface");

        let arbiter = pty.size_requests.lock().unwrap();
        assert_eq!(
            surface.arbitrated(&arbiter),
            (Some((120, 30)), None),
            "the PTY already has the arbitrated size"
        );
        drop(arbiter);

        let mut arbiter = pty.size_requests.lock().unwrap();
        arbiter.requests.insert(2, (80, 24));
        assert_eq!(
            surface.arbitrated(&arbiter),
            (
                Some((80, 24)),
                Some("minimum [1:120x30 2:80x24]".to_string())
            )
        );
    }

    #[tokio::test]
    async fn focused_resize_claims_authority_without_background_stealing_it() {
        let surface = cat_surface();
        let size = |s: &PtySurface| {
            (
                s.cols.load(Ordering::Relaxed) as u16,
                s.rows.load(Ordering::Relaxed) as u16,
            )
        };

        surface
            .request_size(1, 120, 30, false, false)
            .expect("first request");
        surface
            .request_size(2, 80, 24, false, false)
            .expect("second request");
        surface.note_input(1);
        assert_eq!(size(&surface), (120, 30), "typist initially owns the grid");

        surface
            .request_size(2, 100, 40, false, false)
            .expect("background resize");
        assert_eq!(size(&surface), (120, 30), "background resize cannot steal");

        surface
            .request_size(2, 100, 40, true, false)
            .expect("focused resize");
        assert_eq!(size(&surface), (100, 40), "focused resize takes authority");

        surface
            .request_size(1, 140, 50, false, false)
            .expect("old owner background resize");
        assert_eq!(size(&surface), (100, 40), "new owner remains authoritative");
    }

    #[tokio::test]
    async fn smallest_grid_preference_overrides_the_latest_typist_while_attached() {
        let surface = cat_surface();
        let size = |s: &PtySurface| {
            (
                s.cols.load(Ordering::Relaxed) as u16,
                s.rows.load(Ordering::Relaxed) as u16,
            )
        };

        surface.request_size(1, 120, 40, false, false).unwrap();
        surface.request_size(2, 80, 24, false, false).unwrap();
        surface.note_input(1);
        assert_eq!(size(&surface), (120, 40), "latest typist rules by default");

        surface.request_size(2, 80, 24, false, true).unwrap();
        assert_eq!(
            size(&surface),
            (80, 24),
            "a same-size resend that only turns the preference on re-arbitrates"
        );

        surface.note_input(1);
        surface.request_size(1, 120, 40, true, false).unwrap();
        assert_eq!(
            size(&surface),
            (80, 24),
            "typing and focus cannot leave the min"
        );

        surface.request_size(2, 80, 24, false, false).unwrap();
        assert_eq!(
            size(&surface),
            (120, 40),
            "turning it off restores the typist"
        );

        surface.request_size(2, 80, 24, false, true).unwrap();
        assert_eq!(size(&surface), (80, 24));
        surface.drop_size_request(2);
        assert_eq!(
            size(&surface),
            (120, 40),
            "the preference leaves with its attacher"
        );
    }

    #[tokio::test]
    async fn smallest_grid_preference_takes_the_per_axis_min() {
        let surface = cat_surface();
        let size = |s: &PtySurface| {
            (
                s.cols.load(Ordering::Relaxed) as u16,
                s.rows.load(Ordering::Relaxed) as u16,
            )
        };
        surface.request_size(1, 80, 50, true, false).unwrap();
        surface.request_size(2, 120, 30, false, true).unwrap();
        assert_eq!(size(&surface), (80, 30));
    }

    #[tokio::test]
    async fn mode_replay_bytes_serializes_ascending() {
        let surface = cat_surface();
        {
            // Insert out of numeric order to prove BTreeSet ordering,
            // not insertion order, drives the serialized sequence.
            let mut modes = surface.pty_io().expect("pty surface").modes.lock().unwrap();
            modes.insert(1006);
            modes.insert(1002);
        }
        assert_eq!(
            surface.mode_replay_bytes(),
            b"\x1B[?1002h\x1B[?1006h".to_vec()
        );
    }

    /// R1 (peer-relay-bulk-loss): `PtySurface::replay_snapshot_from` is a
    /// thin lock-and-delegate wrapper over `ReplayBuffer::snapshot_from`
    /// (exhaustively tested above at the `ReplayBuffer` level) — this
    /// closes the gap by exercising the public surface entry point a
    /// real `AttachSurface` resume path actually calls, on a real
    /// `PtySurface` (same pattern as the `modes` tests above: reach past
    /// the PTY and manipulate the private `replay` buffer directly, since
    /// no PTY I/O is needed to prove the cut behavior).
    #[tokio::test]
    async fn replay_snapshot_from_on_a_real_surface_cuts_at_the_resume_point() {
        let surface = cat_surface();
        {
            let mut replay = surface.replay.lock().unwrap();
            replay.push(PtyChunk {
                seq: 0,
                bytes: b"hello ".to_vec(),
            });
            replay.push(PtyChunk {
                seq: 6,
                bytes: b"world".to_vec(),
            });
        }

        // from_seq == 0 (no resume) still returns everything.
        assert_eq!(surface.replay_snapshot().len(), 2);
        assert_eq!(
            surface.replay_snapshot_from(0),
            ResumeReplay::Exact(surface.replay_snapshot())
        );

        // A resume point inside the buffered range replays only what the
        // client hasn't already seen.
        assert_eq!(
            surface.replay_snapshot_from(6),
            ResumeReplay::Exact(vec![PtyChunk {
                seq: 6,
                bytes: b"world".to_vec(),
            }])
        );

        // Mid-chunk resume trims the straddling chunk instead of resending
        // whole chunks the client is already partway through.
        assert_eq!(
            surface.replay_snapshot_from(8),
            ResumeReplay::Exact(vec![PtyChunk {
                seq: 8,
                bytes: b"rld".to_vec(),
            }])
        );

        // Fully caught up: nothing left to replay.
        assert_eq!(
            surface.replay_snapshot_from(11),
            ResumeReplay::Exact(Vec::new())
        );
    }

    /// `current_byte_seq()` is what `AttachResult.initial_seq` falls back to
    /// when the replay ring is empty (fresh surface, nothing buffered yet)
    /// — it must track real PTY output as it happens, not just report the
    /// zero it starts at.
    #[tokio::test]
    async fn a_resume_past_an_empty_ring_is_not_an_exact_continuation() {
        let surface = cat_surface();
        assert_eq!(surface.current_byte_seq(), 0);
        assert_eq!(
            surface.replay_snapshot_from(u64::MAX),
            ResumeReplay::Unavailable,
            "an empty ring must not pin initial_seq to a position the surface never reached"
        );
        assert_eq!(
            surface.replay_snapshot_from(0),
            ResumeReplay::Exact(Vec::new())
        );
    }

    #[tokio::test]
    async fn current_byte_seq_reflects_live_pty_output() {
        let surface = cat_surface();
        assert_eq!(
            surface.current_byte_seq(),
            0,
            "fresh surface has produced nothing yet"
        );

        surface
            .write_all(b"ping\n")
            .expect("write to /bin/cat's pty");

        // /bin/cat under a PTY echoes the write back on its output side;
        // wait for the reader task to observe it and advance byte_seq.
        let advanced = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            loop {
                if surface.current_byte_seq() > 0 {
                    break;
                }
                tokio::task::yield_now().await;
            }
        })
        .await;
        assert!(
            advanced.is_ok(),
            "byte_seq must advance once cat echoes the write"
        );
    }

    #[tokio::test]
    async fn mode_replay_bytes_empty_after_reset() {
        let surface = cat_surface();
        {
            let mut modes = surface.pty_io().expect("pty surface").modes.lock().unwrap();
            modes.insert(1000);
            modes.remove(&1000);
        }
        assert!(surface.mode_replay_bytes().is_empty());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_exit_detection_and_hangup_have_single_owners() {
        let surface = cat_surface();
        let barrier = Arc::new(std::sync::Barrier::new(16));
        let mut tasks = Vec::new();
        for index in 0..16 {
            let surface = surface.clone();
            let barrier = barrier.clone();
            tasks.push(tokio::task::spawn_blocking(move || {
                barrier.wait();
                if index % 2 == 0 {
                    surface.hangup();
                } else {
                    let _ = surface.child_has_exited();
                }
            }));
        }
        for task in tasks {
            task.await.expect("lifecycle join");
        }

        let reaped = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            loop {
                if surface.child_has_exited() {
                    break;
                }
                tokio::task::yield_now().await;
            }
        })
        .await;
        assert!(
            reaped.is_ok(),
            "signaled child was not observed/reaped before timeout"
        );
        assert_eq!(surface.signal_owners.load(Ordering::Relaxed), 1);
        assert_eq!(surface.reap_owners.load(Ordering::Relaxed), 1);
        assert_eq!(surface.child.lock().unwrap().state, ChildState::Reaped);
        surface.hangup();
        assert_eq!(surface.signal_owners.load(Ordering::Relaxed), 1);
    }

    /// Regression for the jwserver69 relay outage. `ListSurfaces` and
    /// `ListWorkspaces` both call `is_live`, which reaches
    /// `child_has_exited`. When that call observed a reaped child it invoked
    /// `mark_dead` while still holding `child`; `mark_dead` locks `child` to
    /// log the receipt, so one dead pane permanently parked a Tokio worker.
    /// Concurrent sidebar probes eventually parked every worker, including
    /// the peer accept loop and signal handler.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn observing_an_already_reaped_child_does_not_relock_lifecycle_mutex() {
        let surface = cat_surface();
        surface.shutdown_forcibly();
        assert_eq!(surface.child.lock().unwrap().state, ChildState::Reaped);

        tokio::time::timeout(std::time::Duration::from_secs(1), async {
            assert!(surface.child_has_exited());
        })
        .await
        .expect("exit observation must not deadlock while marking the surface dead");
        assert!(surface.dead.load(Ordering::Acquire));
    }

    /// `Abandoned` is terminal. It is reached when a SIGKILLed child cannot be
    /// reaped inside the teardown window, and the pid was therefore never
    /// waited on — so from that point nothing may signal it again (it can be
    /// recycled), nothing may block on it again, and the surface must read as
    /// dead. Before the bounded reap existed there was no such state: the
    /// teardown simply blocked in `waitpid` forever, hanging every caller of
    /// `remove()` — pane close and workspace delete included.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_abandoned_child_is_terminal_and_never_signalled_again() {
        let surface = PtySurface::spawn(
            surface_id_from_name("abandoned-contract"),
            "cat".into(),
            "/bin/cat",
            &[],
            80,
            24,
            None,
        )
        .expect("spawn /bin/cat");

        // Reap it for real first, so the live child does not outlive the test,
        // then drive the state to Abandoned as an unreapable child would.
        surface.shutdown_forcibly();
        let signals_before = surface.signal_owners.load(Ordering::Relaxed);
        let reaps_before = surface.reap_owners.load(Ordering::Relaxed);
        surface.child.lock().unwrap().state = ChildState::Abandoned;

        // Reads as gone...
        assert!(
            surface.child_has_exited(),
            "an abandoned child must read as exited"
        );
        assert!(!surface.is_live(), "an abandoned surface must not be live");

        // ...and every lifecycle call is now a no-op: no new signal, no new
        // wait, and — the point of the fix — it RETURNS.
        surface.hangup();
        surface.shutdown_forcibly();
        assert_eq!(
            surface.signal_owners.load(Ordering::Relaxed),
            signals_before,
            "an abandoned pid must never be signalled again"
        );
        assert_eq!(
            surface.reap_owners.load(Ordering::Relaxed),
            reaps_before,
            "an abandoned pid must never be waited on again"
        );
        assert_eq!(
            surface.child.lock().unwrap().state,
            ChildState::Abandoned,
            "Abandoned is terminal"
        );
    }

    /// A destructive terminate must leave no live process, even when the
    /// child ignores SIGHUP. `hangup()` alone reaped only children that
    /// honored SIGHUP (the reader hit EOF and unwound the Arc/Drop chain); a
    /// child that traps HUP — the shape a macOS forkpty session leader takes
    /// — kept the reader blocked and the surface Arc alive forever, so the
    /// runner reported TERMINATED while the process leaked as an orphan.
    /// `shutdown_forcibly` escalates to SIGKILL, so here a HUP-ignoring child
    /// is gone and reaped before the call returns.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn shutdown_forcibly_kills_a_sighup_ignoring_child() {
        let surface = PtySurface::spawn(
            surface_id_from_name("force-kill-hup-ignorer"),
            "hup-ignorer".into(),
            "/bin/sh",
            &["-c", "trap '' HUP; read _line"],
            80,
            24,
            None,
        )
        .expect("spawn /bin/sh HUP-ignorer");

        let pid = surface.pid();
        assert!(pid > 0, "spawned child must have a real pid");
        // The child is alive and signalable before we terminate it.
        assert_eq!(
            unsafe { libc::kill(pid, 0) },
            0,
            "child should be alive pre-terminate"
        );

        // Blocking teardown off the async workers, mirroring how the runner's
        // sync terminate path reaches this.
        let s = surface.clone();
        tokio::task::spawn_blocking(move || s.shutdown_forcibly())
            .await
            .expect("shutdown_forcibly join");

        // The child was force-killed and reaped exactly once.
        assert_eq!(surface.child.lock().unwrap().state, ChildState::Reaped);
        assert_eq!(surface.reap_owners.load(Ordering::Relaxed), 1);
        // Its pid is gone: `kill(pid, 0)` now fails with ESRCH. The number is
        // not recycled in the microseconds between reap and this check.
        assert_eq!(
            unsafe { libc::kill(pid, 0) },
            -1,
            "terminated child must no longer be signalable"
        );
        assert_eq!(
            std::io::Error::last_os_error().raw_os_error(),
            Some(libc::ESRCH),
            "terminated child pid must be gone (ESRCH)"
        );

        // Idempotent: a second forced shutdown on the reaped surface is a
        // no-op (no re-signal of a now-recycled pid, no second reap).
        let s2 = surface.clone();
        tokio::task::spawn_blocking(move || s2.shutdown_forcibly())
            .await
            .expect("second shutdown_forcibly join");
        assert_eq!(surface.reap_owners.load(Ordering::Relaxed), 1);
    }

    /// F6 regression: asserting a hardcoded "/bin/bash" result meant this
    /// test failed on exactly the minimal/musl environments (no bash)
    /// docs/peer-linux-host.md targets, where resolve_login_shell falling
    /// through to /bin/sh is the CORRECT behavior, not a bug. Assert the
    /// property instead: never the blocker itself, and always one of the
    /// two real fallback candidates.
    #[test]
    fn login_shell_falls_back_past_blockers() {
        // No passwd candidate: pure env → bash → sh chain (systemd/no-SHELL).
        let assert_falls_back = |candidate: Option<&str>| {
            let result = resolve_login_shell(candidate, None);
            assert_ne!(
                Some(result.as_str()),
                candidate,
                "must not echo back a blocked candidate"
            );
            assert!(
                matches!(result.as_str(), "/bin/bash" | "/bin/sh"),
                "fallback must be /bin/bash or /bin/sh, got {result:?}"
            );
        };
        // Deliberate login blockers (F: systemd service accounts).
        assert_falls_back(Some("/bin/false"));
        assert_falls_back(Some("/usr/sbin/nologin"));
        // Nonexistent / relative / empty candidates.
        assert_falls_back(Some("/no/such/shell"));
        assert_falls_back(Some("zsh"));
        assert_falls_back(Some(""));
        // No candidate at all (SHELL unset under systemd).
        assert_falls_back(None);
        // A usable candidate wins as-is — the one case with an exact
        // expected value, since /bin/sh is universally present.
        assert_eq!(resolve_login_shell(Some("/bin/sh"), None), "/bin/sh");
    }

    #[test]
    fn login_shell_uses_passwd_when_env_absent_or_blocked() {
        // /bin/sh is the one shell universally present in CI/minimal hosts,
        // so use it as the stand-in for "the account's chsh-ed login shell".
        let passwd = Some("/bin/sh");
        // SHELL unset (systemd/non-login SSH) → fall through to passwd shell
        // instead of bash. This is the exact bug this fallback fixes.
        assert_eq!(resolve_login_shell(None, passwd), "/bin/sh");
        // SHELL is a login blocker (service account) → passwd shell still wins.
        assert_eq!(
            resolve_login_shell(Some("/usr/sbin/nologin"), passwd),
            "/bin/sh"
        );
        // A usable $SHELL still takes precedence over passwd.
        assert_eq!(
            resolve_login_shell(Some("/bin/sh"), Some("/no/such/shell")),
            "/bin/sh"
        );
        // A blocked/nonexistent passwd shell is skipped like any other → bash|sh.
        let both_bad = resolve_login_shell(None, Some("/usr/sbin/nologin"));
        assert!(
            matches!(both_bad.as_str(), "/bin/bash" | "/bin/sh"),
            "got {both_bad:?}"
        );
    }

    #[cfg(unix)]
    #[test]
    fn agent_login_shell_prefers_the_account_over_systemd_shell() {
        use std::os::unix::fs::PermissionsExt;

        let home = tempfile::tempdir().expect("temporary shell directory");
        let account_shell = home.path().join("zsh");
        std::fs::write(&account_shell, "#!/bin/sh\nexit 0\n").expect("write mock zsh");
        let mut permissions = std::fs::metadata(&account_shell)
            .expect("mock zsh metadata")
            .permissions();
        permissions.set_mode(0o755);
        std::fs::set_permissions(&account_shell, permissions).expect("make mock zsh executable");

        let selected = resolve_agent_login_shell(Some("/bin/sh"), account_shell.to_str());
        assert_eq!(selected, account_shell.to_string_lossy());
    }

    // --- Container-only end-to-end checks (see scripts/zsh-login-shell-test/) ---
    //
    // These exercise the REAL `getpwuid_r` path, so they only pass on a host
    // whose account is `chsh`-ed to a known shell. They are `#[ignore]`d so
    // ordinary `cargo test` skips them; the zsh container harness runs them
    // with `--ignored` and `EXPECT_PASSWD_SHELL` pointing at the account shell.

    /// The passwd fallback returns the account's actual `/etc/passwd` login
    /// shell. Set `EXPECT_PASSWD_SHELL` to that path (e.g. `/usr/bin/zsh`).
    #[test]
    #[ignore = "requires a host/container with a known passwd login shell"]
    fn passwd_shell_reads_account_login_shell() {
        let expect = std::env::var("EXPECT_PASSWD_SHELL")
            .expect("set EXPECT_PASSWD_SHELL to the account's /etc/passwd login shell");
        assert_eq!(
            passwd_login_shell().as_deref(),
            Some(expect.as_str()),
            "getpwuid_r should report the account's chsh-ed login shell"
        );
    }

    /// With `$SHELL` removed (the systemd / non-login-SSH case), the pane
    /// login command must resolve to the passwd shell — not silently fall to
    /// bash/sh. Run under `env -u SHELL` with `EXPECT_PASSWD_SHELL` set.
    #[test]
    #[ignore = "requires SHELL unset + a passwd login shell; run in the zsh container"]
    fn login_shell_cmd_uses_passwd_when_shell_env_absent() {
        let expect = std::env::var("EXPECT_PASSWD_SHELL")
            .expect("set EXPECT_PASSWD_SHELL to the account's /etc/passwd login shell");
        assert!(
            std::env::var_os("SHELL").is_none(),
            "run this test with `env -u SHELL` so getpwuid_r is the only source"
        );
        assert_eq!(login_shell_cmd(), format!("exec {expect} -l"));
    }

    #[test]
    fn surface_spec_hash_is_canonical_and_boundary_safe() {
        let base = ensure_spec();
        assert_eq!(base.canonical_hash(), base.clone().canonical_hash());

        let mut changed = base.clone();
        changed.cwd.push_str("/other");
        assert_ne!(base.canonical_hash(), changed.canonical_hash());

        let left = SurfaceSpec {
            args: vec!["a".into(), "bc".into()],
            ..base.clone()
        };
        let right = SurfaceSpec {
            args: vec!["ab".into(), "c".into()],
            ..base
        };
        assert_ne!(left.canonical_hash(), right.canonical_hash());
    }

    // ── Agent surfaces (peer agent surface, t9) ──────────────────────────

    #[test]
    fn surface_kind_wire_mapping_round_trips() {
        assert_eq!(SurfaceKind::Pty.as_wire_str(), "terminal");
        assert_eq!(SurfaceKind::Agent.as_wire_str(), "agent");
        assert_eq!(SurfaceKind::from_wire(""), Some(SurfaceKind::Pty));
        assert_eq!(SurfaceKind::from_wire("terminal"), Some(SurfaceKind::Pty));
        assert_eq!(SurfaceKind::from_wire("agent"), Some(SurfaceKind::Agent));
        assert_eq!(SurfaceKind::from_wire("browser"), None);
    }

    /// The pre-SurfaceKind v1 encoding, reconstructed independently: any
    /// drift for a TERMINAL spec means every persisted hash (the only thing
    /// `peer-ensured-surfaces.json` stores) would come back SPEC_CONFLICT
    /// after a daemon upgrade. This is the byte-identity guard the kind
    /// marker's "append only for non-terminal" rule exists to satisfy.
    #[test]
    fn terminal_spec_hash_is_byte_identical_to_pre_kind_encoding() {
        fn legacy_field(hasher: &mut Sha256, bytes: &[u8]) {
            hasher.update((bytes.len() as u64).to_be_bytes());
            hasher.update(bytes);
        }
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: vec!["-u".into(), "-".into()],
            restart_policy: EnsureRestartPolicy::OnDaemonRestart,
            kind: SurfaceKind::Pty,
            agent_cli: String::new(),
        };
        let mut hasher = Sha256::new();
        hasher.update(b"term-mesh.surface-spec.v1\0");
        legacy_field(&mut hasher, spec.cwd.as_bytes());
        legacy_field(&mut hasher, spec.executable.as_bytes());
        hasher.update((spec.args.len() as u64).to_be_bytes());
        for arg in &spec.args {
            legacy_field(&mut hasher, arg.as_bytes());
        }
        hasher.update([1u8]); // EnsureRestartPolicy::OnDaemonRestart
        let legacy: [u8; 32] = hasher.finalize().into();
        assert_eq!(spec.canonical_hash(), legacy);
    }

    #[test]
    fn agent_spec_hash_differs_from_terminal_and_tracks_cli() {
        let terminal = ensure_spec();
        let mut agent = terminal.clone();
        agent.kind = SurfaceKind::Agent;
        agent.agent_cli = "codex".into();
        assert_ne!(terminal.canonical_hash(), agent.canonical_hash());

        let mut other_cli = agent.clone();
        other_cli.agent_cli = "kiro".into();
        assert_ne!(agent.canonical_hash(), other_cli.canonical_hash());
    }

    /// The kind is part of the spec's identity: flipping terminal<->agent
    /// on the same key must SPEC_CONFLICT, never silently convert — or
    /// worse, hand a live surface of the other kind back as REUSED.
    #[tokio::test]
    async fn kind_flip_on_the_same_key_is_a_spec_conflict() {
        let manager = PtyManager::new();
        let terminal = ensure_spec();
        let first = manager
            .ensure("kind-flip", &terminal)
            .expect("create terminal");
        let mut agent = terminal.clone();
        agent.kind = SurfaceKind::Agent;
        agent.agent_cli = "codex".into();
        match manager.ensure("kind-flip", &agent) {
            Err(EnsureError::SpecConflict {
                existing_spec_hash,
                requested_spec_hash,
                ..
            }) => {
                assert_eq!(existing_spec_hash, terminal.canonical_hash());
                assert_eq!(requested_spec_hash, agent.canonical_hash());
            }
            Err(other) => panic!("unexpected ensure error: {other}"),
            Ok(_) => panic!("terminal->agent kind flip must not succeed"),
        }
        stop_ensured(&manager, &first);

        // And the reverse: an agent-held key refuses a terminal spec.
        let manager = PtyManager::new();
        let mut agent = ensure_spec();
        agent.kind = SurfaceKind::Agent;
        agent.agent_cli = "codex".into();
        let first = manager
            .ensure("kind-flip-rev", &agent)
            .expect("create agent");
        match manager.ensure("kind-flip-rev", &ensure_spec()) {
            Err(EnsureError::SpecConflict { .. }) => {}
            Err(other) => panic!("unexpected ensure error: {other}"),
            Ok(_) => panic!("agent->terminal kind flip must not succeed"),
        }
        stop_ensured(&manager, &first);
    }

    /// The agent surface promise, end to end at the surface layer: a
    /// non-PTY child's stdout arrives as line-aligned chunks — each one
    /// newline-terminated — in BOTH the replay ring and the live broadcast,
    /// with `byte_seq` tiling exactly the bytes sent. A non-JSON `[bridge]`
    /// diagnostic line passes through unfiltered.
    #[tokio::test]
    async fn agent_surface_streams_line_chunks_into_replay_and_broadcast() {
        let manager = PtyManager::new();
        let script = r#"sleep 0.3; printf '{"type":"assistant"}\n[bridge] diag\n{"type":"result"}\n'; sleep 5"#;
        let outcome = manager
            .ensure("agent-stream", &agent_ensure_spec(script))
            .expect("ensure agent surface");
        assert_eq!(outcome.disposition, EnsureDisposition::Created);
        let surface = outcome.surface.clone();
        assert_eq!(surface.kind(), SurfaceKind::Agent);
        let mut rx = surface.subscribe();
        let preamble = recv_environment_preamble(&mut rx).await;

        let expected: [&[u8]; 3] = [
            b"{\"type\":\"assistant\"}\n",
            b"[bridge] diag\n",
            b"{\"type\":\"result\"}\n",
        ];

        let mut received = Vec::new();
        for want in expected {
            let chunk = tokio::time::timeout(std::time::Duration::from_secs(5), rx.recv())
                .await
                .expect("agent chunk within timeout")
                .expect("agent broadcast open");
            assert!(
                chunk.bytes.ends_with(b"\n"),
                "every agent chunk must be newline-terminated, got {:?}",
                chunk.bytes
            );
            assert_eq!(chunk.bytes, want.to_vec());
            received.push(chunk);
        }

        // Chunk boundaries == line boundaries, and seqs tile the stream
        // from where the preamble left off.
        let mut expected_seq = preamble.bytes.len() as u64;
        for chunk in &received {
            assert_eq!(chunk.seq, expected_seq);
            expected_seq += chunk.bytes.len() as u64;
        }
        assert_eq!(surface.current_byte_seq(), expected_seq);

        // The replay ring holds the same line-aligned chunks (push happens
        // before the broadcast send, so having received them proves the
        // ring is complete).
        let ring = surface.replay_snapshot();
        assert_eq!(
            ring.len(),
            received.len() + 1,
            "the ring holds the preamble and then one chunk per line"
        );
        assert_environment_preamble(&ring[0]);
        assert_eq!(&ring[1..], received.as_slice());

        // Reported identity: agent surface, its CLI, no grid.
        let info = surface.info();
        assert_eq!(info.surface_type, "agent");
        assert_eq!(info.agent_cli, "codex");
        assert_eq!((info.cols, info.rows), (0, 0));
        assert!(info.attachable, "child is still alive");
        assert_eq!(
            info.cwd, "/tmp",
            "agent cwd is the spec cwd, not a live lookup"
        );
        assert!(!surface.is_busy(), "busy-ness is a PTY concept");
        // Resize is accepted-and-ignored; the grid stays 0×0.
        surface.resize(120, 40).expect("resize is a no-op");
        assert_eq!(surface.cols.load(Ordering::Relaxed), 0);
        // Grid/mode replay degrade to nothing rather than lying.
        assert!(surface.screen_snapshot().is_none());
        assert!(surface.mode_replay_bytes().is_empty());

        manager.remove(&outcome.surface_id);
    }

    /// Kill-loop guard (adversarial finding, peer agent surface): ONE
    /// stdout line larger than `AGENT_CHUNK_MAX_BYTES` must arrive as
    /// multiple bounded chunks, never one giant chunk. Every downstream
    /// path wraps exactly one chunk per `PtyData` frame (live relay and
    /// ring replay alike), so an unbounded chunk past `MAX_FRAME_BYTES`
    /// would error the connection's `write_envelope` — killing every
    /// surface on that connection — and then be REPLAYED from the ring on
    /// each reattach: a reconnect kill-loop. Bounded chunks keep every
    /// frame legal; the split may cut mid-line, which the viewer's decoder
    /// tolerates by contract (it already skips `[bridge]` noise).
    #[tokio::test]
    async fn agent_oversized_line_splits_into_bounded_chunks() {
        let manager = PtyManager::new();
        // 2 × cap + 3 'x's, then the newline: expect cap, cap, 4.
        let line_len = AGENT_CHUNK_MAX_BYTES * 2 + 3;
        let script =
            format!("sleep 0.3; head -c {line_len} /dev/zero | tr '\\0' x; printf '\\n'; sleep 5");
        let outcome = manager
            .ensure("agent-oversized", &agent_ensure_spec(&script))
            .expect("ensure agent surface");
        let surface = outcome.surface.clone();
        let mut rx = surface.subscribe();
        let preamble = recv_environment_preamble(&mut rx).await;

        let total = line_len + 1;
        let mut received: Vec<PtyChunk> = Vec::new();
        let mut got = 0usize;
        while got < total {
            let chunk = tokio::time::timeout(std::time::Duration::from_secs(10), rx.recv())
                .await
                .expect("agent chunk within timeout")
                .expect("agent broadcast open");
            got += chunk.bytes.len();
            received.push(chunk);
        }

        assert_eq!(received.len(), 3, "cap, cap, remainder");
        assert_eq!(received[0].bytes.len(), AGENT_CHUNK_MAX_BYTES);
        assert_eq!(received[1].bytes.len(), AGENT_CHUNK_MAX_BYTES);
        assert_eq!(received[2].bytes.len(), 4);
        // Each chunk still fits a legal wire frame, wrapped exactly the
        // way the attach relay wraps it.
        for chunk in &received {
            let env = peer_proto::v1::Envelope {
                seq: 1,
                correlation_id: 0,
                payload: Some(peer_proto::v1::envelope::Payload::PtyData(
                    peer_proto::v1::PtyData {
                        surface_id: surface.surface_id.clone(),
                        byte_seq: chunk.seq,
                        payload: chunk.bytes.clone(),
                        pty_cols: 0,
                        pty_rows: 0,
                    },
                )),
            };
            assert!(
                prost::Message::encoded_len(&env) <= peer_proto::MAX_FRAME_BYTES as usize,
                "a split chunk must never breach MAX_FRAME_BYTES"
            );
        }
        // Byte-transparent: seqs tile the stream and reassembly restores
        // the original line, newline only on the final piece.
        let mut expected_seq = preamble.bytes.len() as u64;
        let mut reassembled = Vec::new();
        for chunk in &received {
            assert_eq!(chunk.seq, expected_seq);
            expected_seq += chunk.bytes.len() as u64;
            reassembled.extend_from_slice(&chunk.bytes);
        }
        let mut want = vec![b'x'; line_len];
        want.push(b'\n');
        assert_eq!(reassembled, want);
        assert!(received[2].bytes.ends_with(b"\n"));
        assert!(!received[0].bytes.ends_with(b"\n"));
        // The ring holds the same bounded chunks — a reattach replays
        // legal frames, not the killer.
        let ring = surface.replay_snapshot();
        assert_eq!(
            ring.len(),
            received.len() + 1,
            "preamble plus the split chunks"
        );
        assert_environment_preamble(&ring[0]);
        assert_eq!(&ring[1..], received.as_slice());

        manager.remove(&outcome.surface_id);
    }

    /// Byte transparency + EOF flush (adversarial findings, bounded bytes
    /// reader): a non-UTF-8 stdout line passes through byte-exact — the
    /// old `lines()` reader required UTF-8, so one invalid byte errored
    /// the read and killed the surface with nothing emitted — and a final
    /// line the child never newline-terminated is emitted at EOF with
    /// '\n' appended, the same shape `lines()` gave an unterminated tail.
    #[tokio::test]
    async fn agent_reader_passes_non_utf8_bytes_and_flushes_the_eof_partial() {
        let manager = PtyManager::new();
        // \377\376 = 0xFF 0xFE — invalid UTF-8 in any position.
        let script = r#"printf '\377\376{"bin":1}\377\n'; printf 'tail-no-newline'"#;
        let outcome = manager
            .ensure("agent-bytes", &agent_ensure_spec(script))
            .expect("ensure agent surface");
        let surface = outcome.surface.clone();

        // The child exits after its two writes; the reader flushes the
        // EOF partial BEFORE flipping the dead flag (same ordering the
        // child-exit test pins), so once dead the ring is complete.
        let died = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            while !surface.dead.load(Ordering::Acquire) {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await;
        assert!(died.is_ok(), "agent EOF must flip the dead flag");

        let mut expected_first: Vec<u8> = vec![0xFF, 0xFE];
        expected_first.extend_from_slice(b"{\"bin\":1}");
        expected_first.extend_from_slice(&[0xFF, b'\n']);
        let expected_second = b"tail-no-newline\n".to_vec();

        let replay = surface.replay_snapshot();
        assert_eq!(
            replay.len(),
            3,
            "environment preamble, one chunk per line, EOF tail included"
        );
        assert_environment_preamble(&replay[0]);
        let preamble_len = replay[0].bytes.len() as u64;
        assert_eq!(
            replay[1].bytes, expected_first,
            "non-UTF-8 bytes must pass through undecoded and unmangled"
        );
        assert_eq!(
            replay[2].bytes, expected_second,
            "the EOF partial must arrive newline-terminated"
        );
        assert_eq!(replay[1].seq, preamble_len);
        assert_eq!(replay[2].seq, preamble_len + expected_first.len() as u64);

        manager.remove(&outcome.surface_id);
    }

    /// Memory bound (adversarial findings, bounded bytes reader): a
    /// stream with NO newline at all must still flush at
    /// `AGENT_CHUNK_MAX_BYTES` while the child lives. The old `lines()`
    /// reader accumulated a newline-less stream in full — unbounded host
    /// memory, and nothing emitted until a terminator that might never
    /// come (this test would hang against it).
    #[tokio::test]
    async fn agent_reader_flushes_a_newline_less_stream_at_the_cap() {
        let manager = PtyManager::new();
        let overflow = 5usize;
        // The preamble read below needs no sleep: the launcher prints it
        // only after sourcing the login profile, which takes far longer than
        // subscribing. This sleep guards the write that follows it — the
        // cap-flush chunk this test is actually about — then cap+5 'x's and
        // NO newline, with the stream held open.
        let script = format!(
            "sleep 0.3; head -c {} /dev/zero | tr '\\0' x; sleep 30",
            AGENT_CHUNK_MAX_BYTES + overflow
        );
        let outcome = manager
            .ensure("agent-no-newline", &agent_ensure_spec(&script))
            .expect("ensure agent surface");
        let surface = outcome.surface.clone();
        let mut rx = surface.subscribe();
        let preamble = recv_environment_preamble(&mut rx).await;

        let chunk = tokio::time::timeout(std::time::Duration::from_secs(10), rx.recv())
            .await
            .expect("bounded flush must not wait for a newline")
            .expect("agent broadcast open");
        assert_eq!(chunk.seq, preamble.bytes.len() as u64);
        assert_eq!(
            chunk.bytes.len(),
            AGENT_CHUNK_MAX_BYTES,
            "the flush happens exactly at the cap"
        );
        assert!(chunk.bytes.iter().all(|&b| b == b'x'));
        assert!(
            !chunk.bytes.ends_with(b"\n"),
            "mid-line flush carries no newline"
        );
        // The sub-cap remainder stays pending in the reader — bounded,
        // not emitted: no newline has arrived and neither has EOF.
        assert_eq!(
            surface.current_byte_seq(),
            preamble.bytes.len() as u64 + AGENT_CHUNK_MAX_BYTES as u64
        );

        manager.remove(&outcome.surface_id);
    }

    /// stdin plumbing: `write_all` on an agent surface must reach the
    /// child's stdin. `/bin/cat` echoes it straight back, so the written
    /// turn reappears as a newline-terminated broadcast chunk.
    #[tokio::test]
    async fn agent_stdin_reaches_the_child_and_echoes_back_as_line_chunks() {
        let manager = PtyManager::new();
        let spec = SurfaceSpec {
            cwd: "/tmp".into(),
            executable: "/bin/cat".into(),
            args: Vec::new(),
            restart_policy: EnsureRestartPolicy::OnDaemonRestart,
            kind: SurfaceKind::Agent,
            agent_cli: "codex".into(),
        };
        let outcome = manager
            .ensure("agent-stdin", &spec)
            .expect("ensure agent cat");
        let surface = outcome.surface.clone();
        let mut rx = surface.subscribe();
        recv_environment_preamble(&mut rx).await;

        let turn = b"{\"type\":\"user\",\"text\":\"ping\"}\n";
        surface.write_all(turn).expect("write turn input");

        let chunk = tokio::time::timeout(std::time::Duration::from_secs(5), rx.recv())
            .await
            .expect("echo within timeout")
            .expect("agent broadcast open");
        assert_eq!(chunk.bytes, turn.to_vec());

        manager.remove(&outcome.surface_id);
    }

    #[tokio::test]
    async fn agent_input_backpressure_fails_fast_instead_of_blocking_control_plane() {
        let manager = PtyManager::new();
        let outcome = manager
            .ensure(
                "agent-input-backpressure",
                &agent_ensure_spec("exec sleep 30"),
            )
            .expect("ensure non-reading agent");
        let surface = outcome.surface.clone();
        let payload = vec![b'x'; 64 * 1024];
        let started = std::time::Instant::now();
        let mut overflow = None;
        for _ in 0..128 {
            if let Err(error) = surface.write_all(&payload) {
                overflow = Some(error);
                break;
            }
        }
        let overflow = overflow.expect("bounded queue must reject excess input");
        assert_eq!(overflow.kind(), std::io::ErrorKind::WouldBlock);
        assert!(started.elapsed() < std::time::Duration::from_secs(1));
        manager.remove(&outcome.surface_id);
    }

    #[tokio::test]
    async fn requested_env_reaches_agent_but_internal_identity_wins() {
        let manager = PtyManager::new();
        let spec = agent_ensure_spec(r#"printf '%s|%s\n' "$PROFILE_ONLY" "$TERMMESH_SURFACE_ID""#);
        let env = vec![
            ("PROFILE_ONLY".into(), "present".into()),
            ("TERMMESH_SURFACE_ID".into(), "forged".into()),
        ];
        let outcome = manager
            .ensure_with_env("agent-env-order", &spec, &env)
            .expect("ensure env agent");
        let surface = outcome.surface.clone();
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            while !surface.dead.load(Ordering::Acquire) {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("agent exits");
        let ring = surface.replay_snapshot();
        let (preamble, rest) = ring.split_first().expect("agent output");
        assert_environment_preamble(preamble);
        let bytes: Vec<u8> = rest.iter().flat_map(|chunk| chunk.bytes.clone()).collect();
        let output = String::from_utf8(bytes).expect("utf8 output");
        assert!(output.starts_with("present|"));
        assert!(!output.contains("forged"));
        // No preamble assertion here: it reports presence for a fixed key
        // allowlist that TERMMESH_SURFACE_ID is not part of, so checking this
        // value against it could never fail. That the preamble prints key
        // names and never values is covered where it can actually break, in
        // `peer_agent_reports_only_environment_key_presence`.
        assert!(output.trim_end().ends_with(&hex_id(&outcome.surface_id)));
        manager.remove(&outcome.surface_id);
    }

    /// EOF/child-exit follows the PTY contract: the reader marks the
    /// surface dead, `attachable` flips off, and the final line still
    /// landed in the replay ring before the flag flipped.
    #[tokio::test]
    async fn agent_surface_marks_dead_on_child_exit() {
        let manager = PtyManager::new();
        let outcome = manager
            .ensure("agent-eof", &agent_ensure_spec(r#"printf 'bye\n'; exit 7"#))
            .expect("ensure agent surface");
        let surface = outcome.surface.clone();

        let died = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            loop {
                if surface.dead.load(Ordering::Acquire) {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await;
        assert!(died.is_ok(), "agent EOF must flip the dead flag");
        assert!(!surface.info().attachable);
        let replay = surface.replay_snapshot();
        assert_eq!(
            replay.last().map(|chunk| chunk.bytes.as_slice()),
            Some(b"bye\n".as_slice()),
            "the final child line must land after the environment diagnostic"
        );
        assert_eq!(surface.exit_info().exit_code, 7);
        assert_eq!(surface.exit_info().signal, 0);
        assert_eq!(surface.exit_info().reason, "exited");
        assert_eq!(surface.reap_owners.load(Ordering::Relaxed), 1);

        manager.remove(&outcome.surface_id);
    }

    /// Ground-truth regression from jw-server: the tracked shell exited, its
    /// Claude descendant kept the same process group, and the daemon marked
    /// the surface dead while leaving Claude alive under term-meshd.
    #[tokio::test]
    async fn agent_surface_does_not_leave_a_descendant_after_owner_exit() {
        let dir = tempfile::tempdir().expect("temp dir");
        let pid_file = dir.path().join("descendant.pid");
        let script = format!(
            "sleep 30 >/dev/null 2>&1 & echo $! > {}; \
             printf 'orphan-evidence\\n' >&2; printf 'bye\\n'; exit 7",
            tm_agent_bridge::location::shell_quote(&pid_file.display().to_string())
        );
        let manager = PtyManager::new();
        let outcome = manager
            .ensure("agent-orphan", &agent_ensure_spec(&script))
            .expect("ensure agent surface");
        let surface = outcome.surface.clone();

        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            while !surface.dead.load(Ordering::Acquire) {
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("surface becomes terminal");
        let descendant: libc::pid_t = std::fs::read_to_string(pid_file)
            .expect("descendant pid")
            .trim()
            .parse()
            .expect("numeric pid");

        let gone = tokio::time::timeout(std::time::Duration::from_secs(2), async {
            loop {
                if unsafe { libc::kill(descendant, 0) } != 0 {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await;
        if gone.is_err() {
            unsafe { libc::kill(descendant, libc::SIGKILL) };
        }
        assert!(
            gone.is_ok(),
            "surface death must not leave its CLI descendant alive"
        );
        let SurfaceIo::Agent(agent) = &surface.io else {
            panic!("agent test created a terminal surface")
        };
        let mut stderr = agent.stderr_tail.lock().expect("stderr tail");
        assert!(
            String::from_utf8_lossy(stderr.make_contiguous()).contains("orphan-evidence"),
            "terminal receipt must retain a bounded diagnostic tail"
        );
        manager.remove(&outcome.surface_id);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn echild_preserves_the_same_live_process_identity() {
        let pid = std::process::id() as libc::pid_t;
        let child = ChildLifecycle {
            pid,
            process_group: unsafe { libc::getpgid(pid) },
            process_start_time: process_start_time(pid),
            state: ChildState::Running,
            exit: None,
        };
        assert!(child.process_start_time.is_some());
        assert!(same_process_is_live(&child));
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn echild_rejects_a_recycled_process_identity() {
        let pid = std::process::id() as libc::pid_t;
        let child = ChildLifecycle {
            pid,
            process_group: unsafe { libc::getpgid(pid) },
            process_start_time: process_start_time(pid).map(|value| value + 1),
            state: ChildState::Running,
            exit: None,
        };
        assert!(!same_process_is_live(&child));
    }

    /// An attach reports the ensure instance of the process it streams from:
    /// the id the ensure returned, and a new one when the key is ensured again
    /// after its surface was removed, which restarts the seqs at 0 under the
    /// same surface id.
    #[tokio::test]
    async fn a_surface_ensured_again_carries_a_new_instance() {
        let manager = PtyManager::new();
        let first = manager
            .ensure("instance-runner", &ensure_spec())
            .expect("create");
        assert_eq!(
            first.surface.ensure_instance(),
            first.instance_id.as_slice()
        );
        assert!(manager.remove(&first.surface_id));

        let second = manager
            .ensure("instance-runner", &ensure_spec())
            .expect("ensure again");
        assert_eq!(second.disposition, EnsureDisposition::Created);
        assert_eq!(second.surface_id, first.surface_id);
        assert_eq!(
            second.surface.ensure_instance(),
            second.instance_id.as_slice()
        );
        assert_ne!(
            second.surface.ensure_instance(),
            first.surface.ensure_instance()
        );
        assert!(manager.remove(&second.surface_id));
    }

    #[tokio::test]
    async fn ensure_rejects_invalid_keys_before_reservation_lookup() {
        let manager = PtyManager::new();
        assert!(matches!(
            manager.ensure("", &ensure_spec()),
            Err(EnsureError::InvalidKey(_))
        ));
        assert!(matches!(
            manager.ensure(&"x".repeat(257), &ensure_spec()),
            Err(EnsureError::InvalidKey(_))
        ));
        assert!(matches!(
            manager.ensure(&"가".repeat(86), &ensure_spec()),
            Err(EnsureError::InvalidKey(_))
        ));
        assert!(manager.surface_reservations.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn failing_unique_keys_do_not_grow_reservation_registry() {
        let manager = PtyManager::new();
        let mut spec = ensure_spec();
        spec.cwd = "/term-mesh/no-such-runner-directory".into();
        for index in 0..512 {
            assert!(matches!(
                manager.ensure(&format!("failing-runner-{index}"), &spec),
                Err(EnsureError::Spawn(_))
            ));
        }
        assert!(manager.surface_reservations.lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn ensure_reuses_one_instance_across_ten_sequential_calls() {
        let manager = PtyManager::new();
        let spec = ensure_spec();
        let first = manager.ensure("sequential-runner", &spec).expect("create");
        assert_eq!(first.disposition, EnsureDisposition::Created);

        for _ in 0..9 {
            let reused = manager.ensure("sequential-runner", &spec).expect("reuse");
            assert_eq!(reused.disposition, EnsureDisposition::Reused);
            assert_eq!(reused.surface_id, first.surface_id);
            assert_eq!(reused.instance_id, first.instance_id);
            assert_eq!(reused.pid, first.pid);
            assert_eq!(reused.spec_hash, first.spec_hash);
            assert!(Arc::ptr_eq(&reused.surface, &first.surface));
        }
        stop_ensured(&manager, &first);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn ensure_coalesces_twenty_concurrent_identical_requests() {
        const CALLERS: usize = 20;
        let manager = Arc::new(PtyManager::new());
        let barrier = Arc::new(std::sync::Barrier::new(CALLERS));
        let mut tasks = Vec::with_capacity(CALLERS);
        for _ in 0..CALLERS {
            let manager = manager.clone();
            let barrier = barrier.clone();
            tasks.push(tokio::task::spawn_blocking(move || {
                barrier.wait();
                manager.ensure("concurrent-runner", &ensure_spec())
            }));
        }

        let mut outcomes = Vec::with_capacity(CALLERS);
        for task in tasks {
            outcomes.push(task.await.expect("join").expect("ensure"));
        }
        assert_eq!(
            outcomes
                .iter()
                .filter(|outcome| outcome.disposition == EnsureDisposition::Created)
                .count(),
            1
        );
        let first = &outcomes[0];
        assert!(outcomes.iter().all(|outcome| {
            outcome.surface_id == first.surface_id
                && outcome.instance_id == first.instance_id
                && outcome.pid == first.pid
                && Arc::ptr_eq(&outcome.surface, &first.surface)
        }));
        assert!(manager.surface_reservations.lock().unwrap().is_empty());
        stop_ensured(&manager, first);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn concurrent_incompatible_ensure_never_replaces_winner() {
        let manager = Arc::new(PtyManager::new());
        let barrier = Arc::new(std::sync::Barrier::new(2));
        let specs = [ensure_spec(), alternate_ensure_spec()];
        let mut tasks = Vec::new();
        for spec in specs {
            let manager = manager.clone();
            let barrier = barrier.clone();
            tasks.push(tokio::task::spawn_blocking(move || {
                barrier.wait();
                let result = manager.ensure("conflict-runner", &spec);
                (spec, result)
            }));
        }

        let mut winner = None;
        let mut conflict = None;
        for task in tasks {
            let (spec, result) = task.await.expect("join");
            match result {
                Ok(outcome) => winner = Some((spec, outcome)),
                Err(EnsureError::SpecConflict {
                    existing_spec_hash,
                    requested_spec_hash,
                    ..
                }) => conflict = Some((existing_spec_hash, requested_spec_hash)),
                Err(error) => panic!("unexpected ensure error: {error}"),
            }
        }

        let (winning_spec, winning_outcome) = winner.expect("one winner");
        let (existing_hash, requested_hash) = conflict.expect("one conflict");
        assert_eq!(existing_hash, winning_spec.canonical_hash());
        assert_ne!(existing_hash, requested_hash);
        let reused = manager
            .ensure("conflict-runner", &winning_spec)
            .expect("winner remains reusable");
        assert_eq!(reused.pid, winning_outcome.pid);
        assert_eq!(reused.instance_id, winning_outcome.instance_id);
        stop_ensured(&manager, &winning_outcome);
    }

    #[test]
    fn unrelated_keys_receive_independent_reservations() {
        let manager = PtyManager::new();
        let left_id = surface_id_from_name("runner-left");
        let right_id = surface_id_from_name("runner-right");
        let left = manager.surface_reservation(&left_id).unwrap();
        let right = manager.surface_reservation(&right_id).unwrap();
        assert!(!Arc::ptr_eq(&left, &right));

        let _left_guard = left.lock().unwrap();
        assert!(
            right.try_lock().is_ok(),
            "a reservation held for one key must not block another key"
        );
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn ensure_racing_remove_never_reuses_the_closing_instance() {
        let manager = Arc::new(PtyManager::new());
        let spec = ensure_spec();
        let first = manager.ensure("remove-race", &spec).expect("create");
        let surface_id = first.surface_id.clone();

        // Hold the shared boundary so remove can publish close intent but not
        // complete. The racing ensure must observe that intent once admitted.
        let reservation = manager.surface_reservation(&surface_id).unwrap();
        let guard = reservation.lock().unwrap();
        let removing = {
            let manager = manager.clone();
            let surface_id = surface_id.clone();
            tokio::task::spawn_blocking(move || manager.remove(&surface_id))
        };
        loop {
            if manager
                .closing
                .lock()
                .unwrap()
                .get(&surface_id)
                .copied()
                .unwrap_or(0)
                > 0
            {
                break;
            }
            tokio::task::yield_now().await;
        }
        let ensuring = {
            let manager = manager.clone();
            let spec = spec.clone();
            tokio::task::spawn_blocking(move || manager.ensure("remove-race", &spec))
        };
        drop(guard);

        assert!(removing.await.expect("remove join"));
        match ensuring.await.expect("ensure join") {
            Ok(outcome) => {
                assert_ne!(
                    outcome.disposition,
                    EnsureDisposition::Reused,
                    "ensure reused a process after close intent"
                );
                assert_ne!(outcome.instance_id, first.instance_id);
                stop_ensured(&manager, &outcome);
            }
            Err(EnsureError::NotRunning(_)) => {}
            Err(error) => panic!("unexpected ensure error: {error}"),
        }
        drop(reservation);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn two_removes_keep_close_intent_until_both_complete() {
        let manager = Arc::new(PtyManager::new());
        let spec = ensure_spec();
        let first = manager.ensure("double-remove-race", &spec).expect("create");
        let surface_id = first.surface_id.clone();
        let reservation = manager.surface_reservation(&surface_id).unwrap();
        let guard = reservation.lock().unwrap();

        let mut removals = Vec::new();
        for _ in 0..2 {
            let manager = manager.clone();
            let surface_id = surface_id.clone();
            removals.push(tokio::task::spawn_blocking(move || {
                manager.remove(&surface_id)
            }));
        }
        loop {
            if manager
                .closing
                .lock()
                .unwrap()
                .get(&surface_id)
                .copied()
                .unwrap_or(0)
                == 2
            {
                break;
            }
            tokio::task::yield_now().await;
        }
        let ensuring = {
            let manager = manager.clone();
            let spec = spec.clone();
            tokio::task::spawn_blocking(move || manager.ensure("double-remove-race", &spec))
        };
        drop(guard);

        let mut removed_count = 0;
        for removal in removals {
            removed_count += usize::from(removal.await.expect("remove join"));
        }
        assert_eq!(removed_count, 1);
        match ensuring.await.expect("ensure join") {
            Ok(outcome) => {
                assert_ne!(outcome.disposition, EnsureDisposition::Reused);
                assert_ne!(outcome.instance_id, first.instance_id);
                stop_ensured(&manager, &outcome);
            }
            Err(EnsureError::NotRunning(_)) => {}
            Err(error) => panic!("unexpected ensure error: {error}"),
        }
        assert_eq!(
            manager
                .closing
                .lock()
                .unwrap()
                .get(&surface_id)
                .copied()
                .unwrap_or(0),
            0
        );
        drop(reservation);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn register_and_ensure_collision_never_overwrites_or_orphans() {
        let manager = Arc::new(PtyManager::new());
        let key = "namespace-collision";
        let surface_id = surface_id_from_name(key);
        let barrier = Arc::new(std::sync::Barrier::new(2));

        let ensuring = {
            let manager = manager.clone();
            let barrier = barrier.clone();
            tokio::task::spawn_blocking(move || {
                barrier.wait();
                manager.ensure(key, &ensure_spec())
            })
        };
        let registering = {
            let manager = manager.clone();
            let barrier = barrier.clone();
            let surface_id = surface_id.clone();
            tokio::task::spawn_blocking(move || {
                barrier.wait();
                manager.register_and_spawn(
                    surface_id,
                    SpawnSpec {
                        title: "registered-collision".into(),
                        command: "/bin/cat".into(),
                        args: Vec::new(),
                        cols: 80,
                        rows: 24,
                        cwd: Some("/tmp".into()),
                        kind: SurfaceKind::Pty,
                        agent_cli: String::new(),
                    },
                );
            })
        };

        let ensure_result = ensuring.await.expect("ensure join");
        registering.await.expect("register join");
        assert_eq!(manager.list().len(), 1);
        let ensured_count = usize::from(manager.ensured.read().unwrap().contains_key(&surface_id));
        let registered_count = usize::from(manager.specs.read().unwrap().contains_key(&surface_id));
        assert_eq!(ensured_count + registered_count, 1);
        match ensure_result {
            Ok(outcome) => {
                assert_eq!(ensured_count, 1);
                assert_eq!(outcome.surface_id, surface_id);
            }
            Err(EnsureError::SpecConflict { .. }) => assert_eq!(registered_count, 1),
            Err(error) => panic!("unexpected ensure error: {error}"),
        }
        assert!(manager.remove(&surface_id));
    }

    // ── Replay capacity (t11: TERMMESH_PEER_REPLAY_BYTES env + RPC/CLI) ──

    #[test]
    fn parse_replay_bytes_accepts_plain_integer() {
        assert_eq!(parse_and_clamp_replay_bytes("262144"), Ok((262144, false)));
        // Leading/trailing whitespace (e.g. from a shell env file) is trimmed.
        assert_eq!(
            parse_and_clamp_replay_bytes(" 262144 \n"),
            Ok((262144, false))
        );
    }

    #[test]
    fn parse_replay_bytes_rejects_garbage() {
        // No suffix support at this layer — "2mb"/"256kb" are the CLI's job
        // (it converts to a plain byte count before calling the RPC).
        assert!(parse_and_clamp_replay_bytes("2mb").is_err());
        assert!(parse_and_clamp_replay_bytes("not-a-number").is_err());
        assert!(parse_and_clamp_replay_bytes("").is_err());
        assert!(parse_and_clamp_replay_bytes("-1").is_err());
    }

    #[test]
    fn parse_replay_bytes_clamps_out_of_range() {
        let (low, was_clamped) = parse_and_clamp_replay_bytes("1").unwrap();
        assert_eq!(low, REPLAY_CAPACITY_MIN_BYTES);
        assert!(was_clamped);

        let (high, was_clamped) = parse_and_clamp_replay_bytes("999999999999").unwrap();
        assert_eq!(high, REPLAY_CAPACITY_MAX_BYTES);
        assert!(was_clamped);
    }

    #[test]
    fn parse_replay_bytes_in_range_not_clamped() {
        let mid = (REPLAY_CAPACITY_MIN_BYTES + REPLAY_CAPACITY_MAX_BYTES) / 2;
        let (v, was_clamped) = parse_and_clamp_replay_bytes(&mid.to_string()).unwrap();
        assert_eq!(v, mid);
        assert!(!was_clamped);
    }

    #[test]
    fn set_replay_capacity_rejects_out_of_range() {
        assert!(set_replay_capacity(REPLAY_CAPACITY_MIN_BYTES - 1).is_err());
        assert!(set_replay_capacity(REPLAY_CAPACITY_MAX_BYTES + 1).is_err());
    }

    #[test]
    fn set_replay_capacity_accepts_boundaries_and_reports_old_new() {
        let original = replay_capacity();
        let (old, new) = set_replay_capacity(REPLAY_CAPACITY_MIN_BYTES).unwrap();
        assert_eq!(old, original);
        assert_eq!(new, REPLAY_CAPACITY_MIN_BYTES);
        assert_eq!(replay_capacity(), REPLAY_CAPACITY_MIN_BYTES);
        // Restore — REPLAY_CAPACITY is process-wide, shared with other tests.
        set_replay_capacity(original).unwrap();
    }

    /// Proves `ReplayBuffer::push`'s eviction loop reads the *live* static
    /// on every call rather than a value baked in at buffer-creation time —
    /// the whole point of moving off the old compile-time `const`.
    #[test]
    fn replay_buffer_eviction_follows_runtime_capacity_change() {
        let original = replay_capacity();
        let (_old, new) = set_replay_capacity(REPLAY_CAPACITY_MIN_BYTES).unwrap();
        assert_eq!(new, REPLAY_CAPACITY_MIN_BYTES);

        let mut buf = ReplayBuffer::default();
        // 8 chunks of 1024 bytes each; MIN (4096) only fits the last 4.
        for seq in 0..8u64 {
            buf.push(PtyChunk {
                seq,
                bytes: vec![0u8; 1024],
            });
        }
        assert!(
            buf.bytes <= REPLAY_CAPACITY_MIN_BYTES,
            "expected eviction down to the lowered capacity, got {} bytes",
            buf.bytes
        );
        let kept: Vec<u64> = buf.snapshot().iter().map(|c| c.seq).collect();
        assert_eq!(
            kept,
            vec![4, 5, 6, 7],
            "oldest chunks must be evicted first (FIFO)"
        );

        set_replay_capacity(original).unwrap();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn persisted_ensure_recreates_exactly_once_after_daemon_restart() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("peer-ensured-surfaces.json");
        let first_manager = PtyManager::new();
        first_manager.set_ensured_persist_path(path.clone());
        let first = first_manager
            .ensure("restart-runner", &ensure_spec())
            .expect("initial create");
        assert_eq!(first.disposition, EnsureDisposition::Created);
        let old_instance = first.instance_id.clone();
        let old_pid = first.pid;
        first.surface.hangup();
        drop(first);
        drop(first_manager);

        let restarted = Arc::new(PtyManager::new());
        restarted.set_ensured_persist_path(path);
        let tasks: Vec<_> = (0..20)
            .map(|_| {
                let manager = Arc::clone(&restarted);
                tokio::task::spawn_blocking(move || {
                    manager.ensure("restart-runner", &ensure_spec())
                })
            })
            .collect();
        let outcomes = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            let mut outcomes = Vec::new();
            for (index, task) in tasks.into_iter().enumerate() {
                outcomes.push(
                    task.await
                        .unwrap_or_else(|error| panic!("recreate worker {index} join: {error}"))
                        .unwrap_or_else(|error| panic!("recreate worker {index} ensure: {error}")),
                );
            }
            outcomes
        })
        .await
        .expect("concurrent recreate exceeded 5s (reservation/persistence lock deadlock)");

        assert_eq!(
            outcomes
                .iter()
                .filter(|outcome| outcome.disposition == EnsureDisposition::Recreated)
                .count(),
            1
        );
        assert!(outcomes
            .iter()
            .skip(1)
            .all(|outcome| outcome.generation == 2));
        let recreated = outcomes
            .iter()
            .find(|outcome| outcome.disposition == EnsureDisposition::Recreated)
            .unwrap();
        assert_eq!(recreated.surface_id, surface_id_from_name("restart-runner"));
        assert_ne!(recreated.instance_id, old_instance);
        assert_ne!(recreated.pid, old_pid);
        restarted.remove(&recreated.surface_id);
    }

    #[tokio::test]
    async fn terminate_removes_runtime_and_persisted_logical_record_idempotently() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("peer-ensured-surfaces.json");
        let manager = PtyManager::new();
        manager.set_ensured_persist_path(path.clone());
        let created = manager
            .ensure("terminate-runner", &ensure_spec())
            .expect("create");
        assert_eq!(super::super::persist::load_ensured_surfaces(&path).len(), 1);

        assert!(manager.terminate_ensured(&created.surface_id).unwrap());
        assert!(!manager.terminate_ensured(&created.surface_id).unwrap());
        assert!(manager.list().is_empty());
        assert!(super::super::persist::load_ensured_surfaces(&path).is_empty());
    }

    /// The whole point of reading cwd from the OS: it has to follow a `cd`.
    /// Reporting the spawn directory forever is the bug this replaced, and
    /// that bug passes any assertion that only checks the starting value.
    #[tokio::test]
    async fn current_cwd_follows_the_shell_into_a_new_directory() {
        let start = tempfile::tempdir().unwrap();
        let moved_to = tempfile::tempdir().unwrap();
        // Resolve both sides: macOS hands out /var/... symlinks into /private.
        let expected = std::fs::canonicalize(moved_to.path()).unwrap();

        let surface = PtySurface::spawn(
            surface_id_from_name("cwd-follows-test"),
            "sh".into(),
            "/bin/sh",
            &[],
            80,
            24,
            Some(start.path().to_str().unwrap()),
        )
        .expect("spawn /bin/sh");

        surface
            .write_all(format!("cd {}\n", expected.display()).as_bytes())
            .expect("write cd");

        // The shell chdir()s on its own schedule, so poll rather than sleep a
        // fixed amount: fast when it is prompt, still correct when it is slow.
        let mut observed = String::new();
        for i in 0..100 {
            observed = surface.current_cwd();
            if i < 4 || i % 25 == 0 {
                let c = surface.child.lock().unwrap();
                eprintln!(
                    "PROBE i={i} state={:?} raw={:?} observed={:?}",
                    c.state,
                    super::process_cwd(c.pid),
                    observed
                );
            }
            if observed == expected.to_string_lossy() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        eprintln!("PROBE expected={:?} spawn_cwd={:?}", expected, surface.cwd);
        assert_eq!(observed, expected.to_string_lossy());
        // The spawn directory is what the old code would have reported, so
        // stating it separately makes the regression unmistakable.
        assert_ne!(observed, surface.cwd);
    }

    /// Panes are not spawned as a bare shell — they go through `sh -c`, which
    /// is the case the test above does not reach. If that `sh` stays alive as a
    /// parent then the pid we hold is the wrapper's, and a wrapper never
    /// leaves the directory it started in no matter where the shell goes.
    #[tokio::test]
    async fn current_cwd_follows_the_shell_started_through_a_wrapper() {
        assert!(
            login_shell_cmd().starts_with("exec "),
            "the login shell must replace the wrapper, not run under it"
        );

        let start = tempfile::tempdir().unwrap();
        let moved_to = tempfile::tempdir().unwrap();
        let expected = std::fs::canonicalize(moved_to.path()).unwrap();

        // Same shape as a real pane: /bin/sh -c "exec <shell>".
        let surface = PtySurface::spawn(
            surface_id_from_name("cwd-wrapper-test"),
            "sh".into(),
            "/bin/sh",
            &["-c", "exec /bin/sh"],
            80,
            24,
            Some(start.path().to_str().unwrap()),
        )
        .expect("spawn wrapped /bin/sh");

        surface
            .write_all(format!("cd {}\n", expected.display()).as_bytes())
            .expect("write cd");

        let mut observed = String::new();
        for _ in 0..100 {
            observed = surface.current_cwd();
            if observed == expected.to_string_lossy() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(observed, expected.to_string_lossy());
    }

    /// The regression this exists for: a pane inherited the daemon's own
    /// environment, which under systemd has no `TERM` at all. A shell with no
    /// `TERM` cannot tell what its terminal supports, and an agent deciding
    /// how to raise a notification concludes it supports none.
    #[tokio::test]
    async fn a_pane_is_told_what_terminal_it_is_attached_to() {
        let dir = tempfile::tempdir().unwrap();
        let out = dir.path().join("env.txt");
        let surface = PtySurface::spawn(
            surface_id_from_name("env-test"),
            "sh".into(),
            "/bin/sh",
            // Writes what it was given, then stays alive: `spawn` refuses a
            // child that has already exited by the time it checks.
            &[
                "-c",
                &format!(
                    "{{ printenv TERM; printenv TERM_PROGRAM; printenv COLORTERM; }} > {}; exec cat",
                    out.display()
                ),
            ],
            80,
            24,
            None,
        )
        .expect("spawn");

        for _ in 0..100 {
            if std::fs::read_to_string(&out).is_ok_and(|c| c.lines().count() >= 3) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        drop(surface);

        let written = std::fs::read_to_string(&out).expect("the pane wrote its environment");
        let lines: Vec<&str> = written.lines().collect();
        assert_eq!(
            lines.len(),
            3,
            "every variable must be set, got {written:?}"
        );
        assert!(
            lines[0] == PREFERRED_TERM || lines[0] == FALLBACK_TERM,
            "TERM must name a terminal this machine can describe, got {:?}",
            lines[0]
        );
        assert_eq!(lines[1], "ghostty");
        assert_eq!(lines[2], "truecolor");
    }

    /// Inherited, not replaced: `PATH` and `HOME` are where the pane's shell
    /// comes from, and losing them would break it far louder than a missing
    /// `TERM` ever did.
    #[tokio::test]
    async fn a_pane_keeps_the_environment_it_inherited() {
        let dir = tempfile::tempdir().unwrap();
        let out = dir.path().join("path.txt");
        let surface = PtySurface::spawn(
            surface_id_from_name("env-inherit-test"),
            "sh".into(),
            "/bin/sh",
            &[
                "-c",
                &format!("printenv PATH > {}; exec cat", out.display()),
            ],
            80,
            24,
            None,
        )
        .expect("spawn");

        for _ in 0..100 {
            if out.exists() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        drop(surface);

        let written = std::fs::read_to_string(&out).unwrap_or_default();
        assert!(!written.trim().is_empty(), "PATH must survive");
    }

    /// Naming a terminal the machine has no terminfo for is worse than naming
    /// a plainer one: curses programs fail to start rather than lose a
    /// capability. So whatever is chosen must actually be installed.
    #[test]
    fn the_chosen_term_is_one_this_machine_can_describe() {
        let term = resolve_term();
        assert!(
            terminfo_entry_exists(&term),
            "resolved TERM {term:?} has no terminfo entry here"
        );
    }

    #[test]
    fn an_unknown_terminal_is_not_claimed_to_exist() {
        assert!(!terminfo_entry_exists("term-mesh-no-such-terminal-xyz"));
    }

    // -- ReplayBuffer::snapshot_from -----------------------------------

    fn chunk(seq: u64, bytes: &[u8]) -> PtyChunk {
        PtyChunk {
            seq,
            bytes: bytes.to_vec(),
        }
    }

    /// Three chunks covering seq ranges [0,4) [4,8) [8,12).
    fn three_chunk_buffer() -> ReplayBuffer {
        let mut buf = ReplayBuffer::default();
        buf.push(chunk(0, b"aaaa"));
        buf.push(chunk(4, b"bbbb"));
        buf.push(chunk(8, b"cccc"));
        buf
    }

    #[test]
    fn tiny_pty_reads_share_one_bounded_block_and_resume_at_exact_bytes() {
        let mut replay = ReplayBuffer::default();
        let input: Vec<u8> = (0..PTY_REPLAY_BLOCK_BYTES)
            .map(|index| (index % 251) as u8)
            .collect();
        for (seq, byte) in input.iter().copied().enumerate() {
            replay.push_pty(&PtyChunk {
                seq: seq as u64,
                bytes: vec![byte],
            });
        }
        assert_eq!(replay.chunks.len(), 1);
        assert_eq!(replay.bytes, input.len());
        assert_eq!(replay.chunks[0].bytes, input);
        let from = 137;
        assert_eq!(
            replay.snapshot_from(from as u64),
            ResumeReplay::Exact(vec![PtyChunk {
                seq: from as u64,
                bytes: input[from..].to_vec()
            }]),
        );
    }

    #[test]
    fn pty_replay_preserves_a_gap_and_leaves_broadcast_input_intact() {
        let mut replay = ReplayBuffer::default();
        let first = PtyChunk {
            seq: 10,
            bytes: b"ab".to_vec(),
        };
        let second = PtyChunk {
            seq: 12,
            bytes: b"cd".to_vec(),
        };
        let after_gap = PtyChunk {
            seq: 19,
            bytes: b"ef".to_vec(),
        };
        replay.push_pty(&first);
        replay.push_pty(&second);
        replay.push_pty(&after_gap);
        assert_eq!(second.bytes, b"cd");
        assert_eq!(
            replay.snapshot(),
            [
                PtyChunk {
                    seq: 10,
                    bytes: b"abcd".to_vec()
                },
                after_gap,
            ]
        );
    }

    #[test]
    fn snapshot_from_empty_buffer_is_empty() {
        let buf = ReplayBuffer::default();
        assert_eq!(buf.snapshot_from(0), ResumeReplay::Exact(Vec::new()));
        assert_eq!(buf.snapshot_from(999), ResumeReplay::Exact(Vec::new()));
    }

    #[test]
    fn snapshot_from_zero_matches_full_snapshot() {
        let buf = three_chunk_buffer();
        assert_eq!(buf.snapshot_from(0), ResumeReplay::Exact(buf.snapshot()));
    }

    #[test]
    fn snapshot_from_exact_chunk_boundary_drops_earlier_chunks() {
        let buf = three_chunk_buffer();
        let out = buf.snapshot_from(4);
        assert_eq!(
            out,
            ResumeReplay::Exact(vec![chunk(4, b"bbbb"), chunk(8, b"cccc")])
        );
    }

    #[test]
    fn snapshot_from_mid_chunk_trims_the_straddling_chunk() {
        let buf = three_chunk_buffer();
        let out = buf.snapshot_from(6);
        assert_eq!(
            out,
            ResumeReplay::Exact(vec![chunk(6, b"bb"), chunk(8, b"cccc")])
        );
    }

    #[test]
    fn snapshot_from_last_byte_returns_only_the_tail_byte() {
        let buf = three_chunk_buffer();
        let out = buf.snapshot_from(11);
        assert_eq!(out, ResumeReplay::Exact(vec![chunk(11, b"c")]));
    }

    /// `from_seq == end` (one past the last buffered byte) means "caller is
    /// fully caught up" — a legitimate in-range request with nothing new to
    /// send, not a fallback case.
    #[test]
    fn snapshot_from_caught_up_point_is_empty_not_a_fallback() {
        let buf = three_chunk_buffer();
        assert_eq!(buf.snapshot_from(12), ResumeReplay::Exact(Vec::new()));
    }

    /// Older than anything the ring still holds: the gap was already
    /// evicted, so an exact resume is impossible. The connection layer must
    /// choose a kind-aware recovery instead of blindly replaying old bytes.
    #[test]
    fn snapshot_from_before_ring_start_reports_unavailable() {
        // A ring that has evicted its earliest bytes starts later than 0.
        let mut evicted = ReplayBuffer::default();
        evicted.push(chunk(100, b"dddd"));
        evicted.push(chunk(104, b"eeee"));
        assert_eq!(evicted.snapshot_from(50), ResumeReplay::Unavailable);
    }

    /// Newer than anything ever buffered (seq-space mismatch or a stale
    /// caller): also out of range and requires kind-aware recovery.
    #[test]
    fn snapshot_from_past_the_end_reports_unavailable() {
        let buf = three_chunk_buffer();
        assert_eq!(buf.snapshot_from(999), ResumeReplay::Unavailable);
    }

    /// Defends the saturating arithmetic: a chunk whose seq sits near
    /// `u64::MAX` must not panic on overflow, and must still cut correctly.
    /// Real byte_seq counters never get remotely this large (it would take
    /// exabytes of PTY output), but the function must not assume that.
    #[test]
    fn snapshot_from_near_u64_max_does_not_panic_and_cuts_correctly() {
        let near_max = u64::MAX - 4;
        let mut buf = ReplayBuffer::default();
        buf.push(chunk(near_max, b"wxyz"));

        // In range, mid-chunk: still slices correctly right up to the edge.
        let out = buf.snapshot_from(near_max + 2);
        assert_eq!(out, ResumeReplay::Exact(vec![chunk(near_max + 2, b"yz")]));

        // Exactly at the end (one past the last byte) saturates instead of
        // overflowing, and correctly reads as "caught up" (empty), not a
        // fallback.
        let end = near_max.saturating_add(4);
        assert_eq!(end, u64::MAX);
        assert_eq!(buf.snapshot_from(end), ResumeReplay::Exact(Vec::new()));

        // Past `u64::MAX` cannot exist as a `u64` value, so `u64::MAX`
        // itself is the highest possible from_seq — already covered above.
        // A from_seq before the chunk still trims normally.
        let out = buf.snapshot_from(near_max);
        assert_eq!(out, ResumeReplay::Exact(vec![chunk(near_max, b"wxyz")]));
    }

    // -- ReplayBuffer::snapshot_tail -----------------------------------

    #[test]
    fn snapshot_tail_empty_buffer_is_empty() {
        let buf = ReplayBuffer::default();
        assert!(buf.snapshot_tail(0).is_empty());
        assert!(buf.snapshot_tail(64 * 1024).is_empty());
    }

    /// Budget larger than everything buffered: the tail IS the whole ring,
    /// so a small surface still replays in full.
    #[test]
    fn snapshot_tail_budget_above_total_returns_full_snapshot() {
        let buf = three_chunk_buffer();
        assert_eq!(buf.snapshot_tail(64 * 1024), buf.snapshot());
    }

    /// Budget that fits exactly two of the three chunks: the OLDEST is
    /// dropped, not the newest — this is a tail, not a head.
    #[test]
    fn snapshot_tail_drops_oldest_chunks_first() {
        let buf = three_chunk_buffer();
        let out = buf.snapshot_tail(8);
        assert_eq!(out, vec![chunk(4, b"bbbb"), chunk(8, b"cccc")]);
    }

    /// A budget that would only partially cover a chunk does NOT split it:
    /// chunks are whole PTY reads, so the cut lands on the boundary below.
    #[test]
    fn snapshot_tail_cuts_on_chunk_boundaries_never_mid_chunk() {
        let buf = three_chunk_buffer();
        // 6 bytes of budget spans all of "cccc" plus half of "bbbb"; the
        // half chunk is dropped whole rather than sliced.
        let out = buf.snapshot_tail(6);
        assert_eq!(out, vec![chunk(8, b"cccc")]);
    }

    /// The newest chunk is kept even when it alone busts the budget — a
    /// blank pane is strictly worse than one oversized replay.
    #[test]
    fn snapshot_tail_always_keeps_the_newest_chunk() {
        let buf = three_chunk_buffer();
        assert_eq!(buf.snapshot_tail(0), vec![chunk(8, b"cccc")]);
        assert_eq!(buf.snapshot_tail(1), vec![chunk(8, b"cccc")]);
    }

    /// The whole point of the split: the ring stays sized for resume while a
    /// fresh attach only ever sees `FRESH_ATTACH_REPLAY_BYTES`. A surface
    /// that produced far more than that must not replay all of it on open.
    #[test]
    fn snapshot_tail_bounds_a_ring_far_larger_than_the_fresh_budget() {
        let mut buf = ReplayBuffer::default();
        let chunk_len = 4 * 1024usize;
        let chunk_count = 64; // 256 KiB total — 4x the fresh budget
        for i in 0..chunk_count {
            buf.push(chunk((i * chunk_len) as u64, &vec![b'x'; chunk_len]));
        }
        let total: usize = buf.snapshot().iter().map(|c| c.bytes.len()).sum();
        assert_eq!(total, chunk_count * chunk_len);

        let tail = buf.snapshot_tail(FRESH_ATTACH_REPLAY_BYTES);
        let tail_bytes: usize = tail.iter().map(|c| c.bytes.len()).sum();
        assert!(
            tail_bytes <= FRESH_ATTACH_REPLAY_BYTES,
            "fresh-attach replay must stay within its budget, got {tail_bytes}"
        );
        assert!(tail_bytes > 0, "fresh attach must not replay nothing");
        // And it is the NEWEST bytes: the last chunk of the ring is the last
        // chunk of the tail.
        assert_eq!(tail.last(), buf.snapshot().last());
    }

    // -- ScreenModel / screen_snapshot -----------------------------------

    /// Round-trip: feeding a snapshot into a fresh parser must reproduce
    /// the screen. This is the core contract the whole grid-snapshot design
    /// stands on — if state_formatted() can't rebuild its own screen, a
    /// viewer can't either.
    #[test]
    fn screen_model_roundtrip_reproduces_contents() {
        let mut model = ScreenModel::new(80, 24).unwrap();
        model.feed(b"\x1b[31mred\x1b[m plain\r\nline2 \x1b[1mbold\x1b[m\r\n", 0);
        model.feed(b"\x1b[5;10Hcursor-positioned", 0);

        let mut reparsed = ScreenModel::new(80, 24).unwrap();
        reparsed.feed(&model.snapshot().unwrap(), 0);

        assert_eq!(
            reparsed.text(),
            model.text(),
            "a snapshot must reproduce the exact screen contents"
        );
        assert_eq!(reparsed.cursor(), model.cursor());
    }

    #[test]
    fn screen_engine_names_parse_and_unknown_names_are_rejected() {
        assert_eq!(parse_screen_engine(None), Ok(ScreenEngine::Ghostty));
        assert_eq!(parse_screen_engine(Some("")), Ok(ScreenEngine::Ghostty));
        assert_eq!(parse_screen_engine(Some("vt100")), Ok(ScreenEngine::Vt100));
        assert_eq!(
            parse_screen_engine(Some(" ghostty\n")),
            Ok(ScreenEngine::Ghostty)
        );
        let error = parse_screen_engine(Some("Ghostty")).unwrap_err();
        assert!(error.contains("TERMMESH_PEER_SCREEN_ENGINE") && error.contains("\"ghostty\""));
    }

    #[test]
    fn a_screen_engine_value_that_is_not_utf8_is_refused() {
        use std::os::unix::ffi::OsStringExt;
        let raw = std::ffi::OsString::from_vec(vec![b'g', 0xff, b'h']);
        let error = screen_engine_from_var(Err(std::env::VarError::NotUnicode(raw))).unwrap_err();
        assert!(error.contains(SCREEN_ENGINE_ENV), "{error}");
        assert!(error.contains("UTF-8"), "{error}");
        assert_eq!(
            screen_engine_from_var(Err(std::env::VarError::NotPresent)),
            Ok(ScreenEngine::Ghostty)
        );
        assert_eq!(
            screen_engine_from_var(Ok("ghostty".into())),
            Ok(ScreenEngine::Ghostty)
        );
    }

    #[test]
    fn a_resize_the_screen_model_refuses_leaves_the_pty_alone() {
        let mut model = ScreenModel::with_engine(ScreenEngine::Ghostty, 80, 24).unwrap();
        let mut pty_resized = false;
        let result = resize_screen_then_pty(Some(&mut model), (80, 24), (0, 24), || {
            pty_resized = true;
            Ok(())
        });
        assert!(result.is_err(), "libghostty-vt refuses zero columns");
        assert!(
            !pty_resized,
            "the PTY must not take a size the model refused"
        );
        assert_eq!(model.size(), (80, 24));
    }

    #[test]
    fn a_resize_the_pty_refuses_puts_the_screen_model_back() {
        for engine in [ScreenEngine::Vt100, ScreenEngine::Ghostty] {
            let mut model = ScreenModel::with_engine(engine, 80, 24).unwrap();
            let result = resize_screen_then_pty(Some(&mut model), (80, 24), (120, 40), || {
                Err(std::io::Error::other("winsize refused"))
            });
            assert_eq!(result.unwrap_err().to_string(), "winsize refused");
            assert_eq!(model.size(), (80, 24), "{engine:?}");

            resize_screen_then_pty(Some(&mut model), (80, 24), (120, 40), || Ok(())).unwrap();
            assert_eq!(model.size(), (120, 40), "{engine:?}");
        }
    }

    /// Whatever `TERMMESH_PEER_SCREEN_ENGINE` this test run was started with,
    /// both engines have to hand a viewer the same screen and the same
    /// scrollback window.
    #[test]
    fn both_screen_engines_give_a_viewer_the_same_screen() {
        let mut models = [ScreenEngine::Vt100, ScreenEngine::Ghostty]
            .map(|engine| ScreenModel::with_engine(engine, 40, 6).unwrap());
        for model in &mut models {
            for row in 0..30 {
                model.feed(
                    format!("\x1b[3{}mrow {row}\x1b[m\r\n", row % 8).as_bytes(),
                    0,
                );
            }
            model.feed(b"\x1b[?1hlast line", 0);
            assert!(!model.alternate_screen());
            assert!(model.application_cursor());
        }
        let shown = |bytes: &[u8]| {
            let mut viewer = ScreenModel::with_engine(ScreenEngine::Ghostty, 40, 6).unwrap();
            viewer.feed(b"stale\r\nstale\r\nstale", 0);
            viewer.feed(bytes, 0);
            (viewer.text().unwrap(), viewer.cursor())
        };
        let [vt, gh] = &mut models;
        assert_eq!(
            shown(&gh.snapshot().unwrap()),
            shown(&vt.snapshot().unwrap())
        );
        assert_eq!(gh.text(), vt.text());

        let (vt_ansi, vt_effective, vt_total) = vt.scrollback_window(10).unwrap();
        let (gh_ansi, gh_effective, gh_total) = gh.scrollback_window(10).unwrap();
        assert_eq!((gh_effective, gh_total), (vt_effective, vt_total));
        assert_eq!(shown(&gh_ansi).0, shown(&vt_ansi).0);
        // Browsing history must leave the live screen where it was.
        assert_eq!(
            shown(&gh.snapshot().unwrap()),
            shown(&vt.snapshot().unwrap())
        );
    }

    /// An escape sequence split across two feeds (the 4096-byte read
    /// boundary case) must parse as if it arrived whole — vte is a
    /// streaming state machine, and this pins that property so a future
    /// batching layer can't accidentally break it.
    #[test]
    fn screen_model_survives_escape_split_across_feeds() {
        let mut split = ScreenModel::new(80, 24).unwrap();
        // Split an SGR + text mid-sequence: ESC [ 3 | 1 m red
        split.feed(b"\x1b[3", 0);
        split.feed(b"1mred\x1b[m", 0);

        let mut whole = ScreenModel::new(80, 24).unwrap();
        whole.feed(b"\x1b[31mred\x1b[m", 0);

        assert_eq!(
            split.snapshot(),
            whole.snapshot(),
            "chunk-split escape must render identically to the unsplit form"
        );
    }

    /// A program's window title names the surface for viewers, an empty one
    /// gives the spawn name back, and each change is announced once.
    #[tokio::test]
    async fn window_title_from_output_names_the_surface() {
        let id = surface_id_from_name("osc-title");
        let mut changes = subscribe_title_changes();
        let surface = PtySurface::spawn(
            id.clone(),
            "shell 7".into(),
            "/bin/sh",
            &[
                "-c",
                "printf '\\033]2;first\\007'; sleep 0.3; \\
                 printf '\\033]2;build \\342\\234\\263\\007'; read go; \\
                 printf '\\033]2;build \\342\\234\\263\\007repeated'; read go; \\
                 printf '\\033]2;\\007'; sleep 5",
            ],
            80,
            24,
            None,
        )
        .expect("spawn osc-title surface");

        async fn wait_for_title(surface: &PtySurface, want: &str) -> bool {
            for _ in 0..100 {
                if surface.display_title() == want {
                    return true;
                }
                tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            }
            false
        }
        async fn announcements(changes: &mut broadcast::Receiver<Vec<u8>>, id: &[u8]) -> usize {
            let mut count = 0;
            loop {
                match tokio::time::timeout(std::time::Duration::from_millis(300), changes.recv())
                    .await
                {
                    Ok(Ok(changed)) if changed == id => count += 1,
                    Ok(Ok(_)) => {}
                    // The channel is process-wide; other tests' shells title
                    // their panes too.
                    Ok(Err(broadcast::error::RecvError::Lagged(_))) => {}
                    _ => break,
                }
            }
            count
        }

        assert!(
            wait_for_title(&surface, "build \u{2733}").await,
            "the program's title must name the surface"
        );
        assert_eq!(
            surface.info().title,
            "shell 7",
            "clients select surfaces by the spawn name, so SurfaceInfo keeps it"
        );
        assert_eq!(
            announcements(&mut changes, &id).await,
            1,
            "a second title before the host took the first announces nothing"
        );
        surface.mark_title_seen();

        surface
            .write_all(b"\n")
            .expect("let the shell repeat its title");
        let mut repeated = false;
        for _ in 0..100 {
            if surface
                .screen_text()
                .is_some_and(|text| text.contains("repeated"))
            {
                repeated = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        let announced_on_repeat = announcements(&mut changes, &id).await;

        surface
            .write_all(b"\n")
            .expect("let the shell clear its title");
        let cleared = wait_for_title(&surface, "shell 7").await;
        let announced_on_clear = announcements(&mut changes, &id).await;
        surface.hangup();
        assert!(repeated, "the shell must have repeated its title");
        assert_eq!(
            announced_on_repeat, 0,
            "repeating the same title announces nothing"
        );
        assert!(cleared, "an empty title must give the spawn name back");
        assert_eq!(announced_on_clear, 1, "clearing the title announces once");
    }

    /// Alt-screen: the snapshot must carry ESC[?1049h ahead of vt100's own
    /// output, or the viewer paints the TUI into its primary screen and the
    /// app's later ?1049l no-ops (the TUI never goes away).
    #[tokio::test]
    async fn screen_snapshot_prefixes_alt_screen_switch() {
        let surface = PtySurface::spawn(
            surface_id_from_name("alt-snap"),
            "alt-snap".into(),
            "/bin/sh",
            &["-c", "printf '\\033[?1049halt-content'; sleep 5"],
            80,
            24,
            None,
        )
        .expect("spawn alt-snap surface");

        // Poll until the reader has fed the alt-screen switch through.
        let mut saw_alt = false;
        for _ in 0..100 {
            if let Some((bytes, _)) = surface.screen_snapshot() {
                if bytes.starts_with(b"\x1b[?1049h")
                    && bytes.windows(11).any(|w| w == b"alt-content")
                {
                    saw_alt = true;
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        surface.hangup();
        assert!(
            saw_alt,
            "snapshot of an alt-screen surface must start with ESC[?1049h and contain its content"
        );
    }

    /// The watermark must equal the END seq of the last fed chunk, and the
    /// snapshot/seq pair must be read atomically (both under one lock).
    #[test]
    fn live_kitty_queries_follow_active_screen_and_stream_order() {
        let input = b"\x1b[?u\x1b[>7u\x1b[?u\x1b[5n\x1b[?1049h\x1b[?u\x1b[>3u\x1b[?u\x1b[?1049l\x1b[?u\x1b[<u\x1b[?u";
        let expected = b"\x1b[?0u\x1b[?7u\x1b[0n\x1b[?0u\x1b[?3u\x1b[?7u\x1b[?0u";
        for split in 0..=input.len() {
            let mut filter = QueryFilter::default();
            let mut model = ScreenModel::with_engine(ScreenEngine::Ghostty, 80, 24).unwrap();
            let mut all_replies = Vec::new();
            let mut live = Vec::new();
            for part in [&input[..split], &input[split..]] {
                let mut queries = Vec::new();
                let (bytes, replies, _) = filter.process_live(part, Some(&mut queries));
                all_replies.extend(model.feed_and_answer_live_queries(
                    &bytes,
                    live.len() as u64,
                    replies,
                    &queries,
                ));
                live.extend(bytes);
            }
            assert_eq!(all_replies, expected, "split at {split}");
            assert_eq!(live, b"\x1b[>7u\x1b[?1049h\x1b[>3u\x1b[?1049l\x1b[<u");
            assert_eq!(model.fed_through, live.len() as u64);
        }

        let (out, reply, _) = QueryFilter::default().process_live(b"\x1b[?u", None);
        assert_eq!(out, b"\x1b[?u");
        assert!(reply.is_empty(), "vt100 has no kitty state to report");
    }

    #[test]
    fn cursor_query_uses_explicit_cursor_then_foreground_then_daemon_default() {
        let mut filter = QueryFilter::default();
        let mut model = ScreenModel::with_engine(ScreenEngine::Ghostty, 80, 24).unwrap();
        let cases: &[(&[u8], &[u8])] = &[
            (b"\x1b]12;?\x07", b"\x1b]12;rgb:e5e5/e5e5/e5e5\x07"),
            (
                b"\x1b]10;#abcdef\x07\x1b]12;?\x07",
                b"\x1b]12;rgb:abab/cdcd/efef\x07",
            ),
            (
                b"\x1b]12;#123456\x07\x1b]10;#010203\x07\x1b]12;?\x07",
                b"\x1b]12;rgb:1212/3434/5656\x07",
            ),
            (
                b"\x1b]112\x07\x1b]12;?\x07",
                b"\x1b]12;rgb:0101/0202/0303\x07",
            ),
            (
                b"\x1b]110\x07\x1b]12;?\x07",
                b"\x1b]12;rgb:e5e5/e5e5/e5e5\x07",
            ),
        ];
        let mut seq = 0;
        for (input, expected) in cases {
            let mut queries = Vec::new();
            let (bytes, replies, _) = filter.process_live(input, Some(&mut queries));
            assert_eq!(queries.len(), 1);
            let actual = model.feed_and_answer_live_queries(&bytes, seq, replies, &queries);
            assert_eq!(actual.as_slice(), *expected, "input {input:?}");
            seq += bytes.len() as u64;
        }
    }

    #[test]
    fn live_color_queries_report_host_defaults_then_ordered_changes() {
        let cursor_one = b"\x1b]12;#123456\x07";
        let palette_one = b"\x1b]4;16;#abcdef\x1b\\";
        let cursor_two = b"\x1b]12;#010203\x1b\\";
        let palette_two = b"\x1b]4;16;#fedcba\x07";
        let queries = b"\x1b]12;?\x07\x1b]4;16;?\x1b\\";
        let input = [
            queries.as_slice(),
            cursor_one,
            palette_one,
            queries,
            cursor_two,
            palette_two,
            queries,
        ]
        .concat();
        let expected = b"\x1b]12;rgb:e5e5/e5e5/e5e5\x07\x1b]4;16;rgb:0000/0000/0000\x07\x1b]12;rgb:1212/3434/5656\x07\x1b]4;16;rgb:abab/cdcd/efef\x07\x1b]12;rgb:0101/0202/0303\x07\x1b]4;16;rgb:fefe/dcdc/baba\x07";
        for split in 0..=input.len() {
            let mut filter = QueryFilter::default();
            let mut model = ScreenModel::with_engine(ScreenEngine::Ghostty, 80, 24).unwrap();
            let mut replies_out = Vec::new();
            let mut live = Vec::new();
            for part in [&input[..split], &input[split..]] {
                let mut queries = Vec::new();
                let (bytes, replies, _) = filter.process_live(part, Some(&mut queries));
                replies_out.extend(model.feed_and_answer_live_queries(
                    &bytes,
                    live.len() as u64,
                    replies,
                    &queries,
                ));
                live.extend(bytes);
            }
            assert_eq!(replies_out, expected, "split at {split}");
            assert_eq!(
                live,
                [cursor_one.as_slice(), palette_one, cursor_two, palette_two].concat()
            );
        }

        let invalid = b"\x1b]4;256;?\x07\x1b]4;1;?;2;?\x1b\\";
        let mut events = Vec::new();
        let (out, replies, _) = QueryFilter::default().process_live(invalid, Some(&mut events));
        assert_eq!(out, invalid);
        assert!(replies.is_empty() && events.is_empty());
        let (out, replies, _) = QueryFilter::default().process_live(queries, None);
        assert_eq!(out, queries, "vt100 keeps forwarding color queries");
        assert!(replies.is_empty());
    }

    #[tokio::test]
    async fn screen_snapshot_watermark_matches_byte_seq() {
        const MARKER: &[u8] = b"WATERMARK-SYNC";
        let surface = PtySurface::spawn(
            surface_id_from_name("watermark"),
            "watermark".into(),
            "/bin/sh",
            &["-c", "printf WATERMARK-SYNC; sleep 5"],
            80,
            24,
            None,
        )
        .expect("spawn watermark surface");

        let mut synced = false;
        for _ in 0..100 {
            let (snapshot, fed_through) = match surface.screen_snapshot() {
                Some(pair) => pair,
                None => continue,
            };
            let contains = snapshot.windows(MARKER.len()).any(|w| w == MARKER);
            if contains && fed_through == surface.current_byte_seq() {
                synced = true;
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        surface.hangup();
        assert!(
            synced,
            "once output settles, fed_through must equal the surface's byte_seq"
        );
    }

    /// Stress (the done_criteria's 10MB/s case, expressed as throughput):
    /// feeding 10 MB through the model in read-sized chunks must complete
    /// promptly — the per-chunk lock hold is a parse, not I/O, and nothing
    /// about it may block or accumulate.
    #[test]
    fn screen_model_stress_ten_megabytes_of_flood() {
        let mut model = ScreenModel::new(120, 40).unwrap();
        let chunk = vec![b'x'; READ_BUF_SIZE];
        let start = std::time::Instant::now();
        let mut fed = 0u64;
        while fed < 10 * 1024 * 1024 {
            model.feed(&chunk, fed + chunk.len() as u64);
            fed += chunk.len() as u64;
        }
        let elapsed = start.elapsed();
        // Generous bound on purpose: this asserts "a flood terminates
        // promptly", not a benchmark number — under a full parallel test
        // run on a loaded box (observed on the Linux peer) 5s flaked while
        // the single-run time stayed ~100ms.
        assert!(
            elapsed < std::time::Duration::from_secs(60),
            "10MB of plain flood must terminate promptly, took {elapsed:?}"
        );
        // The screen is still coherent after the flood.
        assert_eq!(model.fed_through, fed);
        let rendered = model.snapshot().unwrap();
        assert!(!rendered.is_empty());
    }

    /// A model with enough history to fill several pages.
    fn model_with_history(engine: ScreenEngine) -> ScreenModel {
        let mut model = ScreenModel::with_engine(engine, 120, 40).unwrap();
        for row in 0..5000 {
            model.feed(
                format!(
                    "\x1b[3{}mrow {row} with enough text to fill part of the line\x1b[m\r\n",
                    row % 8
                )
                .as_bytes(),
                0,
            );
        }
        model
    }

    fn compressed_bytes(model: &mut ScreenModel) -> u64 {
        model.memory().1.map_or(0, |usage| usage.compressed_bytes)
    }

    /// Run the idle branch until it stops asking to be called again.
    fn finish_pass(idle: &mut IdleCompression, model: &mut ScreenModel) -> usize {
        let mut steps = 0;
        while idle.due().is_some() {
            idle.step(model, tokio::time::Instant::now());
            steps += 1;
            assert!(steps < 100_000, "compression never completed");
        }
        steps
    }

    #[test]
    fn idle_compression_waits_for_quiet_then_compresses_the_scrollback() {
        let mut model = model_with_history(ScreenEngine::Ghostty);
        let supported = model.memory().1.unwrap().compression_supported;
        let mut idle = IdleCompression::for_screen(&model);
        assert!(idle.is_on());
        assert_eq!(idle.due(), None, "nothing is due before any output");

        let fed = tokio::time::Instant::now();
        idle.output_at(fed);
        assert_eq!(idle.due(), Some(fed + IDLE_COMPRESS_AFTER));

        let first = idle.step(&mut model, fed + IDLE_COMPRESS_AFTER);
        if !supported {
            assert_eq!(first, Some(ghostty_vt::CompressStep::Unsupported));
            assert!(!idle.is_on());
            idle.output_at(fed);
            assert_eq!(idle.due(), None, "an unsupported engine is not asked again");
            return;
        }
        assert_eq!(first, Some(ghostty_vt::CompressStep::Pending));
        assert_eq!(
            idle.due(),
            Some(fed + IDLE_COMPRESS_AFTER),
            "an unfinished pass continues on the next loop pass"
        );
        finish_pass(&mut idle, &mut model);
        assert!(compressed_bytes(&mut model) > 0);

        // Output that changes nothing worth compressing arms the timer, and
        // the step it leads to leaves the engine alone.
        model.feed(b"\x1b[5;5H", 0);
        idle.output_at(fed);
        assert_eq!(idle.step(&mut model, fed), None);
        assert_eq!(idle.due(), None);

        // A row that scrolls into history is worth another pass.
        model.feed(b"\x1b[40;1Hone more row\r\n", 0);
        idle.output_at(fed);
        assert!(idle.step(&mut model, fed).is_some());
    }

    /// A step after output re-queues itself while the engine answers
    /// `Pending`, with no pause. That is only safe if every screen reaches
    /// `Complete` in a few steps, including the ones with nothing to
    /// compress.
    #[test]
    fn a_pass_ends_within_a_few_steps_on_a_screen_with_little_to_compress() {
        let screens: [(&str, &[u8], usize); 4] = [
            ("fresh", b"", 2000),
            ("one line", b"$ ls\r\n", 2000),
            (
                "alternate screen",
                b"shell\r\n\x1b[?1049h\x1b[2J\x1b[Hfull-screen app",
                2000,
            ),
            ("no scrollback", b"", 0),
        ];
        for (name, bytes, scrollback_lines) in screens {
            let terminal = ghostty_vt::Terminal::new(
                120,
                40,
                ghostty_vt::Options {
                    scrollback_lines,
                    kitty_image_storage_limit: 0,
                },
            )
            .unwrap();
            let mut model = ScreenModel {
                screen: Screen::Ghostty(terminal),
                fed_through: 0,
            };
            if scrollback_lines == 0 {
                for row in 0..200 {
                    model.feed(format!("row {row}\r\n").as_bytes(), 0);
                }
            }
            model.feed(bytes, 0);
            if !model.memory().1.unwrap().compression_supported {
                return;
            }
            let mut idle = IdleCompression::for_screen(&model);
            idle.output_at(tokio::time::Instant::now());
            let steps = finish_pass(&mut idle, &mut model);
            assert!(steps <= 8, "{name}: the pass took {steps} steps");
            // And the finished screen is left alone afterwards.
            idle.output_at(tokio::time::Instant::now());
            assert_eq!(finish_pass(&mut idle, &mut model), 1, "{name}");
        }
    }

    #[test]
    fn output_puts_off_a_pass_that_is_under_way() {
        let mut model = model_with_history(ScreenEngine::Ghostty);
        if !model.memory().1.unwrap().compression_supported {
            return;
        }
        let mut idle = IdleCompression::for_screen(&model);
        let start = tokio::time::Instant::now();
        idle.output_at(start);
        assert_eq!(
            idle.step(&mut model, start),
            Some(ghostty_vt::CompressStep::Pending)
        );
        assert_eq!(idle.due(), Some(start));

        let later = start + Duration::from_millis(40);
        idle.output_at(later);
        assert_eq!(idle.due(), Some(later + IDLE_COMPRESS_AFTER));
    }

    /// A scrollback read decompresses what it renders and leaves the
    /// activity token alone, so only `disturbed_at` gets it compressed again.
    #[test]
    fn a_scrollback_read_is_compressed_again_after_it_is_reported() {
        let mut model = model_with_history(ScreenEngine::Ghostty);
        if !model.memory().1.unwrap().compression_supported {
            return;
        }
        let mut idle = IdleCompression::for_screen(&model);
        let now = tokio::time::Instant::now();
        idle.output_at(now);
        finish_pass(&mut idle, &mut model);
        let compressed = compressed_bytes(&mut model);

        model.scrollback_window(1000).expect("window");
        assert!(
            compressed_bytes(&mut model) < compressed,
            "reading history was expected to decompress a page"
        );
        idle.output_at(now);
        assert_eq!(
            idle.step(&mut model, now),
            None,
            "the token alone calls the screen finished"
        );

        idle.disturbed_at(now);
        assert_eq!(idle.due(), Some(now + IDLE_COMPRESS_AFTER));
        finish_pass(&mut idle, &mut model);
        assert_eq!(compressed_bytes(&mut model), compressed);
    }

    /// A relay waits for the reader only up to a deadline: a reader that has
    /// not reached EOF, here because the child is still running, does not
    /// hold it. Once the child is gone the reader finishes and says so.
    #[tokio::test]
    async fn output_finished_by_stops_at_the_deadline_and_reports_a_finished_reader() {
        let surface = PtySurface::spawn(
            surface_id_from_name("output-finished"),
            "output-finished".into(),
            "/bin/sh",
            &["-c", "sleep 5"],
            80,
            24,
            None,
        )
        .expect("spawn output-finished surface");

        let soon = tokio::time::Instant::now() + Duration::from_millis(100);
        assert!(
            !surface.output_finished_by(soon).await,
            "the child is still running, so the reader cannot be done"
        );

        surface.hangup();
        let later = tokio::time::Instant::now() + Duration::from_secs(5);
        assert!(
            surface.output_finished_by(later).await,
            "the reader finishes once the child is gone"
        );
    }

    #[test]
    fn idle_compression_stays_off_for_vt100() {
        let mut model = model_with_history(ScreenEngine::Vt100);
        let rows = model.memory().0;
        assert!(rows > 0);
        let mut idle = IdleCompression::for_screen(&model);
        assert!(!idle.is_on());
        let now = tokio::time::Instant::now();
        idle.output_at(now);
        idle.disturbed_at(now);
        assert_eq!(idle.due(), None);
        assert_eq!(idle.step(&mut model, now), None);
        assert_eq!(model.memory(), (rows, None));
    }

    /// End to end through the reader task: a surface that goes quiet reports
    /// compressed scrollback under the ghostty engine, and no screen-model
    /// figures under vt100.
    #[tokio::test]
    async fn a_quiet_surface_reports_its_memory() {
        let surface = PtySurface::spawn(
            surface_id_from_name("surface-memory"),
            "surface-memory".into(),
            "/bin/sh",
            &[
                "-c",
                "i=0; while [ $i -lt 6000 ]; do echo \"LINE-$i some text to fill the row\"; i=$((i+1)); done; echo DONE-MARK; sleep 30",
            ],
            120,
            40,
            None,
        )
        .expect("spawn surface-memory surface");

        let mut ready = false;
        for _ in 0..500 {
            if let Some((snap, _)) = surface.screen_snapshot() {
                if snap.windows(9).any(|w| w == b"DONE-MARK") {
                    ready = true;
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(ready, "the output never reached the screen model");

        let memory = surface.memory().expect("a PTY surface reports memory");
        assert_eq!(memory.surface_id, hex_id(&surface.surface_id));
        assert_eq!(memory.title, "surface-memory");
        assert_eq!(memory.engine, screen_engine().name());
        // The names `tm-agent daemon surface-memory` reads.
        let mut keys: Vec<String> = serde_json::to_value(&memory)
            .unwrap()
            .as_object()
            .unwrap()
            .keys()
            .cloned()
            .collect();
        keys.sort();
        assert_eq!(
            keys,
            [
                "compressed_bytes",
                "engine",
                "replay_bytes",
                "resident_bytes",
                "scrollback_rows",
                "surface_id",
                "title"
            ]
        );
        // libghostty-vt drops history a page at a time, so it holds at
        // least the configured rows; vt100 holds exactly that many.
        assert!(memory.scrollback_rows >= 2000, "{memory:?}");
        assert!(memory.replay_bytes > 0);

        match screen_engine() {
            ScreenEngine::Vt100 => {
                assert_eq!(memory.resident_bytes, None);
                assert_eq!(memory.compressed_bytes, None);
            }
            ScreenEngine::Ghostty => {
                let supported = surface
                    .pty_io()
                    .unwrap()
                    .screen
                    .lock()
                    .unwrap()
                    .memory()
                    .1
                    .unwrap()
                    .compression_supported;
                let before = memory.resident_bytes.expect("resident bytes");
                if supported {
                    // Poll until the figure stops moving: a pass takes a few
                    // steps, and a value read between two of them is not the
                    // settled one.
                    async fn settled(surface: &PtySurface) -> SurfaceMemory {
                        let mut last = surface.memory().unwrap();
                        let mut unchanged = 0;
                        for _ in 0..250 {
                            tokio::time::sleep(Duration::from_millis(20)).await;
                            let now = surface.memory().unwrap();
                            unchanged = if now == last { unchanged + 1 } else { 0 };
                            last = now;
                            // Longer than IDLE_COMPRESS_AFTER with no change.
                            if unchanged >= 20 && last.compressed_bytes > Some(0) {
                                break;
                            }
                        }
                        last
                    }
                    let after = settled(&surface).await;
                    assert!(
                        after.compressed_bytes > Some(0),
                        "the reader never compressed the idle surface: {after:?}"
                    );
                    assert!(after.resident_bytes < Some(before), "{after:?}");

                    // A history read decompresses; the reader has to notice.
                    surface.scrollback_render(1000).expect("render");
                    let read = surface.memory().unwrap();
                    assert!(
                        read.compressed_bytes < after.compressed_bytes,
                        "the history read was expected to decompress a page: {read:?}"
                    );
                    assert_eq!(settled(&surface).await, after);
                }
            }
        }
        surface.hangup();
    }

    /// Scrollback window rendering: content that scrolled off the live
    /// screen must come back at an offset, clamped at the oldest retained
    /// row, and the browse must leave the live screen untouched.
    #[tokio::test]
    async fn scrollback_render_returns_scrolled_out_content_and_clamps() {
        let surface = PtySurface::spawn(
            surface_id_from_name("sb-render"),
            "sb-render".into(),
            "/bin/sh",
            &["-c", "for i in $(seq 1 40); do echo LINE-$i; done; sleep 5"],
            80,
            24,
            None,
        )
        .expect("spawn sb-render surface");

        // Wait until the tail line has been fed through the screen model.
        let mut ready = false;
        for _ in 0..150 {
            if let Some((snap, _)) = surface.screen_snapshot() {
                if snap.windows(7).any(|w| w == b"LINE-40") {
                    ready = true;
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(ready, "seq output never reached the screen model");

        // 40 lines + prompt on a 24-row screen => 17+ rows of scrollback.
        // A window 10 rows up must show lines the live screen no longer
        // holds, as a full replacement render (clear+home preamble).
        let (ansi, effective, _at_top, total) = surface.scrollback_render(10).expect("render");
        assert_eq!(effective, 10);
        assert!(total >= 10, "expected >=10 rows of scrollback, got {total}");
        assert!(
            ansi.windows(6).any(|w| w == b"\x1b[H\x1b[J".as_slice())
                || ansi.windows(6).any(|w| w == b"\x1b[J\x1b[H".as_slice())
                || ansi.starts_with(b"\x1b[m"),
            "scrollback window must be a full replacement render"
        );
        // The window shows OLDER lines than the live bottom.
        assert!(
            ansi.windows(7).any(|w| w == b"LINE-30".as_slice())
                || ansi.windows(7).any(|w| w == b"LINE-25".as_slice()),
            "scrollback window must contain scrolled-out lines"
        );

        // Clamp: asking far past the retained history reports at_top and an
        // effective offset no larger than the total.
        let (_, effective, at_top, total2) = surface.scrollback_render(1_000_000).expect("render");
        assert!(at_top);
        assert!(effective <= total2);

        // Atomicity/restore: the browse must not disturb the live screen.
        let (snap_after, _) = surface.screen_snapshot().expect("snapshot");
        assert!(
            snap_after.windows(7).any(|w| w == b"LINE-40"),
            "live screen must be untouched after a scrollback browse"
        );
        surface.hangup();
    }

    /// Paging regression guard (live-observed 2026-07-22): three successive
    /// browse windows at growing offsets must render three DIFFERENT slices
    /// of history, each older than the last. Catches any offset that gets
    /// applied but not rendered (window content identical to live screen).
    #[tokio::test]
    async fn scrollback_render_paging_returns_distinct_older_windows() {
        let surface = PtySurface::spawn(
            surface_id_from_name("sb-paging"),
            "sb-paging".into(),
            "/bin/sh",
            &[
                "-c",
                "for i in $(seq 1 300); do echo SBLINE-$i; done; sleep 5",
            ],
            80,
            24,
            None,
        )
        .expect("spawn sb-paging surface");

        let mut ready = false;
        for _ in 0..250 {
            if let Some((snap, _)) = surface.screen_snapshot() {
                if snap.windows(10).any(|w| w == b"SBLINE-300") {
                    ready = true;
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(ready, "seq output never reached the screen model");

        // Highest SBLINE-<n> number present in a render — a strictly
        // decreasing sequence across growing offsets proves each window is
        // genuinely older, not a re-render of the live screen.
        fn max_line_no(ansi: &[u8]) -> u32 {
            let text = String::from_utf8_lossy(ansi);
            text.split("SBLINE-")
                .skip(1)
                .filter_map(|rest| {
                    rest.bytes()
                        .take_while(|b| b.is_ascii_digit())
                        .fold(None, |acc: Option<u32>, b| {
                            Some(acc.unwrap_or(0) * 10 + (b - b'0') as u32)
                        })
                })
                .max()
                .unwrap_or(0)
        }

        let mut prev_max = u32::MAX;
        for offset in [32u32, 64, 96] {
            let (ansi, effective, at_top, _total) =
                surface.scrollback_render(offset).expect("render");
            assert_eq!(effective, offset, "offset {offset} must apply verbatim");
            assert!(
                !at_top,
                "offset {offset} is nowhere near 300 lines of history"
            );
            let this_max = max_line_no(&ansi);
            assert!(
                this_max > 0,
                "offset {offset}: window contains no SBLINE at all"
            );
            assert!(
                this_max < prev_max,
                "offset {offset}: window max SBLINE-{this_max} not older than \
                 previous window's SBLINE-{prev_max} — offset applied but not rendered"
            );
            prev_max = this_max;
        }
        // And every window is older than the live bottom.
        assert!(prev_max < 300);
        surface.hangup();
    }

    /// Alt-screen: scrollback browsing is meaningless there (the alt grid
    /// never accumulates scrollback — same rule as tmux), so the render is
    /// empty and terminal.
    #[tokio::test]
    async fn scrollback_render_on_alt_screen_is_empty_and_terminal() {
        let surface = PtySurface::spawn(
            surface_id_from_name("sb-alt"),
            "sb-alt".into(),
            "/bin/sh",
            &["-c", "printf '\\033[?1049halt'; sleep 5"],
            80,
            24,
            None,
        )
        .expect("spawn sb-alt surface");
        let mut on_alt = false;
        for _ in 0..100 {
            if let Some((snap, _)) = surface.screen_snapshot() {
                if snap.starts_with(b"\x1b[?1049h") {
                    on_alt = true;
                    break;
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert!(on_alt);
        let (ansi, effective, at_top, _total) = surface.scrollback_render(5).expect("render");
        assert!(ansi.is_empty());
        assert_eq!(effective, 0);
        assert!(at_top);
        surface.hangup();
    }

    /// Adversarial: a poisoned screen lock must degrade to None (callers
    /// fall back to the byte-replay path), never panic the attach handler.
    #[tokio::test]
    async fn screen_snapshot_poisoned_lock_returns_none() {
        let surface = PtySurface::spawn(
            surface_id_from_name("poison"),
            "poison".into(),
            "/bin/cat",
            &[],
            80,
            24,
            None,
        )
        .expect("spawn poison surface");

        // Poison the lock: panic while holding it.
        {
            let surface = surface.clone();
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
                let _guard = surface
                    .pty_io()
                    .expect("pty surface")
                    .screen
                    .lock()
                    .unwrap();
                panic!("deliberate poison");
            }));
        }

        assert!(
            surface.screen_snapshot().is_none(),
            "poisoned lock must yield None, not panic"
        );
        // The byte-replay fallback still works.
        let _ = surface.replay_snapshot_fresh();
        surface.hangup();
    }

    // ---- handoff to a new daemon image ----

    fn handoff_manager(name: &str, script: &str) -> (PtyManager, Arc<PtySurface>) {
        let manager = PtyManager::new();
        let surface_id = surface_id_from_name(name);
        manager.register_and_spawn_managed(
            surface_id.clone(),
            SpawnSpec {
                title: name.into(),
                command: "/bin/sh".into(),
                args: vec!["-c".into(), script.into()],
                cols: 80,
                rows: 24,
                cwd: None,
                kind: SurfaceKind::Pty,
                agent_cli: String::new(),
            },
            SurfaceLifetime::Session,
        );
        let surface = manager
            .list()
            .into_iter()
            .find(|surface| surface.surface_id == surface_id)
            .expect("surface spawned");
        (manager, surface)
    }

    fn through_a_file(
        manager: crate::peer::handoff::ManagerHandoff,
    ) -> crate::peer::handoff::ManagerHandoff {
        let bytes = crate::peer::handoff::encode(&crate::peer::handoff::DaemonHandoff {
            manager,
            workspaces: vec![],
            ephemeral_counter: 1,
            watched: vec![],
            presentation_instances: vec![],
        });
        crate::peer::handoff::decode(&bytes)
            .expect("decode")
            .manager
    }

    async fn handoff_wait(what: &str, mut done: impl FnMut() -> bool) {
        for _ in 0..1500 {
            if done() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("timed out waiting for {what}");
    }

    fn ring_bytes(surface: &PtySurface) -> Vec<u8> {
        let replay = surface.replay.lock().unwrap();
        let mut next = replay.chunks.front().map_or(0, |chunk| chunk.seq);
        let mut out = Vec::new();
        for chunk in &replay.chunks {
            assert_eq!(chunk.seq, next, "ring sequence has a gap or an overlap");
            next += chunk.bytes.len() as u64;
            out.extend_from_slice(&chunk.bytes);
        }
        out
    }

    /// The surface's screen and every scrollback window, next to the same
    /// from a screen of the same engine that was fed the whole stream in one
    /// life.
    fn assert_screen_matches_an_uninterrupted_one(surface: &PtySurface) {
        let mut witness = ScreenModel::with_engine(screen_engine(), 80, 24).unwrap();
        let stream = ring_bytes(surface);
        witness.feed(&stream, stream.len() as u64);
        let (snapshot, _) = surface.screen_snapshot().expect("screen snapshot");
        assert_eq!(
            String::from_utf8_lossy(&snapshot),
            String::from_utf8_lossy(&witness.snapshot().unwrap())
        );
        let mut offset = 24;
        loop {
            let (ansi, effective, at_top, total) = surface
                .scrollback_render(offset)
                .expect("scrollback window");
            let (witness_ansi, witness_effective, witness_total) =
                witness.scrollback_window(offset).unwrap();
            assert_eq!((effective, total), (witness_effective, witness_total));
            assert_eq!(
                String::from_utf8_lossy(&ansi),
                String::from_utf8_lossy(&witness_ansi),
                "scrollback window at offset {offset}"
            );
            if at_top {
                break;
            }
            offset += 24;
        }
        assert!(offset > 24, "the surface holds scrollback to compare");
    }

    fn numbered_lines(stream: &[u8]) -> Vec<usize> {
        String::from_utf8_lossy(stream)
            .split('#')
            .filter(|part| part.len() == 5 && part.bytes().all(|b| b.is_ascii_digit()))
            .map(|part| part.parse().unwrap())
            .collect()
    }

    const NUMBERED_LINES: usize = 20_000;

    fn numbered_script() -> String {
        format!(
            "stty -echo; i=0; while [ $i -lt {NUMBERED_LINES} ]; do \
             printf '\\033[3%dm#%05d# \\355\\225\\234\\352\\270\\200 line\\033[0m\\n' $((i%8)) $i; \
             i=$((i+1)); done; read code; exit $code"
        )
    }

    /// What a daemon does across an `exec`, minus the `exec`: stop the
    /// readers, write the handoff, read it back, carry on from it. The child
    /// keeps printing throughout, so a lost or repeated byte shows up as a
    /// gap in its numbering and a lost screen as a difference from a screen
    /// that never stopped.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_adopted_surface_keeps_its_child_sequence_and_history() {
        let (manager, surface) = handoff_manager("handoff-adopt", &numbered_script());
        let surface_id = surface.surface_id.clone();
        let pid = surface.pid();
        handoff_wait("output under way", || surface.current_byte_seq() > 60_000).await;

        if engine_refuses_handoff() {
            assert_eq!(
                manager.park_for_handoff().await.err(),
                Some(HandoffRefusal::Vt100Screen)
            );
            return;
        }
        let handoff = manager.park_for_handoff().await.expect("handoff");
        let exported = &handoff.surfaces[0];
        assert_eq!(exported.pid, pid);
        assert_eq!(
            exported.screen.as_ref().map(|screen| screen.fed_through),
            Some(exported.byte_seq),
            "the screen and the sequence counter describe the same byte"
        );
        let parked_at = exported.byte_seq;
        let decoded = through_a_file(handoff.clone());
        assert_eq!(decoded, handoff);

        // The old image is gone after an exec, destructors unrun. Here it has
        // to be leaked: dropping it would hang the child up and close the fd.
        let instance_id = manager.instance_id().to_vec();
        drop(surface);
        std::mem::forget(manager);

        let adopted = PtyManager::adopt(decoded);
        assert_eq!(adopted.instance_id(), instance_id);
        assert_eq!(
            adopted.lifetime(&surface_id),
            Some(SurfaceLifetime::Session)
        );
        assert!(adopted.specs.read().unwrap().contains_key(&surface_id));
        let surface = adopted.list().pop().expect("adopted surface");
        assert_eq!(surface.pid(), pid);
        assert!(surface.is_live());

        let last = format!("#{:05}#", NUMBERED_LINES - 1);
        handoff_wait("the child's last line", || {
            ring_bytes(&surface)
                .windows(last.len())
                .any(|window| window == last.as_bytes())
        })
        .await;
        assert!(
            surface.current_byte_seq() > parked_at,
            "output continued after the handoff"
        );
        assert_eq!(
            numbered_lines(&ring_bytes(&surface)),
            (0..NUMBERED_LINES).collect::<Vec<_>>(),
            "every line once, in order"
        );
        assert_screen_matches_an_uninterrupted_one(&surface);

        surface.write_all(b"7\n").expect("answer the read");
        handoff_wait("the child's exit", || !surface.is_live()).await;
        assert_eq!(surface.exit_info().exit_code, 7);
    }

    /// The new binary is tried on the end of each ring, not all of it.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_trial_handoff_carries_the_end_of_the_ring() {
        if engine_refuses_handoff() {
            return;
        }
        let (manager, surface) = handoff_manager("handoff-trial", &numbered_script());
        let last = format!("#{:05}#", NUMBERED_LINES - 1);
        handoff_wait("the child's last line", || {
            ring_bytes(&surface)
                .windows(last.len())
                .any(|window| window == last.as_bytes())
        })
        .await;
        let joined = |handoff: &crate::peer::handoff::ManagerHandoff| {
            let mut next = None;
            let mut bytes = Vec::new();
            for (seq, chunk) in &handoff.surfaces[0].replay {
                assert!(next.is_none_or(|next| next == *seq), "a gap at {seq}");
                next = Some(seq + chunk.len() as u64);
                bytes.extend_from_slice(chunk);
            }
            bytes
        };

        let trial = manager.handoff_trial().expect("trial");
        assert_eq!(through_a_file(trial.clone()), trial);
        let end = joined(&trial);
        let whole = joined(&manager.park_for_handoff().await.expect("handoff"));

        assert!(whole.len() > 2 * TRIAL_REPLAY_BYTES);
        assert!(!end.is_empty() && end.len() <= TRIAL_REPLAY_BYTES);
        assert!(whole.ends_with(&end));
        manager.resume_after_handoff();
        surface.write_all(b"0\n").expect("answer the read");
    }

    /// A viewer that left and input a viewer typed are what make a declared
    /// shell count among the shells a stop ends. The next image has to know
    /// both, and nothing for a surface nobody touched.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_handoff_keeps_when_a_viewer_left_and_last_typed() {
        if engine_refuses_handoff() {
            return;
        }
        let (manager, used) = handoff_manager("handoff-activity-used", "read code; exit $code");
        let untouched_id = surface_id_from_name("handoff-activity-untouched");
        manager.register_and_spawn_managed(
            untouched_id.clone(),
            SpawnSpec {
                title: "untouched".into(),
                command: "/bin/sh".into(),
                args: vec!["-c".into(), "read code; exit $code".into()],
                cols: 80,
                rows: 24,
                cwd: None,
                kind: SurfaceKind::Pty,
                agent_cli: String::new(),
            },
            SurfaceLifetime::Session,
        );
        manager.note_attached(&used.surface_id);
        manager.note_detached(&used.surface_id);
        used.note_interactive_input();
        let left = manager.detached_at_ms(&used.surface_id);
        let typed = used.last_input_unix_ms();
        assert!(left.is_some() && typed.is_some());

        let decoded = through_a_file(manager.park_for_handoff().await.expect("handoff"));
        let used_id = used.surface_id.clone();
        drop(used);
        std::mem::forget(manager);
        let adopted = PtyManager::adopt(decoded);

        let surface = |id: &[u8]| {
            adopted
                .list()
                .into_iter()
                .find(|surface| surface.surface_id == id)
                .expect("adopted surface")
        };
        assert_eq!(adopted.detached_at_ms(&used_id), left);
        assert_eq!(surface(&used_id).last_input_unix_ms(), typed);
        assert_eq!(adopted.detached_at_ms(&untouched_id), None);
        assert_eq!(surface(&untouched_id).last_input_unix_ms(), None);

        for id in [&used_id, &untouched_id] {
            let shell = surface(id);
            shell.write_all(b"0\n").expect("answer the read");
            handoff_wait("the child's exit", || !shell.is_live()).await;
        }
    }

    /// The new image restores the screen uncompressed. A surface that prints
    /// nothing after the handoff has no output to schedule a pass with, so
    /// its reader has to compress it on its own.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_adopted_quiet_surface_compresses_its_scrollback_again() {
        if engine_refuses_handoff() {
            return;
        }
        let (manager, surface) = handoff_manager(
            "handoff-compress",
            "stty -echo; i=0; while [ $i -lt 3000 ]; do printf '%079d\\n' $i; \
             i=$((i+1)); done; read code; exit $code",
        );
        let compressed = |surface: &PtySurface| {
            surface
                .memory()
                .and_then(|memory| memory.compressed_bytes)
                .unwrap_or(0)
        };
        handoff_wait("the scrollback compressed before the handoff", || {
            compressed(&surface) > 0
        })
        .await;

        let decoded = through_a_file(manager.park_for_handoff().await.expect("handoff"));
        drop(surface);
        std::mem::forget(manager);
        let adopted = PtyManager::adopt(decoded);
        let surface = adopted.list().pop().expect("adopted surface");

        handoff_wait("the adopted scrollback compressed", || {
            compressed(&surface) > 0
        })
        .await;

        surface.write_all(b"0\n").expect("answer the read");
        handoff_wait("the child's exit", || !surface.is_live()).await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_parked_input_queue_keeps_what_it_accepts_until_it_resumes() {
        let (manager, surface) =
            handoff_manager("handoff-input", "stty raw -echo; echo ready; exec cat");
        let shows = |text: &str| {
            let text = text.as_bytes().to_vec();
            let surface = surface.clone();
            move || ring_bytes(&surface).ends_with(&text)
        };
        handoff_wait("the child", shows("ready\n")).await;
        surface.accept_input(b"one").expect("first input");
        handoff_wait("the first input", shows("one")).await;

        manager.park_input();
        let refused = surface.accept_input(b"refused").expect_err("parked");
        assert_eq!(refused.kind(), std::io::ErrorKind::WouldBlock);
        surface.send_input(b"two".to_vec(), |_| {});
        surface.has_input_room().await;
        assert_eq!(
            manager.unwritten_input(),
            [(surface.surface_id.clone(), b"two".to_vec())]
        );

        manager.resume_after_handoff();
        surface.send_input(b"three".to_vec(), |_| {});
        handoff_wait("the rest", shows("onetwothree")).await;
        assert!(manager.unwritten_input().is_empty());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn input_is_written_once_the_system_has_a_thread_for_it_again() {
        let (_manager, surface) = handoff_manager(
            "handoff-input-thread",
            "stty raw -echo; echo ready; sleep 1; exec cat",
        );
        handoff_wait("the child", || ring_bytes(&surface).ends_with(b"ready\n")).await;
        let pty = surface.pty_io().expect("a PTY");
        pty.input.refused_writers.store(2, Ordering::Release);
        let mut input = vec![b'x'; 100_000];
        input.extend_from_slice(b"<end>");
        surface.send_input(input, |_| {});
        handoff_wait("the input", || ring_bytes(&surface).ends_with(b"x<end>")).await;
        assert_eq!(pty.input.refused_writers.load(Ordering::Acquire), 0);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_child_that_takes_no_input_bounds_what_is_queued_for_it() {
        let (manager, surface) = handoff_manager(
            "handoff-input-full",
            "stty raw -echo; echo ready; exec sleep 600",
        );
        handoff_wait("the child", || ring_bytes(&surface).ends_with(b"ready\n")).await;
        surface.send_input(vec![b'x'; PTY_INPUT_LIMIT + 1024 * 1024], |_| {});
        let room = tokio::time::timeout(Duration::from_millis(200), surface.has_input_room());
        assert!(room.await.is_err(), "the queue is over its limit");
        assert!(surface.accept_input(b"more").is_err());
        let waiting = tokio::spawn({
            let surface = surface.clone();
            async move { surface.has_input_room().await }
        });
        manager.park_input();
        tokio::time::timeout(Duration::from_secs(5), waiting)
            .await
            .expect("a handoff lets the connection go on")
            .expect("join");
    }

    /// A handoff that is called off (the new binary refused the trial, or
    /// `exec` failed) must leave the old image as it was: same readers'
    /// position, no gap, nothing reported finished.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_called_off_handoff_reads_on_without_a_gap() {
        let (manager, surface) = handoff_manager("handoff-resume", &numbered_script());
        handoff_wait("output under way", || surface.current_byte_seq() > 60_000).await;

        if engine_refuses_handoff() {
            // This engine calls off every handoff itself, after the readers
            // have parked: they must read on just the same.
            assert_eq!(
                manager.park_for_handoff().await.err(),
                Some(HandoffRefusal::Vt100Screen)
            );
        } else {
            manager.park_for_handoff().await.expect("handoff");
            let parked_at = surface.current_byte_seq();
            tokio::time::sleep(Duration::from_millis(150)).await;
            assert_eq!(
                surface.current_byte_seq(),
                parked_at,
                "a parked reader reads nothing"
            );
            assert!(!*surface.output_finished.borrow());
            manager.resume_after_handoff();
        }

        let last = format!("#{:05}#", NUMBERED_LINES - 1);
        handoff_wait("the child's last line", || {
            ring_bytes(&surface)
                .windows(last.len())
                .any(|window| window == last.as_bytes())
        })
        .await;
        assert_eq!(
            numbered_lines(&ring_bytes(&surface)),
            (0..NUMBERED_LINES).collect::<Vec<_>>()
        );
        assert_screen_matches_an_uninterrupted_one(&surface);
        assert!(surface.is_live());
        assert!(manager.remove(&surface.surface_id));
    }

    /// An agent child that prints `ready`, then after one input line an
    /// unterminated `half`, then echoes every further line.
    const AGENT_HANDOFF_SCRIPT: &str = "printf 'ready\\n'; IFS= read -r first; printf 'half'; \
         while IFS= read -r line; do printf '%s\\n' \"-$line\"; done";

    /// After an `exec` only the numbers the handoff names are open, each
    /// once. In one process the parked old image still owns its own, so the
    /// new image is given copies of them.
    fn agent_pipes_copied(handoff: &mut crate::peer::handoff::ManagerHandoff) {
        for agent in &mut handoff.agents {
            for fd in [
                &mut agent.stdin_fd,
                &mut agent.stdout_fd,
                &mut agent.stderr_fd,
            ] {
                if *fd >= 0 {
                    *fd = unsafe { libc::fcntl(*fd, libc::F_DUPFD_CLOEXEC, 0) };
                    assert!(*fd >= 0, "copy an agent pipe");
                }
            }
        }
    }

    fn agent_handoff_surface(key: &str) -> (PtyManager, Arc<PtySurface>) {
        let manager = PtyManager::new();
        let outcome = manager
            .ensure(key, &agent_ensure_spec(AGENT_HANDOFF_SCRIPT))
            .expect("ensure agent surface");
        let surface = outcome.surface.clone();
        (manager, surface)
    }

    /// What a daemon does across an `exec` for an agent surface: the writer
    /// stops between inputs and the reader between reads, and the next
    /// image carries on with the same child, the queued input and the
    /// output that had no newline yet.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_adopted_agent_surface_keeps_its_child_input_and_output() {
        let (manager, surface) = agent_handoff_surface("agent-handoff-adopt");
        let surface_id = surface.surface_id.clone();
        let pid = surface.pid();
        handoff_wait("ready", || ring_bytes(&surface).ends_with(b"ready\n")).await;
        surface.write_all(b"one\n").expect("first input");
        // `half` has no newline, so it stays with the reader.
        tokio::time::sleep(Duration::from_millis(500)).await;

        // A writer that stops before an input is queued for it: the input
        // stays queued and goes with the handoff.
        let agent = surface.agent_io().expect("agent surface");
        assert!(agent.input.park(READER_PARK_TIMEOUT));
        agent.input.state().queue.push_back(b"two\n".to_vec());
        let mut handoff = manager.park_for_handoff().await.expect("handoff");
        assert!(handoff.surfaces.is_empty());
        let exported = &handoff.agents[0];
        assert_eq!(exported.pid, pid);
        assert_eq!(exported.stdout_pending, b"half");
        assert_eq!(exported.pending_inputs, vec![b"two\n".to_vec()]);
        assert_eq!(exported.agent_cli, "codex");
        assert_eq!(exported.byte_seq, surface.current_byte_seq());
        let parked_at = exported.byte_seq;
        let err = surface
            .write_all(b"lost\n")
            .expect_err("a parked surface refuses input it could not carry");
        assert_eq!(err.kind(), std::io::ErrorKind::WouldBlock);

        agent_pipes_copied(&mut handoff);
        let decoded = through_a_file(handoff.clone());
        assert_eq!(decoded, handoff);
        drop(surface);
        std::mem::forget(manager);

        let adopted = PtyManager::adopt(decoded);
        let surface = adopted.list().pop().expect("adopted agent surface");
        assert_eq!(surface.kind(), SurfaceKind::Agent);
        assert_eq!(surface.surface_id, surface_id);
        assert_eq!(surface.pid(), pid);
        assert!(surface.is_live());
        assert_eq!(surface.current_byte_seq(), parked_at);
        assert!(
            adopted.ensured.read().unwrap().contains_key(&surface_id),
            "the ensure record that names the agent surface goes with it"
        );

        handoff_wait("the queued input's answer", || {
            ring_bytes(&surface).ends_with(b"half-two\n")
        })
        .await;
        surface
            .write_all(b"three\n")
            .expect("input after the handoff");
        handoff_wait("an answer after the handoff", || {
            ring_bytes(&surface).ends_with(b"ready\nhalf-two\n-three\n")
        })
        .await;
        assert!(adopted.remove(&surface_id));
    }

    /// A called-off handoff leaves an agent surface as it was: the reader
    /// reads on from where it stopped and the writer takes input again.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_called_off_agent_handoff_reads_and_writes_on() {
        let (manager, surface) = agent_handoff_surface("agent-handoff-resume");
        handoff_wait("ready", || ring_bytes(&surface).ends_with(b"ready\n")).await;
        surface.write_all(b"one\n").expect("first input");
        tokio::time::sleep(Duration::from_millis(300)).await;

        let handoff = manager.park_for_handoff().await.expect("handoff");
        assert_eq!(handoff.agents.len(), 1);
        assert!(surface.write_all(b"refused\n").is_err());
        manager.resume_after_handoff();

        surface.write_all(b"two\n").expect("input after resuming");
        handoff_wait("the answer", || {
            ring_bytes(&surface).ends_with(b"ready\nhalf-two\n")
        })
        .await;
        assert!(surface.is_live());
        assert!(manager.remove(&surface.surface_id));
    }

    /// The handoff lands inside an escape sequence: the child has written
    /// the first half of an SGR and waits for input before the second.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_handoff_inside_an_escape_sequence_keeps_the_sequence() {
        let (manager, surface) = handoff_manager(
            "handoff-mid-sequence",
            "stty -echo; i=0; while [ $i -lt 100 ]; do echo \"line $i\"; i=$((i+1)); done; \
             printf 'before\\033[38;5;1'; read go; printf '96mGREEN\\033[0m\\ndone\\n'; read code",
        );
        // The reader's filter holds an unfinished sequence back until it
        // knows what it is, so the ring ends before the escape.
        handoff_wait("the first half of the sequence", || {
            ring_bytes(&surface).ends_with(b"before")
        })
        .await;
        tokio::time::sleep(Duration::from_millis(100)).await;

        if engine_refuses_handoff() {
            assert_eq!(
                manager.park_for_handoff().await.err(),
                Some(HandoffRefusal::Vt100Screen)
            );
            return;
        }
        let handoff = manager.park_for_handoff().await.expect("handoff");
        assert_eq!(handoff.surfaces[0].filter_pending, b"\x1b[38;5;1");
        assert_ne!(handoff.surfaces[0].filter_state, 0);
        let decoded = through_a_file(handoff);
        drop(surface);
        std::mem::forget(manager);
        let adopted = PtyManager::adopt(decoded);
        let surface = adopted.list().pop().expect("adopted surface");

        surface.write_all(b"go\n").expect("release the second half");
        handoff_wait("the second half", || {
            ring_bytes(&surface).ends_with(b"done\r\n")
        })
        .await;
        assert_screen_matches_an_uninterrupted_one(&surface);
        let text = surface.screen_text().expect("screen text");
        assert!(text.contains("beforeGREEN\n"), "{text:?}");
        assert!(adopted.remove(&surface.surface_id));
    }

    /// A screen state the next image cannot read costs the exact screen, not
    /// the surface: the child, the ring and the sequence carry on, and the
    /// screen is rebuilt from the ring.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_unreadable_screen_state_still_adopts_the_surface() {
        let (manager, surface) = handoff_manager(
            "handoff-bad-screen",
            "stty -echo; echo hello-from-before; read code; echo after-$code; read code",
        );
        handoff_wait("first output", || {
            ring_bytes(&surface).ends_with(b"hello-from-before\r\n")
        })
        .await;
        if engine_refuses_handoff() {
            assert_eq!(
                manager.park_for_handoff().await.err(),
                Some(HandoffRefusal::Vt100Screen)
            );
            return;
        }
        let mut handoff = manager.park_for_handoff().await.expect("handoff");
        handoff.surfaces[0]
            .screen
            .as_mut()
            .unwrap()
            .state
            .truncate(40);
        drop(surface);
        std::mem::forget(manager);

        let adopted = PtyManager::adopt(handoff);
        let surface = adopted.list().pop().expect("adopted surface");
        assert!(surface
            .screen_text()
            .expect("screen text")
            .contains("hello-from-before"));
        surface.write_all(b"x\n").expect("write");
        handoff_wait("output after adoption", || {
            ring_bytes(&surface).ends_with(b"after-x\r\n")
        })
        .await;
        assert!(adopted.remove(&surface.surface_id));
    }

    /// A live upgrade keeps an ensured process and its seq space, so the
    /// adopted surface reports the ensure instance it had before.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn an_adopted_ensured_surface_keeps_its_instance() {
        let manager = PtyManager::new();
        let outcome = manager
            .ensure("handoff-ensured", &ensure_spec())
            .expect("create");
        let surface_id = outcome.surface_id.clone();
        if engine_refuses_handoff() {
            assert!(manager.remove(&surface_id));
            return;
        }
        let handoff = manager.park_for_handoff().await.expect("handoff");
        let decoded = through_a_file(handoff);
        let instance_id = outcome.instance_id.clone();
        drop(outcome);
        std::mem::forget(manager);

        let adopted = PtyManager::adopt(decoded);
        let surface = adopted
            .list()
            .into_iter()
            .find(|surface| surface.surface_id == surface_id)
            .expect("adopted surface");
        assert_eq!(surface.ensure_instance(), instance_id.as_slice());
        assert!(adopted.remove(&surface_id));
    }

    /// A handoff naming an fd that is not a PTY adopts nothing for that
    /// surface and still returns a manager.
    #[tokio::test]
    async fn a_surface_whose_fd_is_not_a_pty_is_left_out() {
        let file = std::fs::File::open("/dev/null").unwrap();
        let handoff = crate::peer::handoff::ManagerHandoff {
            instance_id: vec![3; 16],
            surfaces: vec![crate::peer::handoff::SurfaceHandoff {
                surface_id: surface_id_from_name("handoff-not-a-pty"),
                title: "x".into(),
                workspace_name: "peer-host".into(),
                cols: 80,
                rows: 24,
                cwd: "/".into(),
                spawned_at_unix_secs: 0,
                byte_seq: 0,
                master_fd: file.as_raw_fd(),
                pid: std::process::id() as i32,
                process_group: std::process::id() as i32,
                process_start_time: None,
                modes: vec![],
                replay: vec![],
                screen: None,
                filter_state: 0,
                filter_pending: vec![],
                spec: None,
                lifetime: None,
            }],
            exited: vec![],
            ensured: vec![],
            agents: vec![],
            activity: vec![],
            unwritten_input: vec![],
            viewer_unread: vec![],
        };
        let adopted = PtyManager::adopt(handoff);
        assert!(adopted.list().is_empty());
        assert_eq!(adopted.instance_id(), [3; 16]);
    }
}
