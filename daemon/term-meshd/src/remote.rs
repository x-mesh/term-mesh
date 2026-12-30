//! Mobile remote-control exposure registry.
//!
//! Design: `docs/mobile-remote-control.md` §4.1. A surface (GUI pane or daemon
//! PTY) is only reachable from the mobile listener after it has been
//! registered here, which `tm-agent remote on` (the `/rc` skill) does from
//! inside the pane, or by the app when it shows every pane (`remote.sync`).
//! The registry is in-memory: a daemon restart forgets every entry. The app
//! syncs its panes again; a `/rc on` has to be re-run.
//!
//! This module deliberately depends on nothing else in the crate so the
//! integration test in `tests/remote_registry.rs` can include it with
//! `#[path]` the way the sync tests do.

use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::net::SocketAddr;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, RwLock};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::Mutex;

/// Default lifetime of an exposure. `/rc on --ttl` overrides it.
pub const DEFAULT_TTL_SECS: u64 = 24 * 60 * 60;
/// Longest lifetime accepted; longer requests are clamped, not rejected.
pub const MAX_TTL_SECS: u64 = 7 * 24 * 60 * 60;
/// Shortest lifetime accepted; shorter requests are clamped up.
pub const MIN_TTL_SECS: u64 = 60;
/// Upper bound on surface ids (UUID or hex id; both are far shorter).
pub const MAX_SURFACE_ID_BYTES: usize = 128;

/// Mobile listener bind address when `TERM_MESH_MOBILE_ADDR` is unset.
pub const DEFAULT_LISTENER_ADDR: &str = "127.0.0.1:9877";
pub const ENV_LISTENER_ENABLED: &str = "TERM_MESH_MOBILE_ENABLED";
pub const ENV_LISTENER_ADDR: &str = "TERM_MESH_MOBILE_ADDR";
pub const ENV_AUTH_MODE: &str = "TERM_MESH_MOBILE_AUTH";
pub const ENV_ALLOWED_LOGINS: &str = "TERM_MESH_MOBILE_ALLOWED_LOGINS";

/// What the mobile page is allowed to do with the target.
///
/// `leader` routes text through the durable leader request board
/// (`team.leader.send`); `pane` types it straight into the surface
/// (`surface.send_text`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TargetKind {
    Leader,
    Pane,
    /// A native agent pane: the page shows its structured transcript as chat.
    /// A terminal-backed session stays `Pane` and advertises `chat_capable`.
    Agent,
}

/// Which keys the mobile page may send. `safe` is the fixed allowlist in
/// `docs/mobile-remote-control.md` §6; for terminal-backed panes, `none`
/// disables `/key`, `/text`, and Chat turn/interrupt input.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum KeysPolicy {
    Safe,
    None,
}

impl Default for KeysPolicy {
    fn default() -> Self {
        KeysPolicy::Safe
    }
}

/// The newest unread notification of a pane, so the page can list the panes
/// that want an answer first.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Attention {
    pub id: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub at: u64,
}

/// One exposed surface.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    /// GUI pane: the panel UUID the app injects as `TERMMESH_SURFACE_ID`.
    /// Daemon surface: the hex id from `identity_environment`.
    pub surface_id: String,
    pub kind: TargetKind,
    #[serde(default)]
    pub chat_capable: bool,
    /// This pane mirrors a surface on a peer host. Its session log lives
    /// there, so the transcript comes from that host over the pane's own peer
    /// session. Absence of a local session id does not imply this: a local
    /// CLI that has not written its session file yet also has none, and that
    /// case must keep answering `session_unavailable` so the page retries.
    #[serde(default)]
    pub remote_pane: bool,
    #[serde(default)]
    pub relay_host: String,
    /// The mirrored surface is this machine's own daemon's.
    #[serde(default)]
    pub this_host: bool,
    /// The daemon's own id of the surface a `this_host` pane mirrors.
    #[serde(default)]
    pub origin_surface: String,
    /// Someone typed this title, so the page must not replace it.
    #[serde(default)]
    pub custom_title: bool,
    /// Required for `kind = leader`: the team whose durable request board
    /// receives the text. Required for `kind = agent` together with
    /// `agent_name`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub team_name: Option<String>,
    /// Team member identity when this is a managed agent target.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_name: Option<String>,
    #[serde(default)]
    pub agent_cli: String,
    #[serde(default, skip_serializing)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub cwd: String,
    /// The app Unix socket that owns the surface (GUI panes). A daemon-owned
    /// surface has none; the listener reads it in-process instead.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app_socket: Option<String>,
    #[serde(default)]
    pub keys: KeysPolicy,
    /// Registered by `remote.sync` rather than by someone choosing this pane.
    /// A sync replaces and removes only these entries.
    #[serde(default)]
    pub auto: bool,
    #[serde(default)]
    pub workspace_id: String,
    #[serde(default)]
    pub workspace_title: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub attention: Option<Attention>,
    /// Who registered it: the local user for the CLI, the tailnet login for
    /// an HTTP caller. Informational; never used for authorization.
    pub owner: String,
    pub created_at: u64,
    pub expires_at: u64,
    /// Leader panes only: the app's leader-request capability token
    /// (`TERMMESH_LEADER_REQUEST_TOKEN`), needed to list the durable board.
    /// Never serialized: it stays inside the daemon.
    #[serde(default, skip_serializing)]
    pub leader_request_token: Option<String>,
}

