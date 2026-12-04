use serde::Deserialize;
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use crate::tokens::iso8601_to_unix;

/// One Codex rollout session's current cumulative usage.
#[derive(Debug, Clone)]
struct CodexSession {
    cwd: String,
    /// Session start time (Unix seconds), from the `session_meta` payload's
    /// own `timestamp` field. Used for proc-start correlation (R4 v3).
    started_at: i64,
    /// `total_token_usage.input_tokens` from the latest `token_count` event.
    input: u64,
    /// `output_tokens + reasoning_output_tokens` — reasoning is billed output.
    output: u64,
    /// `cached_input_tokens` — surfaced as cache_read to mirror Claude's 4-tuple.
    cache_read: u64,
}

#[derive(Default)]
struct CodexState {
    /// rollout file path → parsed session usage.
    sessions: HashMap<PathBuf, CodexSession>,
    /// rollout file path → byte offset already consumed (incremental parsing).
    file_positions: HashMap<PathBuf, u64>,
}

/// Tracks Codex token usage by parsing rollout JSONL logs under
/// `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`.
///
/// Each rollout file's first line is a `session_meta` (cwd + start timestamp);
/// every `token_count` `event_msg` carries the session's cumulative
/// `total_token_usage`, so the most recent one wins. This replaces the old
/// `state_5.sqlite` reader, which only exposed `total_tokens` (input + output
/// + reasoning lumped together) and forced a misleading "0 in" sidebar value.
///
/// Same incremental-parse model as the Claude `UsageTracker`; the 2s codex
/// broadcaster tick is the poll that drives `scan()`.
/// What one panel is running: its rollout file, and the totals that session
/// has booked. Named because both public views destructure it.
type PanelCorrelation = HashMap<String, (PathBuf, (u64, u64, u64, u64))>;

pub struct CodexUsageTracker {
    sessions_dir: PathBuf,
    state: Arc<Mutex<CodexState>>,
}

// ── rollout JSONL structures ──

#[derive(Debug, Deserialize)]
struct RolloutLine {
    #[serde(rename = "type")]
    line_type: String,
    payload: Option<RolloutPayload>,
}

#[derive(Debug, Deserialize)]
struct RolloutPayload {
    // session_meta fields
    cwd: Option<String>,
    timestamp: Option<String>,
    originator: Option<String>,
    // event_msg fields
    #[serde(rename = "type")]
    event_type: Option<String>,
    info: Option<TokenCountInfo>,
}

#[derive(Debug, Deserialize)]
struct TokenCountInfo {
    total_token_usage: Option<CodexTokenUsage>,
}

#[derive(Debug, Deserialize)]
struct CodexTokenUsage {
    #[serde(default)]
    input_tokens: u64,
    #[serde(default)]
    cached_input_tokens: u64,
    #[serde(default)]
    output_tokens: u64,
    #[serde(default)]
    reasoning_output_tokens: u64,
}

impl CodexUsageTracker {
    /// Returns Some if `~/.codex/sessions/` exists, None otherwise.
    pub fn new() -> Option<Self> {
        let sessions_dir = dirs::home_dir()?.join(".codex").join("sessions");
        if sessions_dir.is_dir() {
            Some(Self {
                sessions_dir,
                state: Arc::new(Mutex::new(CodexState::default())),
            })
        } else {
            None
        }
    }

    /// Incrementally parse every rollout JSONL file under `sessions_dir`.
    fn scan(&self) -> anyhow::Result<()> {
        let mut files = Vec::new();
        collect_rollout_files(&self.sessions_dir, &mut files, 0);

        let mut state = self.state.lock().unwrap();
        // Drop state for files that no longer exist.
        state.file_positions.retain(|p, _| p.exists());
        state.sessions.retain(|p, _| p.exists());

        for path in files {
            if let Err(e) = scan_rollout_file(&mut state, &path) {
                tracing::debug!("codex.token.parse.skip path={} err={e}", path.display());
            }
        }
        Ok(())
    }

    /// Per-panel token totals correlated by process start time, with a PID
    /// tiebreaker for same-second spawns (R4 v3).
    ///
    /// `panes`: (panel_id, cwd, proc_start_unix, pid) from PaneTracker.
    ///
    /// Within one cwd, panes sorted by (proc_start, pid) zip 1:1 against
    /// rollout sessions sorted by (started_at, rollout_path). The rollout file
    /// name embeds the start timestamp, so the path is a stable chronological
    /// tiebreak. The 300s `MAX_DIFF` guard drops stale sessions.
    ///
    /// Returns: panel_id → (input, output, cache_read, cache_write). Codex has
    /// no cache-write concept, so cache_write is always 0.
    pub fn snapshot_by_panel(
        &self,
        panes: &[(String, String, i64, u32)],
    ) -> anyhow::Result<HashMap<String, (u64, u64, u64, u64)>> {
        Ok(self
            .correlate_panels(panes)?
            .into_iter()
            .map(|(panel_id, (_rollout, tokens))| (panel_id, tokens))
            .collect())
    }

