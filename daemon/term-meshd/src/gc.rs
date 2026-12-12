//! Disk reclamation for the artifacts term-mesh leaves behind.
//!
//! Three subsystems create worktrees and none of them knows about the others:
//! the daemon's own `worktree::create` (`term-mesh_wt_<8hex>` under
//! `~/.term-mesh/worktrees`), `tm-agent delegate --worktree` by way of git-kit
//! (`~/.gk/worktree/...`), and `PeerProjectBootstrap` agent checkouts
//! (`<root>/<project>-<role>-<date>-<hex4>` on an `agent/*` branch). Add the
//! per-team result files, task boards and logs on top and a long-lived machine
//! ends up carrying tens of gigabytes nobody can account for.
//!
//! This module is the accounting layer. It never decides on its own that
//! something should disappear: a scan produces candidates carrying both the
//! `reasons` they look reclaimable and the `blockers` that forbid it, and a
//! sweep removes only candidates with zero blockers. Uncommitted work, commits
//! that exist nowhere else, and anything an active session or task still points
//! at are blockers, so the destructive path stays narrow by construction.
//!
//! The periodic sweep in `main.rs` is narrower still — see
//! [`periodic_safe_sweep`], which touches only categories that cannot contain
//! source changes.

use git2::Repository;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

// ---------------------------------------------------------------------------
// Categories
// ---------------------------------------------------------------------------

pub const CATEGORY_DAEMON_WORKTREES: &str = "daemon_worktrees";
pub const CATEGORY_GITKIT_WORKTREES: &str = "gitkit_worktrees";
pub const CATEGORY_PROJECT_CHECKOUTS: &str = "project_checkouts";
pub const CATEGORY_TEAM_RESULTS: &str = "team_results";
pub const CATEGORY_TEAM_BOARDS: &str = "team_boards";
pub const CATEGORY_HEADLESS_ARCHIVES: &str = "headless_archives";
pub const CATEGORY_WORKTREE_META: &str = "worktree_meta";
pub const CATEGORY_LOGS: &str = "logs";
pub const CATEGORY_BUILD_CACHES: &str = "build_caches";
pub const CATEGORY_PEER_SURFACES: &str = "peer_surfaces";

/// Categories a scan covers only when the caller names them. Reclaiming one
/// of these ends a running shell instead of deleting a file, so a plain
/// `tm-agent gc sweep --apply` does not reach it.
pub const OPT_IN_CATEGORIES: &[&str] = &[CATEGORY_PEER_SURFACES];

/// How long a peer surface has to be idle, with nobody attached, before the
/// plan offers it when the caller does not say.
pub const PEER_SURFACE_IDLE_DEFAULT_DAYS: u64 = 7;

const PEER_SURFACE_PATH_PREFIX: &str = "peer-surface:";

/// Categories the unattended sweep is allowed to act on. Everything here is
/// derived state whose liveness the daemon can prove without app state. Team
/// boards are intentionally excluded: startup runs before Swift has synced the
/// live-team set, so age alone is not enough to delete one.
pub const AUTO_CATEGORIES: &[&str] =
    &[CATEGORY_TEAM_RESULTS, CATEGORY_WORKTREE_META, CATEGORY_LOGS];

/// Results older than this are reclaimed. Matches the 24h contract the CLI
/// already advertises in its own `cleanup_old_results`.
pub const RESULTS_TTL: Duration = Duration::from_secs(24 * 60 * 60);
/// Task boards outlive the team by a wide margin so a resumed team still finds
/// its history; a month is far past any resume window.
pub const BOARD_TTL: Duration = Duration::from_secs(30 * 24 * 60 * 60);
/// Daemon logs in /tmp are only interesting while the daemon that wrote them
/// is alive. A week of silence means the writer is long gone.
pub const TMP_LOG_TTL: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// Append-only logs are rotated rather than deleted, so history survives one
/// more generation.
pub const LOG_ROTATE_BYTES: u64 = 10 * 1024 * 1024;

/// Ceiling on entries visited while sizing one candidate. Sizes are shown to
/// humans deciding what to reclaim, so a bounded estimate beats walking a
/// multi-million-file tree.
const SIZE_WALK_BUDGET: usize = 500_000;

/// What a scan saw of a path, to tell later whether the same entry is still
/// there. The plan keeps it in memory until the sweep runs, which can be a
/// while later.
///
/// `(device, inode)` alone is not enough: ext4 and other Linux filesystems
/// give a new file the number of an inode they just freed, so a directory
/// removed and created again at the same path can carry the old number. The
/// birth time does not repeat, and unlike the modification time it does not
/// move when a worktree's files change. A filesystem that reports none gives
/// `None` on both sides, which leaves the pair to decide as before.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileIdentity {
    #[cfg(unix)]
    device: u64,
    #[cfg(unix)]
    inode: u64,
    #[cfg(unix)]
    born: Option<(u64, u32)>,
    #[cfg(not(unix))]
    modified_ms: u64,
    #[cfg(not(unix))]
    len: u64,
}

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize)]
pub struct GcCandidate {
    pub path: String,
    pub bytes: u64,
    pub modified_ms: u64,
    /// `worktree` | `checkout` | `directory` | `file` | `worktree_meta`
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    /// Why this looks reclaimable.
    pub reasons: Vec<String>,
    /// Why it must not be touched. Non-empty means the sweep skips it.
    pub blockers: Vec<String>,
    /// Internal scan identity used to reject path-replacement races.
    #[serde(skip)]
    identity: Option<FileIdentity>,
}