impl Entry {
    pub fn is_expired(&self, now: u64) -> bool {
        now >= self.expires_at
    }
}

/// Everything `remote.on` needs. Re-registering a surface replaces the entry
/// and restarts its TTL, so `/rc on` doubles as "extend".
#[derive(Debug, Clone, Default, Deserialize)]
pub struct EnableSpec {
    pub surface_id: String,
    #[serde(default = "default_kind")]
    pub kind: TargetKind,
    #[serde(default)]
    pub chat_capable: bool,
    /// This pane mirrors a surface on a peer host. Its session log lives
    /// there, so the transcript comes from that host over the pane's own peer
    /// session. Absence of a local session id does not imply this: a local
    /// CLI that has not written its session file yet also has none, and that
    /// case must keep answering `session_unavailable` so the page retries.
    #[serde(default)]
    pub remote_pane: bool,
    #[serde(default)]
    pub relay_host: String,
    /// The mirrored surface is this machine's own daemon's.
    #[serde(default)]
    pub this_host: bool,
    /// The daemon's own id of the surface a `this_host` pane mirrors.
    #[serde(default)]
    pub origin_surface: String,
    /// Someone typed this title, so the page must not replace it.
    #[serde(default)]
    pub custom_title: bool,
    #[serde(default)]
    pub team_name: Option<String>,
    #[serde(default)]
    pub agent_name: Option<String>,
    #[serde(default)]
    pub agent_cli: String,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub cwd: String,
    #[serde(default)]
    pub app_socket: Option<String>,
    #[serde(default)]
    pub keys: KeysPolicy,
    #[serde(default)]
    pub owner: Option<String>,
    #[serde(default)]
    pub ttl_secs: Option<u64>,
    #[serde(default)]
    pub leader_request_token: Option<String>,
    #[serde(default)]
    pub workspace_id: String,
    #[serde(default)]
    pub workspace_title: String,
    #[serde(default)]
    pub attention: Option<Attention>,
}

/// What one `remote.sync` did.
#[derive(Debug, Default, PartialEq, Eq, Serialize)]
pub struct SyncOutcome {
    /// Panes left out because `remote.off` hid them after an earlier sync.
    pub hidden: Vec<String>,
    /// Panes whose spec did not validate, as "surface: reason".
    pub rejected: Vec<String>,
}

fn default_kind() -> TargetKind {
    TargetKind::Pane
}

impl Default for TargetKind {
    fn default() -> Self {
        TargetKind::Pane
    }
}

