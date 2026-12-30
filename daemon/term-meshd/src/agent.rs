use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::watcher::WatcherHandle;
use crate::worktree;

// ---------------------------------------------------------------------------
// Data types — Sessions
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SessionStatus {
    #[allow(dead_code)] // Part of protocol, deserialized from state
    Spawning,
    Running,
    Suspended,
    Terminated,
}

impl SessionStatus {
    fn as_str(&self) -> &'static str {
        match self {
            Self::Spawning => "spawning",
            Self::Running => "running",
            Self::Suspended => "suspended",
            Self::Terminated => "terminated",
        }
    }

    fn from_str(s: &str) -> Self {
        match s {
            "spawning" => Self::Spawning,
            "running" => Self::Running,
            "suspended" => Self::Suspended,
            "terminated" => Self::Terminated,
            _ => Self::Terminated,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentSession {
    pub id: String,
    pub name: String,
    pub repo_path: String,
    pub worktree_name: String,
    pub worktree_path: String,
    pub worktree_branch: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    pub status: SessionStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    pub tracked_pids: Vec<u32>,
    #[serde(skip)]
    tracked_pgids: HashMap<u32, Option<u32>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub panel_id: Option<String>,
    pub created_at_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub terminated_at_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub auto_recycle_every: Option<i64>,
    pub completed_task_count: i64,
}

#[derive(Debug, Deserialize)]
pub struct SpawnParams {
    pub repo_path: String,
    #[serde(default = "default_count")]
    pub count: usize,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub command: Option<String>,
}

fn default_count() -> usize {
    1
}

// ---------------------------------------------------------------------------
// Data types — Tasks (Phase 2)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TaskStatus {
    Pending,
    Assigned,
    InProgress,
    Blocked,
    ReviewReady,
    Completed,
    Failed,
    Cancelled,
}

impl TaskStatus {
    pub(crate) fn as_str(&self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::Assigned => "assigned",
            Self::InProgress => "in_progress",
            Self::Blocked => "blocked",
            Self::ReviewReady => "review_ready",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
        }
    }

    fn from_str(s: &str) -> Option<Self> {
        match s {
            "pending" => Some(Self::Pending),
            "assigned" => Some(Self::Assigned),
            "in_progress" => Some(Self::InProgress),
            "blocked" => Some(Self::Blocked),
            "review_ready" => Some(Self::ReviewReady),
            "completed" => Some(Self::Completed),
            "failed" => Some(Self::Failed),
            "cancelled" => Some(Self::Cancelled),
            _ => None,
        }
    }

    /// Check if transitioning from `self` to `target` is valid.
    fn can_transition_to(&self, target: Self) -> bool {
        matches!(
            (self, target),
            (Self::Pending, Self::Assigned)
                | (Self::Pending, Self::Cancelled)
                | (Self::Assigned, Self::InProgress)
                | (Self::Assigned, Self::Cancelled)
                | (Self::Assigned, Self::Blocked)
                | (Self::InProgress, Self::Completed)
                | (Self::InProgress, Self::Failed)
                | (Self::InProgress, Self::Cancelled)
                | (Self::InProgress, Self::Blocked)
                | (Self::InProgress, Self::ReviewReady)
                | (Self::Blocked, Self::InProgress)
                | (Self::Blocked, Self::Cancelled)
                | (Self::ReviewReady, Self::Completed)
                | (Self::ReviewReady, Self::InProgress)
                | (Self::ReviewReady, Self::Cancelled)
        )
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Task {
    pub id: String,
    pub title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub status: TaskStatus,
    pub priority: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub assignee: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_by: Option<String>,
    pub deps: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fix_budget: Option<i32>,
    pub fix_count: i32,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_policy: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_branch: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_parent: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_created: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_reused: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_init: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_finished_at_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_finish_mode: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub worktree_removed: Option<bool>,
    pub created_at_ms: u64,
    pub updated_at_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TaskLogEntry {
    pub id: i64,
    pub task_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    pub message: String,
    pub created_at_ms: u64,
}

#[derive(Debug, Deserialize)]
pub struct TaskCreateParams {
    pub title: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub priority: Option<i32>,
    #[serde(default)]
    pub created_by: Option<String>,
    #[serde(default)]
    pub deps: Option<Vec<String>>,
    #[serde(default)]
    pub fix_budget: Option<i32>,
    #[serde(default)]
    pub worktree_policy: Option<String>,
}

/// Result of a fix attempt: whether it was accepted or the task was auto-blocked.
#[derive(Debug, Clone, Serialize)]
pub struct TaskFixAttemptResult {
    pub task_id: String,
    pub fix_count: i32,
    pub fix_budget: Option<i32>,
    pub blocked: bool,
}

#[derive(Debug, Deserialize, Default)]
pub struct TaskUpdateParams {
    pub id: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default)]
    pub priority: Option<i32>,
    #[serde(default)]
    pub assignee: Option<String>,
    #[serde(default)]
    pub worktree_policy: Option<String>,
    #[serde(default)]
    pub worktree_path: Option<String>,
    #[serde(default)]
    pub worktree_branch: Option<String>,
    #[serde(default)]
    pub worktree_parent: Option<String>,
    #[serde(default)]
    pub worktree_created: Option<bool>,
    #[serde(default)]
    pub worktree_reused: Option<bool>,
    #[serde(default)]
    pub worktree_init: Option<String>,
    #[serde(default)]
    pub worktree_finished_at_ms: Option<u64>,
    #[serde(default)]
    pub worktree_finish_mode: Option<String>,
    #[serde(default)]
    pub worktree_removed: Option<bool>,
}

#[derive(Debug, Deserialize)]
pub struct TaskAssignParams {
    pub task_id: String,
    pub agent_id: String,
}

#[derive(Debug, Deserialize)]
pub struct TaskListParams {
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default)]
    pub assignee: Option<String>,
}

// ---------------------------------------------------------------------------
// Data types — Messages (Phase 2)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentMessage {
    pub id: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub from_agent: Option<String>,
    pub to_agent: String,
    pub content: String,
    pub read: bool,
    pub created_at_ms: u64,
}

#[derive(Debug, Deserialize)]
pub struct MessageSendParams {
    #[serde(default)]
    pub from_agent: Option<String>,
    pub to_agent: String,
    pub content: String,
}

#[derive(Debug, Deserialize)]
pub struct MessageListParams {
    pub agent_id: String,
    #[serde(default)]
    pub unread_only: Option<bool>,
    #[serde(default)]
    pub limit: Option<i64>,
}

#[derive(Debug, Deserialize)]
pub struct MessageAckParams {
    pub message_ids: Vec<i64>,
}

// ---------------------------------------------------------------------------
// AgentSessionManager
// ---------------------------------------------------------------------------

pub struct AgentSessionManager {
    inner: Mutex<Inner>,
    /// Why the database could not be opened, when this manager stands in for
    /// one that could not.
    unavailable: Option<String>,
}

struct Inner {
    db: Connection,
    sessions: HashMap<String, AgentSession>,
    pending_inputs: HashMap<String, Vec<PendingInput>>,
}

/// A pending text input to be delivered to an agent's PTY via Swift polling.
#[derive(Debug, Clone, Serialize)]
pub struct PendingInput {
    pub session_id: String,
    pub text: String,
    pub created_at_ms: u64,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn validated_pid(pid: u32) -> Result<libc::pid_t, String> {
    if pid <= 1 || pid > i32::MAX as u32 {
        return Err(format!("invalid pid for signal target: {pid}"));
    }
    Ok(pid as libc::pid_t)
}

fn resolve_pgid(pid: u32) -> Result<Option<u32>, String> {
    let pid_i32 = validated_pid(pid)?;
    let pgid = unsafe { libc::getpgid(pid_i32) };
    if pgid > 1 {
        // Only use killpg when this process is its own group leader (pgid == pid).
        // Session-registered PIDs come from Swift pane-CLIs that did not call
        // setsid(), so their pgid may be a shared parent shell group — using
        // killpg on those would kill a much wider process tree than intended.
        // headless-spawned agents always have pgid == pid (setsid in pre_exec).
        if pgid as u32 == pid {
            Ok(Some(pgid as u32))
        } else {
            Ok(None)
        }
    } else if pgid == 0 {
        tracing::warn!("getpgid returned invalid pgid=0 for pid {pid}; falling back to pid kill");
        Ok(None)
    } else {
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::ESRCH) {
            tracing::warn!("getpgid failed with ESRCH for pid {pid}; falling back to pid kill");
            Ok(None)
        } else {
            tracing::warn!("getpgid failed for pid {pid}: {err}; falling back to pid kill");
            Ok(None)
        }
    }
}

#[derive(Debug, Clone, Copy)]
struct KillTarget {
    pid: libc::pid_t,
    pgid: Option<libc::pid_t>,
}

fn kill_target(target: KillTarget, signal: libc::c_int) {
    unsafe {
        if let Some(pgid) = target.pgid {
            libc::killpg(pgid, signal);
        } else {
            libc::kill(target.pid, signal);
        }
    }
}

fn is_pid_alive(pid: libc::pid_t) -> bool {
    unsafe { libc::kill(pid, 0) == 0 }
}

impl AgentSessionManager {
    /// Open (or create) the SQLite database and run migrations.
    pub fn new(db_path: PathBuf) -> anyhow::Result<Self> {
        if let Some(parent) = db_path.parent() {
            std::fs::create_dir_all(parent)?;
        }

        Self::from_connection(Connection::open(&db_path)?)
    }

    /// `new`, or an empty stand-in when the database cannot be opened. The
    /// daemon owns shells that need no database, and exiting here would end
    /// every one a live replacement had just handed over. The stand-in is
    /// read-only, so nothing is accepted that would be gone at the next start.
    pub fn open_or_unavailable(db_path: PathBuf) -> Self {
        let shown = db_path.display().to_string();
        let error = match Self::new(db_path) {
            Ok(manager) => return manager,
            Err(error) => error,
        };
        tracing::error!(
            "agent session database {shown} is unavailable ({error:#}); \
             shells keep running, agent sessions and tasks are off until the daemon starts again"
        );
        let mut manager = Connection::open_in_memory()
            .map_err(anyhow::Error::from)
            .and_then(Self::from_connection)
            .expect("an empty in-memory SQLite database opens");
        manager
            .inner
            .get_mut()
            .unwrap()
            .db
            .execute_batch("PRAGMA query_only=ON;")
            .expect("query_only is a connection flag");
        manager.unavailable = Some(format!(
            "the agent session database is unavailable: {error:#}"
        ));
        manager
    }

    /// Why sessions, tasks, and messages cannot be read or written. `None`
    /// when the database is open.
    pub fn unavailable(&self) -> Option<&str> {
        self.unavailable.as_deref()
    }