    /// The session each panel is running, by the same correlation the token
    /// totals above use. See `UsageTracker::sessions_by_panel` for why the
    /// mobile listener cannot get this from the pane's own environment.
    ///
    /// The id is the rollout file's trailing UUID, which is what
    /// `CODEX_THREAD_ID` holds and what the transcript reader searches file
    /// names for.
    ///
    /// Returns: panel_id → session_id.
    pub fn sessions_by_panel(
        &self,
        panes: &[(String, String, i64, u32)],
    ) -> anyhow::Result<HashMap<String, String>> {
        Ok(self
            .correlate_panels(panes)?
            .into_iter()
            .filter_map(|(panel_id, (rollout, _tokens))| {
                rollout_session_id(&rollout).map(|id| (panel_id, id))
            })
            .collect())
    }

    /// The session a running Codex process is writing, named by the rollout
    /// file it holds open.
    pub fn session_for_pid(&self, pid: u32) -> Option<String> {
        self.rollout_for_pid(pid)
            .and_then(|rollout| rollout_session_id(&rollout))
    }

    fn rollout_for_pid(&self, pid: u32) -> Option<PathBuf> {
        open_rollout(&self.sessions_dir, crate::proc_files::open_file_paths(pid))
    }

    /// Both public views come from one walk so they can never disagree about
    /// which session a panel is running.
    fn correlate_panels(
        &self,
        panes: &[(String, String, i64, u32)],
    ) -> anyhow::Result<PanelCorrelation> {
        self.correlate_panels_with(panes, &|pid| self.rollout_for_pid(pid))
    }

    /// The rollout a process holds open wins over inference. Directory and
    /// start-time pairing is the fallback, and it cannot place a resumed
    /// session, whose rollout began before its process did.
    fn correlate_panels_with(
        &self,
        panes: &[(String, String, i64, u32)],
        pinned_rollout: &dyn Fn(u32) -> Option<PathBuf>,
    ) -> anyhow::Result<PanelCorrelation> {
        self.scan()?;
        // Resolved before the lock: the lookup asks the kernel per descriptor.
        let pinned: HashMap<&str, PathBuf> = panes
            .iter()
            .filter_map(|(panel_id, _, _, pid)| {
                pinned_rollout(*pid).map(|rollout| (panel_id.as_str(), rollout))
            })
            .collect();
        const MAX_DIFF: i64 = 300;
        let state = self.state.lock().unwrap();

        // (started_at, rollout_path, tokens) grouped by cwd.
        let mut sessions_by_cwd: HashMap<&str, Vec<(i64, &Path, (u64, u64, u64, u64))>> =
            HashMap::new();
        let claimed: std::collections::HashSet<&Path> =
            pinned.values().map(PathBuf::as_path).collect();
        for (path, s) in &state.sessions {
            if claimed.contains(path.as_path()) {
                continue;
            }
            sessions_by_cwd.entry(s.cwd.as_str()).or_default().push((
                s.started_at,
                path.as_path(),
                (s.input, s.output, s.cache_read, 0),
            ));
        }
        for v in sessions_by_cwd.values_mut() {
            v.sort_unstable_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(b.1)));
        }

        // Group panes by cwd.
        let mut panes_by_cwd: HashMap<&str, Vec<(&str, i64, u32)>> = HashMap::new();
        for (panel_id, cwd, proc_start, pid) in panes {
            if pinned.contains_key(panel_id.as_str()) {
                continue;
            }
            panes_by_cwd.entry(cwd.as_str()).or_default().push((
                panel_id.as_str(),
                *proc_start,
                *pid,
            ));
        }

        let mut by_panel: PanelCorrelation = pinned
            .iter()
            .map(|(&panel_id, rollout)| {
                // A rollout with no token_count event yet has booked nothing.
                let tokens = state
                    .sessions
                    .get(rollout)
                    .map(|s| (s.input, s.output, s.cache_read, 0))
                    .unwrap_or_default();
                (panel_id.to_string(), (rollout.clone(), tokens))
            })
            .collect();
        for (cwd, mut cwd_panes) in panes_by_cwd {
            let Some(cwd_sessions) = sessions_by_cwd.get(cwd) else {
                continue;
            };
            // Spawn order: earlier proc_start first, PID breaks the same-second tie.
            cwd_panes.sort_unstable_by_key(|&(_, proc_start, pid)| (proc_start, pid));
            // Drop stale sessions not near any pane (keeps the index-zip aligned).
            let relevant: Vec<&(i64, &Path, (u64, u64, u64, u64))> = cwd_sessions
                .iter()
                .filter(|(started, _, _)| {
                    cwd_panes
                        .iter()
                        .any(|&(_, proc_start, _)| (started - proc_start).abs() <= MAX_DIFF)
                })
                .collect();
            for (i, &(panel_id, proc_start, _pid)) in cwd_panes.iter().enumerate() {
                let Some(&&(started, path, tokens)) = relevant.get(i) else {
                    continue;
                };
                if (started - proc_start).abs() > MAX_DIFF {
                    continue;
                }
                by_panel.insert(panel_id.to_string(), (path.to_path_buf(), tokens));
            }
        }
        Ok(by_panel)
    }
}

/// The rollout a codex process holds open under `~/.codex/sessions`, and
/// the session id its name carries.
pub fn open_rollout_of(pid: u32) -> Option<(PathBuf, String)> {
    let sessions_dir = canonical_sessions_dir()?;
    let rollout = open_rollout(&sessions_dir, crate::proc_files::open_file_paths(pid))?;
    let session_id = rollout_session_id(&rollout)?;
    Some((rollout, session_id))
}