impl EnableSpec {
    /// Reject what the listener could never serve. Returns the clamped TTL.
    pub fn validate(&self) -> Result<u64, String> {
        let id = self.surface_id.trim();
        if id.is_empty() {
            return Err("surface_id is required".into());
        }
        if id.len() > MAX_SURFACE_ID_BYTES {
            return Err("surface_id is too long".into());
        }
        if !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
        {
            return Err("surface_id must be alphanumeric, '-', '_' or '.'".into());
        }
        let has_team = !self
            .team_name
            .as_deref()
            .map(str::trim)
            .unwrap_or("")
            .is_empty();
        if self.kind == TargetKind::Leader && !has_team {
            return Err("kind=leader requires team_name".into());
        }
        if self.kind == TargetKind::Agent {
            let has_agent = !self
                .agent_name
                .as_deref()
                .map(str::trim)
                .unwrap_or("")
                .is_empty();
            if !has_team || !has_agent {
                return Err("kind=agent requires team_name and agent_name".into());
            }
        }
        if let Some(session_id) = self.session_id.as_deref() {
            let session_id = session_id.trim();
            if session_id.is_empty()
                || session_id.len() > 128
                || !session_id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
            {
                return Err("session_id must be alphanumeric, '-' or '_' (max 128)".into());
            }
        }
        if let Some(sock) = self.app_socket.as_deref() {
            if !sock.starts_with('/') {
                return Err("app_socket must be an absolute path".into());
            }
        }
        Ok(self
            .ttl_secs
            .unwrap_or(DEFAULT_TTL_SECS)
            .clamp(MIN_TTL_SECS, MAX_TTL_SECS))
    }
}

/// In-memory registry keyed by surface id.
#[derive(Debug, Default)]
pub struct Registry {
    entries: HashMap<String, Entry>,
    /// Registration order. `created_at` has second resolution, so two
    /// `/rc on` in the same second would otherwise list in id order.
    order: HashMap<String, u64>,
    next_seq: u64,
    /// Synced panes someone turned off with `remote.off`. Without this the
    /// app's next sync would expose them again before it learns of the choice.
    hidden: HashSet<String>,
}

pub type SharedRegistry = Arc<Mutex<Registry>>;

pub fn new_registry() -> SharedRegistry {
    Arc::new(Mutex::new(Registry::default()))
}

impl Registry {
    #[allow(dead_code)] // tests construct it directly; the daemon uses `new_registry`
    pub fn new() -> Self {
        Self::default()
    }

    /// Insert or replace. The caller validates first; an invalid spec here is
    /// a programming error, surfaced as `Err` rather than a panic so the RPC
    /// layer can still answer.
    pub fn upsert(&mut self, spec: EnableSpec, now: u64) -> Result<Entry, String> {
        let previous = self.entries.get(spec.surface_id.trim()).cloned();
        let mut entry = self.insert(spec, now, false)?;
        // `/rc on` runs inside the pane and does not know its workspace.
        if let Some(previous) = previous.filter(|_| entry.workspace_id.is_empty()) {
            entry.workspace_id = previous.workspace_id;
            entry.workspace_title = previous.workspace_title;
            entry.attention = previous.attention;
            entry.origin_surface = previous.origin_surface;
            self.entries.insert(entry.surface_id.clone(), entry.clone());
        }
        self.hidden.remove(&entry.surface_id);
        Ok(entry)
    }

    /// Make the automatic entries of one app exactly `specs`, in that order.
    ///
    /// An entry someone registered by hand keeps its key policy, session and
    /// expiry; only what the page displays about it is refreshed.
    pub fn sync(&mut self, app_socket: &str, specs: Vec<EnableSpec>, now: u64) -> SyncOutcome {
        let listed: HashSet<String> = specs
            .iter()
            .map(|spec| spec.surface_id.trim().to_string())
            .collect();
        self.entries.retain(|id, entry| {
            !entry.auto || entry.app_socket.as_deref() != Some(app_socket) || listed.contains(id)
        });
        self.order.retain(|id, _| self.entries.contains_key(id));
        self.hidden.retain(|id| listed.contains(id));

        let mut outcome = SyncOutcome::default();
        for mut spec in specs {
            let id = spec.surface_id.trim().to_string();
            if self.hidden.contains(&id) {
                outcome.hidden.push(id);
                continue;
            }
            let manual = self
                .entries
                .get_mut(&id)
                .filter(|entry| !entry.auto && !entry.is_expired(now));
            if let Some(entry) = manual {
                entry.title = spec.title.trim().to_string();
                entry.cwd = spec.cwd.trim().to_string();
                entry.workspace_id = spec.workspace_id;
                entry.workspace_title = spec.workspace_title;
                entry.attention = spec.attention;
                entry.origin_surface = spec.origin_surface;
                entry.custom_title = spec.custom_title;
                self.next_seq += 1;
                self.order.insert(id, self.next_seq);
                continue;
            }
            spec.app_socket = Some(app_socket.to_string());
            if let Err(error) = self.insert(spec, now, true) {
                outcome.rejected.push(format!("{id}: {error}"));
            }
        }
        outcome
    }