impl GcCandidate {
    pub fn reclaimable(&self) -> bool {
        self.blockers.is_empty()
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct GcCategoryReport {
    pub category: String,
    pub roots: Vec<String>,
    pub entry_count: usize,
    pub total_bytes: u64,
    pub candidates: Vec<GcCandidate>,
    pub reclaimable_bytes: u64,
    /// True when the unattended periodic sweep covers this category.
    pub auto: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

impl GcCategoryReport {
    fn new(category: &str, roots: Vec<String>) -> Self {
        Self {
            category: category.to_string(),
            roots,
            entry_count: 0,
            total_bytes: 0,
            candidates: Vec::new(),
            reclaimable_bytes: 0,
            auto: AUTO_CATEGORIES.contains(&category),
            note: None,
        }
    }

    fn push(&mut self, candidate: GcCandidate) {
        self.entry_count += 1;
        self.total_bytes += candidate.bytes;
        if candidate.reclaimable() {
            self.reclaimable_bytes += candidate.bytes;
        }
        self.candidates.push(candidate);
    }

    pub fn reclaimable_count(&self) -> usize {
        self.candidates.iter().filter(|c| c.reclaimable()).count()
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct GcPlan {
    pub generated_at_ms: u64,
    pub categories: Vec<GcCategoryReport>,
    pub total_bytes: u64,
    pub reclaimable_bytes: u64,
    /// The idle threshold the peer-surface scan used, so the refresh before
    /// a sweep applies the same one.
    #[serde(skip)]
    pub peer_idle_days: Option<u64>,
    /// The extra checkout roots this scan was given.
    ///
    /// `execute_sweep` re-scans some categories immediately before acting on
    /// them, and a refresh that did not know about these roots would not find
    /// the candidates the plan found under them. It reads that absence as
    /// "changed since planning" and skips — so a sweep scoped by `--root`
    /// planned removals it then silently declined to make.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scan_roots: Option<Vec<PathBuf>>,
}

/// Everything the daemon knows to be in use. Collected by the RPC handler from
/// the session database and the team state, then injected so the scan itself
/// stays a pure function of (filesystem, refs, clock).
#[derive(Debug, Clone, Default)]
pub struct GcRefs {
    /// Worktrees belonging to a live agent session.
    pub active_session_worktrees: HashSet<PathBuf>,
    /// Worktrees held by a task that has not finished.
    pub active_task_worktrees: HashSet<PathBuf>,
    /// Repos to inspect for stale worktree bookkeeping.
    pub repo_paths: Vec<PathBuf>,
    /// Team ids whose board must be kept regardless of age.
    pub active_team_uuids: HashSet<String>,
    /// Every PTY surface of this machine's peer host, `None` when the host
    /// is not running.
    pub peer_surfaces: Option<Vec<PeerSurfaceActivity>>,
    /// The host a sweep ends the chosen surfaces on.
    pub peer_host: Option<std::sync::Weak<crate::peer::layout::PeerHost>>,
}

/// What the peer host knows about one surface: what it is, who watches it,
/// and when anything last happened in it. Read by `peer.surfaces.activity`
/// and by the `peer_surfaces` GC category.
#[derive(Debug, Clone, Default, Serialize)]
pub struct PeerSurfaceActivity {
    pub surface_id: String,
    pub title: String,
    pub workspace: String,
    /// `terminal` | `agent`
    pub kind: String,
    /// `declared` | `session` | `temporary`; absent when the host never
    /// recorded one.
    pub lifetime: Option<String>,
    pub live: bool,
    pub attachers: usize,
    pub spawned_at_ms: u64,
    /// When the last viewer left. Absent while one is attached, and for a
    /// surface nobody attached to since `observed_since_ms`.
    pub detached_at_ms: Option<u64>,
    pub last_output_ms: Option<u64>,
    pub last_input_ms: Option<u64>,
    /// Absent when the host cannot tell.
    pub foreground_busy: Option<bool>,
    /// A published Project manifest names this surface.
    pub project_manifest: bool,
    /// The only pane of its workspace.
    pub last_pane: bool,
    /// The key it was ensured under (`local-pane-…` for a shell the app's
    /// user opened, otherwise a runner).
    pub ensured_key: Option<String>,
    /// When this daemon image started. Times before it were not recorded:
    /// an in-place replacement starts every clock above over.
    pub observed_since_ms: u64,
}

impl PeerSurfaceActivity {
    /// The last moment the surface is known to have been in use. Never
    /// earlier than `observed_since_ms`, before which nothing was recorded.
    pub fn last_activity_ms(&self) -> u64 {
        [
            Some(self.spawned_at_ms),
            Some(self.observed_since_ms),
            self.detached_at_ms,
            self.last_output_ms,
            self.last_input_ms,
        ]
        .into_iter()
        .flatten()
        .max()
        .unwrap_or_default()
    }
}

impl GcRefs {
    fn is_pinned(&self, path: &Path) -> Option<&'static str> {
        if self
            .active_session_worktrees
            .iter()
            .any(|active| same_path(active, path))
        {
            return Some("active_session");
        }
        if self
            .active_task_worktrees
            .iter()
            .any(|active| same_path(active, path))
        {
            return Some("active_task");
        }
        None
    }
}

/// Checkouts of the members of app-managed teams, from the Swift-synced
/// `team.sync` state. The app owns those panes without registering a daemon
/// agent session, so the session table alone leaves their worktrees looking
/// idle. Anything that is not a non-empty string is ignored.
pub fn team_member_worktree_paths(team_state: &serde_json::Value) -> HashSet<PathBuf> {
    team_state
        .get("teams")
        .and_then(serde_json::Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|team| team.get("agents").and_then(serde_json::Value::as_array))
        .flatten()
        .filter_map(|agent| {
            agent
                .get("worktree_path")
                .and_then(serde_json::Value::as_str)
        })
        .filter(|path| !path.trim().is_empty())
        .map(PathBuf::from)
        .collect()
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct GcOptions {
    /// Restrict the scan to these category ids. Empty/absent means all.
    #[serde(default)]
    pub categories: Option<Vec<String>>,
    /// Extra directories to search for agent project checkouts.
    #[serde(default)]
    pub roots: Option<Vec<PathBuf>>,
    /// Size the build caches too. Off by default because it walks Xcode
    /// derived data, which is large and rarely what the caller asked about.
    #[serde(default)]
    pub deep: bool,
    /// How many idle days make a peer surface a candidate.
    #[serde(default)]
    pub peer_idle_days: Option<u64>,
}

impl GcOptions {
    fn wants(&self, category: &str) -> bool {
        match &self.categories {
            Some(list) if !list.is_empty() => list.iter().any(|c| c == category),
            _ => !OPT_IN_CATEGORIES.contains(&category),
        }
    }
}

/// Where each category lives. Separated from the scanners so tests can point
/// the whole module at a throwaway tree.
#[derive(Debug, Clone)]
pub struct GcPaths {
    pub daemon_worktrees: PathBuf,
    pub gitkit_worktrees: PathBuf,
    pub results: PathBuf,
    pub teams: PathBuf,
    pub headless: PathBuf,
    pub logs: PathBuf,
    pub tmp: PathBuf,
    pub ghosttykit_cache: PathBuf,
    pub cargo_target_cache: PathBuf,
    pub swiftpm_cache: PathBuf,
    pub xcode_derived_data: PathBuf,
    pub cargo_config: PathBuf,
    pub cargo_build_dir_idle_days: u64,
    pub checkout_roots: Vec<PathBuf>,
    /// `reclaim_idle_shells` in `gc.json`: the periodic sweep also ends
    /// idle peer shells, by the rules of the `peer_surfaces` category.
    pub reclaim_idle_shells: bool,
}

impl GcPaths {
    pub fn from_home(home: &Path) -> Self {
        let term_mesh = home.join(".term-mesh");
        let build_cache = home.join("Library").join("Caches").join("term-mesh");
        Self {
            daemon_worktrees: term_mesh.join("worktrees"),
            gitkit_worktrees: home.join(".gk").join("worktree"),
            results: term_mesh.join("results"),
            teams: term_mesh.join("teams"),
            headless: term_mesh.join("headless"),
            logs: term_mesh.join("logs"),
            tmp: PathBuf::from("/tmp"),
            ghosttykit_cache: home.join(".cache").join("term-mesh").join("ghosttykit"),
            cargo_target_cache: build_cache.join("cargo-target"),
            swiftpm_cache: build_cache.join("SourcePackages"),
            xcode_derived_data: home.join("Library/Developer/Xcode/DerivedData"),
            cargo_config: home.join(".cargo/config.toml"),
            cargo_build_dir_idle_days: 14,
            checkout_roots: Vec::new(),
            reclaim_idle_shells: false,
        }
    }
}

/// Operator settings, read from `~/.term-mesh/gc.json`.
#[derive(Debug, Default, Deserialize)]
struct GcConfig {
    /// Directories that hold agent project checkouts. Checkouts that the app
    /// creates on a peer host leave no session record on that host, so without
    /// this setting `gc` finds them only through `--root`.
    #[serde(default)]
    checkout_roots: Vec<PathBuf>,
    /// Off unless set: ending a shell loses whatever it held.
    #[serde(default)]
    reclaim_idle_shells: bool,
    cargo_build_dir_idle_days: Option<u64>,
}

pub const GC_CONFIG_FILE: &str = "gc.json";

pub fn default_paths() -> Option<GcPaths> {
    dirs::home_dir().map(|home| {
        let mut paths = GcPaths::from_home(&home);
        let config = load_config(&home.join(".term-mesh").join(GC_CONFIG_FILE));
        paths.reclaim_idle_shells = config.reclaim_idle_shells;
        if let Some(days) = config.cargo_build_dir_idle_days {
            paths.cargo_build_dir_idle_days = days;
        }
        paths.checkout_roots =
            checkout_roots(config, &home.join(".term-mesh").join(GC_CONFIG_FILE));
        paths
    })
}

/// A missing file means no extra roots. A file that cannot be read or parsed
/// also yields none, with a warning, so a typo never widens what `gc` scans.
fn load_config(path: &Path) -> GcConfig {
    let bytes = match fs::read(path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return GcConfig::default(),
        Err(error) => {
            tracing::warn!("gc config {} unreadable: {error}", path.display());
            return GcConfig::default();
        }
    };
    match serde_json::from_slice(&bytes) {
        Ok(config) => config,
        Err(error) => {
            tracing::warn!("gc config {} ignored: {error}", path.display());
            GcConfig::default()
        }
    }
}

#[cfg(test)]
fn load_checkout_roots(path: &Path) -> Vec<PathBuf> {
    checkout_roots(load_config(path), path)
}

fn checkout_roots(config: GcConfig, path: &Path) -> Vec<PathBuf> {
    config
        .checkout_roots
        .into_iter()
        .filter(|root| {
            let absolute = root.is_absolute();
            if !absolute {
                tracing::warn!(
                    "gc config {}: ignoring relative checkout root {}",
                    path.display(),
                    root.display()
                );
            }
            absolute
        })
        .collect()
}

#[derive(Debug, Clone, Serialize)]
pub struct SweepOutcome {
    pub path: String,
    pub category: String,
    /// `removed` | `rotated` | `would_remove` | `skipped`
    pub action: String,
    pub reason: String,
    pub bytes: u64,
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct SweepSummary {
    pub applied: bool,
    pub removed: usize,
    pub skipped: usize,
    pub reclaimed_bytes: u64,
    pub outcomes: Vec<SweepOutcome>,
}

// ---------------------------------------------------------------------------
// Sweep state (shared with gc.status)
// ---------------------------------------------------------------------------

/// Serializes sweeps. Two concurrent removals of the same tree race into
/// spurious "not found" errors, and a sweep is never urgent enough to queue.
static SWEEP_LOCK: Mutex<()> = Mutex::new(());

static LAST_SWEEP: Mutex<Option<LastSweep>> = Mutex::new(None);

#[derive(Debug, Clone, Serialize)]
pub struct LastSweep {
    pub at_ms: u64,
    pub mode: String,
    pub removed: usize,
    pub reclaimed_bytes: u64,
}

pub fn last_sweep() -> Option<LastSweep> {
    LAST_SWEEP.lock().ok().and_then(|guard| guard.clone())
}

fn record_sweep(mode: &str, summary: &SweepSummary) {
    if let Ok(mut guard) = LAST_SWEEP.lock() {
        *guard = Some(LastSweep {
            at_ms: now_ms(),
            mode: mode.to_string(),
            removed: summary.removed,
            reclaimed_bytes: summary.reclaimed_bytes,
        });
    }
}

// ---------------------------------------------------------------------------
// Plan
// ---------------------------------------------------------------------------

pub fn build_plan(paths: &GcPaths, opts: &GcOptions, refs: &GcRefs) -> GcPlan {
    build_plan_at(paths, opts, refs, SystemTime::now())
}

pub fn build_plan_at(paths: &GcPaths, opts: &GcOptions, refs: &GcRefs, now: SystemTime) -> GcPlan {
    let mut categories = Vec::new();

    if opts.wants(CATEGORY_DAEMON_WORKTREES) {
        categories.push(scan_daemon_worktrees(paths, refs));
    }
    if opts.wants(CATEGORY_GITKIT_WORKTREES) {
        categories.push(scan_gitkit_worktrees(paths, refs));
    }
    if opts.wants(CATEGORY_PROJECT_CHECKOUTS) {
        categories.push(scan_project_checkouts(paths, opts, refs));
    }
    if opts.wants(CATEGORY_TEAM_RESULTS) {
        categories.push(scan_team_results(paths, now));
    }
    if opts.wants(CATEGORY_TEAM_BOARDS) {
        categories.push(scan_team_boards(paths, refs, now));
    }
    if opts.wants(CATEGORY_HEADLESS_ARCHIVES) {
        categories.push(scan_headless_archives(paths));
    }
    if opts.wants(CATEGORY_WORKTREE_META) {
        categories.push(scan_worktree_meta(refs));
    }
    if opts.wants(CATEGORY_LOGS) {
        categories.push(scan_logs(paths, now));
    }
    if opts.wants(CATEGORY_BUILD_CACHES) {
        categories.push(scan_build_caches(paths, opts, refs, now));
    }
    if opts.wants(CATEGORY_PEER_SURFACES) {
        categories.push(scan_peer_surfaces(opts, refs, now));
    }

    let total_bytes = categories.iter().map(|c| c.total_bytes).sum();
    let reclaimable_bytes = categories.iter().map(|c| c.reclaimable_bytes).sum();

    GcPlan {
        generated_at_ms: system_time_ms(now),
        categories,
        total_bytes,
        reclaimable_bytes,
        peer_idle_days: opts.peer_idle_days,
        scan_roots: opts.roots.clone(),
    }
}

// ---------------------------------------------------------------------------
// Scanners
// ---------------------------------------------------------------------------

fn scan_peer_surfaces(opts: &GcOptions, refs: &GcRefs, now: SystemTime) -> GcCategoryReport {
    let mut report = GcCategoryReport::new(CATEGORY_PEER_SURFACES, Vec::new());
    let idle_days = opts
        .peer_idle_days
        .unwrap_or(PEER_SURFACE_IDLE_DEFAULT_DAYS);
    let Some(surfaces) = &refs.peer_surfaces else {
        report.note = Some("peer host is not running".into());
        return report;
    };
    report.note = Some(format!(
        "shells idle {idle_days}d or more with nobody attached; reclaiming ends the shell"
    ));
    let now_ms = system_time_ms(now);
    for surface in surfaces {
        report.push(peer_surface_candidate(surface, idle_days, now_ms));
    }
    report
}

/// One surface as a reclaim candidate. Only a plain shell that nobody
/// watches, that nothing else refers to, and that has done nothing for
/// `idle_days` is reclaimable. Every other surface is listed with the reason
/// it stays, so the plan doubles as the inventory.
fn peer_surface_candidate(
    surface: &PeerSurfaceActivity,
    idle_days: u64,
    now_ms: u64,
) -> GcCandidate {
    let last_activity = surface.last_activity_ms();
    let idle_ms = now_ms.saturating_sub(last_activity);
    let mut reasons = vec![
        format!("idle_{}h", idle_ms / 3_600_000),
        format!(
            "lifetime_{}",
            surface.lifetime.as_deref().unwrap_or("unknown")
        ),
    ];
    if !surface.workspace.is_empty() {
        reasons.push(format!("workspace={}", surface.workspace));
    }
    if !surface.title.is_empty() {
        reasons.push(format!("title={}", surface.title));
    }
    let mut blockers = Vec::new();
    if !surface.live {
        blockers.push("exited".to_string());
    }
    if surface.attachers > 0 {
        blockers.push("attached".to_string());
    }
    if surface.kind != "terminal" {
        blockers.push("agent_surface".to_string());
    }
    match surface.lifetime.as_deref() {
        Some("session") | Some("temporary") => {}
        Some("declared") => blockers.push("declared".to_string()),
        _ => blockers.push("lifetime_unknown".to_string()),
    }
    if surface.project_manifest {
        blockers.push("project_manifest".to_string());
    }
    if surface.last_pane {
        blockers.push("last_pane".to_string());
    }
    match surface.ensured_key.as_deref() {
        // The app attaches these again when it restores its panes.
        Some(key) if key.starts_with(crate::peer::layout::USER_SHELL_KEY_PREFIX) => {
            blockers.push("user_shell".to_string())
        }
        // Ending one leaves its ensure record, which brings it back.
        Some(_) => blockers.push("ensured".to_string()),
        None => {}
    }
    match surface.foreground_busy {
        Some(false) => {}
        Some(true) => blockers.push("foreground_busy".to_string()),
        None => blockers.push("foreground_unknown".to_string()),
    }
    if idle_ms < idle_days.saturating_mul(24 * 3_600_000) {
        blockers.push("recently_active".to_string());
    }
    GcCandidate {
        path: format!("{PEER_SURFACE_PATH_PREFIX}{}", surface.surface_id),
        bytes: 0,
        modified_ms: last_activity,
        kind: "peer_surface".to_string(),
        branch: None,
        reasons,
        blockers,
        identity: None,
    }
}

fn scan_daemon_worktrees(paths: &GcPaths, refs: &GcRefs) -> GcCategoryReport {
    let root = &paths.daemon_worktrees;
    let mut report = GcCategoryReport::new(CATEGORY_DAEMON_WORKTREES, vec![display(root)]);

    // Layout is <root>/<repo name>/term-mesh_wt_<8hex>.
    for repo_dir in real_subdirectories(root) {
        if let Some(candidate) = empty_repo_dir_candidate(&repo_dir) {
            report.push(candidate);
            continue;
        }
        for entry in real_subdirectories(&repo_dir) {
            let name = file_name(&entry);
            if !is_daemon_worktree_name(&name) {
                continue;
            }
            report.push(worktree_candidate(&entry, "worktree", refs));
        }
    }
    report
}

/// Removing a worktree leaves its `<repo name>` parent behind. Hidden files
/// count as content, so only a directory with no entry at all qualifies.
fn empty_repo_dir_candidate(repo_dir: &Path) -> Option<GcCandidate> {
    let mut entries = fs::read_dir(repo_dir).ok()?;
    if entries.next().is_some() {
        return None;
    }
    let metadata = fs::symlink_metadata(repo_dir).ok()?;
    Some(GcCandidate {
        path: display(repo_dir),
        bytes: 0,
        modified_ms: modified_ms(&metadata),
        kind: "directory".into(),
        branch: None,
        reasons: vec!["empty_repo_dir".into()],
        blockers: Vec::new(),
        identity: Some(file_identity(&metadata)),
    })
}

fn scan_gitkit_worktrees(paths: &GcPaths, refs: &GcRefs) -> GcCategoryReport {
    let root = &paths.gitkit_worktrees;
    let mut report = GcCategoryReport::new(CATEGORY_GITKIT_WORKTREES, vec![display(root)]);

    // git-kit nests <project>/<branch...>, and branch names contain slashes, so
    // the depth is not fixed. Recurse until a linked worktree turns up and stop
    // descending there.
    for path in find_linked_worktrees(root, 4) {
        report.push(worktree_candidate(&path, "worktree", refs));
    }
    report
}

fn scan_project_checkouts(paths: &GcPaths, opts: &GcOptions, refs: &GcRefs) -> GcCategoryReport {
    let mut roots: Vec<PathBuf> = paths.checkout_roots.clone();
    if let Some(extra) = &opts.roots {
        roots.extend(extra.iter().cloned());
    }
    // The checkout sits next to the primary it was cut from.
    for repo in &refs.repo_paths {
        if let Some(parent) = repo.parent() {
            roots.push(parent.to_path_buf());
        }
    }
    roots.sort();
    roots.dedup();

    let mut report = GcCategoryReport::new(
        CATEGORY_PROJECT_CHECKOUTS,
        roots.iter().map(|r| display(r)).collect(),
    );

    let mut seen = HashSet::new();
    for root in &roots {
        for entry in real_subdirectories(root) {
            if !seen.insert(entry.clone()) {
                continue;
            }
            // Identify by structure, not by name: a linked worktree checked out
            // on an `agent/*` branch is one of ours no matter how it was named.
            if !is_linked_worktree(&entry) {
                continue;
            }
            let candidate = worktree_candidate(&entry, "checkout", refs);
            let is_agent_branch = candidate
                .branch
                .as_deref()
                .map(|b| b.starts_with("agent/"))
                .unwrap_or(false);
            if !is_agent_branch && !looks_like_agent_checkout(&file_name(&entry)) {
                continue;
            }
            report.push(candidate);
        }
    }
    report
}

fn scan_team_results(paths: &GcPaths, now: SystemTime) -> GcCategoryReport {
    let root = &paths.results;
    let mut report = GcCategoryReport::new(CATEGORY_TEAM_RESULTS, vec![display(root)]);
    report.note = Some("expired agent reply files (24h)".into());

    for team_dir in real_subdirectories(root) {
        let Ok(entries) = fs::read_dir(&team_dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(metadata) = fs::symlink_metadata(&path) else {
                continue;
            };
            if !metadata.file_type().is_file() {
                continue;
            }
            let Some(age) = age_of(&metadata, now) else {
                continue;
            };
            if age < RESULTS_TTL {
                continue;
            }
            report.push(GcCandidate {
                path: display(&path),
                bytes: metadata.len(),
                modified_ms: modified_ms(&metadata),
                kind: "file".into(),
                branch: None,
                reasons: vec!["expired".into()],
                blockers: Vec::new(),
                identity: Some(file_identity(&metadata)),
            });
        }
    }
    report
}

fn scan_team_boards(paths: &GcPaths, refs: &GcRefs, now: SystemTime) -> GcCategoryReport {
    let root = &paths.teams;
    let mut report = GcCategoryReport::new(CATEGORY_TEAM_BOARDS, vec![display(root)]);
    report.note = Some("task boards of teams that no longer exist (30d)".into());

    for dir in real_subdirectories(root) {
        let name = file_name(&dir);
        let mut blockers = Vec::new();
        if refs.active_team_uuids.contains(&name) {
            blockers.push("team_is_live".to_string());
        }
        // A live headless snapshot means the team can still be resumed.
        if paths.headless.join(&name).is_dir() {
            blockers.push("headless_snapshot_present".to_string());
        }
        let Ok(metadata) = fs::symlink_metadata(&dir) else {
            continue;
        };
        let Some(age) = age_of(&metadata, now) else {
            continue;
        };
        if age < BOARD_TTL {
            continue;
        }
        report.push(GcCandidate {
            path: display(&dir),
            bytes: dir_size(&dir),
            modified_ms: modified_ms(&metadata),
            kind: "directory".into(),
            branch: None,
            reasons: vec!["expired".into()],
            blockers,
            identity: Some(file_identity(&metadata)),
        });
    }
    report
}

fn scan_headless_archives(paths: &GcPaths) -> GcCategoryReport {
    let root = &paths.headless;
    let mut report = GcCategoryReport::new(CATEGORY_HEADLESS_ARCHIVES, vec![display(root)]);
    report.note = Some("owned by the headless GC (12h, 7d retention) — reported only".into());

    for dir in real_subdirectories(root) {
        if !file_name(&dir).contains(".archived.") {
            continue;
        }
        let Ok(metadata) = fs::symlink_metadata(&dir) else {
            continue;
        };
        report.push(GcCandidate {
            path: display(&dir),
            bytes: dir_size(&dir),
            modified_ms: modified_ms(&metadata),
            kind: "directory".into(),
            branch: None,
            reasons: Vec::new(),
            blockers: vec!["owned_by_headless_gc".into()],
            identity: Some(file_identity(&metadata)),
        });
    }
    report
}

fn scan_worktree_meta(refs: &GcRefs) -> GcCategoryReport {
    let mut report = GcCategoryReport::new(
        CATEGORY_WORKTREE_META,
        refs.repo_paths.iter().map(|p| display(p)).collect(),
    );
    report.note = Some("git worktree registrations whose working tree is gone".into());

    for repo_path in &refs.repo_paths {
        let Ok(repo) = Repository::open(repo_path) else {
            continue;
        };
        let Ok(names) = repo.worktrees() else {
            continue;
        };
        for name in names.iter().flatten() {
            let Ok(worktree) = repo.find_worktree(name) else {
                continue;
            };
            let wt_path = worktree.path().to_path_buf();
            if wt_path.exists() {
                continue;
            }
            report.push(GcCandidate {
                path: display(&wt_path),
                bytes: 0,
                modified_ms: 0,
                kind: "worktree_meta".into(),
                branch: None,
                reasons: vec![
                    "working_tree_missing".into(),
                    format!("repo={}", display(repo_path)),
                ],
                blockers: Vec::new(),
                identity: None,
            });
        }
    }
    report
}

fn scan_logs(paths: &GcPaths, now: SystemTime) -> GcCategoryReport {
    let mut report = GcCategoryReport::new(
        CATEGORY_LOGS,
        vec![display(&paths.logs), display(&paths.tmp)],
    );
    report.note = Some("oversized append-only logs are rotated, dead daemon logs removed".into());

    // Append-only logs under ~/.term-mesh/logs grow without bound.
    if let Ok(entries) = fs::read_dir(&paths.logs) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("log") {
                continue;
            }
            let Ok(metadata) = fs::symlink_metadata(&path) else {
                continue;
            };
            if !metadata.file_type().is_file() || metadata.len() < LOG_ROTATE_BYTES {
                continue;
            }
            report.push(GcCandidate {
                path: display(&path),
                bytes: metadata.len(),
                modified_ms: modified_ms(&metadata),
                kind: "file".into(),
                branch: None,
                reasons: vec!["oversized".into(), "rotate".into()],
                blockers: Vec::new(),
                identity: Some(file_identity(&metadata)),
            });
        }
    }

    // Daemon logs in /tmp belong to daemons that are no longer running. A live
    // daemon writes constantly, so a week of silence identifies a dead one.
    if let Ok(entries) = fs::read_dir(&paths.tmp) {
        for entry in entries.flatten() {
            let path = entry.path();
            let name = file_name(&path);
            let is_daemon_log = name.starts_with("term-meshd") && name.ends_with(".log");
            let is_debug_log = name.starts_with("term-mesh-debug") && name.ends_with(".log");
            if !is_daemon_log && !is_debug_log {
                continue;
            }
            let Ok(metadata) = fs::symlink_metadata(&path) else {
                continue;
            };
            if !metadata.file_type().is_file() {
                continue;
            }
            let Some(age) = age_of(&metadata, now) else {
                continue;
            };
            if age < TMP_LOG_TTL {
                continue;
            }
            report.push(GcCandidate {
                path: display(&path),
                bytes: metadata.len(),
                modified_ms: modified_ms(&metadata),
                kind: "file".into(),
                branch: None,
                reasons: vec!["writer_is_gone".into()],
                blockers: Vec::new(),
                identity: Some(file_identity(&metadata)),
            });
        }
    }

    report
}

fn scan_build_caches(
    paths: &GcPaths,
    opts: &GcOptions,
    refs: &GcRefs,
    now: SystemTime,
) -> GcCategoryReport {
    let mut report = GcCategoryReport::new(
        CATEGORY_BUILD_CACHES,
        vec![
            display(&paths.tmp),
            display(&paths.ghosttykit_cache),
            display(&paths.cargo_target_cache),
            display(&paths.swiftpm_cache),
        ],
    );
    report.note = Some(
        "tag/shared caches are reported; inactive Cargo targets, orphaned DerivedData, and stale Cargo build-dir caches are reclaimable"
            .into(),
    );
    if !opts.deep {
        report.note = Some("pass deep=true to size build caches".into());
        return report;
    }

    scan_extra_build_caches(paths, now, &mut report);

    // Tagged debug builds: /tmp/term-mesh-<tag> carrying Xcode derived data.
    if let Ok(entries) = fs::read_dir(&paths.tmp) {
        for entry in entries.flatten() {
            let path = entry.path();
            if !file_name(&path).starts_with("term-mesh-") {
                continue;
            }
            if !path.join("Build").is_dir() || is_symlink(&path) {
                continue;
            }
            let Ok(metadata) = fs::symlink_metadata(&path) else {
                continue;
            };
            report.push(GcCandidate {
                path: display(&path),
                bytes: dir_size(&path),
                modified_ms: modified_ms(&metadata),
                kind: "directory".into(),
                branch: None,
                reasons: vec!["tagged_debug_build".into()],
                blockers: vec!["owned_by_reload_script".into()],
                identity: Some(file_identity(&metadata)),
            });
        }
    }

    for dir in real_subdirectories(&paths.ghosttykit_cache) {
        let Ok(metadata) = fs::symlink_metadata(&dir) else {
            continue;
        };
        report.push(GcCandidate {
            path: display(&dir),
            bytes: dir_size(&dir),
            modified_ms: modified_ms(&metadata),
            kind: "directory".into(),
            branch: None,
            reasons: vec!["ghosttykit_cache".into()],
            blockers: vec!["owned_by_setup_script".into()],
            identity: Some(file_identity(&metadata)),
        });
    }

    for (path, reason) in [
        (&paths.cargo_target_cache, "shared_cargo_target"),
        (&paths.swiftpm_cache, "shared_swiftpm_packages"),
    ] {
        let Ok(metadata) = fs::symlink_metadata(path) else {
            continue;
        };
        if !metadata.file_type().is_dir() || metadata.file_type().is_symlink() {
            continue;
        }
        report.push(GcCandidate {
            path: display(path),
            bytes: dir_size(path),
            modified_ms: modified_ms(&metadata),
            kind: "directory".into(),
            branch: None,
            reasons: vec![reason.into()],
            blockers: vec!["shared_cache_requires_manual_cleanup".into()],
            identity: Some(file_identity(&metadata)),
        });
    }

    // Source changes and generated Cargo output have different lifetimes. A
    // dirty, inactive worktree must be preserved, but its daemon/target can be
    // removed independently and rebuilt later. Active session/task pins still
    // block this path so GC never races an agent build.
    let mut worktrees = Vec::new();
    worktrees.extend(
        scan_daemon_worktrees(paths, refs)
            .candidates
            .into_iter()
            .map(|candidate| candidate.path),
    );
    worktrees.extend(
        scan_gitkit_worktrees(paths, refs)
            .candidates
            .into_iter()
            .map(|candidate| candidate.path),
    );
    worktrees.extend(
        scan_project_checkouts(paths, opts, refs)
            .candidates
            .into_iter()
            .map(|candidate| candidate.path),
    );
    worktrees.sort();
    worktrees.dedup();

    for worktree in worktrees {
        let worktree = PathBuf::from(worktree);
        let mut targets = vec![worktree.join("daemon").join("target")];
        if is_cargo_root_target(&worktree) {
            targets.push(worktree.join("target"));
        }
        for target in targets {
            let Ok(metadata) = fs::symlink_metadata(&target) else {
                continue;
            };
            if !metadata.file_type().is_dir() || metadata.file_type().is_symlink() {
                continue;
            }
            let blockers = refs
                .is_pinned(&worktree)
                .map(|pin| vec![pin.to_string()])
                .unwrap_or_default();
            report.push(GcCandidate {
                path: display(&target),
                bytes: dir_size(&target),
                modified_ms: modified_ms(&metadata),
                kind: "directory".into(),
                branch: None,
                reasons: vec!["worktree_cargo_target".into(), "regenerable".into()],
                blockers,
                identity: Some(file_identity(&metadata)),
            });
        }
    }

    // Primary repositories hold the largest Cargo output on a busy host: every
    // agent builds there or next to it. Their source is never touched here,
    // only `target` directories that cargo itself marked as caches.
    let mut seen: HashSet<String> = report.candidates.iter().map(|c| c.path.clone()).collect();
    for primary in primary_repositories(paths, opts, refs) {
        let repo_blocker = repository_in_use(&primary, refs).then_some("active_session_in_repo");
        for target in primary_cargo_targets(&primary) {
            if !seen.insert(display(&target)) {
                continue;
            }
            let Ok(metadata) = fs::symlink_metadata(&target) else {
                continue;
            };
            if !metadata.file_type().is_dir() || metadata.file_type().is_symlink() {
                continue;
            }
            // A nested clone is its own repository: its linked worktrees can
            // live outside the primary, where the primary's check cannot see.
            let crate_in_use = target
                .parent()
                .filter(|crate_dir| *crate_dir != primary.as_path())
                .is_some_and(|crate_dir| repository_in_use(crate_dir, refs));
            let mut blockers: Vec<String> = repo_blocker
                .or(crate_in_use.then_some("active_session_in_repo"))
                .iter()
                .map(|b| b.to_string())
                .collect();
            if build_running(&target) {
                blockers.push("build_running".into());
            } else if built_recently(&target, now) {
                blockers.push("recently_built".into());
            }
            report.push(GcCandidate {
                path: display(&target),
                bytes: dir_size(&target),
                modified_ms: modified_ms(&metadata),
                kind: "directory".into(),
                branch: None,
                reasons: vec!["primary_cargo_target".into(), "regenerable".into()],
                blockers,
                identity: Some(file_identity(&metadata)),
            });
        }
    }

    report
}

fn scan_extra_build_caches(paths: &GcPaths, now: SystemTime, report: &mut GcCategoryReport) {
    let mut xcode_files = None;
    if cfg!(target_os = "macos") && !is_symlink(&paths.xcode_derived_data) {
        report.roots.push(display(&paths.xcode_derived_data));
        for dir in real_subdirectories(&paths.xcode_derived_data) {
            if orphaned_derived_data(&dir) {
                let open_files = xcode_files.get_or_insert_with(xcode_open_build_files);
                let active = fs::canonicalize(&dir).map_or(true, |resolved| {
                    open_files.iter().any(|file| file.starts_with(&resolved))
                });
                push_extra_cache(
                    report,
                    &dir,
                    now,
                    "orphaned_xcode_derived_data",
                    active,
                    None,
                );
            }
        }
    }

    let Some(root) = cargo_build_dir_root(&paths.cargo_config) else {
        return;
    };
    // Reject symlinked roots and ancestors; the hash glob must not redirect.
    if fs::canonicalize(&root).ok().as_deref() != Some(root.as_path()) {
        return;
    }
    report.roots.push(display(&root));
    let min_age = Duration::from_secs(paths.cargo_build_dir_idle_days.saturating_mul(86_400));
    let is_hex = |path: &Path, len| {
        let name = file_name(path);
        name.len() == len && name.bytes().all(|byte| byte.is_ascii_hexdigit())
    };
    for bucket in real_subdirectories(&root)
        .into_iter()
        .filter(|p| is_hex(p, 2))
    {
        for dir in real_subdirectories(&bucket)
            .into_iter()
            .filter(|p| is_hex(p, 14))
        {
            push_extra_cache(
                report,
                &dir,
                now,
                "stale_cargo_build_dir",
                false,
                Some(min_age),
            );
        }
    }
}

fn push_extra_cache(
    report: &mut GcCategoryReport,
    path: &Path,
    now: SystemTime,
    reason: &str,
    active: bool,
    min_age: Option<Duration>,
) {
    let Ok(metadata) = fs::symlink_metadata(path) else {
        return;
    };
    if !metadata.is_dir() {
        return;
    }
    let newest = newest_cache_write(path, &metadata);
    let age = newest.and_then(|time| now.duration_since(time).ok());
    if min_age.is_some_and(|minimum| age.is_none_or(|age| age < minimum)) {
        return;
    }
    let mut blockers = Vec::new();
    if active || build_running(path) {
        blockers.push("build_running".into());
    } else if age.is_none_or(|age| age < RECENT_BUILD_WINDOW) {
        blockers.push("recently_built".into());
    }
    report.push(GcCandidate {
        path: display(path),
        bytes: dir_size(path),
        modified_ms: newest.map_or_else(|| modified_ms(&metadata), system_time_ms),
        kind: "directory".into(),
        branch: None,
        reasons: vec![reason.into(), "regenerable".into()],
        blockers,
        identity: Some(file_identity(&metadata)),
    });
}

/// Check nested build output as well as the directory itself. Building can
/// overwrite an existing file without changing any of its parents' mtimes.
fn newest_cache_write(path: &Path, metadata: &fs::Metadata) -> Option<SystemTime> {
    let mut newest = metadata.modified().ok()?;
    let mut visited = 0;
    let mut pending = vec![path.to_path_buf()];
    while let Some(dir) = pending.pop() {
        for entry in fs::read_dir(dir).ok()? {
            let entry = entry.ok()?;
            visited += 1;
            if visited > SIZE_WALK_BUDGET {
                return None;
            }
            let metadata = entry.metadata().ok()?;
            newest = newest.max(metadata.modified().ok()?);
            if metadata.is_dir() {
                pending.push(entry.path());
            }
        }
    }
    Some(newest)
}

fn orphaned_derived_data(dir: &Path) -> bool {
    let plist = dir.join("info.plist");
    if !bounded_regular_file(&plist) {
        return false;
    }
    let Ok(result) = std::process::Command::new("/usr/bin/plutil")
        .args([
            "-extract",
            "WorkspacePath",
            "raw",
            "-expect",
            "string",
            "-o",
            "-",
        ])
        .arg(&plist)
        .output()
    else {
        return false;
    };
    let Ok(value) = std::str::from_utf8(&result.stdout) else {
        return false;
    };
    let workspace = Path::new(value.strip_suffix('\n').unwrap_or(value));
    result.status.success()
        && workspace.is_absolute()
        && fs::symlink_metadata(workspace)
            .is_err_and(|err| err.kind() == std::io::ErrorKind::NotFound)
}

fn xcode_open_build_files() -> Vec<PathBuf> {
    let mut system = sysinfo::System::new();
    system.refresh_processes(sysinfo::ProcessesToUpdate::All, true);
    system
        .processes()
        .iter()
        .filter(|(_, process)| {
            let name = process.name().to_string_lossy().to_ascii_lowercase();
            name == "xcodebuild" || name.contains("buildservice")
        })
        .flat_map(|(pid, _)| crate::proc_files::open_file_paths(pid.as_u32()))
        .collect()
}

fn bounded_regular_file(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && m.len() <= 1024 * 1024)
}

fn cargo_build_dir_root(config: &Path) -> Option<PathBuf> {
    if !bounded_regular_file(config) {
        return None;
    }
    parse_cargo_build_dir_root(&fs::read_to_string(config).ok()?)
}

/// Accept Cargo's ordinary single-line [build] setting. Decline multiline
/// strings, ambiguous spellings, and templates that do not name our hash
/// layout. A partial TOML match must never broaden the deletion scope.
fn parse_cargo_build_dir_root(config: &str) -> Option<PathBuf> {
    if config.contains("\"\"\"") || config.contains("'''") {
        return None;
    }
    let mut in_build = false;
    let mut root = None;
    for line in config.lines().map(str::trim) {
        if line.starts_with('[') {
            in_build = line.split('#').next()?.trim() == "[build]";
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        if !in_build || key.trim() != "build-dir" {
            continue;
        }
        if root.is_some() {
            return None;
        }
        let value = value.trim_start();
        let (path, rest) = if let Some(literal) = value.strip_prefix('\'') {
            let (path, rest) = literal.split_once('\'')?;
            (path.to_owned(), rest)
        } else {
            let mut stream = serde_json::Deserializer::from_str(value).into_iter::<String>();
            let path = stream.next()?.ok()?;
            (path, &value[stream.byte_offset()..])
        };
        if !rest.trim().is_empty() && !rest.trim_start().starts_with('#') {
            return None;
        }
        let prefix = path
            .strip_suffix("{workspace-path-hash}")?
            .strip_suffix('/')?;
        let path = Path::new(prefix);
        if !path.is_absolute()
            || path.parent().is_none()
            || path
                .components()
                .any(|c| matches!(c, std::path::Component::ParentDir))
            || prefix.contains(['{', '}'])
        {
            return None;
        }
        root = Some(path.to_path_buf());
    }
    root
}

/// A Cargo target directory touched within this window may belong to a build
/// that is still running. The daemon cannot see builds a person starts by hand
/// in a primary repository, so recent output is the only signal it has.
const RECENT_BUILD_WINDOW: Duration = Duration::from_secs(60 * 60);

/// Repositories whose own Cargo output `--deep` offers: the ones the daemon
/// has sessions for, and those directly under an operator-declared checkout
/// root (`gc.json` or `--root`). Parents of known repositories are not
/// included: they can hold any number of unrelated personal projects.
fn primary_repositories(paths: &GcPaths, opts: &GcOptions, refs: &GcRefs) -> Vec<PathBuf> {
    let mut roots = paths.checkout_roots.clone();
    if let Some(extra) = &opts.roots {
        roots.extend(extra.iter().cloned());
    }
    let mut repos: Vec<PathBuf> = refs.repo_paths.clone();
    for root in &roots {
        repos.extend(real_subdirectories(root));
    }
    repos.retain(|repo| is_primary_repository(repo));
    repos.sort();
    repos.dedup();
    repos
}

fn is_primary_repository(path: &Path) -> bool {
    !is_symlink(path)
        && fs::symlink_metadata(path.join(".git"))
            .map(|m| m.file_type().is_dir())
            .unwrap_or(false)
}

/// `<repo>/target` and `<repo>/<child>/target` (a fuzz crate, a nested
/// clone), each only when cargo's markers identify it. No deeper walk.
fn primary_cargo_targets(repo: &Path) -> Vec<PathBuf> {
    let mut crates = vec![repo.to_path_buf()];
    crates.extend(
        real_subdirectories(repo)
            .into_iter()
            .filter(|child| !matches!(file_name(child).as_str(), ".git" | "target")),
    );
    crates
        .into_iter()
        .filter(|dir| is_cargo_root_target(dir))
        .map(|dir| dir.join("target"))
        .collect()
}

/// True when a live session or unfinished task points inside `repo` or at
/// one of its linked worktrees, wherever that worktree lives.
fn repository_in_use(repo: &Path, refs: &GcRefs) -> bool {
    let pinned: Vec<&PathBuf> = refs
        .active_session_worktrees
        .iter()
        .chain(refs.active_task_worktrees.iter())
        .collect();
    if pinned.is_empty() {
        return false;
    }
    let canonical_repo = fs::canonicalize(repo).unwrap_or_else(|_| repo.to_path_buf());
    if pinned.iter().any(|pin| {
        fs::canonicalize(pin)
            .unwrap_or_else(|_| pin.to_path_buf())
            .starts_with(&canonical_repo)
    }) {
        return true;
    }
    let Ok(repository) = Repository::open(repo) else {
        return false;
    };
    let Ok(names) = repository.worktrees() else {
        return false;
    };
    names.iter().flatten().any(|name| {
        repository
            .find_worktree(name)
            .map(|worktree| pinned.iter().any(|pin| same_path(pin, worktree.path())))
            .unwrap_or(false)
    })
}

/// Newest modification time among `target`, its profile directories and their
/// immediate entries. Cargo rewrites `deps`, `incremental` and `.fingerprint`
/// on every build, so their directory times move even for a no-op rebuild.
fn built_recently(target: &Path, now: SystemTime) -> bool {
    let mut newest = fs::symlink_metadata(target).and_then(|m| m.modified()).ok();
    let mut consider = |path: &Path| {
        if let Ok(modified) = fs::symlink_metadata(path).and_then(|m| m.modified()) {
            newest = Some(newest.map_or(modified, |current| current.max(modified)));
        }
    };
    let profiles: Vec<PathBuf> = fs::read_dir(target)
        .map(|entries| entries.flatten().map(|entry| entry.path()).collect())
        .unwrap_or_default();
    for profile in &profiles {
        consider(profile);
        if is_symlink(profile) {
            continue;
        }
        if let Ok(entries) = fs::read_dir(profile) {
            for entry in entries.flatten() {
                consider(&entry.path());
            }
        }
    }
    match newest {
        // A time in the future also counts as recent: the clock cannot prove
        // the build has stopped.
        Some(modified) => now
            .duration_since(modified)
            .map(|age| age < RECENT_BUILD_WINDOW)
            .unwrap_or(true),
        None => true,
    }
}

/// Whether a cargo process holds a build lock in `target`. A build can rewrite
/// only files deep under `build/` or `.fingerprint/`, which leaves every
/// directory time `built_recently` reads unchanged, but cargo holds a lock in
/// the profile directory (`<profile>/` or `<triple>/<profile>/`) for the whole
/// build: `.cargo-lock` up to the 1.8x releases, `.cargo-build-lock` and
/// `.cargo-artifact-lock` in cargo 1.99, which only opens `.cargo-lock`. The
/// probe takes a shared lock without waiting and drops it at once.
fn build_running(target: &Path) -> bool {
    let real_dirs = |dir: &Path| -> Vec<PathBuf> {
        fs::read_dir(dir)
            .map(|entries| {
                entries
                    .flatten()
                    .map(|entry| entry.path())
                    .filter(|path| {
                        fs::symlink_metadata(path)
                            .map(|m| m.file_type().is_dir())
                            .unwrap_or(false)
                    })
                    .collect()
            })
            .unwrap_or_default()
    };
    let mut profiles = real_dirs(target);
    for triple in profiles.clone() {
        profiles.extend(real_dirs(&triple));
    }
    profiles.iter().any(|profile| {
        CARGO_BUILD_LOCKS
            .iter()
            .any(|name| lock_held(&profile.join(name)))
    })
}

const CARGO_BUILD_LOCKS: [&str; 3] = [".cargo-lock", ".cargo-build-lock", ".cargo-artifact-lock"];

fn lock_held(path: &Path) -> bool {
    use std::os::unix::io::AsRawFd;
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.file_type().is_file() => {}
        _ => return false,
    }
    let Ok(file) = fs::File::open(path) else {
        return false;
    };
    // SAFETY: flock on a descriptor this function owns; it is released below
    // and again when `file` closes.
    let fd = file.as_raw_fd();
    if unsafe { libc::flock(fd, libc::LOCK_SH | libc::LOCK_NB) } == 0 {
        unsafe { libc::flock(fd, libc::LOCK_UN) };
        return false;
    }
    std::io::Error::last_os_error().raw_os_error() == Some(libc::EWOULDBLOCK)
}

/// Signature line cargo writes into every target directory it creates.
const CARGO_CACHEDIR_TAG_SIGNATURE: &str = "Signature: 8a477f597d28d172789f06886806bc55";

/// Whether `<worktree>/target` is Cargo's build output for that worktree.
///
/// Other Rust repositories keep their output at the root rather than under
/// `daemon/`, and agent worktrees of those repositories are what fill a disk.
/// `target` is too common a name to delete on sight, so the directory counts
/// only when the worktree has a `Cargo.toml` and cargo's own `CACHEDIR.TAG`
/// marks the directory as a regenerable cache.
fn is_cargo_root_target(worktree: &Path) -> bool {
    if !worktree.join("Cargo.toml").is_file() {
        return false;
    }
    let tag = worktree.join("target").join("CACHEDIR.TAG");
    // Only a regular file, and only the signature's bytes: a FIFO would block
    // the scan on open, and a large file would be read whole into memory.
    match fs::symlink_metadata(&tag) {
        Ok(metadata) if metadata.file_type().is_file() => {}
        _ => return false,
    }
    let Ok(file) = fs::File::open(&tag) else {
        return false;
    };
    let mut head = Vec::with_capacity(CARGO_CACHEDIR_TAG_SIGNATURE.len());
    use std::io::Read;
    if file
        .take(CARGO_CACHEDIR_TAG_SIGNATURE.len() as u64)
        .read_to_end(&mut head)
        .is_err()
    {
        return false;
    }
    head == CARGO_CACHEDIR_TAG_SIGNATURE.as_bytes()
}

// ---------------------------------------------------------------------------
// Worktree verdicts
// ---------------------------------------------------------------------------

/// Decide whether a worktree directory can go, and say why either way.
///
/// The blocker list is what keeps this safe. Anything that could represent
/// work-in-progress — uncommitted files, commits absent from the parent repo,
/// a session or task still pointing here — lands there, and the sweep honours
/// it even under `--apply`.
fn worktree_candidate(path: &Path, kind: &str, refs: &GcRefs) -> GcCandidate {
    let mut reasons = Vec::new();
    let mut blockers = Vec::new();
    let mut branch = None;
    let metadata = fs::symlink_metadata(path).ok();

    if let Some(pin) = refs.is_pinned(path) {
        blockers.push(pin.to_string());
    } else {
        reasons.push("no_active_session".into());
    }

    // The scanners reject symlinks, but an entry can be replaced after the
    // scan and before an apply pass reaches it. Check before Repository::open:
    // libgit2 follows directory symlinks and could otherwise inspect (or later
    // prune) an unrelated live worktree outside the managed tree.
    if metadata
        .as_ref()
        .map(|value| value.file_type().is_symlink())
        .unwrap_or(false)
    {
        blockers.push("path_is_symlink".into());
        return GcCandidate {
            path: display(path),
            bytes: 0,
            modified_ms: metadata.as_ref().map(modified_ms).unwrap_or(0),
            kind: kind.to_string(),
            branch,
            reasons,
            blockers,
            identity: metadata.as_ref().map(file_identity),
        };
    }

    match Repository::open(path) {
        Ok(repo) => {
            branch = repo
                .head()
                .ok()
                .and_then(|head| head.shorthand().map(|s| s.to_string()));

            match repo.statuses(Some(
                git2::StatusOptions::new()
                    .include_untracked(true)
                    .recurse_untracked_dirs(true),
            )) {
                Ok(statuses) if statuses.is_empty() => reasons.push("clean".into()),
                Ok(_) => blockers.push("uncommitted_changes".into()),
                Err(_) => blockers.push("status_unavailable".into()),
            }

            match unmerged_commits(&repo) {
                Some(0) => reasons.push("no_unmerged_commits".into()),
                Some(ahead) => blockers.push(format!("unmerged_commits={ahead}")),
                None => blockers.push("merge_state_unknown".into()),
            }
        }
        Err(_) if parent_gitdir_missing(path) => {
            // The repository this worktree belonged to is gone, so git cannot
            // prove that the checkout has no uncommitted files. Preserve it by
            // default; an operator can explicitly accept that uncertainty with
            // `--force`, which relaxes this single `unopenable` blocker.
            reasons.push("parent_repo_gone".into());
            blockers.push("unopenable".into());
        }
        Err(_) => blockers.push("unopenable".into()),
    }

    // reclaim() refuses a checkout it cannot match to a registered worktree
    // (no `.git` file, a layout it cannot resolve, or a registration that
    // names another path). Block it here too, so plan and dry-run do not list
    // a removal that the sweep then refuses.
    if !reasons.iter().any(|r| r == "parent_repo_gone") {
        match verified_worktree_owner(path) {
            Ok(Some(_)) => {}
            Ok(None) => blockers.push("registration_missing".into()),
            Err(_) => blockers.push("registration_mismatch".into()),
        }
    }

    GcCandidate {
        path: display(path),
        bytes: dir_size(path),
        modified_ms: metadata.as_ref().map(modified_ms).unwrap_or(0),
        kind: kind.to_string(),
        branch,
        reasons,
        blockers,
        identity: metadata.as_ref().map(file_identity),
    }
}

/// Commits on this worktree's HEAD that exist nowhere else we can see.
///
/// The quick answer compares against the branch's upstream, or the primary
/// repository's HEAD when there is no upstream. That answer is kept whenever it
/// is zero. A non-zero answer is only a lower bound on safety: a release tag, a
/// remote branch or another local branch can hold the same commits after the
/// primary moved on, so the count is redone against every durable ref (see
/// [`commits_held_nowhere_else`]). `None` means no baseline could be
/// established — treated as a blocker.
fn unmerged_commits(repo: &Repository) -> Option<usize> {
    let head = repo.head().ok()?;
    let local_oid = head.target()?;
    let own_branch = head.is_branch().then(|| head.shorthand()).flatten();

    let quick = quick_unmerged_commits(repo, local_oid, own_branch);
    match quick {
        Some(0) | None => quick,
        Some(_) => commits_held_nowhere_else(repo, local_oid, own_branch).or(quick),
    }
}

fn quick_unmerged_commits(
    repo: &Repository,
    local_oid: git2::Oid,
    own_branch: Option<&str>,
) -> Option<usize> {
    if let Some(name) = own_branch {
        if let Ok(branch) = repo.find_branch(name, git2::BranchType::Local) {
            if let Ok(upstream) = branch.upstream() {
                if let Some(upstream_oid) = upstream.get().target() {
                    return repo
                        .graph_ahead_behind(local_oid, upstream_oid)
                        .ok()
                        .map(|(ahead, _)| ahead);
                }
            }
        }
    }

    // No upstream: compare against the repository this worktree was cut from.
    // For a linked worktree `repo.path()` is `<main>/.git/worktrees/<name>/`,
    // so three levels up is the primary working directory.
    let primary = repo
        .path()
        .parent()
        .and_then(Path::parent)
        .and_then(Path::parent)?;
    let primary_repo = Repository::open(primary).ok()?;
    let primary_oid = primary_repo.head().ok()?.target()?;
    repo.graph_ahead_behind(local_oid, primary_oid)
        .ok()
        .map(|(ahead, _)| ahead)
}

/// Commits reachable from `local_oid` that no durable ref also reaches.
///
/// Durable means a tag, a remote-tracking branch, or a local branch that no
/// reclaimable checkout owns. The worktree's own branch, `agent/*` branches and
/// branches checked out in linked worktrees are excluded: they are what a
/// sweep removes, so two agent checkouts must not vouch for each other. Refs
/// outside those namespaces (stash, tool backups) are excluded as well.
/// `None` when no durable ref exists, so the caller keeps its own count.
fn commits_held_nowhere_else(
    repo: &Repository,
    local_oid: git2::Oid,
    own_branch: Option<&str>,
) -> Option<usize> {
    let checked_out = branches_checked_out_in_linked_worktrees(repo);
    let mut walk = repo.revwalk().ok()?;
    walk.push(local_oid).ok()?;

    let mut durable_refs = 0;
    for reference in repo.references().ok()?.flatten() {
        let Some(name) = reference.name() else {
            continue;
        };
        let durable = match name.strip_prefix("refs/heads/") {
            Some(branch) => {
                Some(branch) != own_branch
                    && !branch.starts_with("agent/")
                    && !checked_out.contains(branch)
            }
            None => name.starts_with("refs/remotes/") || name.starts_with("refs/tags/"),
        };
        if !durable {
            continue;
        }
        let Ok(commit) = reference.peel_to_commit() else {
            continue;
        };
        if walk.hide(commit.id()).is_ok() {
            durable_refs += 1;
        }
    }
    if durable_refs == 0 {
        return None;
    }
    let mut count = 0;
    for oid in walk {
        oid.ok()?;
        count += 1;
    }
    Some(count)
}

fn branches_checked_out_in_linked_worktrees(repo: &Repository) -> HashSet<String> {
    let mut branches = HashSet::new();
    let Ok(names) = repo.worktrees() else {
        return branches;
    };
    for name in names.iter().flatten() {
        let Ok(worktree) = repo.find_worktree(name) else {
            continue;
        };
        let Ok(linked) = Repository::open_from_worktree(&worktree) else {
            continue;
        };
        let Ok(head) = linked.head() else {
            continue;
        };
        if head.is_branch() {
            if let Some(branch) = head.shorthand() {
                branches.insert(branch.to_string());
            }
        }
    }
    branches
}

/// True when `.git` is a file pointing at a gitdir that no longer exists.
fn parent_gitdir_missing(path: &Path) -> bool {
    let git_file = path.join(".git");
    let Ok(metadata) = fs::symlink_metadata(&git_file) else {
        return false;
    };
    if !metadata.file_type().is_file() {
        return false;
    }
    let Ok(contents) = fs::read_to_string(&git_file) else {
        return false;
    };
    let Some(target) = contents.trim().strip_prefix("gitdir:") else {
        return false;
    };
    !Path::new(target.trim()).exists()
}

fn is_linked_worktree(path: &Path) -> bool {
    let git_file = path.join(".git");
    fs::symlink_metadata(&git_file)
        .map(|m| m.file_type().is_file())
        .unwrap_or(false)
}

/// `<project>-<role>-<yyMMdd>-<hex4>`, the shape `PeerProjectBootstrap` mints.
fn looks_like_agent_checkout(name: &str) -> bool {
    let parts: Vec<&str> = name.rsplitn(3, '-').collect();
    if parts.len() < 3 {
        return false;
    }
    let suffix = parts[0];
    let date = parts[1];
    suffix.len() == 4
        && suffix.bytes().all(|b| b.is_ascii_hexdigit())
        && date.len() == 6
        && date.bytes().all(|b| b.is_ascii_digit())
}

fn is_daemon_worktree_name(name: &str) -> bool {
    let Some(suffix) = name.strip_prefix("term-mesh_wt_") else {
        return false;
    };
    suffix.len() == 8 && suffix.bytes().all(|b| b.is_ascii_hexdigit())
}

fn find_linked_worktrees(root: &Path, depth: usize) -> Vec<PathBuf> {
    let mut found = Vec::new();
    if depth == 0 {
        return found;
    }
    for dir in real_subdirectories(root) {
        if is_linked_worktree(&dir) {
            found.push(dir);
        } else {
            found.extend(find_linked_worktrees(&dir, depth - 1));
        }
    }
    found
}

// ---------------------------------------------------------------------------
// Sweep
// ---------------------------------------------------------------------------

/// Act on a plan. With `apply == false` nothing is touched and every
/// reclaimable candidate comes back as `would_remove`.
///
/// `force` relaxes exactly one blocker — `unopenable`, where git cannot answer
/// and the operator has decided anyway. Every other blocker holds.
pub fn execute_sweep(
    paths: &GcPaths,
    plan: &GcPlan,
    apply: bool,
    force: bool,
    current_refs: &GcRefs,
) -> Result<SweepSummary, String> {
    // Rust runs independent `#[test]` functions concurrently in one process.
    // They all exercise this process-global lock, so a non-blocking acquire
    // would make otherwise unrelated GC tests fail depending on scheduling.
    // Production keeps the non-blocking contract: a second caller gets a
    // deterministic `GC_BUSY` instead of waiting behind a long filesystem walk.
    #[cfg(test)]
    let _guard = SWEEP_LOCK
        .lock()
        .map_err(|_| "GC_BUSY: sweep lock is poisoned".to_string())?;
    #[cfg(not(test))]
    let _guard = SWEEP_LOCK
        .try_lock()
        .map_err(|_| "GC_BUSY: another sweep is already running".to_string())?;

    let mut summary = SweepSummary {
        applied: apply,
        ..Default::default()
    };

    for category in &plan.categories {
        // Results, boards and logs can change while a large worktree scan is
        // running. Re-scan each managed non-worktree category once immediately
        // before acting on it. A candidate that disappeared, became fresh,
        // gained a liveness blocker, or moved behind a symlink is no longer in
        // scope for this sweep.
        let refreshed_category = if apply {
            match category.category.as_str() {
                CATEGORY_TEAM_RESULTS => Some(scan_team_results(paths, SystemTime::now())),
                CATEGORY_TEAM_BOARDS => {
                    Some(scan_team_boards(paths, current_refs, SystemTime::now()))
                }
                CATEGORY_LOGS => Some(scan_logs(paths, SystemTime::now())),
                CATEGORY_PEER_SURFACES => Some(scan_peer_surfaces(
                    &GcOptions {
                        peer_idle_days: plan.peer_idle_days,
                        ..GcOptions::default()
                    },
                    current_refs,
                    SystemTime::now(),
                )),
                CATEGORY_BUILD_CACHES => Some(scan_build_caches(
                    paths,
                    &GcOptions {
                        categories: Some(vec![CATEGORY_BUILD_CACHES.to_string()]),
                        // Same roots the plan was built with. Dropping them
                        // here hid every candidate found under a caller's
                        // `--root` behind "changed since planning".
                        roots: plan.scan_roots.clone(),
                        deep: true,
                        peer_idle_days: None,
                    },
                    current_refs,
                    SystemTime::now(),
                )),
                _ => None,
            }
        } else {
            None
        };

        for candidate in &category.candidates {
            if !candidate_allowed(candidate, force) {
                summary.skipped += 1;
                summary.outcomes.push(SweepOutcome {
                    path: candidate.path.clone(),
                    category: category.category.clone(),
                    action: "skipped".into(),
                    reason: candidate.blockers.join(","),
                    bytes: candidate.bytes,
                });
                continue;
            }

            if !apply {
                summary.outcomes.push(SweepOutcome {
                    path: candidate.path.clone(),
                    category: category.category.clone(),
                    action: "would_remove".into(),
                    reason: candidate.reasons.join(","),
                    bytes: candidate.bytes,
                });
                summary.reclaimed_bytes += candidate.bytes;
                summary.removed += 1;
                continue;
            }

            // A full scan can take long enough for a clean idle worktree to
            // become dirty or active before its turn in the sweep. Never let a
            // stale plan expand what is removable: only candidates accepted by
            // the original plan reach here, and worktrees are then checked
            // again against the current filesystem and current daemon refs.
            let refreshed_worktree;
            let refreshed_empty_dir;
            let candidate = if candidate.kind == "worktree" || candidate.kind == "checkout" {
                refreshed_worktree =
                    worktree_candidate(Path::new(&candidate.path), &candidate.kind, current_refs);
                if candidate.identity != refreshed_worktree.identity {
                    summary.skipped += 1;
                    summary.outcomes.push(SweepOutcome {
                        path: candidate.path.clone(),
                        category: category.category.clone(),
                        action: "skipped".into(),
                        reason: "candidate_replaced_since_plan".into(),
                        bytes: candidate.bytes,
                    });
                    continue;
                }
                if !candidate_allowed(&refreshed_worktree, force) {
                    summary.skipped += 1;
                    summary.outcomes.push(SweepOutcome {
                        path: refreshed_worktree.path.clone(),
                        category: category.category.clone(),
                        action: "skipped".into(),
                        reason: refreshed_worktree.blockers.join(","),
                        bytes: refreshed_worktree.bytes,
                    });
                    continue;
                }
                &refreshed_worktree
            } else if category.category == CATEGORY_DAEMON_WORKTREES
                && candidate.reasons.iter().any(|r| r == "empty_repo_dir")
            {
                // Re-read only this directory instead of rescanning every
                // worktree: one created in it since planning disqualifies it.
                let Some(current) = empty_repo_dir_candidate(Path::new(&candidate.path)) else {
                    summary.skipped += 1;
                    summary.outcomes.push(SweepOutcome {
                        path: candidate.path.clone(),
                        category: category.category.clone(),
                        action: "skipped".into(),
                        reason: "candidate_changed_or_no_longer_eligible".into(),
                        bytes: candidate.bytes,
                    });
                    continue;
                };
                if candidate.identity != current.identity {
                    summary.skipped += 1;
                    summary.outcomes.push(SweepOutcome {
                        path: candidate.path.clone(),
                        category: category.category.clone(),
                        action: "skipped".into(),
                        reason: "candidate_replaced_since_plan".into(),
                        bytes: candidate.bytes,
                    });
                    continue;
                }
                refreshed_empty_dir = current;
                &refreshed_empty_dir
            } else if let Some(refreshed) = &refreshed_category {
                let Some(current) = refreshed
                    .candidates
                    .iter()
                    .find(|current| current.path == candidate.path)
                else {
                    summary.skipped += 1;
                    summary.outcomes.push(SweepOutcome {
                        path: candidate.path.clone(),
                        category: category.category.clone(),
                        action: "skipped".into(),
                        reason: "candidate_changed_or_no_longer_eligible".into(),
                        bytes: candidate.bytes,
                    });
                    continue;
                };
                if candidate.identity != current.identity {
                    summary.skipped += 1;
                    summary.outcomes.push(SweepOutcome {
                        path: candidate.path.clone(),
                        category: category.category.clone(),
                        action: "skipped".into(),
                        reason: "candidate_replaced_since_plan".into(),
                        bytes: candidate.bytes,
                    });
                    continue;
                }
                if !candidate_allowed(current, force) {
                    summary.skipped += 1;
                    summary.outcomes.push(SweepOutcome {
                        path: current.path.clone(),
                        category: category.category.clone(),
                        action: "skipped".into(),
                        reason: current.blockers.join(","),
                        bytes: current.bytes,
                    });
                    continue;
                }
                current
            } else {
                candidate
            };

            match reclaim(candidate, &category.category, current_refs) {
                Ok(action) => {
                    summary.removed += 1;
                    summary.reclaimed_bytes += candidate.bytes;
                    summary.outcomes.push(SweepOutcome {
                        path: candidate.path.clone(),
                        category: category.category.clone(),
                        action,
                        reason: candidate.reasons.join(","),
                        bytes: candidate.bytes,
                    });
                }
                Err(error) => {
                    summary.skipped += 1;
                    summary.outcomes.push(SweepOutcome {
                        path: candidate.path.clone(),
                        category: category.category.clone(),
                        action: "skipped".into(),
                        reason: error,
                        bytes: candidate.bytes,
                    });
                }
            }
        }
    }

    if apply {
        record_sweep("apply", &summary);
        log_sweep(&paths.logs, "apply", &summary);
    }
    Ok(summary)
}

fn candidate_allowed(candidate: &GcCandidate, force: bool) -> bool {
    candidate.reclaimable()
        || (force && candidate.blockers.len() == 1 && candidate.blockers[0] == "unopenable")
}

fn reclaim(candidate: &GcCandidate, category: &str, refs: &GcRefs) -> Result<String, String> {
    let path = PathBuf::from(&candidate.path);

    if category == CATEGORY_WORKTREE_META {
        return prune_worktree_meta(candidate).map(|_| "removed".to_string());
    }

    if category == CATEGORY_PEER_SURFACES {
        let surface_id = candidate
            .path
            .strip_prefix(PEER_SURFACE_PATH_PREFIX)
            .ok_or_else(|| format!("not a peer surface: {}", candidate.path))?;
        return refs
            .peer_host
            .as_ref()
            .and_then(std::sync::Weak::upgrade)
            .ok_or_else(|| "peer host is not running".to_string())?
            .reclaim_idle_surface(surface_id)
            .map(|()| "ended".to_string());
    }

    if candidate.reasons.iter().any(|r| r == "rotate") {
        return rotate_log(&path).map(|_| "rotated".to_string());
    }

    let is_worktree = candidate.kind == "worktree" || candidate.kind == "checkout";
    let is_empty_repo_dir = candidate.reasons.iter().any(|r| r == "empty_repo_dir");

    // Never ask git/libgit2 to remove the working tree itself. The path may
    // have been replaced after the candidate refresh, and libgit2 follows a
    // directory symlink while resolving the linked checkout. Inspect the
    // path first, read only the registration owner, then use std's
    // symlink-safe removal and prune the now-dangling registration below.
    let metadata = fs::symlink_metadata(&path).map_err(|e| e.to_string())?;
    if metadata.file_type().is_symlink() {
        return Err("refusing to remove a symlink".into());
    }
    if candidate.identity != Some(file_identity(&metadata)) {
        return Err("candidate_replaced_after_refresh".into());
    }

    // Non-recursive on purpose: a worktree created here after planning must
    // make this fail rather than be deleted.
    if is_empty_repo_dir {
        fs::remove_dir(&path).map_err(|e| e.to_string())?;
        return Ok("removed".to_string());
    }

    // The registration has to be read before the directory goes: `.git` is
    // what names the owning repository. If that pointer now names a different
    // live worktree, the candidate was replaced after its refresh and must not
    // be removed. Missing parent repositories remain removable only through
    // the existing explicit `--force` path.
    let owner = if is_worktree {
        let owner = verified_worktree_owner(&path)?;
        if owner.is_none() && !candidate.reasons.iter().any(|r| r == "parent_repo_gone") {
            return Err("refusing to remove a worktree whose registration vanished".into());
        }
        owner
    } else {
        None
    };

    if metadata.file_type().is_dir() {
        fs::remove_dir_all(&path).map_err(|e| e.to_string())?;
    } else {
        fs::remove_file(&path).map_err(|e| e.to_string())?;
    }

    // Drop the now-dangling registration, or `git worktree list` keeps
    // reporting it as `prunable` and the branch cannot be checked out again.
    if let Some((repo_root, name)) = owner {
        prune_registration(&repo_root, &name, false);
    }
    Ok("removed".to_string())
}

/// `(owning repository, worktree name)` read out of a linked worktree's
/// `.git` pointer file, which reads `gitdir: <main>/.git/worktrees/<name>`.
fn worktree_owner(path: &Path) -> Option<(PathBuf, String)> {
    let contents = fs::read_to_string(path.join(".git")).ok()?;
    let target = contents.trim().strip_prefix("gitdir:")?.trim();
    let gitdir = Path::new(target);
    let name = gitdir.file_name()?.to_str()?.to_string();
    let main_root = gitdir.parent()?.parent()?.parent()?.to_path_buf();
    Some((main_root, name))
}

fn verified_worktree_owner(path: &Path) -> Result<Option<(PathBuf, String)>, String> {
    let Some((repo_root, name)) = worktree_owner(path) else {
        return Ok(None);
    };
    let Ok(repo) = Repository::open(&repo_root) else {
        return Ok(None);
    };
    let Ok(worktree) = repo.find_worktree(&name) else {
        return Ok(None);
    };

    let registered = worktree.path();
    let same_path = match (fs::canonicalize(path), fs::canonicalize(registered)) {
        (Ok(candidate), Ok(registered)) => candidate == registered,
        _ => path == registered,
    };
    if !same_path {
        return Err(format!(
            "refusing to remove a worktree whose registration points at {}",
            registered.display()
        ));
    }

    Ok(Some((repo_root, name)))
}

fn prune_registration(repo_root: &Path, name: &str, with_working_tree: bool) -> Option<()> {
    let repo = Repository::open(repo_root).ok()?;
    let worktree = repo.find_worktree(name).ok()?;
    worktree
        .prune(Some(
            git2::WorktreePruneOptions::new()
                .valid(true)
                .working_tree(with_working_tree),
        ))
        .ok()?;
    Some(())
}

fn prune_worktree_meta(candidate: &GcCandidate) -> Result<(), String> {
    // The scan recorded the owning repo alongside the reason so the prune does
    // not have to rediscover it.
    let repo_path = candidate
        .reasons
        .iter()
        .find_map(|r| r.strip_prefix("repo="))
        .ok_or_else(|| "missing repo reference".to_string())?;
    let repo = Repository::open(repo_path).map_err(|e| e.to_string())?;
    let target = PathBuf::from(&candidate.path);

    // A checkout can be recreated after the scan. Never prune its registration
    // from a stale plan. `symlink_metadata` also treats a broken symlink as an
    // occupant, which is the conservative answer at a deletion boundary.
    if fs::symlink_metadata(&target).is_ok() {
        return Err("worktree path exists again".into());
    }

    let names = repo.worktrees().map_err(|e| e.to_string())?;
    for name in names.iter().flatten() {
        let Ok(worktree) = repo.find_worktree(name) else {
            continue;
        };
        if worktree.path() != target {
            continue;
        }
        return worktree
            .prune(Some(git2::WorktreePruneOptions::new().valid(true)))
            .map_err(|e| e.to_string());
    }
    Err("worktree registration no longer present".into())
}

fn rotate_log(path: &Path) -> Result<(), String> {
    let rotated = path.with_extension("log.1");
    let _ = fs::remove_file(&rotated);
    fs::rename(path, &rotated).map_err(|e| e.to_string())
}

/// `refs` for the unattended sweep: the peer host's shells join them only
/// when `gc.json` sets `reclaim_idle_shells` and a peer host runs.
pub fn periodic_refs(
    refs: GcRefs,
    paths: &GcPaths,
    host: Option<std::sync::Arc<crate::peer::layout::PeerHost>>,
) -> GcRefs {
    match host {
        Some(host) if paths.reclaim_idle_shells => GcRefs {
            peer_surfaces: Some(host.surface_activity()),
            peer_host: Some(std::sync::Arc::downgrade(&host)),
            ..refs
        },
        _ => refs,
    }
}

/// The unattended sweep. Restricted to [`AUTO_CATEGORIES`], plus idle peer
/// shells when `gc.json` sets `reclaim_idle_shells`, so it can never remove a
/// worktree or a checkout no matter what the scan turned up.
pub fn periodic_safe_sweep(paths: &GcPaths, refs: &GcRefs) -> Result<SweepSummary, String> {
    let mut categories: Vec<String> = AUTO_CATEGORIES.iter().map(|c| c.to_string()).collect();
    if paths.reclaim_idle_shells {
        categories.push(CATEGORY_PEER_SURFACES.to_string());
    }
    let opts = GcOptions {
        categories: Some(categories),
        roots: None,
        deep: false,
        peer_idle_days: None,
    };
    let plan = build_plan(paths, &opts, refs);
    let summary = execute_sweep(paths, &plan, true, false, refs)?;
    record_sweep("periodic", &summary);
    Ok(summary)
}

/// Append one line per sweep to `<logs>/gc.log`. Best effort.
///
/// Takes the directory rather than resolving the home directory itself so a
/// test sweep writes into its own tree instead of the developer's home.
fn log_sweep(dir: &Path, mode: &str, summary: &SweepSummary) {
    if fs::create_dir_all(dir).is_err() {
        return;
    }
    let entry = serde_json::json!({
        "at_ms": now_ms(),
        "mode": mode,
        "removed": summary.removed,
        "skipped": summary.skipped,
        "reclaimed_bytes": summary.reclaimed_bytes,
    });
    use std::io::Write;
    if let Ok(mut file) = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join("gc.log"))
    {
        let _ = writeln!(file, "{entry}");
    }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn display(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

#[cfg(unix)]
fn file_identity(metadata: &fs::Metadata) -> FileIdentity {
    use std::os::unix::fs::MetadataExt;

    FileIdentity {
        device: metadata.dev(),
        inode: metadata.ino(),
        born: metadata
            .created()
            .ok()
            .and_then(|created| created.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|since_epoch| (since_epoch.as_secs(), since_epoch.subsec_nanos())),
    }
}

#[cfg(not(unix))]
fn file_identity(metadata: &fs::Metadata) -> FileIdentity {
    FileIdentity {
        modified_ms: modified_ms(metadata),
        len: metadata.len(),
    }
}

fn same_path(left: &Path, right: &Path) -> bool {
    if left == right {
        return true;
    }
    match (fs::canonicalize(left), fs::canonicalize(right)) {
        (Ok(left), Ok(right)) => left == right,
        _ => false,
    }
}

fn file_name(path: &Path) -> String {
    path.file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default()
}

fn is_symlink(path: &Path) -> bool {
    fs::symlink_metadata(path)
        .map(|m| m.file_type().is_symlink())
        .unwrap_or(false)
}

/// Direct subdirectories, symlinks excluded. Every scanner goes through this so
/// a symlinked entry can never redirect a sweep outside the managed tree.
fn real_subdirectories(root: &Path) -> Vec<PathBuf> {
    let Ok(entries) = fs::read_dir(root) else {
        return Vec::new();
    };
    let mut dirs = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(metadata) = fs::symlink_metadata(&path) else {
            continue;
        };
        if metadata.file_type().is_dir() {
            dirs.push(path);
        }
    }
    dirs.sort();
    dirs
}

fn dir_size(path: &Path) -> u64 {
    let mut total = 0u64;
    let mut visited = 0usize;
    let mut stack = vec![path.to_path_buf()];

    while let Some(dir) = stack.pop() {
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            if visited >= SIZE_WALK_BUDGET {
                return total;
            }
            visited += 1;
            // DirEntry::metadata does not traverse symlinks, so a link counts
            // as its own small size rather than its target's.
            let Ok(metadata) = entry.metadata() else {
                continue;
            };
            if metadata.file_type().is_dir() {
                stack.push(entry.path());
            } else {
                total += metadata.len();
            }
        }
    }
    total
}

fn age_of(metadata: &fs::Metadata, now: SystemTime) -> Option<Duration> {
    let modified = metadata.modified().ok()?;
    now.duration_since(modified).ok()
}

fn modified_ms(metadata: &fs::Metadata) -> u64 {
    metadata
        .modified()
        .ok()
        .map(system_time_ms)
        .unwrap_or_default()
}

fn system_time_ms(time: SystemTime) -> u64 {
    time.duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or_default()
}

fn now_ms() -> u64 {
    system_time_ms(SystemTime::now())
}

/// Convenience for callers that only need the headline numbers.
pub fn summarize(plan: &GcPlan) -> serde_json::Value {
    serde_json::json!({
        "categories": plan.categories.iter().map(|c| serde_json::json!({
            "category": c.category,
            "entry_count": c.entry_count,
            "candidate_count": c.reclaimable_count(),
            "total_bytes": c.total_bytes,
            "reclaimable_bytes": c.reclaimable_bytes,
            "auto": c.auto,
            "note": c.note,
        })).collect::<Vec<_>>(),
        "total_bytes": plan.total_bytes,
        "reclaimable_bytes": plan.reclaimable_bytes,
    })
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command;

    fn git(args: &[&str], cwd: &Path) {
        let out = Command::new("git")
            .args(args)
            .current_dir(cwd)
            .output()
            .expect("git runs");
        assert!(
            out.status.success(),
            "git {args:?} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
    }

    /// A primary repo with one commit, plus the empty worktree base directory.
    fn init_repo(root: &Path) -> PathBuf {
        let repo = root.join("repo");
        fs::create_dir_all(&repo).unwrap();
        git(&["init", "-b", "main"], &repo);
        git(&["config", "user.email", "t@t.test"], &repo);
        git(&["config", "user.name", "T"], &repo);
        fs::write(repo.join("README.md"), "# test\n").unwrap();
        git(&["add", "."], &repo);
        git(&["commit", "-m", "init"], &repo);
        repo
    }

    fn add_worktree(repo: &Path, path: &Path, branch: &str) {
        git(
            &[
                "worktree",
                "add",
                "-b",
                branch,
                path.to_str().unwrap(),
                "HEAD",
            ],
            repo,
        );
    }

    fn paths_for(root: &Path) -> GcPaths {
        let mut paths = GcPaths::from_home(root);
        paths.tmp = root.join("tmp");
        fs::create_dir_all(&paths.tmp).unwrap();
        paths
    }

    fn only(category: &str) -> GcOptions {
        GcOptions {
            categories: Some(vec![category.to_string()]),
            roots: None,
            deep: false,
            peer_idle_days: None,
        }
    }

    fn deep(category: &str) -> GcOptions {
        GcOptions {
            categories: Some(vec![category.to_string()]),
            roots: None,
            deep: true,
            peer_idle_days: None,
        }
    }

    fn category<'a>(plan: &'a GcPlan, name: &str) -> &'a GcCategoryReport {
        plan.categories
            .iter()
            .find(|c| c.category == name)
            .expect("category present")
    }

    #[test]
    fn a_clean_idle_worktree_is_reclaimable() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/0011aabb");

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let report = category(&plan, CATEGORY_DAEMON_WORKTREES);
        assert_eq!(report.entry_count, 1);
        let candidate = &report.candidates[0];
        assert!(
            candidate.reclaimable(),
            "blockers: {:?}",
            candidate.blockers
        );
        assert!(candidate.reasons.iter().any(|r| r == "clean"));
    }