    fn from_connection(db: Connection) -> anyhow::Result<Self> {
        db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;")?;

        // Phase 1 tables
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS agent_sessions (
                id                    TEXT PRIMARY KEY,
                name                  TEXT NOT NULL,
                repo_path             TEXT NOT NULL,
                worktree_name         TEXT NOT NULL,
                worktree_path         TEXT NOT NULL,
                worktree_branch       TEXT NOT NULL,
                command               TEXT,
                status                TEXT NOT NULL DEFAULT 'spawning',
                pid                   INTEGER,
                panel_id              TEXT,
                created_at_ms         INTEGER NOT NULL,
                terminated_at_ms      INTEGER,
                auto_recycle_every    INTEGER DEFAULT NULL,
                completed_task_count  INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS session_pids (
                session_id TEXT NOT NULL REFERENCES agent_sessions(id),
                pid        INTEGER NOT NULL,
                pgid       INTEGER,
                PRIMARY KEY (session_id, pid)
            );

            -- Phase 2 tables
            CREATE TABLE IF NOT EXISTS tasks (
                id          TEXT PRIMARY KEY,
                title       TEXT NOT NULL,
                description TEXT,
                status      TEXT NOT NULL DEFAULT 'pending',
                priority    INTEGER NOT NULL DEFAULT 0,
                assignee    TEXT REFERENCES agent_sessions(id),
                created_by  TEXT REFERENCES agent_sessions(id),
                worktree_policy TEXT,
                worktree_path TEXT,
                worktree_branch TEXT,
                worktree_parent TEXT,
                worktree_created INTEGER,
                worktree_reused INTEGER,
                worktree_init TEXT,
                worktree_finished_at_ms INTEGER,
                worktree_finish_mode TEXT,
                worktree_removed INTEGER,
                created_at_ms INTEGER NOT NULL,
                updated_at_ms INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS task_deps (
                task_id    TEXT NOT NULL REFERENCES tasks(id),
                depends_on TEXT NOT NULL REFERENCES tasks(id),
                PRIMARY KEY (task_id, depends_on)
            );

            CREATE TABLE IF NOT EXISTS task_log (
                id         INTEGER PRIMARY KEY AUTOINCREMENT,
                task_id    TEXT REFERENCES tasks(id),
                agent_id   TEXT REFERENCES agent_sessions(id),
                message    TEXT NOT NULL,
                created_at_ms INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS agent_messages (
                id            INTEGER PRIMARY KEY AUTOINCREMENT,
                from_agent    TEXT REFERENCES agent_sessions(id),
                to_agent      TEXT NOT NULL REFERENCES agent_sessions(id),
                content       TEXT NOT NULL,
                read          INTEGER NOT NULL DEFAULT 0,
                created_at_ms INTEGER NOT NULL
            );",
        )?;

        // Migration: add priority column if missing (existing DBs from Phase 1)
        let has_priority: bool = db
            .prepare("SELECT COUNT(*) FROM pragma_table_info('tasks') WHERE name='priority'")
            .and_then(|mut s| s.query_row([], |r| r.get::<_, i64>(0)))
            .map(|c| c > 0)
            .unwrap_or(false);
        if !has_priority {
            let _ = db
                .execute_batch("ALTER TABLE tasks ADD COLUMN priority INTEGER NOT NULL DEFAULT 0");
        }

        // Migration: add fix_budget and fix_count columns if missing
        let has_fix_budget: bool = db
            .prepare("SELECT COUNT(*) FROM pragma_table_info('tasks') WHERE name='fix_budget'")
            .and_then(|mut s| s.query_row([], |r| r.get::<_, i64>(0)))
            .map(|c| c > 0)
            .unwrap_or(false);
        if !has_fix_budget {
            let _ = db.execute_batch(
                "ALTER TABLE tasks ADD COLUMN fix_budget INTEGER DEFAULT NULL;
                 ALTER TABLE tasks ADD COLUMN fix_count INTEGER NOT NULL DEFAULT 0",
            );
        }

        // Migration: add task-scoped gk worktree lifecycle columns if missing.
        let has_worktree_policy: bool = db
            .prepare("SELECT COUNT(*) FROM pragma_table_info('tasks') WHERE name='worktree_policy'")
            .and_then(|mut s| s.query_row([], |r| r.get::<_, i64>(0)))
            .map(|c| c > 0)
            .unwrap_or(false);
        if !has_worktree_policy {
            let _ = db.execute_batch(
                "ALTER TABLE tasks ADD COLUMN worktree_policy TEXT;
                 ALTER TABLE tasks ADD COLUMN worktree_path TEXT;
                 ALTER TABLE tasks ADD COLUMN worktree_branch TEXT;
                 ALTER TABLE tasks ADD COLUMN worktree_parent TEXT;
                 ALTER TABLE tasks ADD COLUMN worktree_created INTEGER;
                 ALTER TABLE tasks ADD COLUMN worktree_reused INTEGER;
                 ALTER TABLE tasks ADD COLUMN worktree_init TEXT;
                 ALTER TABLE tasks ADD COLUMN worktree_finished_at_ms INTEGER;
                 ALTER TABLE tasks ADD COLUMN worktree_finish_mode TEXT;
                 ALTER TABLE tasks ADD COLUMN worktree_removed INTEGER",
            );
        }

        // Migration: add pgid column for process-group termination of agent trees.
        let has_session_pids_pgid: bool = db
            .prepare("SELECT COUNT(*) FROM pragma_table_info('session_pids') WHERE name='pgid'")
            .and_then(|mut s| s.query_row([], |r| r.get::<_, i64>(0)))
            .map(|c| c > 0)
            .unwrap_or(false);
        if !has_session_pids_pgid {
            let _ = db.execute_batch("ALTER TABLE session_pids ADD COLUMN pgid INTEGER");
        }

        // Migration: add auto_recycle_every + completed_task_count columns (existing DBs)
        let has_auto_recycle: bool = db
            .prepare("SELECT COUNT(*) FROM pragma_table_info('agent_sessions') WHERE name='auto_recycle_every'")
            .and_then(|mut s| s.query_row([], |r| r.get::<_, i64>(0)))
            .map(|c| c > 0)
            .unwrap_or(false);
        if !has_auto_recycle {
            let _ = db.execute_batch(
                "ALTER TABLE agent_sessions ADD COLUMN auto_recycle_every INTEGER DEFAULT NULL;
                 ALTER TABLE agent_sessions ADD COLUMN completed_task_count INTEGER NOT NULL DEFAULT 0",
            );
        }

        // Load non-terminated sessions into memory
        let mut sessions = HashMap::new();
        {
            let mut stmt = db.prepare(
                "SELECT s.id, s.name, s.repo_path, s.worktree_name, s.worktree_path,
                        s.worktree_branch, s.command, s.status, s.pid, s.panel_id,
                        s.created_at_ms, s.terminated_at_ms,
                        s.auto_recycle_every, s.completed_task_count
                 FROM agent_sessions s
                 WHERE s.status != 'terminated'",
            )?;

            let rows = stmt.query_map([], |row| {
                let id: String = row.get(0)?;
                Ok(AgentSession {
                    id: id.clone(),
                    name: row.get(1)?,
                    repo_path: row.get(2)?,
                    worktree_name: row.get(3)?,
                    worktree_path: row.get(4)?,
                    worktree_branch: row.get(5)?,
                    command: row.get(6)?,
                    status: SessionStatus::from_str(&row.get::<_, String>(7)?),
                    pid: row.get::<_, Option<u32>>(8)?,
                    tracked_pids: Vec::new(), // loaded below
                    tracked_pgids: HashMap::new(),
                    panel_id: row.get(9)?,
                    created_at_ms: row.get(10)?,
                    terminated_at_ms: row.get(11)?,
                    auto_recycle_every: row.get(12)?,
                    completed_task_count: row.get::<_, Option<i64>>(13)?.unwrap_or(0),
                })
            })?;

            for row in rows {
                let session = row?;
                sessions.insert(session.id.clone(), session);
            }

            // Load tracked PIDs
            let mut pid_stmt = db.prepare("SELECT session_id, pid, pgid FROM session_pids")?;
            let pid_rows = pid_stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, u32>(1)?,
                    row.get::<_, Option<u32>>(2)?,
                ))
            })?;
            for row in pid_rows {
                let (session_id, pid, pgid) = row?;
                if let Some(session) = sessions.get_mut(&session_id) {
                    session.tracked_pids.push(pid);
                    // Discard stored pgids that are not self-leaders (pgid != pid).
                    // Such entries are stale or corrupt shared-parent group IDs that
                    // would cause unintended blast radius via killpg on next terminate.
                    let normalized_pgid = pgid.filter(|&g| g == pid);
                    if pgid.is_some() && normalized_pgid.is_none() {
                        tracing::warn!(
                            "DB load: normalizing pgid {:?} → None for pid {} (not self-leader); stale entry discarded",
                            pgid, pid
                        );
                    }
                    session.tracked_pgids.insert(pid, normalized_pgid);
                }
            }
        }

        let count = sessions.len();
        if count > 0 {
            tracing::info!("loaded {count} active agent session(s) from DB");
        }

        Ok(Self {
            inner: Mutex::new(Inner {
                db,
                sessions,
                pending_inputs: HashMap::new(),
            }),
            unavailable: None,
        })
    }

    /// Spawn `count` new agent sessions, each with its own worktree.
    pub fn spawn(
        &self,
        params: SpawnParams,
        watcher: &WatcherHandle,
    ) -> Result<Vec<AgentSession>, String> {
        // Before the worktree, which would be left behind with no record.
        if let Some(reason) = self.unavailable() {
            return Err(reason.to_string());
        }
        let mut results = Vec::with_capacity(params.count);

        for i in 0..params.count {
            let name = params
                .name
                .as_ref()
                .map(|n| {
                    if params.count > 1 {
                        format!("{n}-{}", i + 1)
                    } else {
                        n.clone()
                    }
                })
                .unwrap_or_else(|| format!("agent-{}", i + 1));

            // Create worktree via existing worktree module
            let wt_params = serde_json::json!({ "repo_path": params.repo_path });
            let wt_info = worktree::create(wt_params)?;

            // File heatmap tracking is best-effort. An unavailable watcher
            // must not fail agent creation after its worktree already exists.
            if let Err(error) = watcher.watch_path(&wt_info.path) {
                tracing::warn!(
                    "agent worktree created without file watch ({}): {error}",
                    wt_info.path
                );
            }

            let session = AgentSession {
                id: uuid::Uuid::new_v4().to_string(),
                name,
                repo_path: params.repo_path.clone(),
                worktree_name: wt_info.name.clone(),
                worktree_path: wt_info.path.clone(),
                worktree_branch: wt_info.branch.clone(),
                command: params.command.clone(),
                status: SessionStatus::Running,
                pid: None,
                tracked_pids: Vec::new(),
                tracked_pgids: HashMap::new(),
                panel_id: None,
                created_at_ms: now_ms(),
                terminated_at_ms: None,
                auto_recycle_every: None,
                completed_task_count: 0,
            };

            // Persist to DB + memory
            {
                let inner = self.inner.lock().unwrap();
                inner
                    .db
                    .execute(
                        "INSERT INTO agent_sessions
                        (id, name, repo_path, worktree_name, worktree_path, worktree_branch,
                         command, status, pid, panel_id, created_at_ms, terminated_at_ms,
                         auto_recycle_every, completed_task_count)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)",
                        params![
                            session.id,
                            session.name,
                            session.repo_path,
                            session.worktree_name,
                            session.worktree_path,
                            session.worktree_branch,
                            session.command,
                            session.status.as_str(),
                            session.pid,
                            session.panel_id,
                            session.created_at_ms,
                            session.terminated_at_ms,
                            session.auto_recycle_every,
                            session.completed_task_count,
                        ],
                    )
                    .map_err(|e| format!("DB insert failed: {e}"))?;
            }

            // Insert into memory map (separate lock scope)
            {
                let mut inner = self.inner.lock().unwrap();
                inner.sessions.insert(session.id.clone(), session.clone());
            }

            tracing::info!(
                "spawned agent session {} ({}) at {}",
                session.id,
                session.name,
                session.worktree_path
            );

            results.push(session);
        }

        Ok(results)
    }

    /// List agent sessions. If `include_terminated` is false, only active sessions.
    pub fn list(&self, include_terminated: bool) -> Vec<AgentSession> {
        let inner = self.inner.lock().unwrap();
        if include_terminated {
            // Also fetch terminated sessions from DB
            let mut all: Vec<AgentSession> = inner.sessions.values().cloned().collect();

            if let Ok(mut stmt) = inner.db.prepare(
                "SELECT id, name, repo_path, worktree_name, worktree_path, worktree_branch,
                        command, status, pid, panel_id, created_at_ms, terminated_at_ms,
                        auto_recycle_every, completed_task_count
                 FROM agent_sessions WHERE status = 'terminated'",
            ) {
                if let Ok(rows) = stmt.query_map([], |row| {
                    Ok(AgentSession {
                        id: row.get(0)?,
                        name: row.get(1)?,
                        repo_path: row.get(2)?,
                        worktree_name: row.get(3)?,
                        worktree_path: row.get(4)?,
                        worktree_branch: row.get(5)?,
                        command: row.get(6)?,
                        status: SessionStatus::from_str(&row.get::<_, String>(7)?),
                        pid: row.get::<_, Option<u32>>(8)?,
                        tracked_pids: Vec::new(),
                        tracked_pgids: HashMap::new(),
                        panel_id: row.get(9)?,
                        created_at_ms: row.get(10)?,
                        terminated_at_ms: row.get(11)?,
                        auto_recycle_every: row.get(12)?,
                        completed_task_count: row.get::<_, Option<i64>>(13)?.unwrap_or(0),
                    })
                }) {
                    for row in rows.flatten() {
                        all.push(row);
                    }
                }
            }

            all.sort_by_key(|s| s.created_at_ms);
            all
        } else {
            let mut active: Vec<AgentSession> = inner.sessions.values().cloned().collect();
            active.sort_by_key(|s| s.created_at_ms);
            active
        }
    }

    /// Get a single session by ID.
    pub fn get(&self, id: &str) -> Option<AgentSession> {
        let inner = self.inner.lock().unwrap();
        if let Some(s) = inner.sessions.get(id) {
            return Some(s.clone());
        }

        // Check DB for terminated sessions
        inner
            .db
            .query_row(
                "SELECT id, name, repo_path, worktree_name, worktree_path, worktree_branch,
                    command, status, pid, panel_id, created_at_ms, terminated_at_ms,
                    auto_recycle_every, completed_task_count
             FROM agent_sessions WHERE id = ?1",
                params![id],
                |row| {
                    Ok(AgentSession {
                        id: row.get(0)?,
                        name: row.get(1)?,
                        repo_path: row.get(2)?,
                        worktree_name: row.get(3)?,
                        worktree_path: row.get(4)?,
                        worktree_branch: row.get(5)?,
                        command: row.get(6)?,
                        status: SessionStatus::from_str(&row.get::<_, String>(7)?),
                        pid: row.get::<_, Option<u32>>(8)?,
                        tracked_pids: Vec::new(),
                        tracked_pgids: HashMap::new(),
                        panel_id: row.get(9)?,
                        created_at_ms: row.get(10)?,
                        terminated_at_ms: row.get(11)?,
                        auto_recycle_every: row.get(12)?,
                        completed_task_count: row.get::<_, Option<i64>>(13)?.unwrap_or(0),
                    })
                },
            )
            .ok()
    }

    /// Terminate an agent session: kill processes, unwatch, remove worktree, update DB.
    pub fn terminate(&self, id: &str, force: bool, watcher: &WatcherHandle) -> Result<(), String> {
        let session = {
            let inner = self.inner.lock().unwrap();
            inner.sessions.get(id).cloned()
        };

        let session = session.ok_or_else(|| format!("session not found: {id}"))?;

        if session.status == SessionStatus::Terminated {
            return Ok(());
        }

        // Kill each tracked process. killpg is used only when the process is its
        // own group leader (pgid == pid, guaranteed for headless-spawned agents via
        // setsid in pre_exec). Session-registered PIDs from Swift pane-CLIs may
        // share a parent shell group, so they fall back to kill(pid) to avoid
        // unintended blast radius. Never call killpg(0, ...): that would target
        // the daemon's own process group.
        let pids_to_kill: Vec<KillTarget> = {
            let mut raw = session.tracked_pids.clone();
            if let Some(pid) = session.pid {
                if !raw.contains(&pid) {
                    raw.push(pid);
                }
            }

            raw.into_iter()
                .filter_map(|pid| {
                    let pid_i32 = match validated_pid(pid) {
                        Ok(pid_i32) => pid_i32,
                        Err(e) => {
                            tracing::warn!("skip invalid tracked pid during terminate: {e}");
                            return None;
                        }
                    };
                    let pgid = session
                        .tracked_pgids
                        .get(&pid)
                        .copied()
                        .flatten()
                        // Stored pgid is only valid for killpg when it's the self-leader
                        // (pgid == pid). Discard shared-parent pgids that bypass the
                        // resolve_pgid guard and fall through to resolve_pgid instead.
                        .filter(|&stored_pgid| stored_pgid == pid)
                        .or_else(|| match resolve_pgid(pid) {
                            Ok(pgid) => pgid,
                            Err(e) => {
                                tracing::warn!(
                                    "failed to resolve pgid for pid {pid} during terminate: {e}; falling back to pid kill"
                                );
                                None
                            }
                        });
                    let pgid_i32 = match pgid {
                        Some(pgid) => match validated_pid(pgid) {
                            Ok(pgid_i32) => Some(pgid_i32),
                            Err(e) => {
                                tracing::warn!(
                                    "skip invalid tracked pgid {pgid} for pid {pid}: {e}; falling back to pid kill"
                                );
                                None
                            }
                        },
                        None => None,
                    };
                    Some(KillTarget {
                        pid: pid_i32,
                        pgid: pgid_i32,
                    })
                })
                .collect()
        };

        if force {
            for &target in &pids_to_kill {
                kill_target(target, libc::SIGKILL);
            }
        } else {
            for &target in &pids_to_kill {
                kill_target(target, libc::SIGTERM);
            }
            // Brief wait (up to 1.5 s, 150 ms steps) then SIGKILL any survivors.
            let deadline = std::time::Instant::now() + std::time::Duration::from_millis(1500);
            loop {
                std::thread::sleep(std::time::Duration::from_millis(150));
                let all_dead = pids_to_kill.iter().all(|target| !is_pid_alive(target.pid));
                if all_dead || std::time::Instant::now() >= deadline {
                    break;
                }
            }
            for &target in &pids_to_kill {
                if is_pid_alive(target.pid) {
                    kill_target(target, libc::SIGKILL);
                }
            }
        }

        // Unwatch worktree
        watcher.unwatch_path(&session.worktree_path);

        // Worktree is intentionally kept — user manages via Worktree Manager
        tracing::info!(
            "worktree '{}' detached from terminated session {id} (kept for manual cleanup)",
            session.worktree_name
        );

        // Update DB and memory
        let ts = now_ms();
        {
            let mut inner = self.inner.lock().unwrap();
            let _ = inner.db.execute(
                "UPDATE agent_sessions SET status = 'terminated', terminated_at_ms = ?1 WHERE id = ?2",
                params![ts, id],
            );
            let _ = inner.db.execute(
                "DELETE FROM session_pids WHERE session_id = ?1",
                params![id],
            );
            // Reset assigned/in_progress tasks back to pending
            let _ = inner.db.execute(
                "UPDATE tasks SET assignee = NULL, status = 'pending', updated_at_ms = ?1
                 WHERE assignee = ?2 AND status IN ('assigned', 'in_progress')",
                params![ts, id],
            );
            inner.sessions.remove(id);
            inner.pending_inputs.remove(id);
        }

        tracing::info!("terminated agent session {id} ({})", session.name);
        Ok(())
    }

    /// Called when a task assigned to `assignee_id` transitions to Completed.
    /// Increments the agent's completed_task_count and checks against auto_recycle_every.
    /// Returns `Some((name, team_name))` when the threshold is hit and a recycle should fire;
    /// None otherwise (or when auto_recycle is disabled for this agent).
    pub fn handle_auto_recycle_completion(&self, assignee_id: &str) -> Option<(String, String)> {
        let mut inner = self.inner.lock().unwrap();
        let session = inner.sessions.get_mut(assignee_id)?;
        let every = session.auto_recycle_every?;
        if every <= 0 {
            return None;
        }
        session.completed_task_count += 1;
        let count = session.completed_task_count;
        let name = session.name.clone();
        let _ = inner.db.execute(
            "UPDATE agent_sessions SET completed_task_count = ?1 WHERE id = ?2",
            params![count, assignee_id],
        );
        if count % every == 0 {
            // Extract team name from agent name@team format used by HeadlessManager.
            // agent_sessions.name is the agent_type (e.g. "executor"); team is not
            // stored directly. Return the agent name so the caller can resolve via
            // headless.resolve_agent_id if needed.
            Some((name, assignee_id.to_string()))
        } else {
            None
        }
    }

    /// Bind a UI panel to a session.
    pub fn bind_panel(&self, session_id: &str, panel_id: &str) -> Result<(), String> {
        let mut inner = self.inner.lock().unwrap();
        let session = inner
            .sessions
            .get_mut(session_id)
            .ok_or_else(|| format!("session not found: {session_id}"))?;
        session.panel_id = Some(panel_id.to_string());
        let _ = inner.db.execute(
            "UPDATE agent_sessions SET panel_id = ?1 WHERE id = ?2",
            params![panel_id, session_id],
        );
        tracing::debug!("bound panel {panel_id} to session {session_id}");
        Ok(())
    }

    /// Unbind a UI panel from a session (session stays alive).
    pub fn unbind_panel(&self, session_id: &str) -> Result<(), String> {
        let mut inner = self.inner.lock().unwrap();
        let session = inner
            .sessions
            .get_mut(session_id)
            .ok_or_else(|| format!("session not found: {session_id}"))?;
        session.panel_id = None;
        let _ = inner.db.execute(
            "UPDATE agent_sessions SET panel_id = NULL WHERE id = ?1",
            params![session_id],
        );
        tracing::debug!("unbound panel from session {session_id}");
        Ok(())
    }

    /// Register an additional PID for a session.
    pub fn add_pid(&self, session_id: &str, pid: u32) -> Result<(), String> {
        if let Err(e) = validated_pid(pid) {
            tracing::warn!("reject agent pid registration for session {session_id}: {e}");
            return Err(e);
        }
        let pgid = resolve_pgid(pid)?;

        let mut inner = self.inner.lock().unwrap();
        if !inner.sessions.contains_key(session_id) {
            return Err(format!("session not found: {session_id}"));
        }
        let (need_insert_pid, need_set_main) = {
            let session = inner.sessions.get_mut(session_id).unwrap();
            let need_insert = !session.tracked_pids.contains(&pid);
            let need_main = session.pid.is_none();
            if need_insert {
                session.tracked_pids.push(pid);
            }
            session.tracked_pgids.insert(pid, pgid);
            if need_main {
                session.pid = Some(pid);
                session.status = SessionStatus::Running;
            }
            (need_insert, need_main)
        };
        if need_insert_pid || pgid.is_some() {
            let _ = inner.db.execute(
                "INSERT INTO session_pids (session_id, pid, pgid) VALUES (?1, ?2, ?3)
                 ON CONFLICT(session_id, pid) DO UPDATE SET pgid = excluded.pgid",
                params![session_id, pid, pgid],
            );
        }
        if need_set_main {
            let _ = inner.db.execute(
                "UPDATE agent_sessions SET pid = ?1, status = 'running' WHERE id = ?2",
                params![pid, session_id],
            );
        }
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Task CRUD (Phase 2)
    // -----------------------------------------------------------------------

    /// Create a new task.
    pub fn task_create(&self, params: TaskCreateParams) -> Result<Task, String> {
        let inner = self.inner.lock().unwrap();
        let id = uuid::Uuid::new_v4().to_string();
        let ts = now_ms();
        let priority = params.priority.unwrap_or(0);

        // BUG-2: Dedup deps to prevent PK constraint crash on duplicate entries.
        let raw_deps = params.deps.unwrap_or_default();
        let mut seen = std::collections::HashSet::new();
        let mut deps: Vec<String> = raw_deps
            .into_iter()
            .filter(|d| seen.insert(d.clone()))
            .collect();

        // BUG-1 + ISSUE-3: Validate dep existence BEFORE task INSERT to prevent orphan rows.
        // Unknown deps are stripped with a warning (matches Swift behavior) rather than erroring.
        if !deps.is_empty() {
            let placeholders: Vec<String> = deps
                .iter()
                .enumerate()
                .map(|(i, _)| format!("?{}", i + 1))
                .collect();
            let check_sql = format!(
                "SELECT id FROM tasks WHERE id IN ({})",
                placeholders.join(", ")
            );
            let mut stmt = inner
                .db
                .prepare(&check_sql)
                .map_err(|e| format!("dep check failed: {e}"))?;
            let dep_refs: Vec<&dyn rusqlite::types::ToSql> = deps
                .iter()
                .map(|d| d as &dyn rusqlite::types::ToSql)
                .collect();
            let found_ids: std::collections::HashSet<String> = stmt
                .query_map(dep_refs.as_slice(), |row| row.get::<_, String>(0))
                .map_err(|e| format!("dep check failed: {e}"))?
                .flatten()
                .collect();
            let missing: Vec<&str> = deps
                .iter()
                .filter(|d| !found_ids.contains(*d))
                .map(String::as_str)
                .collect();
            if !missing.is_empty() {
                tracing::warn!(
                    "task_create: stripping {} unknown dep(s): {:?}",
                    missing.len(),
                    missing
                );
                deps.retain(|d| found_ids.contains(d));
            }
        }

        let fix_budget = params.fix_budget;
        inner.db.execute(
            "INSERT INTO tasks (id, title, description, status, priority, assignee, created_by, fix_budget, fix_count, worktree_policy, created_at_ms, updated_at_ms)
             VALUES (?1, ?2, ?3, 'pending', ?4, NULL, ?5, ?6, 0, ?7, ?8, ?9)",
            params![id, params.title, params.description, priority, params.created_by, fix_budget, params.worktree_policy, ts, ts],
        ).map_err(|e| format!("DB insert failed: {e}"))?;

        for dep in &deps {
            inner
                .db
                .execute(
                    "INSERT INTO task_deps (task_id, depends_on) VALUES (?1, ?2)",
                    params![id, dep],
                )
                .map_err(|e| format!("dep insert failed: {e}"))?;
        }

        // Log creation
        inner.db.execute(
            "INSERT INTO task_log (task_id, agent_id, message, created_at_ms) VALUES (?1, ?2, ?3, ?4)",
            params![id, params.created_by, "task created", ts],
        ).map_err(|e| format!("log insert failed: {e}"))?;

        Ok(Task {
            id,
            title: params.title,
            description: params.description,
            status: TaskStatus::Pending,
            priority,
            assignee: None,
            created_by: params.created_by,
            deps,
            fix_budget,
            fix_count: 0,
            worktree_policy: params.worktree_policy,
            worktree_path: None,
            worktree_branch: None,
            worktree_parent: None,
            worktree_created: None,
            worktree_reused: None,
            worktree_init: None,
            worktree_finished_at_ms: None,
            worktree_finish_mode: None,
            worktree_removed: None,
            created_at_ms: ts,
            updated_at_ms: ts,
        })
    }

    /// Get a task by ID (with deps loaded via single JOIN query).
    pub fn task_get(&self, id: &str) -> Result<Task, String> {
        let inner = self.inner.lock().unwrap();
        inner
            .db
            .query_row(
                // Safe: task IDs are hex UUIDs, never contain '|'
                "SELECT t.id, t.title, t.description, t.status, t.priority, t.assignee,
                    t.created_by, t.created_at_ms, t.updated_at_ms,
                    GROUP_CONCAT(td.depends_on, '|') as dep_ids,
                    t.fix_budget, t.fix_count,
                    t.worktree_policy, t.worktree_path, t.worktree_branch, t.worktree_parent,
                    t.worktree_created, t.worktree_reused, t.worktree_init,
                    t.worktree_finished_at_ms, t.worktree_finish_mode, t.worktree_removed
             FROM tasks t
             LEFT JOIN task_deps td ON td.task_id = t.id
             WHERE t.id = ?1
             GROUP BY t.id",
                params![id],
                |row| {
                    let dep_str: Option<String> = row.get(9)?;
                    let deps = dep_str
                        .map(|s| s.split('|').map(String::from).collect())
                        .unwrap_or_default();
                    Ok(Task {
                        id: row.get(0)?,
                        title: row.get(1)?,
                        description: row.get(2)?,
                        status: TaskStatus::from_str(&row.get::<_, String>(3)?)
                            .unwrap_or(TaskStatus::Pending),
                        priority: row.get(4)?,
                        assignee: row.get(5)?,
                        created_by: row.get(6)?,
                        deps,
                        fix_budget: row.get(10)?,
                        fix_count: row.get::<_, i32>(11).unwrap_or(0),
                        worktree_policy: row.get(12)?,
                        worktree_path: row.get(13)?,
                        worktree_branch: row.get(14)?,
                        worktree_parent: row.get(15)?,
                        worktree_created: row.get::<_, Option<i64>>(16)?.map(|v| v != 0),
                        worktree_reused: row.get::<_, Option<i64>>(17)?.map(|v| v != 0),
                        worktree_init: row.get(18)?,
                        worktree_finished_at_ms: row.get::<_, Option<i64>>(19)?.map(|v| v as u64),
                        worktree_finish_mode: row.get(20)?,
                        worktree_removed: row.get::<_, Option<i64>>(21)?.map(|v| v != 0),
                        created_at_ms: row.get(7)?,
                        updated_at_ms: row.get(8)?,
                    })
                },
            )
            .map_err(|_| format!("task not found: {id}"))
    }

    /// List tasks with optional filters, ordered by priority DESC.
    /// Uses LEFT JOIN + GROUP_CONCAT to load deps in a single query (no N+1).
    pub fn task_list(&self, params: TaskListParams) -> Vec<Task> {
        let inner = self.inner.lock().unwrap();
        let mut sql = String::from(
            // Safe: task IDs are hex UUIDs, never contain '|'
            "SELECT t.id, t.title, t.description, t.status, t.priority, t.assignee,
                    t.created_by, t.created_at_ms, t.updated_at_ms,
                    GROUP_CONCAT(td.depends_on, '|') as dep_ids,
                    t.fix_budget, t.fix_count,
                    t.worktree_policy, t.worktree_path, t.worktree_branch, t.worktree_parent,
                    t.worktree_created, t.worktree_reused, t.worktree_init,
                    t.worktree_finished_at_ms, t.worktree_finish_mode, t.worktree_removed
             FROM tasks t
             LEFT JOIN task_deps td ON td.task_id = t.id
             WHERE 1=1",
        );
        let mut bind_values: Vec<Box<dyn rusqlite::types::ToSql>> = Vec::new();

        if let Some(ref status) = params.status {
            bind_values.push(Box::new(status.clone()));
            sql.push_str(&format!(" AND t.status = ?{}", bind_values.len()));
        }
        if let Some(ref assignee) = params.assignee {
            bind_values.push(Box::new(assignee.clone()));
            sql.push_str(&format!(" AND t.assignee = ?{}", bind_values.len()));
        }
        sql.push_str(" GROUP BY t.id ORDER BY t.priority DESC, t.created_at_ms ASC");

        let mut stmt = match inner.db.prepare(&sql) {
            Ok(s) => s,
            Err(_) => return Vec::new(),
        };

        let refs: Vec<&dyn rusqlite::types::ToSql> =
            bind_values.iter().map(|b| b.as_ref()).collect();
        let rows = match stmt.query_map(refs.as_slice(), |row| {
            let dep_str: Option<String> = row.get(9)?;
            let deps = dep_str
                .map(|s| s.split('|').map(String::from).collect())
                .unwrap_or_default();
            Ok(Task {
                id: row.get(0)?,
                title: row.get(1)?,
                description: row.get(2)?,
                status: TaskStatus::from_str(&row.get::<_, String>(3)?)
                    .unwrap_or(TaskStatus::Pending),
                priority: row.get(4)?,
                assignee: row.get(5)?,
                created_by: row.get(6)?,
                deps,
                fix_budget: row.get(10)?,
                fix_count: row.get::<_, i32>(11).unwrap_or(0),
                worktree_policy: row.get(12)?,
                worktree_path: row.get(13)?,
                worktree_branch: row.get(14)?,
                worktree_parent: row.get(15)?,
                worktree_created: row.get::<_, Option<i64>>(16)?.map(|v| v != 0),
                worktree_reused: row.get::<_, Option<i64>>(17)?.map(|v| v != 0),
                worktree_init: row.get(18)?,
                worktree_finished_at_ms: row.get::<_, Option<i64>>(19)?.map(|v| v as u64),
                worktree_finish_mode: row.get(20)?,
                worktree_removed: row.get::<_, Option<i64>>(21)?.map(|v| v != 0),
                created_at_ms: row.get(7)?,
                updated_at_ms: row.get(8)?,
            })
        }) {
            Ok(r) => r,
            Err(_) => return Vec::new(),
        };

        rows.flatten().collect()
    }

    /// Update a task (partial update + state machine validation).
    pub fn task_update(&self, params: TaskUpdateParams) -> Result<Task, String> {
        let inner = self.inner.lock().unwrap();

        // Load current task
        let current = inner
            .db
            .query_row(
                "SELECT status, assignee FROM tasks WHERE id = ?1",
                params![params.id],
                |row| Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?)),
            )
            .map_err(|_| format!("task not found: {}", params.id))?;

        let current_status = TaskStatus::from_str(&current.0)
            .ok_or_else(|| format!("invalid current status: {}", current.0))?;

        // Validate status transition if provided
        if let Some(ref status_str) = params.status {
            let new_status = TaskStatus::from_str(status_str)
                .ok_or_else(|| format!("invalid status: {status_str}"))?;
            if !current_status.can_transition_to(new_status) {
                return Err(format!(
                    "invalid transition: {} -> {}",
                    current_status.as_str(),
                    new_status.as_str()
                ));
            }
        }

        let ts = now_ms();
        let mut sets = vec!["updated_at_ms = ?1".to_string()];
        let mut bind_values: Vec<Box<dyn rusqlite::types::ToSql>> = vec![Box::new(ts)];

        if let Some(ref title) = params.title {
            bind_values.push(Box::new(title.clone()));
            sets.push(format!("title = ?{}", bind_values.len()));
        }
        if let Some(ref desc) = params.description {
            bind_values.push(Box::new(desc.clone()));
            sets.push(format!("description = ?{}", bind_values.len()));
        }
        if let Some(ref status) = params.status {
            bind_values.push(Box::new(status.clone()));
            sets.push(format!("status = ?{}", bind_values.len()));
        }
        if let Some(ref priority) = params.priority {
            bind_values.push(Box::new(*priority));
            sets.push(format!("priority = ?{}", bind_values.len()));
        }
        // Allow clearing assignee by sending explicit null
        if params.assignee.is_some() {
            bind_values.push(Box::new(params.assignee.clone()));
            sets.push(format!("assignee = ?{}", bind_values.len()));
        }
        if let Some(ref value) = params.worktree_policy {
            bind_values.push(Box::new(value.clone()));
            sets.push(format!("worktree_policy = ?{}", bind_values.len()));
        }
        if let Some(ref value) = params.worktree_path {
            bind_values.push(Box::new(value.clone()));
            sets.push(format!("worktree_path = ?{}", bind_values.len()));
        }
        if let Some(ref value) = params.worktree_branch {
            bind_values.push(Box::new(value.clone()));
            sets.push(format!("worktree_branch = ?{}", bind_values.len()));
        }
        if let Some(ref value) = params.worktree_parent {
            bind_values.push(Box::new(value.clone()));
            sets.push(format!("worktree_parent = ?{}", bind_values.len()));
        }
        if let Some(value) = params.worktree_created {
            bind_values.push(Box::new(if value { 1_i64 } else { 0_i64 }));
            sets.push(format!("worktree_created = ?{}", bind_values.len()));
        }
        if let Some(value) = params.worktree_reused {
            bind_values.push(Box::new(if value { 1_i64 } else { 0_i64 }));
            sets.push(format!("worktree_reused = ?{}", bind_values.len()));
        }
        if let Some(ref value) = params.worktree_init {
            bind_values.push(Box::new(value.clone()));
            sets.push(format!("worktree_init = ?{}", bind_values.len()));
        }
        if let Some(value) = params.worktree_finished_at_ms {
            bind_values.push(Box::new(value as i64));
            sets.push(format!("worktree_finished_at_ms = ?{}", bind_values.len()));
        }
        if let Some(ref value) = params.worktree_finish_mode {
            bind_values.push(Box::new(value.clone()));
            sets.push(format!("worktree_finish_mode = ?{}", bind_values.len()));
        }
        if let Some(value) = params.worktree_removed {
            bind_values.push(Box::new(if value { 1_i64 } else { 0_i64 }));
            sets.push(format!("worktree_removed = ?{}", bind_values.len()));
        }

        bind_values.push(Box::new(params.id.clone()));
        let id_idx = bind_values.len();
        let sql = format!(
            "UPDATE tasks SET {} WHERE id = ?{}",
            sets.join(", "),
            id_idx
        );

        let refs: Vec<&dyn rusqlite::types::ToSql> =
            bind_values.iter().map(|b| b.as_ref()).collect();
        inner
            .db
            .execute(&sql, refs.as_slice())
            .map_err(|e| format!("update failed: {e}"))?;

        // Log the change
        let mut log_parts = Vec::new();
        if params.title.is_some() {
            log_parts.push("title");
        }
        if params.description.is_some() {
            log_parts.push("description");
        }
        if let Some(ref s) = params.status {
            log_parts.push(s);
        }
        if params.priority.is_some() {
            log_parts.push("priority");
        }
        if params.assignee.is_some() {
            log_parts.push("assignee");
        }
        if params.worktree_policy.is_some()
            || params.worktree_path.is_some()
            || params.worktree_branch.is_some()
            || params.worktree_parent.is_some()
            || params.worktree_created.is_some()
            || params.worktree_reused.is_some()
            || params.worktree_init.is_some()
            || params.worktree_finished_at_ms.is_some()
            || params.worktree_finish_mode.is_some()
            || params.worktree_removed.is_some()
        {
            log_parts.push("worktree");
        }
        let log_msg = format!("updated: {}", log_parts.join(", "));
        let _ = inner.db.execute(
            "INSERT INTO task_log (task_id, agent_id, message, created_at_ms) VALUES (?1, NULL, ?2, ?3)",
            params![params.id, log_msg, ts],
        );

        // Auto-dispatch dependent tasks if this task just completed
        if params.status.as_deref() == Some("completed") {
            Self::dispatch_ready_dependents(&inner, &params.id);
        }

        drop(inner);
        self.task_get(&params.id)
    }

    /// Assign a task to an agent (checks deps + agent validity).
    pub fn task_assign(&self, params: TaskAssignParams) -> Result<Task, String> {
        let inner = self.inner.lock().unwrap();

        // Verify agent exists and is active
        if !inner.sessions.contains_key(&params.agent_id) {
            return Err(format!(
                "agent not found or terminated: {}",
                params.agent_id
            ));
        }

        // Load current task status
        let current_status_str: String = inner
            .db
            .query_row(
                "SELECT status FROM tasks WHERE id = ?1",
                params![params.task_id],
                |row| row.get(0),
            )
            .map_err(|_| format!("task not found: {}", params.task_id))?;

        let current_status = TaskStatus::from_str(&current_status_str)
            .ok_or_else(|| format!("invalid status: {current_status_str}"))?;

        // Only pending tasks can be assigned
        if !current_status.can_transition_to(TaskStatus::Assigned) {
            return Err(format!(
                "cannot assign task in status: {}",
                current_status.as_str()
            ));
        }

        // Wave 1 D2: reject if the target agent already has an in-flight task
        // (assigned or in_progress). Re-assigning the same task to the same
        // agent is allowed (idempotent no-op path) by excluding `task_id`.
        let busy: Option<String> = inner
            .db
            .query_row(
                "SELECT id FROM tasks
                 WHERE assignee = ?1
                   AND status IN ('assigned', 'in_progress')
                   AND id != ?2
                 LIMIT 1",
                params![params.agent_id, params.task_id],
                |row| row.get(0),
            )
            .ok();
        if let Some(busy_id) = busy {
            return Err(format!("already_busy: existing in-flight task {busy_id}"));
        }

        // Check all deps are completed
        let deps = Self::load_deps(&inner.db, &params.task_id);
        if !deps.is_empty() {
            let placeholders: Vec<String> = deps
                .iter()
                .enumerate()
                .map(|(i, _)| format!("?{}", i + 1))
                .collect();
            let sql = format!(
                "SELECT COUNT(*) FROM tasks WHERE id IN ({}) AND status != 'completed'",
                placeholders.join(", ")
            );
            let mut stmt = inner
                .db
                .prepare(&sql)
                .map_err(|e| format!("query failed: {e}"))?;
            let dep_refs: Vec<&dyn rusqlite::types::ToSql> = deps
                .iter()
                .map(|d| d as &dyn rusqlite::types::ToSql)
                .collect();
            let incomplete: i64 = stmt
                .query_row(dep_refs.as_slice(), |row| row.get(0))
                .map_err(|e| format!("dep check failed: {e}"))?;
            if incomplete > 0 {
                return Err(format!("{incomplete} dependency(ies) not yet completed"));
            }
        }

        let ts = now_ms();
        inner.db.execute(
            "UPDATE tasks SET assignee = ?1, status = 'assigned', updated_at_ms = ?2 WHERE id = ?3",
            params![params.agent_id, ts, params.task_id],
        ).map_err(|e| format!("assign failed: {e}"))?;

        let _ = inner.db.execute(
            "INSERT INTO task_log (task_id, agent_id, message, created_at_ms) VALUES (?1, ?2, ?3, ?4)",
            params![params.task_id, params.agent_id, format!("assigned to {}", params.agent_id), ts],
        );

        drop(inner);
        self.task_get(&params.task_id)
    }

    /// Get task log entries.
    pub fn task_log(&self, task_id: &str, limit: Option<i64>) -> Vec<TaskLogEntry> {
        let inner = self.inner.lock().unwrap();
        let limit = limit.unwrap_or(100);
        let mut stmt = match inner.db.prepare(
            "SELECT id, task_id, agent_id, message, created_at_ms FROM task_log
             WHERE task_id = ?1 ORDER BY id DESC LIMIT ?2",
        ) {
            Ok(s) => s,
            Err(_) => return Vec::new(),
        };

        let rows = match stmt.query_map(params![task_id, limit], |row| {
            Ok(TaskLogEntry {
                id: row.get(0)?,
                task_id: row.get(1)?,
                agent_id: row.get(2)?,
                message: row.get(3)?,
                created_at_ms: row.get(4)?,
            })
        }) {
            Ok(r) => r,
            Err(_) => return Vec::new(),
        };

        rows.flatten().collect()
    }

    // -----------------------------------------------------------------------
    // Wave 1 D5: assigned-state timeout handling
    // -----------------------------------------------------------------------

    /// Test-only: register a fake `running` agent without spawning a subprocess.
    /// Used by unit tests that need to exercise task-assignment code paths.
    #[cfg(test)]
    pub fn testing_register_agent(&self, id: &str) {
        let mut inner = self.inner.lock().unwrap();
        inner
            .db
            .execute(
                "INSERT INTO agent_sessions
                    (id, name, repo_path, worktree_name, worktree_path, worktree_branch,
                     status, created_at_ms)
                 VALUES (?1, ?1, '/r', 'wt', '/wt', 'b', 'running', 1000)",
                params![id],
            )
            .ok();
        inner.sessions.insert(
            id.to_string(),
            AgentSession {
                id: id.into(),
                name: id.into(),
                repo_path: "/r".into(),
                worktree_name: "wt".into(),
                worktree_path: "/wt".into(),
                worktree_branch: "b".into(),
                command: None,
                status: SessionStatus::Running,
                pid: None,
                tracked_pids: vec![],
                tracked_pgids: HashMap::new(),
                panel_id: None,
                created_at_ms: 1000,
                terminated_at_ms: None,
                auto_recycle_every: None,
                completed_task_count: 0,
            },
        );
    }

    /// Test-only: backdate `updated_at_ms` so age-based code paths fire
    /// deterministically in unit tests.
    #[cfg(test)]
    pub fn testing_backdate_task(&self, task_id: &str, age_ms: u64) {
        let inner = self.inner.lock().unwrap();
        let old_ms = now_ms().saturating_sub(age_ms);
        let _ = inner.db.execute(
            "UPDATE tasks SET updated_at_ms = ?1 WHERE id = ?2",
            params![old_ms, task_id],
        );
    }

    /// Force-transition a task that is currently `assigned` into `blocked`
    /// with a reason logged in `task_log`. No-op (Ok(false)) when the task is
    /// no longer in `assigned`. Used by the periodic assigned-timeout watcher
    /// and by the startup sweep so zombie tasks can never linger across
    /// daemon restarts.
    pub fn force_block_assigned(&self, task_id: &str, reason: &str) -> Result<bool, String> {
        let current = self.task_get(task_id)?;
        if current.status != TaskStatus::Assigned {
            return Ok(false);
        }
        self.task_update(TaskUpdateParams {
            id: task_id.to_string(),
            title: None,
            description: None,
            status: Some("blocked".to_string()),
            priority: None,
            assignee: None,
            ..Default::default()
        })?;
        let inner = self.inner.lock().unwrap();
        let _ = inner.db.execute(
            "INSERT INTO task_log (task_id, agent_id, message, created_at_ms) VALUES (?1, NULL, ?2, ?3)",
            params![task_id, format!("auto-blocked: {reason}"), now_ms()],
        );
        Ok(true)
    }

    /// Sweep every task stuck in `assigned` longer than `threshold_ms` and
    /// force-block them with `reason`. Returns the ids that transitioned.
    /// Designed for startup (`reason="startup_sweep"`) and could be reused
    /// from the periodic watcher if a bulk pass is preferred.
    pub fn sweep_assigned_timeouts(&self, threshold_ms: u64, reason: &str) -> Vec<String> {
        let cutoff = now_ms().saturating_sub(threshold_ms);
        let ids: Vec<String> = {
            let inner = self.inner.lock().unwrap();
            let mut stmt = match inner.db.prepare(
                "SELECT id FROM tasks
                 WHERE status = 'assigned' AND updated_at_ms < ?1",
            ) {
                Ok(s) => s,
                Err(_) => return Vec::new(),
            };
            let rows = match stmt.query_map(params![cutoff], |row| row.get::<_, String>(0)) {
                Ok(r) => r.flatten().collect::<Vec<_>>(),
                Err(_) => return Vec::new(),
            };
            rows
        };
        let mut blocked = Vec::new();
        for id in &ids {
            if let Ok(true) = self.force_block_assigned(id, reason) {
                blocked.push(id.clone());
            }
        }
        blocked
    }

    // -----------------------------------------------------------------------
    // Auto-Fix Budget (Phase 3)
    // -----------------------------------------------------------------------

    /// Record a fix attempt for a task. Increments fix_count and auto-blocks
    /// the task if the budget is exhausted. Returns the updated state.
    ///
    /// Security invariants:
    /// - fix_count is server-side only; agents cannot reset it
    /// - block→unblock does NOT reset fix_count (enforced in task_update)
    /// - reassign does NOT reset fix_count (task-scoped, not agent-scoped)
    pub fn task_fix_attempt(
        &self,
        task_id: &str,
        agent_name: &str,
    ) -> Result<TaskFixAttemptResult, String> {
        let inner = self.inner.lock().unwrap();

        // Load current task state
        let (status_str, fix_budget, fix_count): (String, Option<i32>, i32) = inner
            .db
            .query_row(
                "SELECT status, fix_budget, fix_count FROM tasks WHERE id = ?1",
                params![task_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get::<_, i32>(2).unwrap_or(0))),
            )
            .map_err(|_| format!("task not found: {task_id}"))?;

        let status = TaskStatus::from_str(&status_str)
            .ok_or_else(|| format!("invalid status: {status_str}"))?;

        // Only allow fix attempts on in_progress tasks
        if status != TaskStatus::InProgress {
            return Err(format!(
                "fix_attempt only allowed on in_progress tasks, got: {}",
                status.as_str()
            ));
        }

        let new_count = fix_count + 1;
        let ts = now_ms();

        // Check if budget is exhausted after this attempt
        let budget_exhausted = fix_budget.is_some_and(|b| new_count >= b);

        if budget_exhausted {
            // Auto-block: increment count AND set status to blocked in one transaction
            inner
                .db
                .execute(
                    "UPDATE tasks SET fix_count = ?1, status = 'blocked',
                        updated_at_ms = ?2
                 WHERE id = ?3",
                    params![new_count, ts, task_id],
                )
                .map_err(|e| format!("update failed: {e}"))?;

            // Log the auto-block
            let msg = format!(
                "auto-blocked: fix budget exhausted ({}/{}) by {}",
                new_count,
                fix_budget.unwrap_or(0),
                agent_name
            );
            let _ = inner.db.execute(
                "INSERT INTO task_log (task_id, agent_id, message, created_at_ms) VALUES (?1, ?2, ?3, ?4)",
                params![task_id, agent_name, msg, ts],
            );

            tracing::warn!(
                "task {task_id} auto-blocked: fix budget exhausted ({new_count}/{})",
                fix_budget.unwrap_or(0)
            );
        } else {
            // Just increment the count
            inner
                .db
                .execute(
                    "UPDATE tasks SET fix_count = ?1, updated_at_ms = ?2 WHERE id = ?3",
                    params![new_count, ts, task_id],
                )
                .map_err(|e| format!("update failed: {e}"))?;

            // Log the attempt
            let budget_str =
                fix_budget.map_or("unlimited".to_string(), |b| format!("{new_count}/{b}"));
            let msg = format!("fix attempt #{new_count} ({budget_str}) by {agent_name}");
            let _ = inner.db.execute(
                "INSERT INTO task_log (task_id, agent_id, message, created_at_ms) VALUES (?1, ?2, ?3, ?4)",
                params![task_id, agent_name, msg, ts],
            );
        }

        Ok(TaskFixAttemptResult {
            task_id: task_id.to_string(),
            fix_count: new_count,
            fix_budget,
            blocked: budget_exhausted,
        })
    }

    // -----------------------------------------------------------------------
    // Messages (Phase 2)
    // -----------------------------------------------------------------------

    /// Send a message to an agent.
    pub fn message_send(&self, params: MessageSendParams) -> Result<AgentMessage, String> {
        let mut inner = self.inner.lock().unwrap();

        // Verify recipient exists and is active
        if !inner.sessions.contains_key(&params.to_agent) {
            return Err(format!(
                "recipient agent not found or terminated: {}",
                params.to_agent
            ));
        }

        let ts = now_ms();
        inner
            .db
            .execute(
                "INSERT INTO agent_messages (from_agent, to_agent, content, read, created_at_ms)
             VALUES (?1, ?2, ?3, 0, ?4)",
                params![params.from_agent, params.to_agent, params.content, ts],
            )
            .map_err(|e| format!("message insert failed: {e}"))?;

        // Auto-enqueue input for PTY delivery
        let from_label = params.from_agent.as_deref().unwrap_or("dashboard");
        let formatted = format!("[MSG from {}]: {}", from_label, params.content);
        inner
            .pending_inputs
            .entry(params.to_agent.clone())
            .or_default()
            .push(PendingInput {
                session_id: params.to_agent.clone(),
                text: formatted,
                created_at_ms: ts,
            });

        let id = inner.db.last_insert_rowid();
        Ok(AgentMessage {
            id,
            from_agent: params.from_agent,
            to_agent: params.to_agent,
            content: params.content,
            read: false,
            created_at_ms: ts,
        })
    }

    /// List messages for an agent.
    pub fn message_list(&self, params: MessageListParams) -> Vec<AgentMessage> {
        let inner = self.inner.lock().unwrap();
        let limit = params.limit.unwrap_or(50);
        let unread_only = params.unread_only.unwrap_or(false);

        let sql = if unread_only {
            "SELECT id, from_agent, to_agent, content, read, created_at_ms FROM agent_messages
             WHERE to_agent = ?1 AND read = 0 ORDER BY created_at_ms DESC LIMIT ?2"
        } else {
            "SELECT id, from_agent, to_agent, content, read, created_at_ms FROM agent_messages
             WHERE to_agent = ?1 ORDER BY created_at_ms DESC LIMIT ?2"
        };

        let mut stmt = match inner.db.prepare(sql) {
            Ok(s) => s,
            Err(_) => return Vec::new(),
        };

        let rows = match stmt.query_map(params![params.agent_id, limit], |row| {
            Ok(AgentMessage {
                id: row.get(0)?,
                from_agent: row.get(1)?,
                to_agent: row.get(2)?,
                content: row.get(3)?,
                read: row.get::<_, i32>(4)? != 0,
                created_at_ms: row.get(5)?,
            })
        }) {
            Ok(r) => r,
            Err(_) => return Vec::new(),
        };

        rows.flatten().collect()
    }

    /// Acknowledge (mark as read) a list of message IDs.
    pub fn message_ack(&self, message_ids: &[i64]) -> Result<usize, String> {
        if message_ids.is_empty() {
            return Ok(0);
        }
        let inner = self.inner.lock().unwrap();
        let placeholders: Vec<String> = message_ids
            .iter()
            .enumerate()
            .map(|(i, _)| format!("?{}", i + 1))
            .collect();
        let sql = format!(
            "UPDATE agent_messages SET read = 1 WHERE id IN ({})",
            placeholders.join(", ")
        );
        let mut stmt = inner
            .db
            .prepare(&sql)
            .map_err(|e| format!("prepare failed: {e}"))?;
        let refs: Vec<&dyn rusqlite::types::ToSql> = message_ids
            .iter()
            .map(|id| id as &dyn rusqlite::types::ToSql)
            .collect();
        let count = stmt
            .execute(refs.as_slice())
            .map_err(|e| format!("ack failed: {e}"))?;
        Ok(count)
    }

    // -----------------------------------------------------------------------
    // Pending Input Queue (PTY injection via Swift polling)
    // -----------------------------------------------------------------------

    /// Enqueue text to be delivered to an agent's PTY.
    pub fn enqueue_input(&self, session_id: &str, text: &str) -> Result<(), String> {
        let mut inner = self.inner.lock().unwrap();
        match inner.sessions.get(session_id) {
            Some(s) if s.status != SessionStatus::Terminated => {}
            Some(_) => return Err(format!("session is terminated: {session_id}")),
            None => return Err(format!("session not found: {session_id}")),
        }
        inner
            .pending_inputs
            .entry(session_id.to_string())
            .or_default()
            .push(PendingInput {
                session_id: session_id.to_string(),
                text: text.to_string(),
                created_at_ms: now_ms(),
            });
        Ok(())
    }

    /// Drain all pending inputs (called by Swift app via polling).
    pub fn poll_inputs(&self) -> Vec<PendingInput> {
        let mut inner = self.inner.lock().unwrap();
        let mut all = Vec::new();
        for (_, queue) in inner.pending_inputs.drain() {
            all.extend(queue);
        }
        all
    }

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------

    /// After a task completes, auto-dispatch any dependent tasks whose all deps are now met.
    /// Only dispatches tasks that are in 'pending' status with an assignee already set.
    fn dispatch_ready_dependents(inner: &Inner, completed_task_id: &str) {
        // Find tasks that depend on the just-completed task
        let mut stmt = match inner
            .db
            .prepare("SELECT DISTINCT task_id FROM task_deps WHERE depends_on = ?1")
        {
            Ok(s) => s,
            Err(_) => return,
        };
        let dependent_ids: Vec<String> =
            match stmt.query_map(params![completed_task_id], |row| row.get::<_, String>(0)) {
                Ok(rows) => rows.flatten().collect(),
                Err(_) => return,
            };

        let ts = now_ms();
        for task_id in &dependent_ids {
            // Only dispatch pending tasks that already have an assignee
            let task_info = match inner.db.query_row(
                "SELECT status, assignee FROM tasks WHERE id = ?1",
                params![task_id],
                |row| Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?)),
            ) {
                Ok(info) => info,
                Err(_) => continue,
            };
            let (status, assignee) = task_info;
            if status != "pending" || assignee.is_none() {
                continue;
            }

            // Check if ALL deps of this task are now completed
            let deps = Self::load_deps(&inner.db, task_id);
            if deps.is_empty() {
                continue;
            }
            let placeholders: Vec<String> = deps
                .iter()
                .enumerate()
                .map(|(i, _)| format!("?{}", i + 1))
                .collect();
            let sql = format!(
                "SELECT COUNT(*) FROM tasks WHERE id IN ({}) AND status != 'completed'",
                placeholders.join(", ")
            );
            let mut dep_stmt = match inner.db.prepare(&sql) {
                Ok(s) => s,
                Err(_) => continue,
            };
            let dep_refs: Vec<&dyn rusqlite::types::ToSql> = deps
                .iter()
                .map(|d| d as &dyn rusqlite::types::ToSql)
                .collect();
            let incomplete: i64 = match dep_stmt.query_row(dep_refs.as_slice(), |row| row.get(0)) {
                Ok(n) => n,
                Err(_) => continue,
            };

            if incomplete == 0 {
                let agent_id = assignee.unwrap();
                let _ = inner.db.execute(
                    "UPDATE tasks SET status = 'assigned', updated_at_ms = ?1 WHERE id = ?2",
                    params![ts, task_id],
                );
                let _ = inner.db.execute(
                    "INSERT INTO task_log (task_id, agent_id, message, created_at_ms) VALUES (?1, ?2, ?3, ?4)",
                    params![task_id, agent_id, "auto-dispatched: all dependencies completed", ts],
                );
                tracing::info!("auto-dispatched task {task_id} to {agent_id} (all deps completed)");
            }
        }
    }

    fn load_deps(db: &Connection, task_id: &str) -> Vec<String> {
        let mut stmt = match db.prepare("SELECT depends_on FROM task_deps WHERE task_id = ?1") {
            Ok(s) => s,
            Err(_) => return Vec::new(),
        };
        let rows = match stmt.query_map(params![task_id], |row| row.get::<_, String>(0)) {
            Ok(r) => r,
            Err(_) => return Vec::new(),
        };
        rows.flatten().collect()
    }

    /// BFS cycle detection: returns true if adding the edge from_task → to_task would
    /// introduce a cycle in the dependency graph. Not currently called but reserved for
    /// future use when cycle prevention is enforced at assignment or creation time.
    #[allow(dead_code)]
    fn check_cycle(db: &Connection, from_task: &str, to_task: &str) -> bool {
        let mut visited = std::collections::HashSet::new();
        let mut queue = std::collections::VecDeque::new();
        queue.push_back(to_task.to_string());
        while let Some(current) = queue.pop_front() {
            if current == from_task {
                return true; // cycle detected
            }
            if !visited.insert(current.clone()) {
                continue;
            }
            for dep in Self::load_deps(db, &current) {
                queue.push_back(dep);
            }
        }
        false
    }

    /// Watch the worktree of every session loaded from the database. The
    /// watches belong to the process, so a new daemon image, a replacement
    /// included, starts without them.
    pub fn watch_worktrees(&self, watcher: &WatcherHandle) {
        let paths: Vec<String> = {
            let inner = self.inner.lock().unwrap();
            inner
                .sessions
                .values()
                .map(|session| session.worktree_path.clone())
                .collect()
        };
        for path in paths {
            // Best effort, as at spawn: a missing worktree must not stop startup.
            if let Err(error) = watcher.watch_path(&path) {
                tracing::warn!("agent worktree not watched ({path}): {error}");
            }
        }
    }

    /// Terminate all active sessions (called during graceful shutdown).
    pub fn terminate_all(&self, watcher: &WatcherHandle) {
        let ids: Vec<String> = {
            let inner = self.inner.lock().unwrap();
            inner.sessions.keys().cloned().collect()
        };

        for id in ids {
            if let Err(e) = self.terminate(&id, false, watcher) {
                tracing::warn!("failed to terminate session {id}: {e}");
            }
        }
    }

    // -----------------------------------------------------------------------
    // Disk reclamation support (see `crate::gc`)
    // -----------------------------------------------------------------------

    /// Worktrees belonging to sessions that have not terminated. The GC treats
    /// these as pinned — a live agent is still working in them.
    pub fn active_worktree_paths(&self) -> HashSet<PathBuf> {
        let inner = self.inner.lock().unwrap();
        let Ok(mut stmt) = inner
            .db
            .prepare("SELECT worktree_path FROM agent_sessions WHERE status != 'terminated'")
        else {
            return HashSet::new();
        };
        let Ok(rows) = stmt.query_map([], |row| row.get::<_, String>(0)) else {
            return HashSet::new();
        };
        rows.flatten().map(PathBuf::from).collect()
    }

    /// Worktrees held by a task that has neither finished nor been released.
    /// `worktree_finished_at_ms IS NULL` is the "still in play" marker written
    /// by `tm-agent task finish-worktree`.
    pub fn active_task_worktree_paths(&self) -> HashSet<PathBuf> {
        let inner = self.inner.lock().unwrap();
        let Ok(mut stmt) = inner.db.prepare(
            "SELECT worktree_path FROM tasks
             WHERE worktree_path IS NOT NULL
               AND worktree_path != ''
               AND COALESCE(worktree_removed, 0) = 0
               AND worktree_finished_at_ms IS NULL
               AND status NOT IN ('completed', 'cancelled')",
        ) else {
            return HashSet::new();
        };
        let Ok(rows) = stmt.query_map([], |row| row.get::<_, String>(0)) else {
            return HashSet::new();
        };
        rows.flatten().map(PathBuf::from).collect()
    }

    /// Every repository the daemon has ever created a session for. Used as the
    /// starting set for stale-registration pruning and for locating agent
    /// checkouts that sit next to a primary.
    pub fn known_repo_paths(&self) -> Vec<PathBuf> {
        let inner = self.inner.lock().unwrap();
        let Ok(mut stmt) = inner
            .db
            .prepare("SELECT DISTINCT repo_path FROM agent_sessions WHERE repo_path != ''")
        else {
            return Vec::new();
        };
        let Ok(rows) = stmt.query_map([], |row| row.get::<_, String>(0)) else {
            return Vec::new();
        };
        let mut paths: Vec<PathBuf> = rows.flatten().map(PathBuf::from).collect();
        paths.sort();
        paths.dedup();
        paths
    }

    /// Prune old data: terminated sessions, task logs, and messages older than `max_age_ms`.
    pub fn prune_old_data(&self, max_age_ms: u64) {
        let cutoff = now_ms().saturating_sub(max_age_ms);
        let inner = self.inner.lock().unwrap();

        // Delete old task_log entries
        let _ = inner.db.execute(
            "DELETE FROM task_log WHERE created_at_ms < ?1",
            params![cutoff],
        );

        // Delete old read messages
        let _ = inner.db.execute(
            "DELETE FROM agent_messages WHERE read = 1 AND created_at_ms < ?1",
            params![cutoff],
        );

        // Delete terminated sessions older than cutoff (cascade deps first)
        let _ = inner.db.execute(
            "DELETE FROM session_pids WHERE session_id IN \
             (SELECT id FROM agent_sessions WHERE status = 'terminated' AND terminated_at_ms < ?1)",
            params![cutoff],
        );
        let _ = inner.db.execute(
            "DELETE FROM agent_sessions WHERE status = 'terminated' AND terminated_at_ms < ?1",
            params![cutoff],
        );

        // Checkpoint WAL to prevent unbounded WAL growth
        let _ = inner.db.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");

        tracing::debug!("pruned data older than {max_age_ms}ms");
    }
}