/// A value rebuilt at most once per `ttl`: callers inside the window share
/// the last one, and one rebuilding holds the others until it is done, so a
/// burst of requests costs one build.
pub struct Recent<T> {
    ttl: std::time::Duration,
    slot: Mutex<Option<(std::time::Instant, Arc<T>)>>,
}

impl<T> Recent<T> {
    pub fn new(ttl: std::time::Duration) -> Self {
        Self {
            ttl,
            slot: Mutex::new(None),
        }
    }

    /// `build` gets the value it replaces, to carry over what does not change.
    pub fn get(&self, now: std::time::Instant, build: impl FnOnce(Option<&T>) -> T) -> Arc<T> {
        let mut slot = self
            .slot
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some((at, value)) = slot.as_ref() {
            // `now` is read before the lock, so a request that waited on a
            // build can carry an instant earlier than the one it stored.
            if now < *at || now.duration_since(*at) < self.ttl {
                return Arc::clone(value);
            }
        }
        let value = Arc::new(build(slot.as_ref().map(|(_, value)| value.as_ref())));
        *slot = Some((now, Arc::clone(&value)));
        value
    }
}

/// What a codex pane's background answer reads about the host: the process
/// table, the rollouts codex processes hold open, and their first lines.
/// Every pane asks every 2 s, so this is built once for all of them.
pub struct CodexHostView {
    pub table: crate::proc_children::ProcessTable,
    /// Each rollout a `codex` process holds open, with that process.
    pub held: Vec<(u32, PathBuf)>,
    /// `rollout_meta` of each held rollout. A rollout's first line never
    /// changes, so it is read once while the file stays open.
    pub meta: HashMap<PathBuf, Option<(String, i64)>>,
}

impl CodexHostView {
    pub fn build(previous: Option<&CodexHostView>) -> Self {
        let table = crate::proc_children::ProcessTable::scan();
        let held = open_rollouts_of(&table.named("codex"));
        Self::with(table, held, previous, rollout_meta)
    }

    fn with(
        table: crate::proc_children::ProcessTable,
        held: Vec<(u32, PathBuf)>,
        previous: Option<&CodexHostView>,
        read_meta: impl Fn(&Path) -> Option<(String, i64)>,
    ) -> Self {
        let meta = held
            .iter()
            .map(|(_, path)| {
                let known = previous.and_then(|view| view.meta.get(path)).cloned();
                (path.clone(), known.unwrap_or_else(|| read_meta(path)))
            })
            .collect();
        Self { table, held, meta }
    }

    /// The one rollout `pid` holds open, as `open_rollout_of` reads it; for
    /// a process not named `codex` that is a read of its open files now.
    pub fn sole_rollout_of(&self, pid: u32) -> Option<(PathBuf, String)> {
        if !self.table.named("codex").contains(&pid) {
            return open_rollout_of(pid);
        }
        let mut paths = self
            .held
            .iter()
            .filter(|(holder, _)| *holder == pid)
            .map(|(_, path)| path);
        let first = paths.next()?;
        if !paths.all(|other| other == first) {
            return None;
        }
        Some((first.clone(), rollout_session_id(first)?))
    }

    /// (path, cwd, start) of every held interactive rollout that no process
    /// in `pane_pids` holds itself. A TUI that runs its thread in-process is
    /// that thread's pane, so its rollout is not another pane's to take.
    pub fn interactive_rollouts(&self, pane_pids: &[u32]) -> Vec<(PathBuf, String, i64)> {
        let mut seen: Vec<(PathBuf, String, i64)> = Vec::new();
        for (path, meta) in &self.meta {
            let held_by_pane = self
                .held
                .iter()
                .any(|(holder, held)| held == path && pane_pids.contains(holder));
            if let (Some((cwd, started)), false) = (meta, held_by_pane) {
                seen.push((path.clone(), cwd.clone(), *started));
            }
        }
        seen.sort();
        seen
    }
}

/// `~/.codex/sessions` as the kernel names the files open under it: macOS
/// reports `/private/var/...` for a home under the `/var` link.
fn canonical_sessions_dir() -> Option<PathBuf> {
    let dir = dirs::home_dir()?.join(".codex").join("sessions");
    Some(dir.canonicalize().unwrap_or(dir))
}

/// The cwd and start (Unix seconds) a rollout's first line records, for a
/// thread an interactive codex runs. A `codex exec` started by some other
/// agent writes another `originator`; a rollout with none predates the field.
pub fn rollout_meta(path: &Path) -> Option<(String, i64)> {
    use std::io::Read;
    let file = std::fs::File::open(path).ok()?;
    let mut line = String::new();
    BufReader::new(file.take(1 << 20))
        .read_line(&mut line)
        .ok()?;
    let parsed: RolloutLine = serde_json::from_str(line.trim()).ok()?;
    if parsed.line_type != "session_meta" {
        return None;
    }
    let payload = parsed.payload?;
    if payload
        .originator
        .as_deref()
        .is_some_and(|origin| origin != "codex-tui")
    {
        return None;
    }
    let started = iso8601_to_unix(payload.timestamp.as_deref()?)?;
    Some((payload.cwd?, started))
}