    #[test]
    fn dirty_worktree_keeps_source_but_exposes_cargo_target() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/0011aabb");
        fs::write(wt.join("uncommitted.txt"), "keep me").unwrap();
        let target = wt.join("daemon/target");
        fs::create_dir_all(&target).unwrap();
        fs::write(target.join("artifact"), vec![0u8; 32]).unwrap();

        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
        let candidate = category(&plan, CATEGORY_BUILD_CACHES)
            .candidates
            .iter()
            .find(|candidate| candidate.path == display(&target))
            .expect("worktree target candidate");
        assert!(candidate.reclaimable());

        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 1);
        assert!(!target.exists());
        assert_eq!(
            fs::read_to_string(wt.join("uncommitted.txt")).unwrap(),
            "keep me"
        );
        assert!(wt.exists());
    }

    #[test]
    fn active_worktree_blocks_cargo_target_reclamation() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/0011aabb");
        let target = wt.join("daemon/target");
        fs::create_dir_all(&target).unwrap();

        let refs = GcRefs {
            active_session_worktrees: HashSet::from([wt.clone()]),
            ..Default::default()
        };
        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &refs);
        let candidate = category(&plan, CATEGORY_BUILD_CACHES)
            .candidates
            .iter()
            .find(|candidate| candidate.path == display(&target))
            .expect("worktree target candidate");
        assert_eq!(candidate.blockers, ["active_session"]);

        let summary = execute_sweep(&paths, &plan, true, false, &refs).unwrap();
        assert_eq!(summary.removed, 0);
        assert!(target.exists());
    }

    fn gitkit_rust_worktree(temp: &Path, paths: &GcPaths, name: &str) -> PathBuf {
        let repo = init_repo(temp);
        let wt = paths.gitkit_worktrees.join("rust-repo").join(name);
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, name);
        wt
    }

    fn root_target_candidate<'a>(plan: &'a GcPlan, target: &Path) -> Option<&'a GcCandidate> {
        category(plan, CATEGORY_BUILD_CACHES)
            .candidates
            .iter()
            .find(|candidate| candidate.path == display(target))
    }

    #[test]
    fn a_cargo_root_target_in_an_idle_worktree_is_reclaimed() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let wt = gitkit_rust_worktree(temp.path(), &paths, "narrow-list");
        fs::write(wt.join("Cargo.toml"), "[package]\nname = \"x\"\n").unwrap();
        fs::write(wt.join("uncommitted.rs"), "keep me").unwrap();
        let target = wt.join("target");
        fs::create_dir_all(target.join("debug/incremental")).unwrap();
        fs::write(
            target.join("CACHEDIR.TAG"),
            format!("{CARGO_CACHEDIR_TAG_SIGNATURE}\n# cargo\n"),
        )
        .unwrap();
        fs::write(target.join("debug/incremental/blob"), vec![0u8; 64]).unwrap();

        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
        assert!(root_target_candidate(&plan, &target)
            .expect("root cargo target is planned")
            .reclaimable());

        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 1);
        assert!(!target.exists());
        assert_eq!(
            fs::read_to_string(wt.join("uncommitted.rs")).unwrap(),
            "keep me"
        );
    }

    #[test]
    fn a_root_target_without_cargo_markers_is_left_alone() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let wt = gitkit_rust_worktree(temp.path(), &paths, "not-cargo");
        // Cargo.toml present, but the directory carries no cargo tag.
        fs::write(wt.join("Cargo.toml"), "[package]\nname = \"x\"\n").unwrap();
        let untagged = wt.join("target");
        fs::create_dir_all(&untagged).unwrap();
        fs::write(untagged.join("CACHEDIR.TAG"), "Signature: something-else\n").unwrap();

        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
        assert!(root_target_candidate(&plan, &untagged).is_none());

        // A cargo tag alone is not enough without the worktree's Cargo.toml.
        fs::remove_file(wt.join("Cargo.toml")).unwrap();
        fs::write(
            untagged.join("CACHEDIR.TAG"),
            format!("{CARGO_CACHEDIR_TAG_SIGNATURE}\n"),
        )
        .unwrap();
        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
        assert!(root_target_candidate(&plan, &untagged).is_none());
        assert!(untagged.exists());
    }

    /// Opening a FIFO for reading blocks until a writer appears, which would
    /// hang the whole scan; the tag has to be a regular file to be read.
    #[test]
    fn a_fifo_cachedir_tag_does_not_block_the_scan() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let wt = gitkit_rust_worktree(temp.path(), &paths, "fifo-tag");
        fs::write(wt.join("Cargo.toml"), "[package]\nname = \"x\"\n").unwrap();
        let target = wt.join("target");
        fs::create_dir_all(&target).unwrap();
        let status = Command::new("mkfifo")
            .arg(target.join("CACHEDIR.TAG"))
            .status()
            .expect("mkfifo runs");
        assert!(status.success());

        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
        assert!(root_target_candidate(&plan, &target).is_none());
    }

    #[test]
    fn a_cachedir_tag_is_matched_on_its_signature_alone() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let wt = gitkit_rust_worktree(temp.path(), &paths, "long-tag");
        fs::write(wt.join("Cargo.toml"), "[package]\nname = \"x\"\n").unwrap();
        let target = wt.join("target");
        fs::create_dir_all(&target).unwrap();
        let mut tag = format!("{CARGO_CACHEDIR_TAG_SIGNATURE}\n").into_bytes();
        tag.extend(std::iter::repeat(b'#').take(1 << 20));
        fs::write(target.join("CACHEDIR.TAG"), tag).unwrap();

        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
        assert!(root_target_candidate(&plan, &target).is_some());

        // A file shorter than the signature is not a tag.
        fs::write(target.join("CACHEDIR.TAG"), "Signature: 8a47").unwrap();
        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
        assert!(root_target_candidate(&plan, &target).is_none());
    }

    #[test]
    fn an_active_worktree_blocks_its_root_cargo_target() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let wt = gitkit_rust_worktree(temp.path(), &paths, "busy");
        fs::write(wt.join("Cargo.toml"), "[package]\nname = \"x\"\n").unwrap();
        let target = wt.join("target");
        fs::create_dir_all(&target).unwrap();
        fs::write(
            target.join("CACHEDIR.TAG"),
            format!("{CARGO_CACHEDIR_TAG_SIGNATURE}\n"),
        )
        .unwrap();

        let refs = GcRefs {
            active_session_worktrees: HashSet::from([wt.clone()]),
            ..Default::default()
        };
        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &refs);
        assert_eq!(
            root_target_candidate(&plan, &target)
                .expect("root cargo target is planned")
                .blockers,
            ["active_session"]
        );
        let summary = execute_sweep(&paths, &plan, true, false, &refs).unwrap();
        assert_eq!(summary.removed, 0);
        assert!(target.exists());
    }

    /// A sweep scoped by `--root` has to act on what it planned.
    ///
    /// `execute_sweep` re-scans build caches immediately before removing
    /// anything, and that refresh used to be built with `roots: None`. The
    /// candidates found under the caller's root were therefore absent from it,
    /// which the sweep reads as "changed since planning" — so `gc sweep --deep
    /// --apply --root <path>` reported a plan and then quietly removed nothing.
    #[test]
    fn a_sweep_scoped_by_root_removes_what_it_planned() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());

        // A checkout the scan only reaches through an explicit root.
        let elsewhere = temp.path().join("elsewhere");
        fs::create_dir_all(&elsewhere).unwrap();
        let checkout = elsewhere.join("term-mesh-executor-260801-ab12");
        add_worktree(&repo, &checkout, "agent/executor");
        let target = checkout.join("daemon/target");
        fs::create_dir_all(&target).unwrap();
        fs::write(target.join("artifact"), vec![0u8; 64]).unwrap();

        let opts = GcOptions {
            categories: Some(vec![CATEGORY_BUILD_CACHES.to_string()]),
            roots: Some(vec![elsewhere.clone()]),
            deep: true,
            peer_idle_days: None,
        };
        let plan = build_plan(&paths, &opts, &GcRefs::default());
        assert_eq!(plan.scan_roots.as_deref(), Some(&[elsewhere][..]));
        let candidate = category(&plan, CATEGORY_BUILD_CACHES)
            .candidates
            .iter()
            .find(|candidate| candidate.path == display(&target))
            .expect("target under the caller's root is planned");
        assert!(candidate.reclaimable());

        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert_eq!(
            summary.removed, 1,
            "the planned removal must actually happen"
        );
        assert!(!target.exists());
        // Only the regenerable output goes; the checkout itself stays.
        assert!(checkout.exists());
    }

    #[test]
    fn removing_a_worktree_also_drops_its_registration() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/0011aabb");

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        assert_eq!(
            execute_sweep(&paths, &plan, true, false, &GcRefs::default())
                .unwrap()
                .removed,
            1
        );

        assert!(!wt.exists());
        // A directory-only delete would leave git holding a prunable entry.
        let handle = Repository::open(&repo).unwrap();
        assert_eq!(
            handle.worktrees().unwrap().len(),
            0,
            "the worktree registration must be gone too"
        );
    }

    /// git refuses to remove a working tree containing submodules, and this
    /// repository has one (`ghostty`) — so every real term-mesh worktree hits
    /// that path. Deleting the directory without pruning afterwards is what
    /// leaves `git worktree list` full of `prunable` entries.
    #[test]
    fn a_worktree_with_a_submodule_is_still_fully_reclaimed() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let sub = init_repo(&temp.path().join("sub-src"));
        git(
            &[
                "-c",
                "protocol.file.allow=always",
                "submodule",
                "add",
                sub.to_str().unwrap(),
                "vendored",
            ],
            &repo,
        );
        git(&["commit", "-m", "add submodule"], &repo);

        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_5ab00001");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/5ab00001");
        // An initialized submodule is what triggers git's refusal — and it
        // leaves the worktree clean, so nothing else blocks the sweep.
        git(
            &[
                "-c",
                "protocol.file.allow=always",
                "submodule",
                "update",
                "--init",
            ],
            &wt,
        );

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let candidate = &category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0];
        assert!(
            candidate.reclaimable(),
            "a clean worktree must not be blocked by its submodule: {:?}",
            candidate.blockers
        );
        assert_eq!(
            execute_sweep(&paths, &plan, true, false, &GcRefs::default())
                .unwrap()
                .removed,
            1
        );

        assert!(!wt.exists(), "the directory must go even when git will not");
        let handle = Repository::open(&repo).unwrap();
        assert_eq!(
            handle.worktrees().unwrap().len(),
            0,
            "and the registration must not be left behind as prunable"
        );
    }

    #[test]
    fn uncommitted_changes_block_removal() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/0011aabb");
        fs::write(wt.join("scratch.txt"), "unsaved work").unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let candidate = &category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0];
        assert!(candidate
            .blockers
            .iter()
            .any(|b| b == "uncommitted_changes"));

        // Even an apply pass must leave it alone.
        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 0);
        assert!(wt.exists());
    }

    #[test]
    fn worktree_that_becomes_dirty_after_planning_is_preserved() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/0011aabb");

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        assert!(category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0].reclaimable());

        fs::write(wt.join("scratch.txt"), "created after the scan\n").unwrap();
        // `--force` relaxes the refreshed `unopenable` blocker, so this
        // reaches the final registration-identity guard in `reclaim`.
        let summary = execute_sweep(&paths, &plan, true, true, &GcRefs::default()).unwrap();

        assert_eq!(summary.removed, 0);
        assert_eq!(summary.skipped, 1);
        assert!(summary.outcomes[0].reason.contains("uncommitted_changes"));
        assert!(wt.join("scratch.txt").exists());
    }

    #[test]
    fn commits_missing_from_the_parent_repo_block_removal() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_00c0ffee");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/00c0ffee");
        fs::write(wt.join("feature.txt"), "done\n").unwrap();
        git(&["add", "."], &wt);
        git(&["commit", "-m", "agent work"], &wt);

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let candidate = &category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0];
        assert!(
            candidate
                .blockers
                .iter()
                .any(|b| b.starts_with("unmerged_commits")),
            "blockers: {:?}",
            candidate.blockers
        );
    }

    #[test]
    fn an_active_session_pins_its_worktree() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/0011aabb");

        let refs = GcRefs {
            active_session_worktrees: [wt.clone()].into_iter().collect(),
            ..Default::default()
        };
        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &refs);
        let candidate = &category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0];
        assert!(candidate.blockers.iter().any(|b| b == "active_session"));
    }

    #[test]
    fn an_active_session_pins_the_same_canonical_worktree_path() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/0011aabb");
        let aliased = wt
            .parent()
            .unwrap()
            .join("..")
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        let refs = GcRefs {
            active_session_worktrees: [aliased].into_iter().collect(),
            ..Default::default()
        };

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &refs);
        let candidate = &category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0];
        assert!(candidate.blockers.iter().any(|b| b == "active_session"));
    }

    #[test]
    fn team_member_worktree_paths_ignore_missing_empty_and_non_string_values() {
        let state = serde_json::json!({"teams": [
            {"agents": [
                {"name": "a", "worktree_path": "/wt/a"},
                {"name": "b"},
                {"name": "c", "worktree_path": ""},
                {"name": "d", "worktree_path": "  "},
                {"name": "e", "worktree_path": 7},
                {"name": "f", "worktree_path": null},
            ]},
            {"agents": "not-a-list"},
            {"name": "no-agents"},
        ]});

        assert_eq!(
            team_member_worktree_paths(&state),
            HashSet::from([PathBuf::from("/wt/a")])
        );
        assert!(team_member_worktree_paths(&serde_json::json!({})).is_empty());
        assert!(team_member_worktree_paths(&serde_json::json!({"teams": 3})).is_empty());
    }

    #[test]
    fn team_member_worktree_paths_reads_budgeted_team_state() {
        let state = serde_json::json!({
            "teams": [{
                "team_name": "budgeted",
                "agents": [
                    {"name": "agent-a", "worktree_path": "/worktrees/budgeted/a", "heartbeat_age_seconds": 4},
                    {"name": "agent-b", "worktree_path": "/worktrees/budgeted/b", "heartbeat_is_stale": false}
                ],
                "tasks": [{"id": "task-1", "status": "review_ready", "title": "slim task"}]
            }],
            "instance": {
                "omitted_terminal_task_count": 133,
                "omitted_attention_count": 12
            }
        });

        assert_eq!(
            team_member_worktree_paths(&state),
            HashSet::from([
                PathBuf::from("/worktrees/budgeted/a"),
                PathBuf::from("/worktrees/budgeted/b")
            ])
        );
    }

    #[test]
    fn a_synced_team_member_worktree_is_blocked_until_the_team_is_gone() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_5570b2e8");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "team/t/executor/5570b2e8");
        let synced = serde_json::json!({"teams": [
            {"agents": [{"name": "executor", "worktree_path": wt.to_string_lossy()}]}
        ]});

        let live = GcRefs {
            active_session_worktrees: team_member_worktree_paths(&synced),
            ..Default::default()
        };
        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &live);
        let candidate = &category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0];
        assert!(candidate.blockers.iter().any(|b| b == "active_session"));

        let gone = GcRefs {
            active_session_worktrees: team_member_worktree_paths(&serde_json::json!({"teams": []})),
            ..Default::default()
        };
        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &gone);
        let candidate = &category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0];
        assert!(!candidate.blockers.iter().any(|b| b == "active_session"));
    }

    #[test]
    fn a_worktree_whose_repo_vanished_requires_force() {
        // The shape the leaked unit-test worktrees take: .git points at a
        // gitdir under a deleted temp directory.
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_deadbeef");
        fs::create_dir_all(&wt).unwrap();
        fs::write(wt.join("scratch.txt"), "possibly valuable\n").unwrap();
        fs::write(
            wt.join(".git"),
            "gitdir: /nonexistent/repo/.git/worktrees/term-mesh_wt_deadbeef\n",
        )
        .unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let candidate = &category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0];
        assert!(!candidate.reclaimable());
        assert!(candidate.reasons.iter().any(|r| r == "parent_repo_gone"));
        assert_eq!(candidate.blockers, ["unopenable"]);

        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 0);
        assert!(
            wt.exists(),
            "default apply must preserve unverifiable files"
        );

        let summary = execute_sweep(&paths, &plan, true, true, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 1);
        assert!(!wt.exists(), "force explicitly accepts the unopenable risk");
    }

    #[test]
    fn names_outside_the_managed_shape_are_ignored() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let repo_dir = paths.daemon_worktrees.join("repo");
        fs::create_dir_all(repo_dir.join("term-mesh_wt_short")).unwrap();
        fs::create_dir_all(repo_dir.join("term-mesh_wt_zzzzzzzz")).unwrap();
        fs::create_dir_all(repo_dir.join("my-own-checkout")).unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        assert_eq!(category(&plan, CATEGORY_DAEMON_WORKTREES).entry_count, 0);
    }

    #[cfg(unix)]
    #[test]
    fn symlinked_entries_are_never_candidates() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let repo_dir = paths.daemon_worktrees.join("repo");
        fs::create_dir_all(&repo_dir).unwrap();
        let precious = temp.path().join("precious");
        fs::create_dir_all(&precious).unwrap();
        symlink(&precious, repo_dir.join("term-mesh_wt_00001111")).unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        assert_eq!(category(&plan, CATEGORY_DAEMON_WORKTREES).entry_count, 0);
        assert!(precious.exists());
    }

    #[cfg(unix)]
    #[test]
    fn worktree_replaced_by_a_symlink_after_planning_is_preserved() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(&repo, &wt, "term-mesh/0011aabb");
        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());

        fs::remove_dir_all(&wt).unwrap();
        let precious = temp.path().join("precious");
        fs::create_dir_all(&precious).unwrap();
        fs::write(precious.join("keep.txt"), "keep\n").unwrap();
        symlink(&precious, &wt).unwrap();

        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 0);
        assert_eq!(summary.outcomes[0].reason, "candidate_replaced_since_plan");
        assert!(precious.join("keep.txt").exists());
    }

    #[test]
    fn worktree_replaced_by_another_registration_after_planning_is_preserved() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let candidate = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(candidate.parent().unwrap()).unwrap();
        add_worktree(&repo, &candidate, "term-mesh/0011aabb");
        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());

        let other = temp.path().join("other-worktree");
        add_worktree(&repo, &other, "term-mesh/other");
        let other_git_pointer = fs::read_to_string(other.join(".git")).unwrap();
        fs::remove_dir_all(&candidate).unwrap();
        fs::create_dir_all(&candidate).unwrap();
        fs::write(candidate.join(".git"), other_git_pointer).unwrap();

        let summary = execute_sweep(&paths, &plan, true, true, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 0);
        assert_eq!(summary.skipped, 1);
        assert_eq!(summary.outcomes[0].reason, "candidate_replaced_since_plan");
        assert!(candidate.exists());
        assert!(other.exists());
        assert!(Repository::open(&repo)
            .unwrap()
            .find_worktree("other-worktree")
            .is_ok());
    }

    #[test]
    fn worktree_replaced_by_an_unregistered_directory_after_planning_is_preserved() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let candidate = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(candidate.parent().unwrap()).unwrap();
        add_worktree(&repo, &candidate, "term-mesh/0011aabb");
        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());

        fs::remove_dir_all(&candidate).unwrap();
        fs::create_dir_all(&candidate).unwrap();
        fs::write(candidate.join("keep.txt"), "new occupant\n").unwrap();

        let summary = execute_sweep(&paths, &plan, true, true, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 0);
        assert_eq!(summary.skipped, 1);
        assert_eq!(summary.outcomes[0].reason, "candidate_replaced_since_plan");
        assert!(candidate.join("keep.txt").exists());
    }

    #[test]
    fn worktree_recreated_clean_at_the_same_path_after_planning_is_preserved() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let candidate = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_0011aabb");
        fs::create_dir_all(candidate.parent().unwrap()).unwrap();
        add_worktree(&repo, &candidate, "term-mesh/original");
        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());

        git(
            &["worktree", "remove", "--force", candidate.to_str().unwrap()],
            &repo,
        );
        add_worktree(&repo, &candidate, "term-mesh/recreated");

        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();

        assert_eq!(summary.removed, 0);
        assert_eq!(summary.skipped, 1);
        assert_eq!(summary.outcomes[0].reason, "candidate_replaced_since_plan");
        assert!(candidate.exists());
        assert!(Repository::open(&repo)
            .unwrap()
            .find_worktree("term-mesh_wt_0011aabb")
            .is_ok());
    }

    #[test]
    fn dry_run_removes_nothing() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_deadbeef");
        fs::create_dir_all(&wt).unwrap();
        fs::write(wt.join(".git"), "gitdir: /nonexistent/x\n").unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let summary = execute_sweep(&paths, &plan, false, true, &GcRefs::default()).unwrap();
        assert!(!summary.applied);
        assert_eq!(summary.removed, 1);
        assert_eq!(summary.outcomes[0].action, "would_remove");
        assert!(wt.exists(), "dry run must not touch the filesystem");
    }

    fn empty_repo_candidates(plan: &GcPlan) -> Vec<&GcCandidate> {
        category(plan, CATEGORY_DAEMON_WORKTREES)
            .candidates
            .iter()
            .filter(|c| c.reasons.iter().any(|r| r == "empty_repo_dir"))
            .collect()
    }

    #[test]
    fn an_empty_repo_dir_is_a_candidate_and_a_populated_one_is_not() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let empty = paths.daemon_worktrees.join("empty-repo");
        let hidden = paths.daemon_worktrees.join("hidden-file");
        let with_worktree = paths.daemon_worktrees.join("repo");
        fs::create_dir_all(&empty).unwrap();
        fs::create_dir_all(&hidden).unwrap();
        fs::write(hidden.join(".keep"), "").unwrap();
        add_worktree(
            &repo,
            &with_worktree.join("term-mesh_wt_0a0b0c0d"),
            "term-mesh/0a0b0c0d",
        );

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let candidates = empty_repo_candidates(&plan);
        assert_eq!(candidates.len(), 1);
        assert_eq!(candidates[0].path, display(&empty));
        assert_eq!(candidates[0].kind, "directory");
        assert_eq!(candidates[0].bytes, 0);
        assert!(candidates[0].blockers.is_empty());
        assert!(candidates[0].identity.is_some());
    }

    #[test]
    fn sweep_apply_removes_an_empty_repo_dir() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let empty = paths.daemon_worktrees.join("empty-repo");
        fs::create_dir_all(&empty).unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 1);
        assert!(!empty.exists());
        assert!(paths.daemon_worktrees.exists());
    }

    #[test]
    fn a_repo_dir_that_gains_content_after_planning_is_preserved() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let by_file = paths.daemon_worktrees.join("by-file");
        let by_dir = paths.daemon_worktrees.join("by-dir");
        fs::create_dir_all(&by_file).unwrap();
        fs::create_dir_all(&by_dir).unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        assert_eq!(empty_repo_candidates(&plan).len(), 2);
        fs::write(by_file.join("late.txt"), "live").unwrap();
        fs::create_dir_all(by_dir.join("term-mesh_wt_cafe0001")).unwrap();

        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert_eq!(summary.removed, 0);
        assert_eq!(summary.skipped, 2);
        assert!(by_file.join("late.txt").exists());
        assert!(by_dir.join("term-mesh_wt_cafe0001").exists());
    }

    #[test]
    fn reclaim_never_recurses_into_an_empty_repo_dir_candidate() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let dir = paths.daemon_worktrees.join("raced");
        fs::create_dir_all(&dir).unwrap();
        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let candidate = empty_repo_candidates(&plan)[0].clone();
        fs::write(dir.join("late.txt"), "live").unwrap();

        assert!(reclaim(&candidate, CATEGORY_DAEMON_WORKTREES, &GcRefs::default()).is_err());
        assert!(dir.join("late.txt").exists());
    }

    #[cfg(unix)]
    #[test]
    fn a_symlinked_empty_repo_dir_is_not_a_candidate() {
        use std::os::unix::fs::symlink;

        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        fs::create_dir_all(&paths.daemon_worktrees).unwrap();
        let target = temp.path().join("elsewhere");
        fs::create_dir_all(&target).unwrap();
        symlink(&target, paths.daemon_worktrees.join("linked")).unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        assert!(empty_repo_candidates(&plan).is_empty());
        assert!(target.exists());
    }

    #[test]
    fn a_worktree_without_a_git_pointer_is_not_promised_to_force() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_1ea758cc");
        let session = wt.join(".omc").join("sessions").join("s.json");
        fs::create_dir_all(session.parent().unwrap()).unwrap();
        fs::write(&session, "{}").unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        let candidate = &category(&plan, CATEGORY_DAEMON_WORKTREES).candidates[0];
        assert_eq!(candidate.blockers, ["unopenable", "registration_missing"]);

        let dry_run = execute_sweep(&paths, &plan, false, true, &GcRefs::default()).unwrap();
        assert!(dry_run.outcomes.iter().all(|o| o.action != "would_remove"));
        let applied = execute_sweep(&paths, &plan, true, true, &GcRefs::default()).unwrap();
        assert_eq!(applied.removed, 0);
        assert!(session.exists());
    }

    #[test]
    fn results_expire_on_the_ttl_boundary() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let team = paths.results.join("my-team");
        fs::create_dir_all(&team).unwrap();
        let file = team.join("task-1.md");
        fs::write(&file, "report").unwrap();
        let modified = fs::metadata(&file).unwrap().modified().unwrap();

        let fresh = build_plan_at(
            &paths,
            &only(CATEGORY_TEAM_RESULTS),
            &GcRefs::default(),
            modified + RESULTS_TTL - Duration::from_secs(1),
        );
        assert_eq!(category(&fresh, CATEGORY_TEAM_RESULTS).entry_count, 0);

        let expired = build_plan_at(
            &paths,
            &only(CATEGORY_TEAM_RESULTS),
            &GcRefs::default(),
            modified + RESULTS_TTL,
        );
        assert_eq!(category(&expired, CATEGORY_TEAM_RESULTS).entry_count, 1);
    }

    #[test]
    fn a_live_team_keeps_its_board() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let board = paths.teams.join("team-uuid-1");
        fs::create_dir_all(&board).unwrap();
        fs::write(board.join("board.json"), "{}").unwrap();
        let modified = fs::metadata(&board).unwrap().modified().unwrap();

        let refs = GcRefs {
            active_team_uuids: ["team-uuid-1".to_string()].into_iter().collect(),
            ..Default::default()
        };
        let plan = build_plan_at(
            &paths,
            &only(CATEGORY_TEAM_BOARDS),
            &refs,
            modified + BOARD_TTL,
        );
        let candidate = &category(&plan, CATEGORY_TEAM_BOARDS).candidates[0];
        assert!(candidate.blockers.iter().any(|b| b == "team_is_live"));
    }

    #[test]
    fn a_team_that_becomes_live_after_planning_keeps_its_board() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let board = paths.teams.join("team-uuid-1");
        fs::create_dir_all(&board).unwrap();
        fs::write(board.join("board.json"), "{}").unwrap();
        let old = SystemTime::now() - BOARD_TTL - Duration::from_secs(60);
        filetime_set(&board, old);
        let plan = build_plan(&paths, &only(CATEGORY_TEAM_BOARDS), &GcRefs::default());
        assert!(category(&plan, CATEGORY_TEAM_BOARDS).candidates[0].reclaimable());
        let refs = GcRefs {
            active_team_uuids: ["team-uuid-1".to_string()].into_iter().collect(),
            ..Default::default()
        };

        let summary = execute_sweep(&paths, &plan, true, false, &refs).unwrap();

        assert_eq!(summary.removed, 0);
        assert_eq!(summary.skipped, 1);
        assert_eq!(summary.outcomes[0].reason, "team_is_live");
        assert!(board.exists());
    }

    #[test]
    fn an_expired_result_replaced_after_planning_is_preserved() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let team = paths.results.join("team");
        fs::create_dir_all(&team).unwrap();
        let result = team.join("task.md");
        fs::write(&result, "old").unwrap();
        let old = SystemTime::now() - RESULTS_TTL - Duration::from_secs(60);
        filetime_set(&result, old);
        let plan = build_plan(&paths, &only(CATEGORY_TEAM_RESULTS), &GcRefs::default());
        fs::write(&result, "new result").unwrap();

        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();

        assert_eq!(summary.removed, 0);
        assert_eq!(summary.skipped, 1);
        assert_eq!(
            summary.outcomes[0].reason,
            "candidate_changed_or_no_longer_eligible"
        );
        assert_eq!(fs::read_to_string(result).unwrap(), "new result");
    }

    #[test]
    fn oversized_logs_rotate_instead_of_vanishing() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        fs::create_dir_all(&paths.logs).unwrap();
        let log = paths.logs.join("worktree.log");
        fs::write(&log, vec![b'x'; (LOG_ROTATE_BYTES + 1) as usize]).unwrap();

        let plan = build_plan(&paths, &only(CATEGORY_LOGS), &GcRefs::default());
        let summary = execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert_eq!(summary.outcomes[0].action, "rotated");
        assert!(!log.exists());
        assert!(paths.logs.join("worktree.log.1").exists());
    }

    #[test]
    fn the_periodic_sweep_never_touches_worktrees() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        // A worktree that a full sweep would happily reclaim.
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join("term-mesh_wt_deadbeef");
        fs::create_dir_all(&wt).unwrap();
        fs::write(wt.join(".git"), "gitdir: /nonexistent/x\n").unwrap();
        // And an expired result, which it should reclaim.
        let team = paths.results.join("t");
        fs::create_dir_all(&team).unwrap();
        let stale = team.join("old.md");
        fs::write(&stale, "x").unwrap();
        let old = SystemTime::now() - RESULTS_TTL - Duration::from_secs(60);
        filetime_set(&stale, old);

        periodic_safe_sweep(&paths, &GcRefs::default()).unwrap();
        assert!(wt.exists(), "worktrees are out of scope for the auto sweep");
        assert!(!stale.exists(), "expired results are in scope");
    }

    #[test]
    fn the_periodic_sweep_never_deletes_team_boards_without_live_state() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let board = paths.teams.join("team-uuid-1");
        fs::create_dir_all(&board).unwrap();
        fs::write(board.join("board.json"), "{}").unwrap();
        let old = SystemTime::now() - BOARD_TTL - Duration::from_secs(60);
        filetime_set(&board, old);

        periodic_safe_sweep(&paths, &GcRefs::default()).unwrap();

        assert!(
            board.exists(),
            "the background daemon has no authoritative live-team snapshot"
        );
    }

    #[test]
    fn stale_worktree_registrations_are_pruned() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let wt = temp.path().join("gone");
        add_worktree(&repo, &wt, "term-mesh/gone");
        fs::remove_dir_all(&wt).unwrap();

        let refs = GcRefs {
            repo_paths: vec![repo.clone()],
            ..Default::default()
        };
        let paths = paths_for(temp.path());
        let plan = build_plan(&paths, &only(CATEGORY_WORKTREE_META), &refs);
        assert_eq!(category(&plan, CATEGORY_WORKTREE_META).entry_count, 1);

        execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        let repo_handle = Repository::open(&repo).unwrap();
        assert_eq!(repo_handle.worktrees().unwrap().len(), 0);
    }

    #[test]
    fn worktree_registration_that_becomes_live_after_planning_is_preserved() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let wt = temp.path().join("gone");
        add_worktree(&repo, &wt, "term-mesh/gone");
        fs::remove_dir_all(&wt).unwrap();

        let refs = GcRefs {
            repo_paths: vec![repo.clone()],
            ..Default::default()
        };
        let paths = paths_for(temp.path());
        let plan = build_plan(&paths, &only(CATEGORY_WORKTREE_META), &refs);
        assert_eq!(category(&plan, CATEGORY_WORKTREE_META).entry_count, 1);

        fs::create_dir_all(&wt).unwrap();
        fs::write(wt.join("keep.txt"), "new occupant\n").unwrap();
        let summary = execute_sweep(&paths, &plan, true, false, &refs).unwrap();

        assert_eq!(summary.removed, 0);
        assert_eq!(summary.skipped, 1);
        assert_eq!(summary.outcomes[0].reason, "worktree path exists again");
        assert!(wt.join("keep.txt").exists());
        assert!(Repository::open(&repo)
            .unwrap()
            .find_worktree("gone")
            .is_ok());
    }

    #[test]
    fn agent_checkout_names_are_recognized() {
        assert!(looks_like_agent_checkout("term-mesh-executor-260731-5ce8"));
        assert!(looks_like_agent_checkout("app-reviewer-2-260731-ab12"));
        assert!(!looks_like_agent_checkout("term-mesh"));
        assert!(!looks_like_agent_checkout("term-mesh-executor-26073-5ce8"));
        assert!(!looks_like_agent_checkout("term-mesh-executor-260731-5ce"));
    }

    /// Set a file's mtime without pulling in another dependency.
    fn filetime_set(path: &Path, time: SystemTime) {
        let seconds = time
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let stamp = format!("@{seconds}");
        let out = Command::new("touch")
            .args(["-d", &stamp, path.to_str().unwrap()])
            .output()
            .expect("touch runs");
        if !out.status.success() {
            // BSD touch wants -t with a formatted stamp; fall back to -r on a
            // helper file created with the right time is overkill, so use -A.
            let ts = Command::new("date")
                .args(["-r", &seconds.to_string(), "+%Y%m%d%H%M.%S"])
                .output()
                .expect("date runs");
            let formatted = String::from_utf8_lossy(&ts.stdout).trim().to_string();
            let out = Command::new("touch")
                .args(["-t", &formatted, path.to_str().unwrap()])
                .output()
                .expect("touch runs");
            assert!(out.status.success(), "could not set mtime");
        }
    }

    // -- unmerged commits: durable refs ------------------------------------

    fn init_repo_at(repo: &Path) {
        fs::create_dir_all(repo).unwrap();
        git(&["init", "-b", "main"], repo);
        git(&["config", "user.email", "t@t.test"], repo);
        git(&["config", "user.name", "T"], repo);
        fs::write(repo.join("README.md"), "# test\n").unwrap();
        git(&["add", "."], repo);
        git(&["commit", "-m", "init"], repo);
    }

    /// A daemon worktree on `branch` carrying one commit of its own.
    fn daemon_worktree_with_commit(
        paths: &GcPaths,
        repo: &Path,
        hex: &str,
        branch: &str,
    ) -> PathBuf {
        let wt = paths
            .daemon_worktrees
            .join("repo")
            .join(format!("term-mesh_wt_{hex}"));
        fs::create_dir_all(wt.parent().unwrap()).unwrap();
        add_worktree(repo, &wt, branch);
        fs::write(wt.join(format!("{hex}.txt")), "work\n").unwrap();
        git(&["add", "."], &wt);
        git(&["commit", "-m", "agent work"], &wt);
        wt
    }

    fn unmerged_blocker(paths: &GcPaths, wt: &Path) -> Option<String> {
        let plan = build_plan(paths, &only(CATEGORY_DAEMON_WORKTREES), &GcRefs::default());
        category(&plan, CATEGORY_DAEMON_WORKTREES)
            .candidates
            .iter()
            .find(|c| c.path == display(wt))
            .expect("worktree planned")
            .blockers
            .iter()
            .find(|b| b.starts_with("unmerged_commits"))
            .cloned()
    }

    #[test]
    fn a_tag_holds_commits_after_the_primary_diverged() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = daemon_worktree_with_commit(&paths, &repo, "0a0a0a0a", "agent/executor-1");
        git(
            &["tag", "-a", "v1.0.0", "-m", "release", "agent/executor-1"],
            &repo,
        );
        fs::write(repo.join("later.txt"), "x\n").unwrap();
        git(&["add", "."], &repo);
        git(&["commit", "-m", "primary moves on"], &repo);

        assert_eq!(unmerged_blocker(&paths, &wt), None);
    }

    #[test]
    fn another_local_branch_holds_commits_its_upstream_lacks() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        git(&["branch", "published"], &repo);
        let wt = daemon_worktree_with_commit(&paths, &repo, "0b0b0b0b", "agent/executor-2");
        git(
            &["branch", "--set-upstream-to=published", "agent/executor-2"],
            &repo,
        );
        git(&["branch", "fix/keep", "agent/executor-2"], &repo);

        assert_eq!(unmerged_blocker(&paths, &wt), None);
    }

    #[test]
    fn another_agent_branch_does_not_vouch_for_commits() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = daemon_worktree_with_commit(&paths, &repo, "0c0c0c0c", "agent/executor-3");
        git(&["branch", "agent/reviewer-3", "agent/executor-3"], &repo);

        assert_eq!(
            unmerged_blocker(&paths, &wt).as_deref(),
            Some("unmerged_commits=1")
        );
    }

    #[test]
    fn a_branch_checked_out_elsewhere_does_not_vouch_for_commits() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = daemon_worktree_with_commit(&paths, &repo, "0d0d0d0d", "term-mesh/0d0d0d0d");
        git(&["branch", "feature/z", "term-mesh/0d0d0d0d"], &repo);
        let other = temp.path().join("elsewhere");
        git(
            &["worktree", "add", other.to_str().unwrap(), "feature/z"],
            &repo,
        );

        assert_eq!(
            unmerged_blocker(&paths, &wt).as_deref(),
            Some("unmerged_commits=1")
        );
    }

    #[test]
    fn refs_outside_branches_tags_and_remotes_do_not_vouch_for_commits() {
        let temp = tempfile::tempdir().unwrap();
        let repo = init_repo(temp.path());
        let paths = paths_for(temp.path());
        let wt = daemon_worktree_with_commit(&paths, &repo, "0e0e0e0e", "agent/executor-5");
        git(
            &[
                "update-ref",
                "refs/gk/ai-commit-backup/x/1",
                "agent/executor-5",
            ],
            &repo,
        );

        assert_eq!(
            unmerged_blocker(&paths, &wt).as_deref(),
            Some("unmerged_commits=1")
        );
    }

    // -- primary repository Cargo targets ----------------------------------

    fn cargo_target(crate_dir: &Path) -> PathBuf {
        fs::write(crate_dir.join("Cargo.toml"), "[package]\nname = \"x\"\n").unwrap();
        let target = crate_dir.join("target");
        fs::create_dir_all(target.join("debug/deps")).unwrap();
        fs::write(
            target.join("CACHEDIR.TAG"),
            format!("{CARGO_CACHEDIR_TAG_SIGNATURE}\n# cargo\n"),
        )
        .unwrap();
        fs::write(target.join("debug/deps/blob"), vec![0u8; 64]).unwrap();
        target
    }

    /// Ages a target the way an idle one looks: the directory, its profiles and
    /// their entries all older than the recent-build window.
    fn age_target(target: &Path) {
        let old = SystemTime::now() - RECENT_BUILD_WINDOW - Duration::from_secs(60);
        let mut paths = vec![target.to_path_buf()];
        for profile in fs::read_dir(target).unwrap().flatten() {
            paths.push(profile.path());
            if profile.path().is_dir() {
                paths.extend(
                    fs::read_dir(profile.path())
                        .unwrap()
                        .flatten()
                        .map(|e| e.path()),
                );
            }
        }
        // Children first, so setting a child's time cannot move its parent's.
        for path in paths.iter().rev() {
            filetime_set(path, old);
        }
    }

    fn primary_under_root(temp: &Path, name: &str) -> (PathBuf, PathBuf) {
        let root = temp.join("projects");
        let primary = root.join(name);
        init_repo_at(&primary);
        (root, primary)
    }

    #[test]
    fn a_primary_under_a_checkout_root_offers_its_cargo_targets() {
        let temp = tempfile::tempdir().unwrap();
        let mut paths = paths_for(temp.path());
        let (root, primary) = primary_under_root(temp.path(), "app");
        paths.checkout_roots = vec![root];
        let target = cargo_target(&primary);
        fs::create_dir_all(primary.join("fuzz")).unwrap();
        let fuzz_target = cargo_target(&primary.join("fuzz"));
        age_target(&target);
        age_target(&fuzz_target);

        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
        for path in [&target, &fuzz_target] {
            let candidate = root_target_candidate(&plan, path).expect("primary target planned");
            assert!(
                candidate.reclaimable(),
                "blockers: {:?}",
                candidate.blockers
            );
            assert!(candidate
                .reasons
                .iter()
                .any(|r| r == "primary_cargo_target"));
        }

        execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert!(!target.exists() && !fuzz_target.exists());
        assert!(primary.join("Cargo.toml").exists(), "source stays");
        assert!(primary.join(".git").is_dir());
    }

    #[test]
    fn a_recently_built_primary_target_is_kept() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let (root, primary) = primary_under_root(temp.path(), "app");
        let target = cargo_target(&primary);
        let opts = GcOptions {
            roots: Some(vec![root]),
            ..deep(CATEGORY_BUILD_CACHES)
        };

        let plan = build_plan(&paths, &opts, &GcRefs::default());
        let candidate = root_target_candidate(&plan, &target).expect("planned");
        assert_eq!(candidate.blockers, vec!["recently_built".to_string()]);

        execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
        assert!(target.exists());
    }

    #[test]
    fn a_session_inside_the_primary_or_its_worktree_blocks_its_target() {
        let temp = tempfile::tempdir().unwrap();
        let mut paths = paths_for(temp.path());
        let (root, primary) = primary_under_root(temp.path(), "app");
        paths.checkout_roots = vec![root];
        let target = cargo_target(&primary);
        age_target(&target);
        let linked = temp.path().join("linked-checkout");
        git(
            &["worktree", "add", "-b", "agent/x", linked.to_str().unwrap()],
            &primary,
        );

        for pin in [primary.join("sub"), linked] {
            fs::create_dir_all(&pin).unwrap();
            let refs = GcRefs {
                active_session_worktrees: [pin].into_iter().collect(),
                ..Default::default()
            };
            let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &refs);
            let candidate = root_target_candidate(&plan, &target).expect("planned");
            assert_eq!(
                candidate.blockers,
                vec!["active_session_in_repo".to_string()]
            );
        }
    }

    #[test]
    fn a_session_in_a_linked_worktree_of_a_nested_clone_blocks_its_target() {
        let temp = tempfile::tempdir().unwrap();
        let mut paths = paths_for(temp.path());
        let (root, primary) = primary_under_root(temp.path(), "app");
        paths.checkout_roots = vec![root];
        let nested = primary.join("vendor-clone");
        init_repo_at(&nested);
        let target = cargo_target(&nested);
        age_target(&target);
        let linked = temp.path().join("nested-linked");
        git(
            &["worktree", "add", "-b", "agent/y", linked.to_str().unwrap()],
            &nested,
        );
        let refs = GcRefs {
            active_session_worktrees: [linked].into_iter().collect(),
            ..Default::default()
        };

        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &refs);
        let candidate = root_target_candidate(&plan, &target).expect("planned");
        assert_eq!(
            candidate.blockers,
            vec!["active_session_in_repo".to_string()]
        );

        execute_sweep(&paths, &plan, true, false, &refs).unwrap();
        assert!(target.exists());
    }

    #[test]
    fn cargo_build_dir_templates_must_point_to_the_workspace_hash_layout() {
        for value in [
            "[build]
 build-dir = '/tmp/cache with spaces/{workspace-path-hash}' # retained
",
            "[build] # cargo
 build-dir = \"/tmp/cache with spaces/{workspace-path-hash}\"
",
        ] {
            assert_eq!(
                parse_cargo_build_dir_root(value),
                Some(PathBuf::from("/tmp/cache with spaces"))
            );
        }
        for value in [
            "",
            "[net]
build-dir = '/tmp/cache/{workspace-path-hash}'",
            "[build]
build-dir = '/tmp/cache'",
            "[build]
build-dir = '/tmp/cache/{workspace-path-hash}/debug'",
            "[build]
build-dir = 'relative/{workspace-path-hash}'",
            "[build]
build-dir = '/{workspace-path-hash}'",
            "[build]
build-dir = '/tmp/../cache/{workspace-path-hash}'",
        ] {
            assert_eq!(parse_cargo_build_dir_root(value), None, "{value:?}");
        }
    }

    #[test]
    fn stale_cargo_build_dirs_require_config_and_keep_recent_or_locked_builds() {
        use std::os::unix::io::AsRawFd;

        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let paths = paths_for(&root);
        let cache = root.join("builds");
        let old = cache.join("ab/0123456789abcd");
        let locked = cache.join("ab/123456789abcde");
        let recent = cache.join("ab/23456789abcdef");
        let wrong = cache.join("ab/not-a-hash");
        let stale = SystemTime::now() - Duration::from_secs(15 * 86_400);
        for dir in [&old, &locked, &recent, &wrong] {
            let profile = dir.join("debug");
            fs::create_dir_all(&profile).unwrap();
            let lock = profile.join(".cargo-build-lock");
            fs::write(&lock, b"").unwrap();
            for path in [&profile, dir, &lock] {
                filetime_set(path, stale);
            }
        }
        fs::write(recent.join("debug/recent-output"), b"fresh").unwrap();
        let lock = fs::File::open(locked.join("debug/.cargo-build-lock")).unwrap();
        assert_eq!(
            unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
            0
        );
        let refs = GcRefs::default();
        let opts = deep(CATEGORY_BUILD_CACHES);
        assert!(root_target_candidate(&build_plan(&paths, &opts, &refs), &old).is_none());
        fs::create_dir_all(paths.cargo_config.parent().unwrap()).unwrap();
        fs::write(
            &paths.cargo_config,
            format!(
                "[build]
build-dir = '{}/{{workspace-path-hash}}'
",
                cache.display()
            ),
        )
        .unwrap();

        let plan = build_plan(&paths, &opts, &refs);
        assert!(root_target_candidate(&plan, &old).unwrap().reclaimable());
        assert_eq!(
            root_target_candidate(&plan, &locked).unwrap().blockers,
            ["build_running"]
        );
        assert!(root_target_candidate(&plan, &recent).is_none());
        assert!(root_target_candidate(&plan, &wrong).is_none());
        assert!(root_target_candidate(
            &build_plan(&paths, &only(CATEGORY_BUILD_CACHES), &refs),
            &old
        )
        .is_none());
        execute_sweep(&paths, &plan, false, false, &refs).unwrap();
        assert!(old.exists(), "preview must not delete");
        execute_sweep(&paths, &plan, true, false, &refs).unwrap();
        assert!(!old.exists());
        assert!(locked.exists() && recent.exists() && wrong.exists());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn derived_data_needs_a_readable_orphaned_workspace_and_no_recent_writes() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let existing = temp.path().join("live.xcworkspace");
        fs::create_dir(&existing).unwrap();
        let missing = temp.path().join("gone.xcworkspace");
        let make_plist = |name: &str, workspace: &Path| {
            let dir = paths.xcode_derived_data.join(name);
            fs::create_dir_all(&dir).unwrap();
            let plist = dir.join("info.plist");
            fs::write(
                &plist,
                format!(r#"<?xml version="1.0"?><plist version="1.0"><dict><key>WorkspacePath</key><string>{}</string></dict></plist>"#, workspace.display()),
            ).unwrap();
            (dir, plist)
        };
        let (old, plist) = make_plist("Old-cache", &missing);
        let stale = SystemTime::now() - RECENT_BUILD_WINDOW - Duration::from_secs(60);
        filetime_set(&old, stale);
        filetime_set(&plist, stale);
        let (orphan, orphan_plist) =
            make_plist("Orphan-cache", &temp.path().join("absent.xcodeproj"));
        filetime_set(&orphan, stale);
        filetime_set(&orphan_plist, stale);
        let (live, _) = make_plist("Live-cache", &existing);
        let (recent, _) = make_plist("Recent-cache", &missing);
        let invalid = paths.xcode_derived_data.join("Bad-cache");
        let absent = paths.xcode_derived_data.join("No-plist");
        fs::create_dir(&invalid).unwrap();
        fs::create_dir(&absent).unwrap();
        fs::write(invalid.join("info.plist"), "invalid").unwrap();

        let refs = GcRefs::default();
        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &refs);
        assert!(root_target_candidate(&plan, &old).unwrap().reclaimable());
        assert_eq!(
            root_target_candidate(&plan, &recent).unwrap().blockers,
            ["recently_built"]
        );
        for keep in [&live, &invalid, &absent] {
            assert!(root_target_candidate(&plan, keep).is_none());
        }

        // If the checkout is restored after planning, apply must recheck it.
        fs::create_dir(&missing).unwrap();
        execute_sweep(&paths, &plan, true, false, &refs).unwrap();
        assert!(old.exists());
        assert!(!orphan.exists());
    }

    #[test]
    fn a_target_whose_build_lock_is_held_is_kept() {
        use std::os::unix::io::AsRawFd;
        for (name, profile) in [
            (".cargo-lock", "debug"),
            (".cargo-build-lock", "debug"),
            (".cargo-artifact-lock", "aarch64-apple-darwin/release"),
        ] {
            let temp = tempfile::tempdir().unwrap();
            let mut paths = paths_for(temp.path());
            let (root, primary) = primary_under_root(temp.path(), "app");
            paths.checkout_roots = vec![root];
            let target = cargo_target(&primary);
            fs::create_dir_all(target.join(profile)).unwrap();
            let lock_path = target.join(profile).join(name);
            fs::write(&lock_path, b"").unwrap();
            age_target(&target);
            filetime_set(
                &lock_path,
                SystemTime::now() - RECENT_BUILD_WINDOW - Duration::from_secs(60),
            );
            let lock = fs::OpenOptions::new().write(true).open(&lock_path).unwrap();
            assert_eq!(
                unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
                0
            );

            let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
            let candidate = root_target_candidate(&plan, &target).expect("planned");
            assert_eq!(
                candidate.blockers,
                vec!["build_running".to_string()],
                "{profile}/{name}"
            );
            execute_sweep(&paths, &plan, true, false, &GcRefs::default()).unwrap();
            assert!(target.exists(), "{profile}/{name}");

            drop(lock);
            let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &GcRefs::default());
            let candidate = root_target_candidate(&plan, &target).expect("planned");
            assert!(
                candidate.reclaimable(),
                "{profile}/{name} blockers: {:?}",
                candidate.blockers
            );
        }
    }

    #[test]
    fn neighbours_of_a_known_repository_are_not_offered() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let known = temp.path().join("work").join("known");
        let neighbour = temp.path().join("work").join("personal");
        init_repo_at(&known);
        init_repo_at(&neighbour);
        let known_target = cargo_target(&known);
        let neighbour_target = cargo_target(&neighbour);
        let refs = GcRefs {
            repo_paths: vec![known],
            ..Default::default()
        };

        let plan = build_plan(&paths, &deep(CATEGORY_BUILD_CACHES), &refs);
        assert!(root_target_candidate(&plan, &known_target).is_some());
        assert!(root_target_candidate(&plan, &neighbour_target).is_none());
    }

    // -- gc.json checkout roots --------------------------------------------

    #[test]
    fn checkout_roots_come_from_gc_json() {
        let temp = tempfile::tempdir().unwrap();
        let config = temp.path().join(GC_CONFIG_FILE);
        assert!(load_checkout_roots(&config).is_empty(), "missing file");

        fs::write(&config, "{ not json").unwrap();
        assert!(load_checkout_roots(&config).is_empty(), "malformed file");

        fs::write(
            &config,
            r#"{"checkout_roots": ["/app/tm-projects", "relative/dir"]}"#,
        )
        .unwrap();
        assert_eq!(
            load_checkout_roots(&config),
            vec![PathBuf::from("/app/tm-projects")]
        );
    }

    #[test]
    fn idle_shell_reclaim_is_off_unless_gc_json_sets_it() {
        let temp = tempfile::tempdir().unwrap();
        let config = temp.path().join(GC_CONFIG_FILE);
        assert!(!load_config(&config).reclaim_idle_shells, "missing file");
        fs::write(&config, r#"{"checkout_roots": []}"#).unwrap();
        assert!(!load_config(&config).reclaim_idle_shells, "key absent");
        fs::write(&config, r#"{"reclaim_idle_shells": true}"#).unwrap();
        assert!(load_config(&config).reclaim_idle_shells);
    }

    /// The periodic sweep reaches idle shells only when the setting is on,
    /// and then by the same rules as `gc sweep --category peer_surfaces`.
    #[test]
    fn the_periodic_sweep_ends_idle_shells_only_when_enabled() {
        let temp = tempfile::tempdir().unwrap();
        let mut paths = paths_for(temp.path());
        let wall_clock_idle = PeerSurfaceActivity {
            spawned_at_ms: 0,
            detached_at_ms: None,
            last_output_ms: None,
            observed_since_ms: 0,
            ..idle_shell()
        };
        let refs = GcRefs {
            peer_surfaces: Some(vec![
                wall_clock_idle.clone(),
                PeerSurfaceActivity {
                    surface_id: "bb22".into(),
                    foreground_busy: Some(true),
                    ..wall_clock_idle
                },
            ]),
            ..GcRefs::default()
        };
        let touched = |summary: &SweepSummary, path: &str| {
            summary
                .outcomes
                .iter()
                .find(|o| o.path == path)
                .map(|o| o.reason.clone())
        };

        let off = periodic_safe_sweep(&paths, &refs).unwrap();
        assert_eq!(touched(&off, "peer-surface:aa11"), None);

        paths.reclaim_idle_shells = true;
        let on = periodic_safe_sweep(&paths, &refs).unwrap();
        // No peer host runs in a unit test, so the reclaim itself fails:
        // reaching it is what the setting decides.
        assert_eq!(
            touched(&on, "peer-surface:aa11").as_deref(),
            Some("peer host is not running")
        );
        assert_eq!(
            touched(&on, "peer-surface:bb22").as_deref(),
            Some("foreground_busy")
        );
    }

    #[test]
    fn the_periodic_sweep_sees_the_running_host_only_when_enabled() {
        use crate::peer::layout::PeerHost;
        use crate::peer::surface::PtyManager;
        let temp = tempfile::tempdir().unwrap();
        let mut paths = paths_for(temp.path());
        let host = std::sync::Arc::new(PeerHost::new(std::sync::Arc::new(PtyManager::new())));

        let off = periodic_refs(GcRefs::default(), &paths, Some(host.clone()));
        assert!(off.peer_surfaces.is_none() && off.peer_host.is_none());

        paths.reclaim_idle_shells = true;
        let no_host = periodic_refs(GcRefs::default(), &paths, None);
        assert!(no_host.peer_surfaces.is_none() && no_host.peer_host.is_none());

        let repo = temp.path().join("repo");
        let refs = GcRefs {
            repo_paths: vec![repo.clone()],
            ..GcRefs::default()
        };
        let on = periodic_refs(refs, &paths, Some(host.clone()));
        assert_eq!(on.peer_surfaces.as_deref().map(<[_]>::len), Some(0));
        let held = on.peer_host.as_ref().and_then(|weak| weak.upgrade());
        assert!(held.is_some_and(|held| std::sync::Arc::ptr_eq(&held, &host)));
        assert_eq!(on.repo_paths, vec![repo], "the other references stay");
        periodic_safe_sweep(&paths, &on).unwrap();
    }

    #[test]
    fn a_configured_root_finds_checkouts_but_the_periodic_sweep_leaves_them() {
        let temp = tempfile::tempdir().unwrap();
        let mut paths = paths_for(temp.path());
        let (root, primary) = primary_under_root(temp.path(), "app");
        let checkout = root.join("app-executor-260916-0d5b");
        git(
            &[
                "worktree",
                "add",
                "-b",
                "agent/executor-260916-0d5b",
                checkout.to_str().unwrap(),
            ],
            &primary,
        );
        paths.checkout_roots = vec![root];

        let plan = build_plan(
            &paths,
            &only(CATEGORY_PROJECT_CHECKOUTS),
            &GcRefs::default(),
        );
        let candidate = category(&plan, CATEGORY_PROJECT_CHECKOUTS)
            .candidates
            .iter()
            .find(|c| c.path == display(&checkout))
            .expect("checkout found through the configured root");
        assert!(
            candidate.reclaimable(),
            "blockers: {:?}",
            candidate.blockers
        );

        periodic_safe_sweep(&paths, &GcRefs::default()).unwrap();
        assert!(
            checkout.exists(),
            "the unattended sweep never removes checkouts"
        );
    }

    // -----------------------------------------------------------------
    // peer_surfaces
    // -----------------------------------------------------------------

    const DAY_MS: u64 = 24 * 3_600_000;
    const NOW_MS: u64 = 100 * DAY_MS;

    /// A shell nobody has touched for ten days: the one case the plan offers.
    fn idle_shell() -> PeerSurfaceActivity {
        PeerSurfaceActivity {
            surface_id: "aa11".into(),
            title: "zsh".into(),
            workspace: "main".into(),
            kind: "terminal".into(),
            lifetime: Some("session".into()),
            live: true,
            attachers: 0,
            spawned_at_ms: NOW_MS - 30 * DAY_MS,
            detached_at_ms: Some(NOW_MS - 10 * DAY_MS),
            last_output_ms: Some(NOW_MS - 12 * DAY_MS),
            last_input_ms: None,
            foreground_busy: Some(false),
            project_manifest: false,
            last_pane: false,
            ensured_key: None,
            observed_since_ms: NOW_MS - 40 * DAY_MS,
        }
    }

    fn peer_plan(surfaces: Vec<PeerSurfaceActivity>, idle_days: Option<u64>) -> GcPlan {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let refs = GcRefs {
            peer_surfaces: Some(surfaces),
            ..GcRefs::default()
        };
        let opts = GcOptions {
            peer_idle_days: idle_days,
            ..only(CATEGORY_PEER_SURFACES)
        };
        build_plan_at(
            &paths,
            &opts,
            &refs,
            UNIX_EPOCH + Duration::from_millis(NOW_MS),
        )
    }

    fn blockers_of(surface: PeerSurfaceActivity) -> Vec<String> {
        peer_surface_candidate(&surface, PEER_SURFACE_IDLE_DEFAULT_DAYS, NOW_MS).blockers
    }

    #[test]
    fn peer_surfaces_are_scanned_only_when_named() {
        let refs = GcRefs {
            peer_surfaces: Some(vec![idle_shell()]),
            ..GcRefs::default()
        };
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let everything = build_plan(&paths, &GcOptions::default(), &refs);
        assert!(
            everything
                .categories
                .iter()
                .all(|c| c.category != CATEGORY_PEER_SURFACES),
            "a plain sweep --apply must not end shells"
        );
        let named = peer_plan(vec![idle_shell()], None);
        assert_eq!(category(&named, CATEGORY_PEER_SURFACES).entry_count, 1);
    }

    #[test]
    fn an_idle_unwatched_shell_is_reclaimable() {
        let plan = peer_plan(vec![idle_shell()], None);
        let report = category(&plan, CATEGORY_PEER_SURFACES);
        let candidate = &report.candidates[0];
        assert!(
            candidate.reclaimable(),
            "blockers: {:?}",
            candidate.blockers
        );
        assert_eq!(candidate.path, "peer-surface:aa11");
        assert_eq!(candidate.kind, "peer_surface");
        assert!(candidate.reasons.iter().any(|r| r == "idle_240h"));
        assert!(candidate.reasons.iter().any(|r| r == "lifetime_session"));
        assert_eq!(report.reclaimable_count(), 1);
    }

    #[test]
    fn the_idle_threshold_comes_from_the_caller() {
        let plan = peer_plan(vec![idle_shell()], Some(11));
        let candidate = &category(&plan, CATEGORY_PEER_SURFACES).candidates[0];
        assert_eq!(candidate.blockers, vec!["recently_active".to_string()]);
        assert_eq!(
            plan.peer_idle_days,
            Some(11),
            "kept for the refresh before a sweep"
        );
    }

    #[test]
    fn any_recent_use_keeps_a_shell() {
        for recent in [
            PeerSurfaceActivity {
                detached_at_ms: Some(NOW_MS - DAY_MS),
                ..idle_shell()
            },
            PeerSurfaceActivity {
                last_output_ms: Some(NOW_MS - DAY_MS),
                ..idle_shell()
            },
            PeerSurfaceActivity {
                last_input_ms: Some(NOW_MS - DAY_MS),
                ..idle_shell()
            },
            // Nothing before this image started was recorded, so a replaced
            // daemon cannot call an old shell idle.
            PeerSurfaceActivity {
                observed_since_ms: NOW_MS - DAY_MS,
                ..idle_shell()
            },
        ] {
            assert_eq!(blockers_of(recent), vec!["recently_active".to_string()]);
        }
    }

    #[test]
    fn each_reference_or_doubt_keeps_a_shell() {
        let cases: Vec<(PeerSurfaceActivity, &str)> = vec![
            (
                PeerSurfaceActivity {
                    live: false,
                    ..idle_shell()
                },
                "exited",
            ),
            (
                PeerSurfaceActivity {
                    attachers: 1,
                    ..idle_shell()
                },
                "attached",
            ),
            (
                PeerSurfaceActivity {
                    kind: "agent".into(),
                    ..idle_shell()
                },
                "agent_surface",
            ),
            (
                PeerSurfaceActivity {
                    lifetime: Some("declared".into()),
                    ..idle_shell()
                },
                "declared",
            ),
            (
                PeerSurfaceActivity {
                    lifetime: None,
                    ..idle_shell()
                },
                "lifetime_unknown",
            ),
            (
                PeerSurfaceActivity {
                    project_manifest: true,
                    ..idle_shell()
                },
                "project_manifest",
            ),
            (
                PeerSurfaceActivity {
                    last_pane: true,
                    ..idle_shell()
                },
                "last_pane",
            ),
            (
                PeerSurfaceActivity {
                    ensured_key: Some("local-pane-1".into()),
                    ..idle_shell()
                },
                "user_shell",
            ),
            (
                PeerSurfaceActivity {
                    ensured_key: Some("workspace-runner".into()),
                    ..idle_shell()
                },
                "ensured",
            ),
            (
                PeerSurfaceActivity {
                    foreground_busy: Some(true),
                    ..idle_shell()
                },
                "foreground_busy",
            ),
            (
                PeerSurfaceActivity {
                    foreground_busy: None,
                    ..idle_shell()
                },
                "foreground_unknown",
            ),
        ];
        for (surface, blocker) in cases {
            assert_eq!(blockers_of(surface), vec![blocker.to_string()], "{blocker}");
        }
        assert!(blockers_of(PeerSurfaceActivity {
            lifetime: Some("temporary".into()),
            ..idle_shell()
        })
        .is_empty());
    }

    #[test]
    fn without_a_peer_host_the_category_says_so() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let plan = build_plan(&paths, &only(CATEGORY_PEER_SURFACES), &GcRefs::default());
        let report = category(&plan, CATEGORY_PEER_SURFACES);
        assert_eq!(report.entry_count, 0);
        assert_eq!(report.note.as_deref(), Some("peer host is not running"));
    }

    #[test]
    fn a_dry_run_lists_the_shell_and_an_apply_rechecks_it() {
        let temp = tempfile::tempdir().unwrap();
        let paths = paths_for(temp.path());
        let refs = GcRefs {
            peer_surfaces: Some(vec![PeerSurfaceActivity {
                // Idle by the wall clock the sweep reads, not only by NOW_MS.
                spawned_at_ms: 0,
                detached_at_ms: None,
                last_output_ms: None,
                observed_since_ms: 0,
                ..idle_shell()
            }]),
            ..GcRefs::default()
        };
        let plan = build_plan(&paths, &only(CATEGORY_PEER_SURFACES), &refs);

        let dry = execute_sweep(&paths, &plan, false, false, &refs).unwrap();
        assert_eq!(dry.outcomes.len(), 1);
        assert_eq!(dry.outcomes[0].action, "would_remove");
        assert_eq!(dry.outcomes[0].path, "peer-surface:aa11");

        // A viewer attached between the plan and the sweep.
        let mut now_attached = refs.clone();
        now_attached.peer_surfaces.as_mut().unwrap()[0].attachers = 1;
        let applied = execute_sweep(&paths, &plan, true, false, &now_attached).unwrap();
        assert_eq!(applied.removed, 0);
        assert_eq!(applied.outcomes[0].action, "skipped");
        assert_eq!(applied.outcomes[0].reason, "attached");
    }
}