// ---------------------------------------------------------------------------
// Default DB path
// ---------------------------------------------------------------------------

pub fn default_db_path() -> PathBuf {
    dirs::data_local_dir()
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join("term-mesh")
        .join("agent_sessions.db")
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn test_manager() -> (tempfile::TempDir, AgentSessionManager) {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("test.db");
        let mgr = AgentSessionManager::new(db_path).unwrap();
        (dir, mgr)
    }

    #[test]
    fn new_creates_tables() {
        let (_dir, mgr) = test_manager();
        let inner = mgr.inner.lock().unwrap();
        // Verify tables exist
        let count: i64 = inner
            .db
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN
             ('agent_sessions', 'session_pids', 'tasks', 'task_deps', 'task_log')",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(count, 5);
    }

    /// Each way the file at the path has failed to be a usable database.
    #[tokio::test]
    async fn an_unusable_database_leaves_a_read_only_stand_in() {
        let dir = tempfile::tempdir().unwrap();
        let directory = dir.path().join("directory.db");
        std::fs::create_dir(&directory).unwrap();
        let garbage = dir.path().join("garbage.db");
        std::fs::write(&garbage, vec![b'x'; 8192]).unwrap();
        let other_schema = dir.path().join("schema.db");
        Connection::open(&other_schema)
            .unwrap()
            .execute_batch("CREATE TABLE agent_sessions (id TEXT PRIMARY KEY)")
            .unwrap();
        let locked = dir.path().join("locked.db");
        let holder = Connection::open(&locked).unwrap();
        holder
            .execute_batch("CREATE TABLE held (id TEXT); BEGIN EXCLUSIVE")
            .unwrap();
        let parent_is_a_file = garbage.join("agents.db");

        for path in [directory, garbage, other_schema, locked, parent_is_a_file] {
            assert!(AgentSessionManager::new(path.clone()).is_err(), "{path:?}");
            let mgr = AgentSessionManager::open_or_unavailable(path.clone());
            let reason = mgr.unavailable().expect("a reason");
            assert!(
                reason.contains("agent session database is unavailable"),
                "{reason}"
            );
            assert!(mgr.list(true).is_empty());
            mgr.prune_old_data(0);
            let created = mgr.task_create(TaskCreateParams {
                title: "lost at the next start".into(),
                description: None,
                priority: None,
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            });
            assert!(created.is_err(), "{path:?}");
            let repo = dir.path().join("repo");
            let spawned = mgr.spawn(
                serde_json::from_value(serde_json::json!({"repo_path": repo})).unwrap(),
                &crate::watcher::start_watcher(),
            );
            assert_eq!(spawned.err().as_deref(), Some(reason));
        }
    }

    #[test]
    fn a_usable_database_is_available() {
        let dir = tempfile::tempdir().unwrap();
        let mgr = AgentSessionManager::open_or_unavailable(dir.path().join("agents.db"));
        assert_eq!(mgr.unavailable(), None);
    }

    #[test]
    fn list_empty() {
        let (_dir, mgr) = test_manager();
        assert!(mgr.list(false).is_empty());
        assert!(mgr.list(true).is_empty());
    }

    #[test]
    fn get_nonexistent() {
        let (_dir, mgr) = test_manager();
        assert!(mgr.get("nonexistent").is_none());
    }

    #[test]
    fn bind_unbind_panel() {
        let (_dir, mgr) = test_manager();

        // Insert a fake session directly
        {
            let inner = mgr.inner.lock().unwrap();
            inner
                .db
                .execute(
                    "INSERT INTO agent_sessions
                    (id, name, repo_path, worktree_name, worktree_path, worktree_branch,
                     status, created_at_ms)
                 VALUES ('s1', 'test', '/repo', 'wt', '/wt', 'branch', 'running', 1000)",
                    [],
                )
                .unwrap();
        }
        // Also add to memory
        {
            let mut inner = mgr.inner.lock().unwrap();
            inner.sessions.insert(
                "s1".to_string(),
                AgentSession {
                    id: "s1".into(),
                    name: "test".into(),
                    repo_path: "/repo".into(),
                    worktree_name: "wt".into(),
                    worktree_path: "/wt".into(),
                    worktree_branch: "branch".into(),
                    command: None,
                    status: SessionStatus::Running,
                    pid: None,
                    tracked_pids: vec![],
                    tracked_pgids: HashMap::new(),
                    panel_id: None,
                    created_at_ms: 1000,
                    terminated_at_ms: None,
                    auto_recycle_every: None,
                    completed_task_count: 0,
                },
            );
        }

        mgr.bind_panel("s1", "panel-123").unwrap();
        let s = mgr.get("s1").unwrap();
        assert_eq!(s.panel_id, Some("panel-123".into()));

        mgr.unbind_panel("s1").unwrap();
        let s = mgr.get("s1").unwrap();
        assert!(s.panel_id.is_none());
    }

    #[test]
    fn add_pid_sets_main() {
        let (_dir, mgr) = test_manager();
        {
            let mut inner = mgr.inner.lock().unwrap();
            inner
                .db
                .execute(
                    "INSERT INTO agent_sessions
                    (id, name, repo_path, worktree_name, worktree_path, worktree_branch,
                     status, created_at_ms)
                 VALUES ('s2', 'test2', '/repo', 'wt2', '/wt2', 'b2', 'spawning', 2000)",
                    [],
                )
                .unwrap();
            inner.sessions.insert(
                "s2".to_string(),
                AgentSession {
                    id: "s2".into(),
                    name: "test2".into(),
                    repo_path: "/repo".into(),
                    worktree_name: "wt2".into(),
                    worktree_path: "/wt2".into(),
                    worktree_branch: "b2".into(),
                    command: None,
                    status: SessionStatus::Spawning,
                    pid: None,
                    tracked_pids: vec![],
                    tracked_pgids: HashMap::new(),
                    panel_id: None,
                    created_at_ms: 2000,
                    terminated_at_ms: None,
                    auto_recycle_every: None,
                    completed_task_count: 0,
                },
            );
        }

        mgr.add_pid("s2", 12345).unwrap();
        let s = mgr.get("s2").unwrap();
        assert_eq!(s.pid, Some(12345));
        assert_eq!(s.tracked_pids, vec![12345]);
        assert_eq!(s.status, SessionStatus::Running);
    }

    // --- Phase 2 Task Tests ---

    fn insert_fake_agent(mgr: &AgentSessionManager, id: &str) {
        let mut inner = mgr.inner.lock().unwrap();
        inner
            .db
            .execute(
                "INSERT INTO agent_sessions
                (id, name, repo_path, worktree_name, worktree_path, worktree_branch,
                 status, created_at_ms)
             VALUES (?1, ?1, '/repo', 'wt', '/wt', 'b', 'running', 1000)",
                params![id],
            )
            .unwrap();
        inner.sessions.insert(
            id.to_string(),
            AgentSession {
                id: id.into(),
                name: id.into(),
                repo_path: "/repo".into(),
                worktree_name: "wt".into(),
                worktree_path: "/wt".into(),
                worktree_branch: "b".into(),
                command: None,
                status: SessionStatus::Running,
                pid: None,
                tracked_pids: vec![],
                tracked_pgids: HashMap::new(),
                panel_id: None,
                created_at_ms: 1000,
                terminated_at_ms: None,
                auto_recycle_every: None,
                completed_task_count: 0,
            },
        );
    }

    #[test]
    fn task_create_and_get() {
        let (_dir, mgr) = test_manager();
        let task = mgr
            .task_create(TaskCreateParams {
                title: "Test task".into(),
                description: Some("A description".into()),
                priority: Some(5),
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();

        assert_eq!(task.title, "Test task");
        assert_eq!(task.status, TaskStatus::Pending);
        assert_eq!(task.priority, 5);

        let fetched = mgr.task_get(&task.id).unwrap();
        assert_eq!(fetched.title, "Test task");
        assert_eq!(fetched.description, Some("A description".into()));
    }

    #[test]
    fn task_list_with_filters() {
        let (_dir, mgr) = test_manager();
        insert_fake_agent(&mgr, "a1");

        let t1 = mgr
            .task_create(TaskCreateParams {
                title: "High priority".into(),
                description: None,
                priority: Some(10),
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();
        let _t2 = mgr
            .task_create(TaskCreateParams {
                title: "Low priority".into(),
                description: None,
                priority: Some(1),
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();

        // List all — should be ordered by priority DESC
        let all = mgr.task_list(TaskListParams {
            status: None,
            assignee: None,
        });
        assert_eq!(all.len(), 2);
        assert_eq!(all[0].title, "High priority");

        // Assign t1 and filter by status
        mgr.task_assign(TaskAssignParams {
            task_id: t1.id.clone(),
            agent_id: "a1".into(),
        })
        .unwrap();

        let assigned = mgr.task_list(TaskListParams {
            status: Some("assigned".into()),
            assignee: None,
        });
        assert_eq!(assigned.len(), 1);
        assert_eq!(assigned[0].id, t1.id);

        let by_agent = mgr.task_list(TaskListParams {
            status: None,
            assignee: Some("a1".into()),
        });
        assert_eq!(by_agent.len(), 1);
    }

    #[test]
    fn task_update_state_machine() {
        let (_dir, mgr) = test_manager();
        insert_fake_agent(&mgr, "a1");

        let task = mgr
            .task_create(TaskCreateParams {
                title: "SM test".into(),
                description: None,
                priority: None,
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();

        // Invalid: pending -> in_progress (must go through assigned)
        let err = mgr.task_update(TaskUpdateParams {
            id: task.id.clone(),
            title: None,
            description: None,
            status: Some("in_progress".into()),
            priority: None,
            assignee: None,
            ..Default::default()
        });
        assert!(err.is_err());

        // Valid: pending -> cancelled
        let updated = mgr
            .task_update(TaskUpdateParams {
                id: task.id.clone(),
                title: None,
                description: None,
                status: Some("cancelled".into()),
                priority: None,
                assignee: None,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(updated.status, TaskStatus::Cancelled);

        // Create another to test full lifecycle
        let t2 = mgr
            .task_create(TaskCreateParams {
                title: "Lifecycle".into(),
                description: None,
                priority: None,
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();

        // pending -> assigned (via task_assign)
        mgr.task_assign(TaskAssignParams {
            task_id: t2.id.clone(),
            agent_id: "a1".into(),
        })
        .unwrap();

        // assigned -> in_progress
        let t2 = mgr
            .task_update(TaskUpdateParams {
                id: t2.id.clone(),
                title: None,
                description: None,
                status: Some("in_progress".into()),
                priority: None,
                assignee: None,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(t2.status, TaskStatus::InProgress);

        // in_progress -> completed
        let t2 = mgr
            .task_update(TaskUpdateParams {
                id: t2.id.clone(),
                title: None,
                description: None,
                status: Some("completed".into()),
                priority: None,
                assignee: None,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(t2.status, TaskStatus::Completed);
    }

    #[test]
    fn task_assign_checks_deps() {
        let (_dir, mgr) = test_manager();
        insert_fake_agent(&mgr, "a1");

        // Create dep task (not completed)
        let dep = mgr
            .task_create(TaskCreateParams {
                title: "Dep task".into(),
                description: None,
                priority: None,
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();

        // Create task with dep
        let task = mgr
            .task_create(TaskCreateParams {
                title: "Blocked task".into(),
                description: None,
                priority: None,
                created_by: None,
                deps: Some(vec![dep.id.clone()]),
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();

        // Should fail — dep not completed
        let err = mgr.task_assign(TaskAssignParams {
            task_id: task.id.clone(),
            agent_id: "a1".into(),
        });
        assert!(err.is_err());
        assert!(err.unwrap_err().contains("not yet completed"));

        // Complete the dep: pending -> assigned -> in_progress -> completed
        mgr.task_assign(TaskAssignParams {
            task_id: dep.id.clone(),
            agent_id: "a1".into(),
        })
        .unwrap();
        mgr.task_update(TaskUpdateParams {
            id: dep.id.clone(),
            title: None,
            description: None,
            status: Some("in_progress".into()),
            priority: None,
            assignee: None,
            ..Default::default()
        })
        .unwrap();
        mgr.task_update(TaskUpdateParams {
            id: dep.id.clone(),
            title: None,
            description: None,
            status: Some("completed".into()),
            priority: None,
            assignee: None,
            ..Default::default()
        })
        .unwrap();

        // Now assign should succeed
        let assigned = mgr
            .task_assign(TaskAssignParams {
                task_id: task.id.clone(),
                agent_id: "a1".into(),
            })
            .unwrap();
        assert_eq!(assigned.status, TaskStatus::Assigned);
    }

    #[test]
    fn task_log_records_changes() {
        let (_dir, mgr) = test_manager();

        let task = mgr
            .task_create(TaskCreateParams {
                title: "Log test".into(),
                description: None,
                priority: None,
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();

        mgr.task_update(TaskUpdateParams {
            id: task.id.clone(),
            title: Some("Updated title".into()),
            description: None,
            status: None,
            priority: None,
            assignee: None,
            ..Default::default()
        })
        .unwrap();

        let log = mgr.task_log(&task.id, None);
        assert!(log.len() >= 2); // create + update
                                 // Most recent first
        assert!(log[0].message.contains("updated"));
        assert!(log[1].message.contains("created"));
    }

    #[test]
    fn message_send_and_list() {
        let (_dir, mgr) = test_manager();
        insert_fake_agent(&mgr, "a1");
        insert_fake_agent(&mgr, "a2");

        let msg = mgr
            .message_send(MessageSendParams {
                from_agent: Some("a1".into()),
                to_agent: "a2".into(),
                content: "hello".into(),
            })
            .unwrap();

        assert_eq!(msg.to_agent, "a2");
        assert!(!msg.read);

        let inbox = mgr.message_list(MessageListParams {
            agent_id: "a2".into(),
            unread_only: Some(true),
            limit: None,
        });
        assert_eq!(inbox.len(), 1);
        assert_eq!(inbox[0].content, "hello");

        // a1 inbox should be empty
        let a1_inbox = mgr.message_list(MessageListParams {
            agent_id: "a1".into(),
            unread_only: None,
            limit: None,
        });
        assert!(a1_inbox.is_empty());
    }

    #[test]
    fn message_ack() {
        let (_dir, mgr) = test_manager();
        insert_fake_agent(&mgr, "a1");
        insert_fake_agent(&mgr, "a2");

        let m1 = mgr
            .message_send(MessageSendParams {
                from_agent: Some("a1".into()),
                to_agent: "a2".into(),
                content: "msg1".into(),
            })
            .unwrap();
        let m2 = mgr
            .message_send(MessageSendParams {
                from_agent: Some("a1".into()),
                to_agent: "a2".into(),
                content: "msg2".into(),
            })
            .unwrap();

        let count = mgr.message_ack(&[m1.id, m2.id]).unwrap();
        assert_eq!(count, 2);

        // Unread should be empty now
        let unread = mgr.message_list(MessageListParams {
            agent_id: "a2".into(),
            unread_only: Some(true),
            limit: None,
        });
        assert!(unread.is_empty());

        // But all messages still visible
        let all = mgr.message_list(MessageListParams {
            agent_id: "a2".into(),
            unread_only: Some(false),
            limit: None,
        });
        assert_eq!(all.len(), 2);
        assert!(all.iter().all(|m| m.read));
    }

    // ──────────────────────────────────────────────────────────────────────
    // Wave 1 (D1+D2+D5) — assigned-state guard / transition / sweep
    // ──────────────────────────────────────────────────────────────────────

    fn make_assigned_task(mgr: &AgentSessionManager, agent: &str, title: &str) -> Task {
        let task = mgr
            .task_create(TaskCreateParams {
                title: title.into(),
                description: None,
                priority: None,
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();
        mgr.task_assign(TaskAssignParams {
            task_id: task.id.clone(),
            agent_id: agent.into(),
        })
        .unwrap()
    }

    #[test]
    fn can_transition_assigned_to_blocked_allowed() {
        let (_dir, mgr) = test_manager();
        insert_fake_agent(&mgr, "a1");
        let task = make_assigned_task(&mgr, "a1", "blockable");

        // assigned → blocked must now be a valid edge (Wave 1 D1).
        let updated = mgr
            .task_update(TaskUpdateParams {
                id: task.id.clone(),
                title: None,
                description: None,
                status: Some("blocked".into()),
                priority: None,
                assignee: None,
                ..Default::default()
            })
            .expect("assigned -> blocked must be allowed");
        assert_eq!(updated.status, TaskStatus::Blocked);

        // assigned → cancelled remains valid for completeness.
        let task2 = make_assigned_task(&mgr, "a1", "cancellable");
        let cancelled = mgr
            .task_update(TaskUpdateParams {
                id: task2.id.clone(),
                title: None,
                description: None,
                status: Some("cancelled".into()),
                priority: None,
                assignee: None,
                ..Default::default()
            })
            .expect("assigned -> cancelled must be allowed");
        assert_eq!(cancelled.status, TaskStatus::Cancelled);
    }

    #[test]
    fn task_assign_blocks_when_agent_busy() {
        let (_dir, mgr) = test_manager();
        insert_fake_agent(&mgr, "a1");
        let busy_task = make_assigned_task(&mgr, "a1", "first");

        // A second task assigned to the same agent must be rejected with
        // the busy-task id in the error message.
        let second = mgr
            .task_create(TaskCreateParams {
                title: "second".into(),
                description: None,
                priority: None,
                created_by: None,
                deps: None,
                fix_budget: None,
                worktree_policy: None,
            })
            .unwrap();
        let err = mgr
            .task_assign(TaskAssignParams {
                task_id: second.id.clone(),
                agent_id: "a1".into(),
            })
            .unwrap_err();
        assert!(err.starts_with("already_busy:"), "unexpected error: {err}");
        assert!(err.contains(&busy_task.id), "error must name the busy task");

        // Once the first task is finished the second one can be assigned.
        mgr.task_update(TaskUpdateParams {
            id: busy_task.id.clone(),
            title: None,
            description: None,
            status: Some("blocked".into()),
            priority: None,
            assignee: None,
            ..Default::default()
        })
        .unwrap();
        mgr.task_assign(TaskAssignParams {
            task_id: second.id.clone(),
            agent_id: "a1".into(),
        })
        .expect("agent free after blocking first task");
    }

    #[test]
    fn startup_sweep_blocks_existing_zombies() {
        let (_dir, mgr) = test_manager();
        insert_fake_agent(&mgr, "a1");
        let zombie = make_assigned_task(&mgr, "a1", "stuck");

        // Backdate the task so the sweep cutoff catches it.
        mgr.testing_backdate_task(&zombie.id, 10 * 60_000);

        let blocked = mgr.sweep_assigned_timeouts(180_000, "startup_sweep");
        assert_eq!(blocked, vec![zombie.id.clone()]);

        let now = mgr.task_get(&zombie.id).unwrap();
        assert_eq!(now.status, TaskStatus::Blocked);

        // task_log must carry the reason.
        let log = mgr.task_log(&zombie.id, None);
        assert!(
            log.iter()
                .any(|e| e.message.contains("auto-blocked: startup_sweep")),
            "task_log missing auto-blocked reason"
        );

        // Second sweep is a no-op (task no longer assigned).
        let again = mgr.sweep_assigned_timeouts(180_000, "startup_sweep");
        assert!(again.is_empty());
    }
}