    fn insert(&mut self, spec: EnableSpec, now: u64, auto: bool) -> Result<Entry, String> {
        let ttl = spec.validate()?;
        let surface_id = spec.surface_id.trim().to_string();
        let entry = Entry {
            surface_id: surface_id.clone(),
            kind: spec.kind,
            chat_capable: spec.chat_capable || spec.kind == TargetKind::Agent,
            remote_pane: spec.remote_pane,
            relay_host: spec.relay_host.trim().to_string(),
            this_host: spec.this_host,
            origin_surface: spec.origin_surface.trim().to_string(),
            custom_title: spec.custom_title,
            team_name: spec
                .team_name
                .map(|t| t.trim().to_string())
                .filter(|t| !t.is_empty()),
            agent_name: spec
                .agent_name
                .map(|a| a.trim().to_string())
                .filter(|a| !a.is_empty()),
            agent_cli: spec.agent_cli.trim().to_string(),
            session_id: spec
                .session_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
            title: spec.title.trim().to_string(),
            cwd: spec.cwd.trim().to_string(),
            app_socket: spec.app_socket,
            keys: spec.keys,
            auto,
            workspace_id: spec.workspace_id,
            workspace_title: spec.workspace_title,
            attention: spec.attention,
            owner: spec
                .owner
                .map(|o| o.trim().to_string())
                .filter(|o| !o.is_empty())
                .unwrap_or_else(|| "local".to_string()),
            created_at: now,
            expires_at: now.saturating_add(ttl),
            leader_request_token: spec
                .leader_request_token
                .map(|t| t.trim().to_string())
                .filter(|t| !t.is_empty()),
        };
        self.next_seq += 1;
        self.order.insert(surface_id.clone(), self.next_seq);
        self.entries.insert(surface_id, entry.clone());
        Ok(entry)
    }

    /// Take a target off because its surface is gone.
    pub fn remove(&mut self, surface_id: &str) -> bool {
        self.order.remove(surface_id.trim());
        self.entries.remove(surface_id.trim()).is_some()
    }

    pub fn unhide(&mut self, surface_ids: &[String]) {
        for id in surface_ids {
            self.hidden.remove(id.trim());
        }
    }

    /// Take a target off because someone asked to (`remote.off`).
    pub fn hide(&mut self, surface_id: &str) -> bool {
        let id = surface_id.trim();
        if self.entries.contains_key(id) {
            self.hidden.insert(id.to_string());
        }
        self.remove(id)
    }

    pub fn get(&self, surface_id: &str) -> Option<&Entry> {
        self.entries.get(surface_id.trim())
    }

    /// Live entry only: an expired one reads as absent so a stale exposure
    /// can never be served, even before the next prune.
    pub fn get_live(&self, surface_id: &str, now: u64) -> Option<&Entry> {
        self.get(surface_id).filter(|e| !e.is_expired(now))
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    #[allow(dead_code)]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Entries in registration order, oldest first. Re-registering moves an
    /// entry to the end.
    pub fn list(&self) -> Vec<Entry> {
        let mut out: Vec<Entry> = self.entries.values().cloned().collect();
        out.sort_by_key(|e| self.order.get(&e.surface_id).copied().unwrap_or(0));
        out
    }

    /// Drop expired entries and entries whose owner is gone (`alive` says
    /// whether the surface can still be reached). Returns the removed ids so
    /// the RPC can report what it dropped.
    pub fn prune<F>(&mut self, now: u64, alive: F) -> Vec<String>
    where
        F: Fn(&Entry) -> bool,
    {
        let dead: Vec<String> = self
            .entries
            .values()
            .filter(|e| e.is_expired(now) || !alive(e))
            .map(|e| e.surface_id.clone())
            .collect();
        for id in &dead {
            self.entries.remove(id);
            self.order.remove(id);
        }
        let mut dead = dead;
        dead.sort();
        dead
    }
}

pub fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// A GUI entry is reachable while its app socket still exists as a socket.
/// Daemon-owned entries (no `app_socket`) are the listener's own concern and
/// count as alive here.
pub fn app_socket_alive(entry: &Entry) -> bool {
    match entry.app_socket.as_deref() {
        None => true,
        Some(path) => std::fs::metadata(path)
            .map(|m| {
                use std::os::unix::fs::FileTypeExt;
                m.file_type().is_socket()
            })
            .unwrap_or(false),
    }
}

/// The listener settings applied while this daemon runs. They replace the
/// environment it started with, which a running process cannot change safely.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListenerSettings {
    pub enabled: bool,
    pub addr: SocketAddr,
    pub auth: &'static str,
    pub allowed_logins: String,
}