/// Every rollout under `~/.codex/sessions` that one of `pids` holds open,
/// with the process holding it.
pub fn open_rollouts_of(pids: &[u32]) -> Vec<(u32, PathBuf)> {
    let Some(sessions_dir) = canonical_sessions_dir() else {
        return Vec::new();
    };
    let mut found: Vec<(u32, PathBuf)> = pids
        .iter()
        .flat_map(|pid| {
            crate::proc_files::open_file_paths(*pid)
                .into_iter()
                .filter(|path| is_rollout_under(&sessions_dir, path))
                .map(move |path| (*pid, path))
        })
        .collect();
    found.sort();
    found.dedup();
    found
}

/// A codex pane that is a client of a shared app-server: of the rollouts
/// that server holds open in the pane's directory, the newest that started
/// after the pane did and before any later codex pane there did. The server
/// keeps a thread's rollout open after `/new` leaves it, and a TUI shows one
/// thread at a time, the newest.
/// `panes`: (cwd, process start) of every codex pane, this one included.
pub fn shared_rollout_for(
    cwd: &str,
    started: i64,
    panes: &[(String, i64)],
    rollouts: &[(PathBuf, String, i64)],
) -> Option<PathBuf> {
    // Pane starts are whole seconds, and on Linux they count from the
    // whole-second `btime`, so a rollout written right after its pane can
    // read up to a second earlier. A wider slack hands a new pane the open
    // rollout of a run that started just before it.
    const SLACK: i64 = 1;
    rollouts
        .iter()
        .filter(|(_, rollout_cwd, rollout_start)| {
            rollout_cwd == cwd
                && *rollout_start >= started - SLACK
                && !panes.iter().any(|(pane_cwd, pane_start)| {
                    pane_cwd == cwd && *pane_start > started && *pane_start <= rollout_start + SLACK
                })
        })
        .max_by_key(|(_, _, rollout_start)| *rollout_start)
        .map(|(path, _, _)| path.clone())
}

fn is_rollout_under(sessions_dir: &Path, path: &Path) -> bool {
    path.starts_with(sessions_dir)
        && path.extension().is_some_and(|ext| ext == "jsonl")
        && path
            .file_name()
            .and_then(|name| name.to_str())
            .is_some_and(|name| name.starts_with("rollout-"))
}

/// The session id a rollout's file name carries.
pub fn session_id_of(path: &Path) -> Option<String> {
    rollout_session_id(path)
}

/// The one rollout under `sessions_dir` among a process's open files. None
/// when there is none or several: an app-server hosting more than one thread
/// does not say which belongs to the pane.
fn open_rollout(sessions_dir: &Path, open_files: Vec<PathBuf>) -> Option<PathBuf> {
    let mut rollouts = open_files.into_iter().filter(|path| {
        path.starts_with(sessions_dir)
            && path.extension().is_some_and(|ext| ext == "jsonl")
            && path
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with("rollout-"))
    });
    let first = rollouts.next()?;
    rollouts.all(|other| other == first).then_some(first)
}

/// The session UUID a rollout file name ends with.
///
/// `rollout-<ISO timestamp>-<uuid>.jsonl`, where the timestamp itself is
/// dash-separated — so the split has to come from the fixed 36-character UUID
/// at the end rather than from counting dashes.
fn rollout_session_id(path: &Path) -> Option<String> {
    const UUID_LEN: usize = 36;
    let stem = path.file_stem()?.to_str()?;
    let candidate = stem.get(stem.len().checked_sub(UUID_LEN)?..)?;
    let shaped = candidate.len() == UUID_LEN
        && candidate.chars().enumerate().all(|(i, c)| match i {
            8 | 13 | 18 | 23 => c == '-',
            _ => c.is_ascii_hexdigit(),
        });
    shaped.then(|| candidate.to_string())
}

/// Recursively collect `rollout-*.jsonl` files. Depth-capped as a guard; the
/// real layout is `YYYY/MM/DD/` (depth 3).
fn collect_rollout_files(dir: &Path, out: &mut Vec<PathBuf>, depth: u32) {
    if depth > 5 {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_rollout_files(&path, out, depth + 1);
        } else if path
            .file_name()
            .and_then(|n| n.to_str())
            .map(|n| n.starts_with("rollout-") && n.ends_with(".jsonl"))
            .unwrap_or(false)
        {
            out.push(path);
        }
    }
}

/// Incrementally parse one rollout file from its last consumed byte offset.
fn scan_rollout_file(state: &mut CodexState, path: &Path) -> anyhow::Result<()> {
    let file_len = std::fs::metadata(path)?.len();
    let mut offset = state.file_positions.get(path).copied().unwrap_or(0);

    if file_len < offset {
        // Truncated/rotated — restart from the top.
        state.sessions.remove(path);
        offset = 0;
    }
    if file_len == offset {
        return Ok(());
    }

    let file = std::fs::File::open(path)?;
    let mut reader = BufReader::new(file);
    reader.seek(SeekFrom::Start(offset))?;

    let mut line_buf = String::new();
    while reader.read_line(&mut line_buf)? > 0 {
        let trimmed = line_buf.trim();
        if !trimmed.is_empty() {
            if let Ok(line) = serde_json::from_str::<RolloutLine>(trimmed) {
                apply_rollout_line(state, path, &line);
            }
        }
        line_buf.clear();
    }

    let new_offset = reader.stream_position()?;
    state.file_positions.insert(path.to_path_buf(), new_offset);
    Ok(())
}

/// Fold one parsed rollout line into the per-session state.
fn apply_rollout_line(state: &mut CodexState, path: &Path, line: &RolloutLine) {
    let Some(payload) = &line.payload else {
        return;
    };
    match line.line_type.as_str() {
        "session_meta" => {
            let (Some(cwd), Some(ts)) = (&payload.cwd, &payload.timestamp) else {
                return;
            };
            let started_at = iso8601_to_unix(ts).unwrap_or(0);
            state.sessions.insert(
                path.to_path_buf(),
                CodexSession {
                    cwd: cwd.clone(),
                    started_at,
                    input: 0,
                    output: 0,
                    cache_read: 0,
                },
            );
        }
        "event_msg" => {
            if payload.event_type.as_deref() != Some("token_count") {
                return;
            }
            let Some(usage) = payload
                .info
                .as_ref()
                .and_then(|i| i.total_token_usage.as_ref())
            else {
                return;
            };
            // total_token_usage is cumulative — the latest event wins.
            if let Some(session) = state.sessions.get_mut(path) {
                session.input = usage.input_tokens;
                session.output = usage.output_tokens + usage.reasoning_output_tokens;
                session.cache_read = usage.cached_input_tokens;
            }
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    const META: &str = r#"{"timestamp":"2026-01-01T00:00:00.000Z","type":"session_meta","payload":{"id":"x","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/c"}}"#;

    /// Write a minimal rollout file: one session_meta + one token_count event.
    /// `usage` = (input_tokens, cached_input_tokens, output_tokens, reasoning_output_tokens).
    fn write_rollout(
        dir: &Path,
        name: &str,
        cwd: &str,
        started_iso: &str,
        usage: (u64, u64, u64, u64),
    ) -> PathBuf {
        let path = dir.join(name);
        let meta = format!(
            r#"{{"timestamp":"2026-01-01T00:00:00.000Z","type":"session_meta","payload":{{"id":"x","timestamp":"{started_iso}","cwd":"{cwd}"}}}}"#
        );
        let tc = format!(
            r#"{{"timestamp":"2026-01-01T00:00:01.000Z","type":"event_msg","payload":{{"type":"token_count","info":{{"total_token_usage":{{"input_tokens":{},"cached_input_tokens":{},"output_tokens":{},"reasoning_output_tokens":{},"total_tokens":0}}}}}}}}"#,
            usage.0, usage.1, usage.2, usage.3
        );
        std::fs::write(&path, format!("{meta}\n{tc}\n")).unwrap();
        path
    }

    #[test]
    fn parses_token_count_event_fields() {
        let json = r#"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50023,"cached_input_tokens":44160,"output_tokens":481,"reasoning_output_tokens":223,"total_tokens":50504}}}}"#;
        let line: RolloutLine = serde_json::from_str(json).unwrap();
        let usage = line
            .payload
            .unwrap()
            .info
            .unwrap()
            .total_token_usage
            .unwrap();
        assert_eq!(usage.input_tokens, 50023);
        assert_eq!(usage.cached_input_tokens, 44160);
        assert_eq!(usage.output_tokens, 481);
        assert_eq!(usage.reasoning_output_tokens, 223);
    }

    #[test]
    fn parses_session_meta_cwd_and_timestamp() {
        let line: RolloutLine = serde_json::from_str(META).unwrap();
        assert_eq!(line.line_type, "session_meta");
        let p = line.payload.unwrap();
        assert_eq!(p.cwd.as_deref(), Some("/c"));
        assert_eq!(p.timestamp.as_deref(), Some("2026-01-01T00:00:00.000Z"));
    }

    #[test]
    fn apply_rollout_line_folds_meta_then_token_count() {
        let mut state = CodexState::default();
        let path = PathBuf::from("/tmp/rollout-x.jsonl");
        let meta: RolloutLine = serde_json::from_str(META).unwrap();
        apply_rollout_line(&mut state, &path, &meta);

        let tc_json = r#"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50023,"cached_input_tokens":44160,"output_tokens":481,"reasoning_output_tokens":223,"total_tokens":50504}}}}"#;
        let tc: RolloutLine = serde_json::from_str(tc_json).unwrap();
        apply_rollout_line(&mut state, &path, &tc);

        let s = state.sessions.get(&path).unwrap();
        assert_eq!(s.cwd, "/c");
        assert_eq!(s.input, 50023);
        // output = output_tokens + reasoning_output_tokens (reasoning is billed output)
        assert_eq!(s.output, 481 + 223);
        // cached_input_tokens → cache_read
        assert_eq!(s.cache_read, 44160);
    }

    #[test]
    fn apply_rollout_line_latest_token_count_wins() {
        let mut state = CodexState::default();
        let path = PathBuf::from("/tmp/rollout-y.jsonl");
        let meta: RolloutLine = serde_json::from_str(META).unwrap();
        apply_rollout_line(&mut state, &path, &meta);

        for (input, output) in [(100u64, 10u64), (250u64, 30u64)] {
            let json = format!(
                r#"{{"type":"event_msg","payload":{{"type":"token_count","info":{{"total_token_usage":{{"input_tokens":{input},"cached_input_tokens":0,"output_tokens":{output},"reasoning_output_tokens":0,"total_tokens":0}}}}}}}}"#
            );
            let line: RolloutLine = serde_json::from_str(&json).unwrap();
            apply_rollout_line(&mut state, &path, &line);
        }
        let s = state.sessions.get(&path).unwrap();
        // cumulative — last event (250/30) replaces, not sums.
        assert_eq!(s.input, 250);
        assert_eq!(s.output, 30);
    }

    #[test]
    fn snapshot_by_panel_emits_four_tuple_from_rollout() {
        let dir = TempDir::new().unwrap();
        write_rollout(
            dir.path(),
            "rollout-a.jsonl",
            "/proj",
            "2026-01-01T01:00:00.000Z",
            (50023, 44160, 481, 223),
        );
        let tracker = CodexUsageTracker {
            sessions_dir: dir.path().to_path_buf(),
            state: Arc::new(Mutex::new(CodexState::default())),
        };
        let base = iso8601_to_unix("2026-01-01T01:00:00.000Z").unwrap();
        let panes = vec![("panel1".to_string(), "/proj".to_string(), base + 3, 100_u32)];
        let by_panel = tracker.snapshot_by_panel(&panes).unwrap();

        let (input, output, cache_read, cache_write) = by_panel["panel1"];
        assert_eq!(input, 50023);
        assert_eq!(output, 481 + 223); // output + reasoning
        assert_eq!(cache_read, 44160); // cached_input_tokens
        assert_eq!(cache_write, 0); // codex has no cache-write
    }

    #[test]
    fn snapshot_by_panel_same_second_spawn_pid_tiebreak() {
        // 3 rollout sessions, same cwd, same start second. Panes share
        // proc_start; PID order must align 1:1 with rollout-path order.
        let dir = TempDir::new().unwrap();
        write_rollout(
            dir.path(),
            "rollout-a.jsonl",
            "/team",
            "2026-01-01T05:00:00.000Z",
            (111, 0, 0, 0),
        );
        write_rollout(
            dir.path(),
            "rollout-b.jsonl",
            "/team",
            "2026-01-01T05:00:00.000Z",
            (222, 0, 0, 0),
        );
        write_rollout(
            dir.path(),
            "rollout-c.jsonl",
            "/team",
            "2026-01-01T05:00:00.000Z",
            (333, 0, 0, 0),
        );
        let tracker = CodexUsageTracker {
            sessions_dir: dir.path().to_path_buf(),
            state: Arc::new(Mutex::new(CodexState::default())),
        };
        let base = iso8601_to_unix("2026-01-01T05:00:00.000Z").unwrap();
        // Panes given out of order; same proc_start, PIDs 9001<9002<9003.
        let panes = vec![
            ("panel3".to_string(), "/team".to_string(), base, 9003_u32),
            ("panel1".to_string(), "/team".to_string(), base, 9001_u32),
            ("panel2".to_string(), "/team".to_string(), base, 9002_u32),
        ];
        let by_panel = tracker.snapshot_by_panel(&panes).unwrap();
        assert_eq!(by_panel.len(), 3, "no tie-refusal — all 3 panels matched");
        // PID order 9001<9002<9003 ↔ path order rollout-a/b/c.
        assert_eq!(by_panel["panel1"].0, 111);
        assert_eq!(by_panel["panel2"].0, 222);
        assert_eq!(by_panel["panel3"].0, 333);
    }

    #[test]
    fn snapshot_by_panel_exceeds_max_diff_skipped() {
        let dir = TempDir::new().unwrap();
        write_rollout(
            dir.path(),
            "rollout-x.jsonl",
            "/far",
            "2026-01-01T00:00:00.000Z",
            (10, 0, 5, 0),
        );
        let tracker = CodexUsageTracker {
            sessions_dir: dir.path().to_path_buf(),
            state: Arc::new(Mutex::new(CodexState::default())),
        };
        let base = iso8601_to_unix("2026-01-01T00:00:00.000Z").unwrap();
        // proc_start = base + 500 → diff 500s > MAX_DIFF(300)
        let panes = vec![("panelX".to_string(), "/far".to_string(), base + 500, 1_u32)];
        let by_panel = tracker.snapshot_by_panel(&panes).unwrap();
        assert!(by_panel.is_empty());
    }

    #[test]
    /// The id Chat needs out of a rollout path. The timestamp in the name is
    /// dash-separated too, so counting dashes finds the wrong boundary; the
    /// UUID's fixed width is what makes the split unambiguous.
    #[test]
    fn a_shared_server_rollout_goes_to_the_latest_pane_that_started_before_it() {
        let a = PathBuf::from("/s/rollout-a.jsonl");
        let b = PathBuf::from("/s/rollout-b.jsonl");
        let other = PathBuf::from("/s/rollout-other.jsonl");
        let rollouts = vec![
            (a.clone(), "/w".to_string(), 1_000),
            (b.clone(), "/w".to_string(), 1_200),
            (other, "/elsewhere".to_string(), 1_210),
        ];
        let panes = vec![("/w".to_string(), 990), ("/w".to_string(), 1_190)];
        assert_eq!(shared_rollout_for("/w", 990, &panes, &rollouts), Some(a));
        assert_eq!(
            shared_rollout_for("/w", 1_190, &panes, &rollouts),
            Some(b.clone())
        );
        // A rollout older than the pane is a run that is over.
        assert_eq!(
            shared_rollout_for("/w", 1_300, &[("/w".to_string(), 1_300)], &rollouts),
            None
        );
        // Even one a few seconds older, still open on the server.
        for pane in [1_202, 1_203] {
            assert_eq!(
                shared_rollout_for("/w", pane, &[("/w".to_string(), pane)], &rollouts),
                None
            );
        }
        // One second earlier is the clock's rounding.
        assert_eq!(
            shared_rollout_for("/w", 1_201, &[("/w".to_string(), 1_201)], &rollouts),
            Some(b.clone())
        );
        // Alone in its directory with two open threads, as after `/new`:
        // the newest is the one on screen.
        assert_eq!(
            shared_rollout_for("/w", 990, &[("/w".to_string(), 990)], &rollouts),
            Some(b)
        );
    }

    #[test]
    fn recent_reuses_a_value_inside_its_window_and_hands_the_old_one_to_the_rebuild() {
        use std::time::{Duration, Instant};
        let recent = Recent::new(Duration::from_secs(1));
        let start = Instant::now();
        let builds = std::cell::Cell::new(0);
        let build = |previous: Option<&u32>| {
            builds.set(builds.get() + 1);
            previous.map_or(1, |value| value + 1)
        };
        assert_eq!(*recent.get(start, build), 1);
        assert_eq!(*recent.get(start + Duration::from_millis(900), build), 1);
        assert_eq!(builds.get(), 1, "inside the window the scan is shared");
        assert_eq!(*recent.get(start + Duration::from_millis(1_000), build), 2);
        assert_eq!(builds.get(), 2);
    }

    #[test]
    fn a_request_that_waited_on_a_build_shares_it() {
        use std::time::{Duration, Instant};
        let recent = Recent::new(Duration::from_secs(1));
        let earlier = Instant::now();
        let later = earlier + Duration::from_millis(10);
        assert_eq!(*recent.get(later, |_| 1), 1);
        assert_eq!(*recent.get(earlier, |_| 2), 1);
    }

    #[test]
    fn a_rollout_a_pane_holds_itself_is_not_a_shared_candidate() {
        use crate::proc_children::{ProcEntry, ProcessTable};
        let codex = |pid| ProcEntry {
            pid,
            ppid: 1,
            session: pid,
            started_at: 0.0,
            comm: "codex".into(),
        };
        let own = PathBuf::from("/s/rollout-own.jsonl");
        let served = PathBuf::from("/s/rollout-served.jsonl");
        let view = CodexHostView::with(
            ProcessTable::from_entries(vec![codex(7), codex(9)]),
            vec![(7, own), (9, served.clone())],
            None,
            |_| Some(("/w".to_string(), 1_050)),
        );
        let candidates = view.interactive_rollouts(&[7]);
        assert_eq!(
            candidates.iter().map(|c| c.0.clone()).collect::<Vec<_>>(),
            vec![served.clone()],
            "pane 7 runs its own thread; only the server's rollout is shared"
        );
        assert_eq!(
            shared_rollout_for(
                "/w",
                1_000,
                &[("/w".to_string(), 900), ("/w".to_string(), 1_000)],
                &candidates
            ),
            Some(served)
        );
    }

    #[test]
    fn a_host_view_reads_a_rollouts_first_line_once_while_it_stays_open() {
        use crate::proc_children::{ProcEntry, ProcessTable};
        let codex = |pid| ProcEntry {
            pid,
            ppid: 1,
            session: pid,
            started_at: 0.0,
            comm: "codex".into(),
        };
        let a = PathBuf::from(
            "/s/rollout-2026-01-01T00-00-00-00000000-0000-0000-0000-00000000000a.jsonl",
        );
        let b = PathBuf::from(
            "/s/rollout-2026-01-01T00-00-00-00000000-0000-0000-0000-00000000000b.jsonl",
        );
        let reads = std::cell::Cell::new(0);
        let read = |_: &Path| {
            reads.set(reads.get() + 1);
            Some(("/w".to_string(), 1))
        };
        let first = CodexHostView::with(
            ProcessTable::from_entries(vec![codex(7)]),
            vec![(7, a.clone())],
            None,
            read,
        );
        assert_eq!(reads.get(), 1);
        let second = CodexHostView::with(
            ProcessTable::from_entries(vec![codex(7)]),
            vec![(7, a.clone()), (7, b.clone())],
            Some(&first),
            read,
        );
        assert_eq!(reads.get(), 2, "only the newly opened rollout is read");
        assert_eq!(second.interactive_rollouts(&[]).len(), 2);
        assert_eq!(
            first.sole_rollout_of(7).map(|found| found.1),
            Some("00000000-0000-0000-0000-00000000000a".to_string())
        );
        assert_eq!(
            second.sole_rollout_of(7),
            None,
            "a process holding two threads names neither"
        );
    }

    /// `cargo test --release -- --ignored host_view_cost --nocapture`: what
    /// a background answer paid per request before the shared view (three
    /// process-table walks, the open files of every codex process, every
    /// held rollout's first line) against one shared build and a cached read.
    #[test]
    #[ignore]
    fn host_view_cost() {
        use std::time::{Duration, Instant};
        const ROUNDS: u32 = 50;
        let per = |run: &dyn Fn()| {
            let start = Instant::now();
            for _ in 0..ROUNDS {
                run();
            }
            start.elapsed() / ROUNDS
        };
        let uncached = per(&|| {
            let table = crate::proc_children::ProcessTable::scan();
            let _ = table.children(1);
            let held = open_rollouts_of(&crate::proc_children::ProcessTable::scan().named("codex"));
            for (_, path) in &held {
                let _ = rollout_meta(path);
            }
            let _ = crate::proc_children::ProcessTable::scan().session_leader_children(1);
        });
        let build = per(&|| {
            let _ = CodexHostView::build(None);
        });
        let recent = Recent::new(Duration::from_secs(1));
        let now = Instant::now();
        recent.get(now, CodexHostView::build);
        let cached = per(&|| {
            let _ = recent.get(now, CodexHostView::build);
        });
        let processes = crate::proc_children::ProcessTable::scan()
            .named("codex")
            .len();
        println!("host_view_cost: uncached request {uncached:?}, one build {build:?}, cached read {cached:?}, codex processes {processes}");
    }

    #[test]
    fn rollout_meta_reads_the_first_line() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("rollout-x.jsonl");
        std::fs::write(&path, format!("{META}\n{{}}\n")).unwrap();
        assert_eq!(rollout_meta(&path), Some(("/c".to_string(), 1_767_225_600)));
        let tui = META.replace(r#""cwd":"/c""#, r#""cwd":"/c","originator":"codex-tui""#);
        std::fs::write(&path, format!("{tui}\n")).unwrap();
        assert_eq!(
            rollout_meta(&path).map(|meta| meta.0),
            Some("/c".to_string())
        );
        let exec = META.replace(r#""cwd":"/c""#, r#""cwd":"/c","originator":"codex_exec""#);
        std::fs::write(&path, format!("{exec}\n")).unwrap();
        assert_eq!(
            rollout_meta(&path),
            None,
            "another agent's codex exec is not a pane's"
        );
    }

    #[test]
    fn rollout_session_id_takes_the_trailing_uuid() {
        assert_eq!(
            rollout_session_id(Path::new(
                "/x/2026/06/02/rollout-2026-06-02T16-15-19-019e872f-d511-7171-b210-0860b926ed70.jsonl"
            ))
            .as_deref(),
            Some("019e872f-d511-7171-b210-0860b926ed70")
        );
        // Anything not shaped like a UUID is refused rather than guessed at:
        // a wrong id would open somebody else's transcript.
        assert_eq!(
            rollout_session_id(Path::new("/x/rollout-2026-06-02.jsonl")),
            None
        );
        assert_eq!(rollout_session_id(Path::new("/x/rollout.jsonl")), None);
        assert_eq!(
            rollout_session_id(Path::new(
                "/x/rollout-2026-06-02T16-15-19-not-a-uuid-here-000000000000.jsonl"
            )),
            None
        );
    }

    #[test]
    fn snapshot_by_panel_no_sessions_dir_is_empty() {
        let dir = TempDir::new().unwrap();
        let tracker = CodexUsageTracker {
            sessions_dir: dir.path().to_path_buf(),
            state: Arc::new(Mutex::new(CodexState::default())),
        };
        let panes = vec![("p".to_string(), "/c".to_string(), 1000_i64, 1_u32)];
        assert!(tracker.snapshot_by_panel(&panes).unwrap().is_empty());
    }

    /// A resumed session's rollout began hours before the process writing it,
    /// so only the open file places it.
    #[test]
    fn an_open_rollout_places_a_resumed_session() {
        let dir = TempDir::new().unwrap();
        let resumed = write_rollout(
            dir.path(),
            "rollout-2026-01-01T01-00-00-01a1525b-1392-7872-bffb-7f7478c7f76e.jsonl",
            "/proj",
            "2026-01-01T01:00:00.000Z",
            (500, 0, 0, 0),
        );
        let tracker = CodexUsageTracker {
            sessions_dir: dir.path().to_path_buf(),
            state: Arc::new(Mutex::new(CodexState::default())),
        };
        let base = iso8601_to_unix("2026-01-01T08:00:00.000Z").unwrap();
        let panes = vec![("panel1".to_string(), "/proj".to_string(), base, 100_u32)];

        assert!(tracker
            .correlate_panels_with(&panes, &|_| None)
            .unwrap()
            .is_empty());
        let by_panel = tracker
            .correlate_panels_with(&panes, &|pid| (pid == 100).then(|| resumed.clone()))
            .unwrap();
        assert_eq!(by_panel["panel1"], (resumed, (500, 0, 0, 0)));
    }

    #[test]
    fn open_rollout_needs_exactly_one_session_file() {
        let sessions = Path::new("/home/u/.codex/sessions");
        let a = sessions.join("2026/01/01/rollout-a.jsonl");
        let b = sessions.join("2026/01/01/rollout-b.jsonl");
        let unrelated = PathBuf::from("/tmp/rollout-c.jsonl");
        let log = sessions.join("2026/01/01/notes.jsonl");

        assert_eq!(
            open_rollout(sessions, vec![unrelated.clone(), a.clone(), log]),
            Some(a.clone())
        );
        assert_eq!(
            open_rollout(sessions, vec![a.clone(), a.clone()]),
            Some(a.clone())
        );
        assert_eq!(open_rollout(sessions, vec![a, b]), None);
        assert_eq!(open_rollout(sessions, vec![unrelated]), None);
    }
}