static APPLIED_SETTINGS: RwLock<Option<ListenerSettings>> = RwLock::new(None);

pub fn set_applied_settings(settings: ListenerSettings) {
    *APPLIED_SETTINGS.write().unwrap() = Some(settings);
}

fn applied_settings() -> Option<ListenerSettings> {
    APPLIED_SETTINGS.read().unwrap().clone()
}

/// The environment that gives a replacement of this daemon the listener it
/// has now. Empty when the environment it started with still says so.
pub fn applied_environment() -> Vec<(&'static str, String)> {
    let Some(settings) = applied_settings() else {
        return Vec::new();
    };
    vec![
        (
            ENV_LISTENER_ENABLED,
            if settings.enabled { "1" } else { "0" }.to_string(),
        ),
        (ENV_LISTENER_ADDR, settings.addr.to_string()),
        (ENV_AUTH_MODE, settings.auth.to_string()),
        (ENV_ALLOWED_LOGINS, settings.allowed_logins),
    ]
}

/// Whether the listener is meant to be on. `TERM_MESH_MOBILE_ENABLED=1|true`
/// turns it on at start; anything else, including unset, leaves it off:
/// exposure is opt-in.
pub fn listener_enabled() -> bool {
    match applied_settings() {
        Some(settings) => settings.enabled,
        None => std::env::var(ENV_LISTENER_ENABLED)
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false),
    }
}

/// Bind address for the listener. Only loopback is accepted: the tailnet
/// reaches it through Tailscale Serve, never directly.
pub fn listener_addr() -> Result<SocketAddr, String> {
    match applied_settings() {
        Some(settings) => Ok(settings.addr),
        None => listener_addr_from_env(),
    }
}

pub fn listener_addr_from_env() -> Result<SocketAddr, String> {
    let raw = std::env::var(ENV_LISTENER_ADDR)
        .ok()
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| DEFAULT_LISTENER_ADDR.to_string());
    parse_loopback_addr(&raw)
}

pub fn parse_loopback_addr(raw: &str) -> Result<SocketAddr, String> {
    let addr: SocketAddr = raw
        .trim()
        .parse()
        .map_err(|e| format!("{ENV_LISTENER_ADDR}={raw:?} is not host:port: {e}"))?;
    if !addr.ip().is_loopback() {
        return Err(format!(
            "{ENV_LISTENER_ADDR}={raw:?} is not a loopback address; the mobile listener only binds 127.0.0.1/::1 (expose it with `tailscale serve`)"
        ));
    }
    Ok(addr)
}

static LISTENERS_SERVING: AtomicUsize = AtomicUsize::new(0);

/// Whether a mobile listener holds its bound socket now. `listener_enabled`
/// reports only the settings, which stay on when the bind fails.
pub fn listener_serving() -> bool {
    LISTENERS_SERVING.load(Ordering::SeqCst) > 0
}

/// Counts one mobile listener as serving until it is dropped.
pub struct ListenerServing(());

impl ListenerServing {
    pub fn begin() -> Self {
        LISTENERS_SERVING.fetch_add(1, Ordering::SeqCst);
        Self(())
    }
}

impl Drop for ListenerServing {
    fn drop(&mut self) {
        LISTENERS_SERVING.fetch_sub(1, Ordering::SeqCst);
    }
}

/// Where the mobile page for one surface lives on the loopback listener.
/// Phase 2 prefixes the Tailscale Serve hostname on the CLI side.
pub fn target_url(addr: &SocketAddr, surface_id: &str) -> String {
    format!("http://{addr}/t/{surface_id}")
}
