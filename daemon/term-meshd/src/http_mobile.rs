//! Mobile remote-control listener (`docs/mobile-remote-control.md` §4.4–§7).
//!
//! A loopback-only HTTP server, separate from the dashboard in `http.rs`, that
//! exposes registered surfaces (`crate::remote`) to a phone through Tailscale
//! Serve. It owns no state beyond the registry and a short request-id
//! deduplication window; reads and writes are proxied to the app Unix socket
//! that owns each surface.
//!
//! Depends only on `crate::remote`, `crate::app_socket` and its own
//! `mobile_model` submodule so `tests/mobile_http.rs` can include them with
//! `#[path]`.

use axum::{
    body::Body,
    extract::{ConnectInfo, DefaultBodyLimit, Path, Query, State},
    http::{header, HeaderValue, Request, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap, VecDeque};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::net::SocketAddr;
use std::os::unix::fs::MetadataExt;
use std::path::{Path as FsPath, PathBuf};
// term-meshd and tm-agent both include this file and each uses a different part.
#[allow(dead_code)]
#[path = "../../question_store.rs"]
pub(crate) mod question_store;
use std::sync::OnceLock;
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;
use tokio::sync::watch;

use crate::app_socket::{self, RpcFailure};
use crate::remote::{self, Entry, KeysPolicy, SharedRegistry, TargetKind};

#[path = "cli_path.rs"]
pub(crate) mod cli_path;
#[path = "mobile_model.rs"]
mod mobile_model;
use mobile_model::{DriveError, PaneDriver};

pub use crate::remote::{ENV_ALLOWED_LOGINS, ENV_AUTH_MODE};
/// Header Tailscale Serve adds to requests from tailnet users (KB 1312).
/// Absent for tagged devices and Funnel traffic, so absence means "deny".
pub const TAILSCALE_LOGIN_HEADER: &str = "tailscale-user-login";
/// POST body cap. Text for a pane never legitimately approaches this.
pub const MAX_BODY_BYTES: usize = 64 * 1024;
/// How long a pane `request_id` is remembered to swallow client retries.
pub const DEDUPE_WINDOW: Duration = Duration::from_secs(10 * 60);
pub const DEFAULT_SCREEN_LINES: u32 = 200;
pub const MIN_SCREEN_LINES: u32 = 20;
pub const MAX_SCREEN_LINES: u32 = 1000;
const QUESTION_CLEANUP_INTERVAL: Duration = Duration::from_secs(24 * 60 * 60);
static QUESTION_CLEANUP_AT: OnceLock<Mutex<Option<Instant>>> = OnceLock::new();

/// Keys the page may send when the entry's policy is `safe`.
pub const SAFE_KEYS: &[&str] = &[
    "Enter",
    "Escape",
    "Tab",
    "Backspace",
    "Up",
    "Down",
    "Left",
    "Right",
    "y",
    "n",
    "1",
    "2",
    "3",
    "4",
    "5",
    "6",
    "7",
    "8",
    "9",
    "C-c",
];

const PAGE_HTML: &str = include_str!("../../../Resources/mobile/index.html");
const PAGE_JS: &str = include_str!("../../../Resources/mobile/app.js");
const PAGE_CSS: &str = include_str!("../../../Resources/mobile/app.css");

// Called only from tests/mobile_http.rs, which includes this file by path.
#[cfg(test)]
#[allow(dead_code)]
pub(crate) fn embedded_page_js() -> &'static str {
    PAGE_JS
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AuthMode {
    /// Development only: any loopback peer passes. Logged loudly at startup.
    Loopback,
    /// Default: `Tailscale-User-Login` must name an allowed tailnet login.
    Tailscale,
}

impl AuthMode {
    pub fn as_str(self) -> &'static str {
        match self {
            AuthMode::Loopback => "loopback",
            AuthMode::Tailscale => "tailscale",
        }
    }

    /// Unset means `tailscale`; an unknown mode is an error, never a fallback.
    pub fn parse(raw: Option<&str>) -> Result<Self, String> {
        match raw.map(|v| v.trim().to_ascii_lowercase()).as_deref() {
            None | Some("" | "tailscale") => Ok(AuthMode::Tailscale),
            Some("loopback") => Ok(AuthMode::Loopback),
            Some(other) => Err(format!(
                "{ENV_AUTH_MODE}={other:?} is not one of loopback|tailscale"
            )),
        }
    }
}

#[derive(Debug, Clone)]
pub struct MobileConfig {
    pub addr: SocketAddr,
    pub auth: AuthMode,
    /// Lower-cased tailnet logins. Empty means nobody passes in `tailscale` mode.
    pub allowed_logins: BTreeSet<String>,
}

impl MobileConfig {
    /// Read the listener configuration from the environment. Errors are fatal
    /// for the listener (it does not start) and are logged by the caller.
    pub fn from_env() -> Result<Self, String> {
        Ok(Self {
            addr: remote::listener_addr_from_env()?,
            auth: AuthMode::parse(std::env::var(ENV_AUTH_MODE).ok().as_deref())?,
            allowed_logins: parse_logins(std::env::var(ENV_ALLOWED_LOGINS).ok().as_deref()),
        })
    }
}

pub fn parse_logins(raw: Option<&str>) -> BTreeSet<String> {
    raw.unwrap_or("")
        .split(',')
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .collect()
}

/// What the CLI says about its own turn.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnState {
    Working,
    /// Stopped on a question or an approval.
    Waiting,
    Idle,
}

/// The CLI session a pane is running.
#[derive(Default)]
pub struct PaneSession {
    pub cli: String,
    /// None while the CLI is running but has written nothing a transcript
    /// can be read from: a fresh session only appears after its first reply.
    pub session_id: Option<String>,
    /// None when the CLI keeps no such record.
    pub turn: Option<TurnState>,
    /// The title the CLI gave the conversation.
    pub name: Option<String>,
}

/// Finds the session behind a surface whose exposure record carries none.
///
/// A CLI exports its session id only to its own children, so `/rc on` — which
/// the CLI runs as a child — reads it straight from the environment, while the
/// app that owns the pane cannot see it and cannot put it in the record. The
/// app's mobile button therefore registered terminal panes with no session,
/// the page saw `chat_capable: false`, and the Chat/Terminal switch vanished
/// for exactly the panes people run a CLI in by hand.
///
/// Injected rather than imported: this module stays on `crate::remote` and
/// `crate::app_socket` alone so `tests/mobile_http.rs` can `#[path]` the three
/// together, and the trackers behind this reach the rest of the daemon.
pub type SessionResolver = Arc<dyn Fn(&str) -> Option<PaneSession> + Send + Sync>;

/// Answers the `surface.*` calls for a surface this daemon owns itself.
///
/// A pane the app owns is read and typed into through `entry.app_socket`. A
/// peer host's own surface has no app behind it, so those calls have to be
/// served from this daemon's PTY registry instead. Injected rather than
/// imported for the same reason [`SessionResolver`] is: this module stays on
/// `crate::remote` and `crate::app_socket` alone.
///
/// `None` means the method is not one this accessor serves, which the caller
/// turns into `method_not_found` so an optional call (`surface.read_screen_grid`)
/// keeps its documented fallback.
pub type SurfaceAccess = Arc<dyn Fn(&str, &Value) -> Option<Result<Value, String>> + Send + Sync>;

pub struct MobileState {
    /// Read for every request, so a change reaches the connections already open.
    config: RwLock<MobileConfig>,
    pub registry: SharedRegistry,
    /// None in tests and wherever the daemon cannot correlate panes, which
    /// leaves the record's own answer standing.
    session_resolver: Option<SessionResolver>,
    /// None in tests and wherever this daemon owns no surfaces of its own.
    surface_access: Option<SurfaceAccess>,
    /// Request ids are reserved while delivery is in flight and become
    /// deduplicable only after the app acknowledges the write.
    dedupe: Mutex<HashMap<String, (Instant, DedupeState)>>,
    /// Surfaces whose model popup is being driven. Any other write would land
    /// in the popup instead of the composer.
    model_busy: Mutex<BTreeSet<String>>,
}

struct ModelLock<'a> {
    state: &'a MobileState,
    surface_id: String,
}

impl Drop for ModelLock<'_> {
    fn drop(&mut self) {
        self.state
            .model_busy
            .lock()
            .unwrap()
            .remove(&self.surface_id);
    }
}

impl MobileState {
    fn config(&self) -> MobileConfig {
        self.config.read().unwrap().clone()
    }

    pub fn set_config(&self, config: MobileConfig) {
        *self.config.write().unwrap() = config;
    }

    /// Refuses every request, also on connections that outlive the listener.
    fn refuse_everyone(&self) {
        let mut config = self.config.write().unwrap();
        config.auth = AuthMode::Tailscale;
        config.allowed_logins.clear();
    }

    fn lock_model(&self, surface_id: &str) -> Result<ModelLock<'_>, ApiError> {
        if !self
            .model_busy
            .lock()
            .unwrap()
            .insert(surface_id.to_string())
        {
            return Err(model_busy_error());
        }
        Ok(ModelLock {
            state: self,
            surface_id: surface_id.to_string(),
        })
    }

    fn refuse_while_model_busy(&self, surface_id: &str) -> Result<(), ApiError> {
        if self.model_busy.lock().unwrap().contains(surface_id) {
            return Err(model_busy_error());
        }
        Ok(())
    }

    /// The session this entry can show a transcript for, from the record when
    /// the exposing client knew it and from the daemon's own pane correlation
    /// when it did not.
    fn resolved_session(&self, entry: &Entry) -> Option<PaneSession> {
        if let (Some(session_id), false) = (entry.session_id.as_deref(), entry.agent_cli.is_empty())
        {
            return Some(PaneSession {
                cli: entry.agent_cli.clone(),
                session_id: Some(session_id.to_string()),
                ..PaneSession::default()
            });
        }
        self.session_resolver.as_ref()?(&entry.surface_id)
    }

    /// The CLI process behind this entry when it runs on this machine.
    ///
    /// A pane that mirrors this daemon's own surface has the app's panel id,
    /// while its processes are tagged with the surface's id.
    fn running_session(&self, entry: &Entry) -> Option<PaneSession> {
        let id = match (entry.remote_pane, entry.this_host) {
            (true, false) => return None,
            (true, true) if entry.origin_surface.is_empty() => return None,
            (true, true) => &entry.origin_surface,
            (false, _) => &entry.surface_id,
        };
        self.session_resolver.as_ref()?(id)
    }

    /// The title and directory of this daemon's own surface right now.
    ///
    /// The app stops following both while a mirrored pane is off screen, so
    /// what it sent can be hours old.
    fn live_surface(&self, entry: &Entry) -> Option<Value> {
        if !entry.remote_pane || !entry.this_host || entry.origin_surface.is_empty() {
            return None;
        }
        let params = json!({ "surface_id": entry.origin_surface });
        self.surface_access.as_ref()?("surface.describe", &params)?.ok()
    }

    /// Whether the phone should offer Chat beside Terminal.
    ///
    /// Only ever adds: an agent target is a chat by construction, and a record
    /// that already claims the capability keeps it. What changes is the pane
    /// running a hand-started CLI, which can now say so.
    fn chat_capable(&self, entry: &Entry) -> bool {
        entry.chat_capable || self.resolved_session(entry).is_some()
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
enum TextState {
    Submitted,
    Delivered,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DedupeState {
    Pending,
    Accepted(TextState),
    Unconfirmed,
}

enum DedupeAdmission {
    New,
    Accepted(TextState),
    Unconfirmed,
    Pending,
}

pub type SharedState = Arc<MobileState>;

pub fn new_state(
    config: MobileConfig,
    registry: SharedRegistry,
    session_resolver: Option<SessionResolver>,
    surface_access: Option<SurfaceAccess>,
) -> SharedState {
    Arc::new(MobileState {
        config: RwLock::new(config),
        registry,
        session_resolver,
        surface_access,
        dedupe: Mutex::new(HashMap::new()),
        model_busy: Mutex::new(BTreeSet::new()),
    })
}

/// How long a listener that is being turned off may finish its requests.
const STOP_LIMIT: Duration = Duration::from_secs(2);

struct RunningListener {
    addr: SocketAddr,
    stop: watch::Sender<bool>,
    task: tokio::task::JoinHandle<anyhow::Result<()>>,
}

/// Turns the mobile listener on and off and changes its settings while the
/// daemon runs, so none of that has to end the shells the daemon owns.
pub struct ListenerControl {
    state: SharedState,
    shutdown_rx: watch::Receiver<bool>,
    running: tokio::sync::Mutex<Option<RunningListener>>,
}

impl ListenerControl {
    pub fn new(
        registry: SharedRegistry,
        session_resolver: Option<SessionResolver>,
        surface_access: Option<SurfaceAccess>,
        shutdown_rx: watch::Receiver<bool>,
    ) -> Self {
        let nobody = MobileConfig {
            addr: remote::DEFAULT_LISTENER_ADDR
                .parse()
                .expect("the default listener address parses"),
            auth: AuthMode::Tailscale,
            allowed_logins: BTreeSet::new(),
        };
        Self {
            state: new_state(nobody, registry, session_resolver, surface_access),
            shutdown_rx,
            running: tokio::sync::Mutex::new(None),
        }
    }

    /// Serve with `config`, or stop serving for `None`. A failed bind leaves
    /// the listener on but not serving, which is what `remote.status` reports.
    pub async fn apply(&self, config: Option<MobileConfig>) -> Result<(), String> {
        let mut running = self.running.lock().await;
        let shown = config.clone().unwrap_or_else(|| self.state.config());
        remote::set_applied_settings(remote::ListenerSettings {
            enabled: config.is_some(),
            addr: shown.addr,
            auth: shown.auth.as_str(),
            allowed_logins: shown
                .allowed_logins
                .iter()
                .map(String::as_str)
                .collect::<Vec<_>>()
                .join(","),
        });
        if let Some(config) = &config {
            let same_socket = running
                .as_ref()
                .is_some_and(|now| now.addr == config.addr && !now.task.is_finished());
            if same_socket {
                log_access(config);
                self.state.set_config(config.clone());
                return Ok(());
            }
        }
        self.state.refuse_everyone();
        if let Some(old) = running.take() {
            stop_listener(old).await;
        }
        let Some(config) = config else {
            return Ok(());
        };
        let addr = config.addr;
        let listener = TcpListener::bind(addr)
            .await
            .map_err(|e| format!("mobile listener could not bind {addr}: {e}"))?;
        self.state.set_config(config);
        let (stop, mut stop_rx) = watch::channel(false);
        let mut shutdown_rx = self.shutdown_rx.clone();
        let state = self.state.clone();
        let serving = remote::ListenerServing::begin();
        let task = tokio::spawn(async move {
            let _serving = serving;
            serve_until(listener, state, async move {
                tokio::select! {
                    _ = stop_rx.changed() => {}
                    _ = shutdown_rx.changed() => {}
                }
            })
            .await
        });
        *running = Some(RunningListener { addr, stop, task });
        Ok(())
    }

    /// Wait for the listener to end after the daemon's shutdown signal.
    pub async fn join(&self) {
        if let Some(old) = self.running.lock().await.take() {
            let _ = old.task.await;
        }
    }
}

async fn stop_listener(mut old: RunningListener) {
    let _ = old.stop.send(true);
    if tokio::time::timeout(STOP_LIMIT, &mut old.task)
        .await
        .is_err()
    {
        old.task.abort();
        let _ = old.task.await;
    }
}

fn log_access(config: &MobileConfig) {
    let addr = config.addr;
    match config.auth {
        AuthMode::Loopback => tracing::warn!(
            "mobile listener on http://{addr} with {ENV_AUTH_MODE}=loopback: every loopback client passes (development only)"
        ),
        AuthMode::Tailscale => tracing::info!(
            "mobile listener on http://{addr} (auth=tailscale, {} allowed login(s))",
            config.allowed_logins.len()
        ),
    }
    if config.auth == AuthMode::Tailscale && config.allowed_logins.is_empty() {
        tracing::warn!(
            "mobile listener: {ENV_ALLOWED_LOGINS} is empty, every request will be refused"
        );
    }
}

async fn serve_until(
    listener: TcpListener,
    state: SharedState,
    stop: impl std::future::Future<Output = ()> + Send + 'static,
) -> anyhow::Result<()> {
    log_access(&state.config());
    axum::serve(
        listener,
        router(state).into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(async move {
        stop.await;
        tracing::info!("mobile listener shutting down");
    })
    .await?;
    Ok(())
}

/// Serve on an already-bound listener (tests bind `127.0.0.1:0`).
#[cfg(test)]
#[allow(dead_code)]
pub async fn serve_listener(
    listener: TcpListener,
    state: SharedState,
    mut shutdown_rx: watch::Receiver<bool>,
) -> anyhow::Result<()> {
    serve_until(listener, state, async move {
        let _ = shutdown_rx.changed().await;
    })
    .await
}

pub fn router(state: SharedState) -> Router {
    Router::new()
        .route("/", get(page_handler))
        .route("/t/{surface_id}", get(page_handler))
        .route("/app.js", get(js_handler))
        .route("/app.css", get(css_handler))
        .route("/api/health", get(health_handler))
        .route("/api/targets", get(targets_handler))
        .route("/api/targets/{surface_id}/commands", get(commands_handler))
        .route(
            "/api/targets/{surface_id}/models",
            get(models_handler).layer(middleware::from_fn(outlive_connection)),
        )
        .route(
            "/api/targets/{surface_id}/model",
            post(model_handler).layer(middleware::from_fn(outlive_connection)),
        )
        .route(
            "/api/targets/{surface_id}/effort",
            get(effort_handler)
                .post(effort_set_handler)
                .layer(middleware::from_fn(outlive_connection)),
        )
        .route(
            "/api/targets/{surface_id}/prompt",
            post(prompt_answer_handler)
                .layer(middleware::from_fn(outlive_connection))
                .get(prompt_handler),
        )
        .route(
            "/api/targets/{surface_id}/questions",
            get(questions_handler),
        )
        .route(
            "/api/targets/{surface_id}/questions/{question_id}/answer",
            post(question_answer_handler).layer(middleware::from_fn(outlive_connection)),
        )
        .route("/api/targets/{surface_id}/screen", get(screen_handler))
        .route("/api/targets/{surface_id}/requests", get(requests_handler))
        .route(
            "/api/targets/{surface_id}/transcript",
            get(transcript_handler),
        )
        .route(
            "/api/targets/{surface_id}/interrupt",
            post(interrupt_handler),
        )
        .route("/api/targets/{surface_id}/text", post(text_handler))
        .route(
            "/api/targets/{surface_id}/recipient",
            get(mesh_recipient_handler),
        )
        .route(
            "/api/targets/{surface_id}/mesh-send",
            post(mesh_text_handler),
        )
        .route("/api/targets/{surface_id}/key", post(key_handler))
        .fallback(not_found_handler)
        .layer(DefaultBodyLimit::max(MAX_BODY_BYTES))
        .layer(middleware::from_fn_with_state(
            state.clone(),
            auth_middleware,
        ))
        .layer(middleware::from_fn(security_headers))
        .with_state(state)
}

// ── auth ────────────────────────────────────────────────────────────────

/// Who the caller is, as far as the listener can tell. Only used for logs.
#[derive(Clone, Debug)]
struct Caller(String);

async fn auth_middleware(
    State(state): State<SharedState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    mut req: Request<Body>,
    next: Next,
) -> Response {
    if !peer.ip().is_loopback() {
        // Cannot happen with a loopback bind; kept as the invariant's last line.
        return ApiError::forbidden("not_loopback", "only loopback peers are accepted")
            .into_response();
    }
    let config = state.config();
    let caller = match config.auth {
        AuthMode::Loopback => Caller(format!("loopback:{}", peer.ip())),
        AuthMode::Tailscale => {
            let login = req
                .headers()
                .get(TAILSCALE_LOGIN_HEADER)
                .and_then(|v| v.to_str().ok())
                .map(|v| v.trim().to_ascii_lowercase())
                .filter(|v| !v.is_empty());
            match login {
                None => {
                    return ApiError::forbidden(
                        "login_required",
                        "no Tailscale identity on this request; reach the listener through `tailscale serve`",
                    )
                    .into_response()
                }
                Some(login) if config.allowed_logins.contains(&login) => Caller(login),
                Some(_) => {
                    return ApiError::forbidden("login_not_allowed", "this tailnet login is not allowed")
                        .into_response()
                }
            }
        }
    };
    req.extensions_mut().insert(caller);
    next.run(req).await
}

async fn security_headers(req: Request<Body>, next: Next) -> Response {
    let mut res = next.run(req).await;
    let h = res.headers_mut();
    h.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    h.insert(
        header::REFERRER_POLICY,
        HeaderValue::from_static("no-referrer"),
    );
    h.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    h.insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static(
            "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
        ),
    );
    res
}

// ── errors ──────────────────────────────────────────────────────────────

#[derive(Debug)]
pub struct ApiError {
    status: StatusCode,
    code: &'static str,
    message: String,
    rpc_code: Option<String>,
}

impl ApiError {
    /// `code: message`, for an error that leaves this listener's HTTP surface
    /// — a peer link carries no status code of ours.
    pub(crate) fn message_for_peer(&self) -> String {
        format!("{}: {}", self.code, self.message)
    }

    fn new(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            code,
            message: message.into(),
            rpc_code: None,
        }
    }
    fn bad_request(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::BAD_REQUEST, code, message)
    }
    fn forbidden(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::FORBIDDEN, code, message)
    }
    fn not_found(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::NOT_FOUND, code, message)
    }
    fn conflict(code: &'static str, message: impl Into<String>) -> Self {
        Self::new(StatusCode::CONFLICT, code, message)
    }

    /// Map an app-socket failure to the error table in the design doc:
    /// connect failure 503, app-side `not_found` 404, anything else 502.
    fn from_rpc(failure: RpcFailure) -> Self {
        match failure {
            RpcFailure::Unavailable(m) => {
                Self::new(StatusCode::SERVICE_UNAVAILABLE, "app_unavailable", m)
            }
            RpcFailure::Rpc { code, message } if code == "not_found" => {
                Self::not_found("target_gone", message)
            }
            RpcFailure::Rpc { code, message } if code == "request_in_flight" => {
                Self::conflict("request_in_flight", message)
            }
            RpcFailure::Rpc { code, message } => Self {
                status: StatusCode::BAD_GATEWAY,
                code: "app_rpc_failed",
                message: format!("{code}: {message}"),
                rpc_code: Some(code),
            },
            RpcFailure::Transport(m) => Self::new(StatusCode::BAD_GATEWAY, "app_rpc_failed", m),
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        (
            self.status,
            Json(json!({ "error": { "code": self.code, "message": self.message } })),
        )
            .into_response()
    }
}

type ApiResult = Result<Response, ApiError>;

/// A task of its own: a handler is dropped when the phone's connection ends. A
/// send would then never be marked as done or failed, and a terminal menu would
/// stay open for the next message to land in.
async fn detached(
    work: impl std::future::Future<Output = ApiResult> + Send + 'static,
) -> ApiResult {
    tokio::spawn(work).await.unwrap_or_else(|error| {
        Err(ApiError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal_error",
            format!("request ended early: {error}"),
        ))
    })
}

/// For the routes that drive a terminal menu key by key. The pane's model lock
/// belongs to the handler, so a retry is refused until the keys are done.
async fn outlive_connection(req: Request<Body>, next: Next) -> ApiResult {
    detached(async move { Ok(next.run(req).await) }).await
}

// ── static page ─────────────────────────────────────────────────────────

async fn page_handler() -> Response {
    (
        [(header::CONTENT_TYPE, "text/html; charset=utf-8")],
        PAGE_HTML,
    )
        .into_response()
}

async fn js_handler() -> Response {
    (
        [(header::CONTENT_TYPE, "text/javascript; charset=utf-8")],
        PAGE_JS,
    )
        .into_response()
}

async fn css_handler() -> Response {
    (
        [(header::CONTENT_TYPE, "text/css; charset=utf-8")],
        PAGE_CSS,
    )
        .into_response()
}

async fn not_found_handler() -> Response {
    ApiError::not_found("no_such_route", "not found").into_response()
}

// ── API ─────────────────────────────────────────────────────────────────

async fn health_handler(State(state): State<SharedState>) -> Response {
    let config = state.config();
    Json(json!({
        "ok": true,
        "auth_mode": config.auth.as_str(),
        "version": env!("CARGO_PKG_VERSION"),
        "listener": config.addr.to_string(),
        // A tagged Debug app runs beside the installed one with an identical
        // page; the tag is how a viewer tells which app they reached.
        "tag": std::env::var("TERMMESH_TAG").ok().filter(|tag| !tag.is_empty()),
    }))
    .into_response()
}

/// The title without the frame a CLI animates in front of it, as the app
/// strips it (`Workspace.mobileTitle`).
fn without_title_spinner(title: &str) -> &str {
    title.trim_start_matches(|c: char| {
        c.is_whitespace()
            || matches!(c, '\u{2800}'..='\u{28FF}' | '\u{25D0}'..='\u{25D3}' | '\u{2733}')
    })
}

/// One target as the page sees it.
///
/// `chat_capable` and `agent_cli` are answered by `state`, not read straight
/// off the record: a pane the app exposed carries neither, because the CLI
/// running in it hands its session id only to its own children. The page hides
/// the whole Chat/Terminal switch on a false here, so leaving the record to
/// answer alone is what made that switch disappear.
fn target_json(state: &MobileState, entry: &Entry) -> Value {
    // Resolving can read session files, so it runs only for what the record
    // does not answer. The page asks for this list every two seconds.
    let session = if entry.chat_capable && !entry.agent_cli.is_empty() {
        None
    } else {
        state.resolved_session(entry)
    };
    let cli = if entry.agent_cli.is_empty() {
        session.as_ref().map(|s| s.cli.clone()).unwrap_or_default()
    } else {
        entry.agent_cli.clone()
    };
    let chat_capable = entry.chat_capable || session.is_some();
    // The lookup above asked the same resolver unless the record answered it.
    let running = match session {
        Some(session) if !entry.remote_pane && entry.session_id.is_none() => Some(session),
        _ => state.running_session(entry),
    };
    let live = state.live_surface(entry);
    let live = |key: &str| live.as_ref()?.get(key)?.as_str().map(str::to_string);
    let cwd = live("cwd").unwrap_or_else(|| entry.cwd.clone());
    let title = live("title")
        .filter(|_| !entry.custom_title)
        .map(|title| without_title_spinner(&title).to_string())
        .unwrap_or_else(|| entry.title.clone());
    let activity = running.as_ref().and_then(|s| session_activity(s, &cwd));
    let project = crate::project_root::project_root_for(&cwd);
    let project = FsPath::new(&project)
        .file_name()
        .map(|name| name.to_string_lossy())
        .unwrap_or_default();
    json!({
        "surface_id": entry.surface_id,
        "kind": entry.kind,
        "chat_capable": chat_capable,
        "team_name": entry.team_name,
        "agent_name": entry.agent_name,
        "agent_cli": cli,
        "title": title,
        "cwd": cwd,
        "project": project,
        "source": if entry.app_socket.is_some() { "gui" } else { "headless" },
        "remote_pane": entry.remote_pane,
        "relay_host": entry.relay_host,
        "this_host": entry.this_host,
        "keys": entry.keys,
        "auto": entry.auto,
        "workspace_id": entry.workspace_id,
        "workspace_title": entry.workspace_title,
        "attention": entry.attention,
        "custom_title": entry.custom_title,
        "session_name": running.and_then(|s| s.name),
        "activity": activity,
        "owner": entry.owner,
        "created_at": entry.created_at,
        "expires_at": entry.expires_at,
    })
}

#[derive(Debug, Clone, Serialize)]
pub(crate) struct MobileCommand {
    pub name: String,
    pub invocation: String,
    pub kind: &'static str,
    pub description: String,
    pub source: &'static str,
    pub argument_hint: String,
    pub selectable: bool,
    pub reason: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub action: Option<&'static str>,
}

const COMMAND_SCAN_LIMIT: usize = 4096;
const COMMAND_METADATA_BYTES: u64 = 16 * 1024;

fn command_metadata(path: &FsPath) -> std::io::Result<HashMap<String, String>> {
    let mut bytes = Vec::new();
    File::open(path)?
        .take(COMMAND_METADATA_BYTES)
        .read_to_end(&mut bytes)?;
    // The cap can split a multi-byte character in a longer file, which used
    // to fail the whole scan root and drop every command after it. Only a
    // character cut at the end is dropped; bytes that are not UTF-8 anywhere
    // else still fail, so a broken file stays visible as a warning.
    let text = match std::str::from_utf8(&bytes) {
        Ok(text) => text,
        Err(error) if error.error_len().is_none() => {
            std::str::from_utf8(&bytes[..error.valid_up_to()]).unwrap_or_default()
        }
        Err(error) => return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, error)),
    };
    let mut values = HashMap::new();
    let mut lines = text.lines();
    if lines.next().map(str::trim) != Some("---") {
        return Ok(values);
    }
    let mut multiline: Option<String> = None;
    for line in lines {
        if line.trim() == "---" {
            break;
        }
        if line.starts_with(' ') || line.starts_with('\t') {
            if let Some(key) = &multiline {
                let value = values.entry(key.clone()).or_insert_with(String::new);
                if !value.is_empty() {
                    value.push(' ');
                }
                value.push_str(line.trim());
            }
            continue;
        }
        multiline = None;
        let Some((key, value)) = line.split_once(':') else {
            continue;
        };
        if !matches!(
            key,
            "name" | "description" | "argument-hint" | "user-invocable"
        ) {
            continue;
        }
        let value = value.trim();
        if matches!(value, ">" | "|" | ">-" | "|-") {
            multiline = Some(key.to_string());
            values.insert(key.to_string(), String::new());
        } else {
            let value = if value.starts_with('"') {
                serde_json::from_str::<String>(value).map_err(std::io::Error::other)?
            } else if value.len() >= 2 && value.starts_with('\'') && value.ends_with('\'') {
                value[1..value.len() - 1].replace("''", "'")
            } else {
                value.to_string()
            };
            values.insert(key.to_string(), value);
        }
    }
    for (key, value) in &mut values {
        let limit = if key == "description" { 600 } else { 160 };
        *value = value.chars().take(limit).collect();
    }
    Ok(values)
}

fn command_name_valid(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 160
        && name
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_' | b':' | b'.'))
}

fn scan_mobile_commands(
    root: &FsPath,
    cli: &str,
    kind: &'static str,
    source: &'static str,
    namespace: &str,
    budget: &mut usize,
    items: &mut HashMap<String, MobileCommand>,
) -> std::io::Result<()> {
    let mut stack = vec![(root.to_path_buf(), namespace.to_string(), 0usize)];
    let mut visited = BTreeSet::new();
    while let Some((dir, prefix, depth)) = stack.pop() {
        if *budget == 0 {
            return Err(std::io::Error::other("command scan limit reached"));
        }
        *budget -= 1;
        let canonical = match fs::canonicalize(&dir) {
            Ok(path) => path,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        };
        if !visited.insert(canonical) {
            continue;
        }
        let skill = dir.join("SKILL.md");
        if kind == "skill" && skill.is_file() {
            let meta = command_metadata(&skill)?;
            if meta.get("user-invocable").is_some_and(|v| v == "false") {
                continue;
            }
            let fallback = dir.file_name().and_then(|n| n.to_str()).unwrap_or("");
            let name = meta.get("name").map(String::as_str).unwrap_or(fallback);
            let name = if prefix.is_empty() || name.starts_with(&format!("{prefix}:")) {
                name.to_string()
            } else {
                format!("{prefix}:{name}")
            };
            if command_name_valid(&name) {
                let invocation = format!("{}{name}", if cli == "codex" { '$' } else { '/' });
                items.entry(invocation.clone()).or_insert(MobileCommand {
                    name,
                    invocation,
                    kind,
                    source,
                    description: meta.get("description").cloned().unwrap_or_default(),
                    argument_hint: meta.get("argument-hint").cloned().unwrap_or_default(),
                    selectable: true,
                    action: None,
                    reason: String::new(),
                });
            }
            continue;
        }
        let mut entries = fs::read_dir(&dir)?
            .take(*budget + 1)
            .collect::<Result<Vec<_>, _>>()?;
        if entries.len() > *budget {
            return Err(std::io::Error::other("command scan limit reached"));
        }
        entries.sort_by_key(|e| e.file_name());
        for entry in entries.into_iter().rev() {
            if *budget == 0 {
                return Err(std::io::Error::other("command scan limit reached"));
            }
            *budget -= 1;
            let path = entry.path();
            let filename = entry.file_name().to_string_lossy().into_owned();
            if filename.starts_with('.') && filename != ".system" {
                continue;
            }
            if path.is_dir() && depth < 5 {
                let next = if kind == "command" {
                    if prefix.is_empty() {
                        filename
                    } else {
                        format!("{prefix}:{filename}")
                    }
                } else {
                    prefix.clone()
                };
                stack.push((path, next, depth + 1));
            } else if kind == "command" && path.extension().is_some_and(|ext| ext == "md") {
                let stem = path.file_stem().and_then(|v| v.to_str()).unwrap_or("");
                let name = if prefix.is_empty() {
                    stem.to_string()
                } else {
                    format!("{prefix}:{stem}")
                };
                if !command_name_valid(&name) {
                    continue;
                }
                let meta = command_metadata(&path)?;
                let invocation = format!("/{name}");
                items.entry(invocation.clone()).or_insert(MobileCommand {
                    name,
                    invocation,
                    kind,
                    source,
                    description: meta.get("description").cloned().unwrap_or_default(),
                    argument_hint: meta.get("argument-hint").cloned().unwrap_or_default(),
                    selectable: true,
                    action: None,
                    reason: String::new(),
                });
            }
        }
    }
    Ok(())
}

/// What the page does with a built-in command instead of typing it: open a
/// picker the daemon drives, or send it and switch to the terminal, because
/// the command answers with a menu or screen output Chat never sees (Codex
/// logs no slash-command output at all).
fn builtin_action(cli: &str, invocation: &str) -> Option<&'static str> {
    match (cli, invocation) {
        (_, "/model") => Some("pick_model"),
        ("claude", "/effort") => Some("pick_effort"),
        (
            "claude",
            "/permissions" | "/mcp" | "/resume" | "/config" | "/plugin" | "/rewind" | "/status"
            | "/help" | "/skills",
        ) => Some("terminal"),
        ("codex", "/compact" | "/init") => None,
        ("codex", _) => Some("terminal"),
        _ => None,
    }
}

pub(crate) fn mobile_command_catalog(
    cli: &str,
    cwd: &FsPath,
    home: &FsPath,
    native: bool,
) -> Result<(Vec<MobileCommand>, Option<String>), ApiError> {
    let mut items = HashMap::new();
    let mut budget = COMMAND_SCAN_LIMIT;
    let mut incomplete = false;
    let mut roots = Vec::new();
    if !matches!(cli, "claude" | "codex") {
        return Err(ApiError::conflict(
            "commands_unavailable",
            "this CLI has no command catalog",
        ));
    }
    if cli == "claude" {
        if cwd.is_absolute() {
            for ancestor in cwd.ancestors() {
                roots.push((ancestor.join(".claude/skills"), "skill", "project"));
                roots.push((ancestor.join(".claude/commands"), "command", "project"));
                if ancestor.join(".git").exists() || ancestor == home {
                    break;
                }
            }
        }
        roots.push((home.join(".claude/skills"), "skill", "user"));
        roots.push((home.join(".claude/commands"), "command", "user"));
    }
    for (root, kind, source) in roots {
        if scan_mobile_commands(&root, cli, kind, source, "", &mut budget, &mut items).is_err() {
            incomplete = true;
        }
    }
    let common = [
        ("/model", "Choose a model"),
        ("/compact", "Summarize the conversation to free context"),
        ("/review", "Review code changes"),
        ("/skills", "List skills"),
        ("/permissions", "Set run permissions"),
        ("/mcp", "Show MCP connections"),
        ("/init", "Create project instructions"),
        ("/plan", "Use plan mode"),
        ("/resume", "Resume an earlier conversation"),
    ];
    let extra: &[(&str, &str)] = if cli == "claude" {
        &[
            ("/help", "Show available commands"),
            ("/cost", "Show token usage and cost"),
            ("/clear", "Clear the conversation"),
            ("/context", "Show context usage"),
            ("/effort", "Choose reasoning effort"),
            ("/plugin", "Manage plugins"),
            ("/status", "Show current status"),
            ("/config", "Show settings"),
            ("/rewind", "Rewind to an earlier point"),
        ]
    } else {
        &[
            ("/status", "Show session status and usage"),
            ("/new", "Start a new conversation"),
            ("/diff", "Show file changes"),
            ("/fork", "Fork the current conversation"),
            ("/mention", "Add a file to the context"),
            ("/apps", "Show app connections"),
        ]
    };
    for (invocation, description) in common.iter().chain(extra.iter()) {
        items
            .entry(invocation.to_string())
            .or_insert(MobileCommand {
                name: invocation.trim_start_matches('/').to_string(),
                invocation: invocation.to_string(),
                kind: "command",
                source: "builtin",
                description: description.to_string(),
                argument_hint: String::new(),
                selectable: !native,
                action: if native {
                    None
                } else {
                    builtin_action(cli, invocation)
                },
                reason: if native {
                    "Use this command in the terminal CLI.".to_string()
                } else {
                    String::new()
                },
            });
    }
    let mut items: Vec<_> = items.into_values().collect();
    items.sort_by(|a, b| a.invocation.cmp(&b.invocation));
    Ok((
        items,
        incomplete.then(|| {
            "Some commands and skills could not be read. Reopen the list to retry.".to_string()
        }),
    ))
}

async fn commands_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
) -> ApiResult {
    let entry = live_entry(&state, &surface_id).await?;
    if !state.chat_capable(&entry) {
        return Err(ApiError::conflict(
            "commands_unavailable",
            "this pane has no supported CLI session",
        ));
    }
    let mut cli = state
        .resolved_session(&entry)
        .map(|s| s.cli)
        .unwrap_or_else(|| entry.agent_cli.clone());
    let mut cwd = PathBuf::from(&entry.cwd);
    if entry.kind == TargetKind::Agent {
        let roster = app_call(
            &state,
            &entry,
            "team.status",
            json!({"team_name":entry.team_name}),
        )
        .await?;
        let agent = roster
            .get("agents")
            .and_then(Value::as_array)
            .and_then(|agents| {
                agents.iter().find(|agent| {
                    agent.get("name").and_then(Value::as_str) == entry.agent_name.as_deref()
                })
            })
            .ok_or_else(|| {
                ApiError::conflict(
                    "commands_unavailable",
                    "agent command environment is unavailable",
                )
            })?;
        if agent.get("host").is_some_and(|host| !host.is_null()) {
            return Err(ApiError::conflict(
                "remote_commands_unavailable",
                "Commands and skills of a remote agent cannot be listed yet.",
            ));
        }
        if let Some(value) = agent.get("working_directory").and_then(Value::as_str) {
            cwd = PathBuf::from(value);
        }
        if let Some(value) = agent.get("cli").and_then(Value::as_str) {
            cli = value.to_string();
        }
    }
    let home = home_dir()?;
    let native = entry.kind != TargetKind::Pane;
    let catalog_cli = cli.clone();
    let catalog_cwd = cwd.clone();
    let (mut items, mut warning) = tokio::task::spawn_blocking(move || {
        mobile_command_catalog(&catalog_cli, &catalog_cwd, &home, native)
    })
    .await
    .map_err(|_| ApiError::conflict("commands_unavailable", "command catalog failed"))??;
    if cli == "codex" {
        let result = codex_mobile_skills(&cwd).await?;
        let (skills, skill_warning) = mobile_codex_skill_items(&result)?;
        items.retain(|item| item.kind != "skill");
        items.extend(skills);
        warning = skill_warning;
    } else {
        let output = tokio::time::timeout(
            Duration::from_secs(8),
            tokio::process::Command::new("claude")
                .env("PATH", spawn_path())
                .args(["plugin", "list", "--json"])
                .current_dir(&cwd)
                .kill_on_drop(true)
                .output(),
        )
        .await;
        match output {
            Ok(Ok(output)) if output.status.success() && output.stdout.len() <= 1024 * 1024 => {
                if let Ok(plugins) = serde_json::from_slice::<Value>(&output.stdout) {
                    let (plugins, plugin_warning) =
                        tokio::task::spawn_blocking(move || mobile_claude_plugin_items(&plugins))
                            .await
                            .map_err(|_| {
                                ApiError::conflict("commands_unavailable", "plugin catalog failed")
                            })?;
                    items.extend(plugins);
                    if plugin_warning.is_some() {
                        warning = plugin_warning;
                    }
                } else {
                    warning = Some(
                        "The plugin list could not be read. Reopen the list to retry.".to_string(),
                    );
                }
            }
            _ => {
                warning = Some(
                    "The plugin list could not be loaded. Reopen the list to retry.".to_string(),
                )
            }
        }
    }
    items.sort_by(|a, b| a.invocation.cmp(&b.invocation));
    items.dedup_by(|a, b| a.invocation == b.invocation);
    Ok(Json(json!({"surface_id":surface_id,"items":items,"warning":warning})).into_response())
}

/// An app-launched daemon inherits a PATH without the user's bin dirs, so a
/// bare `claude`/`codex` reached only the bundled wrapper, which then could not
/// find the real CLI either: the catalog always warned that plugins failed.
fn spawn_path() -> String {
    cli_path::compose_agent_path("", &std::env::var("PATH").unwrap_or_default())
}

// ── model picker ────────────────────────────────────────────────────────

const MODEL_SCREEN_LINES: u32 = 80;

fn model_busy_error() -> ApiError {
    ApiError::conflict(
        "model_change_in_flight",
        "The model is being changed. Try again in a moment.",
    )
}

fn drive_error(error: DriveError) -> ApiError {
    ApiError::conflict(error.code(), error.message())
}

struct AppDriver<'a> {
    state: &'a MobileState,
    entry: &'a Entry,
    /// The app error behind the last `DriveError::Io`, kept so a dead app
    /// still answers 503 `app_unavailable` instead of a generic conflict.
    failure: Mutex<Option<ApiError>>,
}

impl<'a> AppDriver<'a> {
    fn new(state: &'a MobileState, entry: &'a Entry) -> Self {
        Self {
            state,
            entry,
            failure: Mutex::new(None),
        }
    }

    async fn call(&self, method: &str, params: Value) -> Result<Value, DriveError> {
        match app_call(self.state, self.entry, method, params).await {
            Ok(value) => Ok(value),
            Err(error) => {
                let message = error.message.clone();
                *self.failure.lock().unwrap() = Some(error);
                Err(DriveError::Io(message))
            }
        }
    }

    fn api_error(&self, error: DriveError) -> ApiError {
        match (&error, self.failure.lock().unwrap().take()) {
            (DriveError::Io(_), Some(failure)) => failure,
            _ => drive_error(error),
        }
    }
}

impl PaneDriver for AppDriver<'_> {
    async fn read_screen(&self) -> Result<String, DriveError> {
        let result = self
            .call(
                "surface.read_text",
                json!({ "surface_id": self.entry.surface_id, "lines": MODEL_SCREEN_LINES, "scrollback": true }),
            )
            .await?;
        Ok(result
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string())
    }

    async fn send_key(&self, key: &'static str) -> Result<(), DriveError> {
        self.call(
            "surface.send_key",
            json!({ "surface_id": self.entry.surface_id, "key": key }),
        )
        .await
        .map(drop)
    }

    async fn send_text(&self, text: &str) -> Result<(), DriveError> {
        self.call(
            "surface.send_text",
            json!({ "surface_id": self.entry.surface_id, "text": text }),
        )
        .await
        .map(drop)
    }

    async fn send_turn(&self, text: &str) -> Result<(), DriveError> {
        self.call(
            "surface.send_turn",
            json!({ "surface_id": self.entry.surface_id, "text": text }),
        )
        .await
        .map(drop)
    }

    async fn pause(&self, duration: Duration) {
        tokio::time::sleep(duration).await;
    }
}

/// A terminal pane running Claude or Codex, with its session filled in the
/// same way `transcript_handler` does. Native agent panes take turns, not
/// keys, so their popup cannot be driven.
async fn model_target(state: &MobileState, surface_id: &str) -> Result<Entry, ApiError> {
    cli_pane(state, surface_id, "model_unavailable").await
}

async fn cli_pane(
    state: &MobileState,
    surface_id: &str,
    unavailable: &'static str,
) -> Result<Entry, ApiError> {
    let mut entry = live_entry(state, surface_id).await?;
    if entry.kind != TargetKind::Pane {
        return Err(ApiError::conflict(
            unavailable,
            "Supported only in terminal panes.",
        ));
    }
    if entry.keys == KeysPolicy::None {
        return Err(ApiError::forbidden(
            "keys_disabled",
            "terminal input is disabled with keys=none",
        ));
    }
    if entry.session_id.is_none() || entry.agent_cli.is_empty() {
        if let Some(session) = state.resolved_session(&entry) {
            entry.session_id = session.session_id.or(entry.session_id.take());
            entry.agent_cli = session.cli;
        }
    }
    if !matches!(entry.agent_cli.as_str(), "claude" | "codex") {
        return Err(ApiError::conflict(
            unavailable,
            "this pane has no Claude or Codex session",
        ));
    }
    Ok(entry)
}

async fn claude_pane(state: &MobileState, surface_id: &str) -> Result<Entry, ApiError> {
    let entry = cli_pane(state, surface_id, "effort_unavailable").await?;
    if entry.agent_cli != "claude" {
        return Err(ApiError::conflict(
            "effort_unavailable",
            "Codex sets reasoning effort in its model picker",
        ));
    }
    Ok(entry)
}

async fn effort_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
) -> ApiResult {
    let entry = claude_pane(&state, &surface_id).await?;
    let _lock = state.lock_model(&entry.surface_id)?;
    let driver = AppDriver::new(&state, &entry);
    let slider = mobile_model::read_effort(&driver)
        .await
        .map_err(|error| driver.api_error(error))?;
    Ok(Json(json!({
        "surface_id": entry.surface_id,
        "levels": slider.levels,
        "current": slider.current,
    }))
    .into_response())
}

#[derive(Deserialize)]
struct EffortBody {
    level: String,
    #[serde(default)]
    save_default: bool,
}

async fn effort_set_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
    axum::Extension(caller): axum::Extension<Caller>,
    Json(body): Json<EffortBody>,
) -> ApiResult {
    let entry = claude_pane(&state, &surface_id).await?;
    let _lock = state.lock_model(&entry.surface_id)?;
    tracing::info!(
        "mobile: effort {} by {} to {}",
        body.level,
        caller.0,
        entry.surface_id
    );
    let driver = AppDriver::new(&state, &entry);
    let change = mobile_model::set_effort(&driver, body.level.trim(), body.save_default)
        .await
        .map_err(|error| driver.api_error(error))?;
    Ok(Json(json!({
        "surface_id": entry.surface_id,
        "message": change.message,
        "session_only": change.session_only,
    }))
    .into_response())
}

fn prompt_tui(entry: &Entry) -> &'static mobile_model::PromptTui {
    if entry.agent_cli == "codex" {
        &mobile_model::CODEX_PROMPT
    } else {
        &mobile_model::CLAUDE_PROMPT
    }
}

/// The approval question a terminal CLI is waiting on, if any. Chat cannot
/// show it: it lives only on the terminal screen.
async fn prompt_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
) -> ApiResult {
    let entry = cli_pane(&state, &surface_id, "prompt_unavailable").await?;
    let driver = AppDriver::new(&state, &entry);
    let screen = driver
        .read_screen()
        .await
        .map_err(|error| driver.api_error(error))?;
    let tui = prompt_tui(&entry);
    let prompt = mobile_model::approval_prompt(tui, &screen);
    let preview = if prompt.is_some() {
        Vec::new()
    } else {
        mobile_model::screen_preview(tui, &screen)
    };
    Ok(
        Json(json!({ "surface_id": entry.surface_id, "prompt": prompt, "preview": preview }))
            .into_response(),
    )
}

#[derive(Deserialize)]
struct PromptAnswer {
    fingerprint: String,
    index: usize,
}

async fn prompt_answer_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
    axum::Extension(caller): axum::Extension<Caller>,
    Json(body): Json<PromptAnswer>,
) -> ApiResult {
    let entry = cli_pane(&state, &surface_id, "prompt_unavailable").await?;
    let _lock = state.lock_model(&entry.surface_id)?;
    tracing::info!(
        "mobile: prompt option {} by {} to {}",
        body.index,
        caller.0,
        entry.surface_id
    );
    let driver = AppDriver::new(&state, &entry);
    mobile_model::answer_prompt(&driver, prompt_tui(&entry), &body.fingerprint, body.index)
        .await
        .map_err(|error| driver.api_error(error))?;
    Ok(Json(json!({ "surface_id": entry.surface_id, "answered": body.index })).into_response())
}

#[derive(Clone, Deserialize, Serialize)]
struct QuestionOption {
    label: String,
    #[serde(default)]
    description: String,
}

#[derive(Clone, Deserialize, Serialize)]
struct QuestionItem {
    #[serde(default)]
    header: String,
    question: String,
    #[serde(default, rename = "multiSelect")]
    multi_select: bool,
    options: Vec<QuestionOption>,
}

#[derive(Clone, Deserialize, Serialize)]
struct StoredQuestion {
    id: String,
    fingerprint: String,
    surface_id: String,
    state: String,
    questions: Vec<QuestionItem>,
}

#[derive(Deserialize)]
struct QuestionAnswer {
    fingerprint: String,
    answers: Vec<QuestionAnswerItem>,
}

#[derive(Clone, Deserialize)]
struct QuestionAnswerItem {
    question_index: usize,
    selected: Vec<usize>,
    #[serde(default)]
    other: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct AskOption {
    index: usize,
    label: String,
    checked: bool,
    has_checkbox: bool,
    focused: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum AskScreen {
    Question {
        tabs: Vec<String>,
        question: String,
        options: Vec<AskOption>,
        multi: bool,
        submit_focused: bool,
    },
    Review {
        tabs: Vec<String>,
    },
}

fn ask_tabs(line: &str) -> Vec<String> {
    line.split(['☐', '☒'])
        .skip(1)
        .map(|part| {
            part.split('✔')
                .next()
                .unwrap_or(part)
                .trim()
                .trim_matches(['←', '→', ' '])
                .to_string()
        })
        .filter(|tab| !tab.is_empty())
        .collect()
}

fn ask_option(line: &str) -> Option<AskOption> {
    let focused = line.starts_with("❯ ");
    let rest = if focused {
        line.strip_prefix("❯ ")?
    } else {
        line.strip_prefix("  ")?
    };
    let (number, tail) = rest.split_once(". ")?;
    let index = number.parse().ok()?;
    let (checked, has_checkbox, label) = if let Some(rest) = tail.strip_prefix("[✔] ") {
        (true, true, rest)
    } else if let Some(rest) = tail.strip_prefix("[ ] ") {
        (false, true, rest)
    } else {
        (false, false, tail)
    };
    (!label.trim().is_empty()).then(|| AskOption {
        index,
        label: label.trim().to_string(),
        checked,
        has_checkbox,
        focused,
    })
}

fn is_rule(line: &str) -> bool {
    let trimmed = line.trim();
    !trimmed.is_empty() && trimmed.chars().all(|character| character == '─')
}

fn ask_screen(screen: &str) -> Option<AskScreen> {
    let lines: Vec<&str> = screen.lines().map(str::trim_end).collect();
    let footer = lines.iter().rposition(|line| {
        line.trim_start().starts_with("Enter to select") && line.contains("Esc to cancel")
    });
    let review = lines
        .iter()
        .rposition(|line| line.trim() == "Review your answers");
    let end = footer.or(review)?;
    let header = (0..end).rev().find(|index| {
        let line = lines[*index];
        (line.contains('☐') || line.contains('☒')) && !line.contains('─')
    })?;
    if header == 0
        || !lines[..header]
            .iter()
            .rev()
            .take(3)
            .any(|line| is_rule(line))
    {
        return None;
    }
    let tabs = ask_tabs(lines[header]);
    if tabs.is_empty() {
        return None;
    }
    if let Some(review) = review {
        if review > header
            && lines[review + 1..]
                .iter()
                .any(|line| line.trim() == "❯ 1. Submit answers")
        {
            return Some(AskScreen::Review { tabs });
        }
        return None;
    }
    let footer = footer?;
    let mut first = header + 1;
    while first < footer && lines[first].trim().is_empty() {
        first += 1;
    }
    let question_end = (first + 1..footer)
        .find(|index| ask_option(lines[*index]).is_some())
        .unwrap_or(footer);
    let question = lines[first..question_end]
        .iter()
        .map(|line| line.trim())
        .filter(|line| !line.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    if question.is_empty() {
        return None;
    }
    let block_end = (first + 1..footer)
        .find(|index| is_rule(lines[*index]))
        .unwrap_or(footer);
    let mut options = Vec::new();
    let mut submit_focused = false;
    for line in &lines[question_end..block_end] {
        if let Some(option) = ask_option(line) {
            options.push(option);
        } else if line.starts_with("  ") && !line.starts_with("     ") {
            if let Some(option) = options.last_mut() {
                let continuation = line.trim();
                if !continuation.is_empty() {
                    option.label.push(' ');
                    option.label.push_str(continuation);
                }
            }
        }
        if line.trim() == "❯    Submit" {
            submit_focused = true;
        }
    }
    let multi = options.iter().any(|option| option.has_checkbox);
    let cursor_count =
        options.iter().filter(|option| option.focused).count() + usize::from(submit_focused);
    (options.len() >= 2 && cursor_count == 1).then(|| AskScreen::Question {
        tabs,
        question,
        options,
        multi,
        submit_focused,
    })
}

fn ask_matches(record: &StoredQuestion, index: usize, parsed: &AskScreen) -> bool {
    let AskScreen::Question {
        tabs,
        question,
        options,
        multi,
        ..
    } = parsed
    else {
        return false;
    };
    let Some(stored) = record.questions.get(index) else {
        return false;
    };
    let labels: Vec<_> = options
        .iter()
        .take(stored.options.len())
        .map(|option| option.label.as_str())
        .collect();
    let headers = record.questions.iter().map(|item| item.header.as_str());
    question == &stored.question
        && options.len() == stored.options.len() + 1
        && labels
            == stored
                .options
                .iter()
                .map(|option| option.label.as_str())
                .collect::<Vec<_>>()
        && *multi == stored.multi_select
        && if record.questions.len() == 1 {
            tabs.as_slice() == [stored.header.as_str()]
        } else {
            tabs.iter().map(String::as_str).eq(headers)
        }
}

fn question_root(surface: &str) -> Result<PathBuf, String> {
    let socket = std::env::var("TERMMESH_DAEMON_UNIX_PATH")
        .or_else(|_| std::env::var("TERMMESH_SOCKET"))
        .unwrap_or_else(|_| "/tmp/term-meshd.sock".into());
    question_store::root_for_socket(&socket).map(|root| root.join(surface))
}
fn pending_question(surface: &str, wanted: Option<&str>) -> Option<(PathBuf, StoredQuestion)> {
    let root = question_root(surface).ok()?;
    if !root.exists() {
        return None;
    }
    let store = root.parent()?;
    let cleanup_at = QUESTION_CLEANUP_AT.get_or_init(|| Mutex::new(None));
    let mut cleanup_at = cleanup_at.lock().ok()?;
    if cleanup_at.is_none_or(|last| last.elapsed() >= QUESTION_CLEANUP_INTERVAL) {
        let _ = question_store::cleanup(store, |path| {
            fs::read(path)
                .ok()
                .and_then(|raw| serde_json::from_slice::<StoredQuestion>(&raw).ok())
                .is_some_and(|record| record.state != "pending")
        });
        *cleanup_at = Some(Instant::now());
    }
    drop(cleanup_at);
    for session in fs::read_dir(root).ok()?.flatten() {
        let Ok(files) = fs::read_dir(session.path()) else {
            continue;
        };
        for file in files.flatten() {
            let path = file.path();
            if path.extension().is_some_and(|extension| extension == "tmp") {
                continue;
            }
            let Ok(raw) = fs::read(&path) else { continue };
            let Ok(record) = serde_json::from_slice::<StoredQuestion>(&raw) else {
                continue;
            };
            if record.state == "pending" && wanted.is_none_or(|id| id == record.id) {
                return Some((path, record));
            }
        }
    }
    None
}
async fn questions_handler(
    State(state): State<SharedState>,
    Path(surface): Path<String>,
) -> ApiResult {
    let entry = cli_pane(&state, &surface, "questions_unavailable").await?;
    if entry.app_socket.is_none() {
        return Err(ApiError::conflict(
            "questions_unavailable",
            "relay targets are not supported yet",
        ));
    }
    Ok(Json(json!({
        "surface_id": entry.surface_id,
        "question": pending_question(&entry.surface_id, None).map(|(_, question)| question),
    }))
    .into_response())
}

async fn question_answer_handler(
    State(state): State<SharedState>,
    Path((surface, question_id)): Path<(String, String)>,
    axum::Extension(caller): axum::Extension<Caller>,
    Json(body): Json<QuestionAnswer>,
) -> ApiResult {
    let entry = cli_pane(&state, &surface, "questions_unavailable").await?;
    if entry.app_socket.is_none() {
        return Err(ApiError::conflict(
            "questions_unavailable",
            "relay targets are not supported yet",
        ));
    }
    let _lock = state.lock_model(&entry.surface_id)?;
    let Some((path, record)) = pending_question(&entry.surface_id, Some(&question_id)) else {
        return Err(ApiError::conflict(
            "prompt_gone",
            "The question is no longer waiting for an answer.",
        ));
    };
    if body.fingerprint != record.fingerprint || body.answers.len() != record.questions.len() {
        return Err(ApiError::conflict("prompt_gone", "The question changed."));
    }
    for (index, question) in record.questions.iter().enumerate() {
        let Some(answer) = body
            .answers
            .iter()
            .find(|answer| answer.question_index == index)
        else {
            return Err(ApiError::conflict(
                "prompt_gone",
                "The answer is incomplete.",
            ));
        };
        let other = question.options.len() + 1;
        if answer.selected.is_empty()
            || answer
                .selected
                .iter()
                .any(|item| *item == 0 || *item > other)
            || (!question.multi_select && answer.selected.len() != 1)
            || answer.selected.contains(&other) != answer.other.is_some()
            || answer.other.as_ref().is_some_and(|text| {
                text.is_empty() || text.len() > 2048 || text.chars().any(char::is_control)
            })
        {
            return Err(ApiError::conflict(
                "prompt_gone",
                "The answer is not in a valid format.",
            ));
        }
    }
    let driver = AppDriver::new(&state, &entry);
    answer_claude_question(&driver, &record, &body.answers)
        .await
        .map_err(|error| driver.api_error(error))?;
    let mut answered = record;
    answered.state = "answered".into();
    question_store::atomic_write(
        &path,
        &serde_json::to_vec(&answered).expect("record serializes"),
    )
    .map_err(|_| ApiError::conflict("prompt_gone", "The question state could not be saved."))?;
    tracing::info!(
        "mobile: Claude question {} by {} to {}",
        question_id,
        caller.0,
        entry.surface_id
    );
    Ok(Json(json!({"surface_id": entry.surface_id, "answered": question_id})).into_response())
}

async fn answer_claude_question<D: PaneDriver>(
    driver: &D,
    record: &StoredQuestion,
    answers: &[QuestionAnswerItem],
) -> Result<(), DriveError> {
    for (index, question) in record.questions.iter().enumerate() {
        let answer = answers
            .iter()
            .find(|answer| answer.question_index == index)
            .expect("validated answer");
        wait_question(driver, record, index).await?;
        let selected = normalized_selected(question, answer).ok_or(DriveError::PromptGone)?;
        if question.multi_select {
            let mut expected = Vec::new();
            for option in &selected {
                driver.send_text(&option.to_string()).await?;
                expected.push(*option);
                wait_question_marks(driver, record, index, &expected).await?;
            }
            if let Some(other) = &answer.other {
                let other_index = question.options.len() + 1;
                let mut current = wait_question_marks(driver, record, index, &selected).await?;
                for _ in 0..question.options.len() + 3 {
                    if current_options(&current)
                        .iter()
                        .any(|option| option.index == other_index && option.focused)
                    {
                        break;
                    }
                    driver.send_key("Down").await?;
                    current = wait_question_marks(driver, record, index, &selected).await?;
                }
                if !current_options(&current)
                    .iter()
                    .any(|option| option.index == other_index && option.focused)
                {
                    return Err(DriveError::PromptGone);
                }
                driver.send_text(other).await?;
                wait_question_marks(driver, record, index, &selected).await?;
            }
            let mut current = wait_question_marks(driver, record, index, &selected).await?;
            for _ in 0..question.options.len() + 3 {
                if matches!(
                    current,
                    AskScreen::Question {
                        submit_focused: true,
                        ..
                    }
                ) {
                    break;
                }
                driver.send_key("Down").await?;
                current = wait_question_marks(driver, record, index, &selected).await?;
            }
            if !matches!(
                current,
                AskScreen::Question {
                    submit_focused: true,
                    ..
                }
            ) {
                return Err(DriveError::PromptGone);
            }
            driver.send_key("Enter").await?;
        } else if let Some(other) = &answer.other {
            driver
                .send_text(&(question.options.len() + 1).to_string())
                .await?;
            wait_question(driver, record, index).await?;
            driver.send_text(other).await?;
            wait_question(driver, record, index).await?;
            driver.send_key("Enter").await?;
        } else {
            driver.send_text(&selected[0].to_string()).await?;
        }
        if index + 1 < record.questions.len() {
            wait_question(driver, record, index + 1).await?;
        }
    }
    if record.questions.len() > 1
        || record
            .questions
            .iter()
            .any(|question| question.multi_select)
    {
        wait_review(driver, record).await?;
        driver.send_text("1").await?;
    }
    wait_question_closed(driver).await
}

fn current_options(screen: &AskScreen) -> &[AskOption] {
    let AskScreen::Question { options, .. } = screen else {
        unreachable!("wait_question returns only a question screen");
    };
    options
}

fn normalized_selected(question: &QuestionItem, answer: &QuestionAnswerItem) -> Option<Vec<usize>> {
    let mut selected = answer.selected.clone();
    selected.sort_unstable();
    selected.dedup();
    let other = question.options.len() + 1;
    if selected.is_empty()
        || selected.iter().any(|item| *item == 0 || *item > other)
        || (!question.multi_select && selected.len() != 1)
    {
        return None;
    }
    Some(selected)
}

async fn wait_question<D: PaneDriver>(
    driver: &D,
    record: &StoredQuestion,
    index: usize,
) -> Result<AskScreen, DriveError> {
    for _ in 0..30 {
        let screen = driver.read_screen().await?;
        if let Some(parsed @ AskScreen::Question { .. }) = ask_screen(&screen) {
            if ask_matches(record, index, &parsed) {
                return Ok(parsed);
            }
        }
        driver.pause(std::time::Duration::from_millis(80)).await;
    }
    Err(DriveError::PromptGone)
}

async fn wait_question_marks<D: PaneDriver>(
    driver: &D,
    record: &StoredQuestion,
    index: usize,
    expected: &[usize],
) -> Result<AskScreen, DriveError> {
    for _ in 0..30 {
        if let Ok(parsed) = wait_question_once(driver, record, index).await {
            let checked: Vec<_> = current_options(&parsed)
                .iter()
                .filter(|option| option.checked)
                .map(|option| option.index)
                .collect();
            if checked == expected {
                return Ok(parsed);
            }
        }
        driver.pause(std::time::Duration::from_millis(80)).await;
    }
    Err(DriveError::PromptGone)
}

async fn wait_question_once<D: PaneDriver>(
    driver: &D,
    record: &StoredQuestion,
    index: usize,
) -> Result<AskScreen, DriveError> {
    let screen = driver.read_screen().await?;
    let Some(parsed @ AskScreen::Question { .. }) = ask_screen(&screen) else {
        return Err(DriveError::PromptGone);
    };
    ask_matches(record, index, &parsed)
        .then_some(parsed)
        .ok_or(DriveError::PromptGone)
}

async fn wait_review<D: PaneDriver>(driver: &D, record: &StoredQuestion) -> Result<(), DriveError> {
    for _ in 0..30 {
        let screen = driver.read_screen().await?;
        if let Some(AskScreen::Review { tabs }) = ask_screen(&screen) {
            let headers = record
                .questions
                .iter()
                .map(|question| question.header.as_str());
            if tabs.iter().map(String::as_str).eq(headers) {
                return Ok(());
            }
        }
        driver.pause(std::time::Duration::from_millis(80)).await;
    }
    Err(DriveError::PromptGone)
}

async fn wait_question_closed<D: PaneDriver>(driver: &D) -> Result<(), DriveError> {
    let mut closed_reads = 0;
    for _ in 0..30 {
        let screen = driver.read_screen().await?;
        if screen.contains("User answered Claude's questions:") {
            return Ok(());
        }
        if ask_screen(&screen).is_none() {
            closed_reads += 1;
            if closed_reads == 3 {
                return Ok(());
            }
        } else {
            closed_reads = 0;
        }
        driver.pause(std::time::Duration::from_millis(80)).await;
    }
    Err(DriveError::PromptGone)
}

#[cfg(test)]
mod question_tests {
    use super::*;
    use std::collections::VecDeque;
    use std::ffi::CString;
    use std::fs;
    use std::os::unix::ffi::OsStrExt;
    use std::os::unix::fs::PermissionsExt;
    use std::time::SystemTime;

    struct FixtureDriver {
        screens: Mutex<VecDeque<String>>,
        keys: Mutex<Vec<String>>,
    }

    impl FixtureDriver {
        fn new(screens: impl IntoIterator<Item = &'static str>) -> Self {
            Self {
                screens: Mutex::new(screens.into_iter().map(str::to_string).collect()),
                keys: Mutex::new(Vec::new()),
            }
        }
    }

    impl PaneDriver for FixtureDriver {
        async fn read_screen(&self) -> Result<String, DriveError> {
            let screens = self.screens.lock().unwrap();
            Ok(screens.front().cloned().unwrap_or_default())
        }
        async fn send_key(&self, key: &'static str) -> Result<(), DriveError> {
            self.keys.lock().unwrap().push(key.into());
            self.screens.lock().unwrap().pop_front();
            Ok(())
        }
        async fn send_text(&self, text: &str) -> Result<(), DriveError> {
            self.keys.lock().unwrap().push(text.into());
            self.screens.lock().unwrap().pop_front();
            Ok(())
        }
        async fn send_turn(&self, _text: &str) -> Result<(), DriveError> {
            Ok(())
        }
        async fn pause(&self, _duration: Duration) {}
    }

    const SINGLE: &str = include_str!("../tests/fixtures/ask_user_question/s1_single.txt");
    const TWO: &str = include_str!("../tests/fixtures/ask_user_question/s2_two_q1.txt");
    const REVIEW: &str = include_str!("../tests/fixtures/ask_user_question/s2_review_full.txt");
    const ANSWERED: &str = include_str!("../tests/fixtures/ask_user_question/s2_after_submit.txt");
    const MULTI: &str = include_str!("../tests/fixtures/ask_user_question/s3_after_toggle_D.txt");
    const WRAPPED: &str = include_str!("../tests/fixtures/ask_user_question/s1_wrapped.txt");

    fn option(label: &str) -> QuestionOption {
        QuestionOption {
            label: label.into(),
            description: String::new(),
        }
    }

    fn answer(index: usize, selected: &[usize], other: Option<&str>) -> QuestionAnswerItem {
        QuestionAnswerItem {
            question_index: index,
            selected: selected.to_vec(),
            other: other.map(str::to_string),
        }
    }

    #[test]
    fn a_session_log_is_read_again_only_when_it_changed() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("log.jsonl");
        let row = |id: &str| {
            let message = json!({ "content": [{ "type": "text", "text": id }] });
            format!(
                "{}\n",
                json!({ "type": "assistant", "uuid": id, "message": message })
            )
        };
        let texts = |read: &SessionLogRead| -> Vec<String> {
            let text = |entry: &Value| entry["text"].as_str().unwrap().to_string();
            read.entries.iter().map(text).collect()
        };
        let read = |limit| read_session_log(&path, "claude", limit).unwrap();

        fs::write(&path, row("a") + &row("b")).unwrap();
        let first = read(200);
        assert_eq!(texts(&first), ["a", "b"]);
        assert!(Arc::ptr_eq(&first, &read(200)));
        assert_eq!(texts(&read(1)), ["b"], "another limit is another answer");

        let next = row("c");
        let (half, rest) = next.split_at(next.len() / 2);
        let append = |text: &str| {
            use std::io::Write;
            let mut file = fs::OpenOptions::new().append(true).open(&path).unwrap();
            file.write_all(text.as_bytes()).unwrap();
        };
        append(half);
        assert_eq!(texts(&read(200)), ["a", "b"]);
        append(rest);
        assert_eq!(texts(&read(200)), ["a", "b", "c"]);

        let replaced = dir.path().join("new.jsonl");
        fs::write(&replaced, row("x") + &row("y") + &row("z")).unwrap();
        assert_eq!(
            fs::metadata(&replaced).unwrap().len(),
            fs::metadata(&path).unwrap().len()
        );
        fs::rename(&replaced, &path).unwrap();
        assert_eq!(texts(&read(200)), ["x", "y", "z"]);

        fs::write(&path, row("p") + &row("q") + &row("r")).unwrap();
        // A coarse file clock can give both writes the same time.
        let later = std::time::SystemTime::now() + Duration::from_secs(1);
        fs::File::options()
            .write(true)
            .open(&path)
            .unwrap()
            .set_modified(later)
            .unwrap();
        assert_eq!(texts(&read(200)), ["p", "q", "r"]);
    }

    #[test]
    fn parses_open_question_review_and_multi_select_but_not_answered_scrollback() {
        let AskScreen::Question {
            question,
            options,
            multi,
            ..
        } = ask_screen(SINGLE).expect("single")
        else {
            panic!("question")
        };
        assert_eq!(question, "Pick a color");
        assert_eq!(options[0].label, "Red");
        assert!(!multi);
        assert!(matches!(ask_screen(REVIEW), Some(AskScreen::Review { .. })));
        assert!(ask_screen(ANSWERED).is_none());
        let AskScreen::Question { multi, options, .. } = ask_screen(MULTI).expect("multi") else {
            panic!("question")
        };
        assert!(multi);
        assert!(options.iter().any(|option| option.checked));
    }

    #[test]
    fn parses_wrapped_question_text_and_option_labels() {
        let AskScreen::Question {
            question, options, ..
        } = ask_screen(WRAPPED).expect("wrapped")
        else {
            panic!("question")
        };
        assert_eq!(question, "Pick a very long color");
        assert_eq!(options[0].label, "Deep Red");
    }

    #[tokio::test]
    async fn answer_state_machine_drives_single_and_multi_question_fixtures() {
        let single = StoredQuestion {
            id: "single".into(),
            fingerprint: "fp".into(),
            surface_id: "surface".into(),
            state: "pending".into(),
            questions: vec![QuestionItem {
                header: "Color".into(),
                question: "Pick a color".into(),
                multi_select: false,
                options: vec![option("Red"), option("Green"), option("Blue")],
            }],
        };
        let driver = FixtureDriver::new([
            SINGLE,
            include_str!("../tests/fixtures/ask_user_question/s1_after_digit2.txt"),
        ]);
        answer_claude_question(&driver, &single, &[answer(0, &[2], None)])
            .await
            .unwrap();
        assert_eq!(*driver.keys.lock().unwrap(), vec!["2"]);

        let multiple = StoredQuestion {
            id: "multiple".into(),
            fingerprint: "fp".into(),
            surface_id: "surface".into(),
            state: "pending".into(),
            questions: vec![
                QuestionItem {
                    header: "Fruit".into(),
                    question: "Pick fruit".into(),
                    multi_select: false,
                    options: vec![option("Apple"), option("Banana")],
                },
                QuestionItem {
                    header: "Size".into(),
                    question: "Pick size".into(),
                    multi_select: false,
                    options: vec![option("Small"), option("Large")],
                },
            ],
        };
        let driver = FixtureDriver::new([
            TWO,
            include_str!("../tests/fixtures/ask_user_question/s2_after_q1_enter.txt"),
            include_str!("../tests/fixtures/ask_user_question/s2_after_q2_digit.txt"),
            REVIEW,
            ANSWERED,
        ]);
        answer_claude_question(
            &driver,
            &multiple,
            &[answer(0, &[2], None), answer(1, &[2], None)],
        )
        .await
        .unwrap();
        assert_eq!(*driver.keys.lock().unwrap(), vec!["2", "2", "1"]);
    }

    #[tokio::test]
    async fn answer_state_machine_refuses_stale_or_not_closed_screens_without_extra_input() {
        let record = StoredQuestion {
            id: "single".into(),
            fingerprint: "fp".into(),
            surface_id: "surface".into(),
            state: "pending".into(),
            questions: vec![QuestionItem {
                header: "Color".into(),
                question: "Pick a color".into(),
                multi_select: false,
                options: vec![option("Red"), option("Green"), option("Blue")],
            }],
        };
        let stale = FixtureDriver::new([ANSWERED]);
        assert_eq!(
            answer_claude_question(&stale, &record, &[answer(0, &[1], None)]).await,
            Err(DriveError::PromptGone)
        );
        assert!(stale.keys.lock().unwrap().is_empty());
        let not_closed = FixtureDriver::new([SINGLE, SINGLE]);
        assert_eq!(
            answer_claude_question(&not_closed, &record, &[answer(0, &[1], None)]).await,
            Err(DriveError::PromptGone)
        );
        assert_eq!(*not_closed.keys.lock().unwrap(), vec!["1"]);
    }

    #[tokio::test]
    async fn answer_state_machine_drives_multi_select_and_single_other_fixtures() {
        let letters = StoredQuestion {
            id: "letters".into(),
            fingerprint: "fp".into(),
            surface_id: "surface".into(),
            state: "pending".into(),
            questions: vec![QuestionItem {
                header: "Letters".into(),
                question: "Pick letters".into(),
                multi_select: true,
                options: vec![option("A"), option("B"), option("C"), option("D")],
            }],
        };
        let driver = FixtureDriver::new([
            include_str!("../tests/fixtures/ask_user_question/s3_multi_initial.txt"),
            include_str!("../tests/fixtures/ask_user_question/s3_after_digit2.txt"),
            MULTI,
            include_str!("../tests/fixtures/ask_user_question/s3_cursor_on_submit.txt"),
            include_str!("../tests/fixtures/ask_user_question/s3_after_submit_row_enter.txt"),
            include_str!("../tests/fixtures/ask_user_question/s3_done.txt"),
        ]);
        answer_claude_question(&driver, &letters, &[answer(0, &[4, 2, 2], None)])
            .await
            .unwrap();
        assert_eq!(
            *driver.keys.lock().unwrap(),
            vec!["2", "4", "Down", "Enter", "1"]
        );

        let number = StoredQuestion {
            id: "number".into(),
            fingerprint: "fp".into(),
            surface_id: "surface".into(),
            state: "pending".into(),
            questions: vec![QuestionItem {
                header: "Num".into(),
                question: "Pick a number".into(),
                multi_select: false,
                options: vec![option("One"), option("Two")],
            }],
        };
        let driver = FixtureDriver::new([
            include_str!("../tests/fixtures/ask_user_question/s4_other_single_focus.txt"),
            include_str!("../tests/fixtures/ask_user_question/s4_other_single_typed.txt"),
            include_str!("../tests/fixtures/ask_user_question/s4_other_single_typed.txt"),
            include_str!("../tests/fixtures/ask_user_question/s4_other_single_done.txt"),
        ]);
        answer_claude_question(
            &driver,
            &number,
            &[answer(0, &[3], Some("my answer 안녕 😀"))],
        )
        .await
        .unwrap();
        assert_eq!(
            *driver.keys.lock().unwrap(),
            vec!["3", "my answer 안녕 😀", "Enter"]
        );
    }

    #[test]
    fn stored_question_requires_exact_visible_question_options_and_tabs() {
        let record = StoredQuestion {
            id: "id".into(),
            fingerprint: "fp".into(),
            surface_id: "surface".into(),
            state: "pending".into(),
            questions: vec![
                QuestionItem {
                    header: "Fruit".into(),
                    question: "Pick fruit".into(),
                    multi_select: false,
                    options: vec![
                        QuestionOption {
                            label: "Apple".into(),
                            description: String::new(),
                        },
                        QuestionOption {
                            label: "Banana".into(),
                            description: String::new(),
                        },
                    ],
                },
                QuestionItem {
                    header: "Size".into(),
                    question: "Pick size".into(),
                    multi_select: false,
                    options: vec![],
                },
            ],
        };
        assert!(ask_matches(&record, 0, &ask_screen(TWO).unwrap()));
        let stale = format!("{}", ANSWERED);
        assert!(ask_screen(&stale).is_none());
    }

    #[test]
    fn normalized_answers_sort_dedupe_and_refuse_invalid_values() {
        let question = QuestionItem {
            header: String::new(),
            question: "Pick".into(),
            multi_select: true,
            options: vec![
                QuestionOption {
                    label: "A".into(),
                    description: String::new(),
                },
                QuestionOption {
                    label: "B".into(),
                    description: String::new(),
                },
                QuestionOption {
                    label: "C".into(),
                    description: String::new(),
                },
                QuestionOption {
                    label: "D".into(),
                    description: String::new(),
                },
            ],
        };
        assert_eq!(
            normalized_selected(
                &question,
                &QuestionAnswerItem {
                    question_index: 0,
                    selected: vec![3, 1, 3],
                    other: None
                }
            ),
            Some(vec![1, 3])
        );
        assert_eq!(
            normalized_selected(
                &question,
                &QuestionAnswerItem {
                    question_index: 0,
                    selected: vec![0],
                    other: None
                }
            ),
            None
        );
    }

    #[test]
    fn question_store_cleans_old_and_terminal_files_and_skips_corrupt_records() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("questions");
        question_store::prepare_test_root(&root).unwrap();
        let surface = root.join("surface");
        let session = surface.join("session");
        fs::create_dir(&surface).unwrap();
        fs::create_dir(&session).unwrap();
        fs::set_permissions(&surface, fs::Permissions::from_mode(0o700)).unwrap();
        fs::set_permissions(&session, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(session.join("corrupt.json"), b"{").unwrap();
        fs::write(session.join("pending.json"), br#"{"id":"pending","fingerprint":"fp","surface_id":"surface","state":"pending","questions":[]}"#).unwrap();
        fs::write(session.join("answered.json"), br#"{"id":"answered","fingerprint":"fp","surface_id":"surface","state":"answered","questions":[]}"#).unwrap();
        let stale = session.join("old.tmp");
        fs::write(&stale, b"partial").unwrap();
        let atomic = session.join("atomic.json");
        question_store::atomic_write(&atomic, br#"{"state":"pending"}"#).unwrap();
        assert_eq!(fs::read(&atomic).unwrap(), br#"{"state":"pending"}"#);
        set_old_mtime(&stale);
        question_store::cleanup(&root, |path| {
            fs::read(path)
                .ok()
                .is_some_and(|raw| raw.windows(8).any(|part| part == b"answered"))
        })
        .unwrap();
        assert!(!session.join("answered.json").exists());
        assert!(!stale.exists());
        assert!(fs::read_dir(&session).unwrap().all(|entry| !entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .ends_with(".tmp")));
        assert!(pending_question_from(&session).is_some());
    }

    #[test]
    fn question_store_refuses_a_symlinked_private_component() {
        let temp = tempfile::tempdir().unwrap();
        let target = temp.path().join("target");
        fs::create_dir(&target).unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o700)).unwrap();
        let link = temp.path().join("link");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(question_store::verify_private_directory(&link).is_err());
    }

    fn set_old_mtime(path: &FsPath) {
        let seconds = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64
            - 25 * 60 * 60;
        let times = [
            libc::timespec {
                tv_sec: seconds,
                tv_nsec: 0,
            },
            libc::timespec {
                tv_sec: seconds,
                tv_nsec: 0,
            },
        ];
        let path = CString::new(path.as_os_str().as_bytes()).unwrap();
        assert_eq!(
            unsafe { libc::utimensat(libc::AT_FDCWD, path.as_ptr(), times.as_ptr(), 0) },
            0
        );
    }

    fn pending_question_from(directory: &FsPath) -> Option<StoredQuestion> {
        fs::read_dir(directory).ok()?.flatten().find_map(|entry| {
            let path = entry.path();
            if path.extension().is_some_and(|extension| extension == "tmp") {
                return None;
            }
            fs::read(path)
                .ok()
                .and_then(|raw| serde_json::from_slice(&raw).ok())
        })
    }
}

fn model_tui(entry: &Entry) -> &'static mobile_model::Tui {
    if entry.agent_cli == "codex" {
        &mobile_model::CODEX
    } else {
        &mobile_model::CLAUDE
    }
}

async fn models_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
) -> ApiResult {
    let entry = model_target(&state, &surface_id).await?;
    let _lock = state.lock_model(&entry.surface_id)?;
    let driver = AppDriver::new(&state, &entry);
    let models = mobile_model::list_models(&driver, model_tui(&entry))
        .await
        .map_err(|error| driver.api_error(error))?;
    let current = models
        .iter()
        .find(|model| model.current)
        .map(|model| model.label.clone());
    Ok(Json(json!({
        "surface_id": entry.surface_id,
        "cli": entry.agent_cli,
        "current_model": current,
        "custom": entry.agent_cli == "claude",
        "models": models,
    }))
    .into_response())
}

#[derive(Deserialize)]
struct ModelBody {
    model: String,
    #[serde(default)]
    save_default: bool,
    /// Claude only: an id the popup does not list, sent as `/model <id>`.
    #[serde(default)]
    custom: bool,
}

async fn model_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
    axum::Extension(caller): axum::Extension<Caller>,
    Json(body): Json<ModelBody>,
) -> ApiResult {
    let model = body.model.trim().to_string();
    if model.is_empty() || model.chars().count() > 128 {
        return Err(ApiError::bad_request("invalid_model", "model is required"));
    }
    let entry = model_target(&state, &surface_id).await?;
    let _lock = state.lock_model(&entry.surface_id)?;
    tracing::info!(
        "mobile: model {model} by {} to {}",
        caller.0,
        entry.surface_id
    );
    let tui = model_tui(&entry);
    let driver = AppDriver::new(&state, &entry);
    if body.custom {
        // Typed into the composer as a turn: anything but a bare id would
        // reach the model as a prompt. Claude saves an inline pick as the
        // default for new sessions.
        if entry.agent_cli != "claude" {
            return Err(ApiError::bad_request(
                "invalid_model",
                "only Claude takes a model id that is not in its list",
            ));
        }
        if !mobile_model::valid_model_id(&model) {
            return Err(ApiError::bad_request(
                "invalid_model",
                "model must be a single id such as claude-opus-4-1",
            ));
        }
        let screen = driver
            .read_screen()
            .await
            .map_err(|error| driver.api_error(error))?;
        mobile_model::check_ready(tui, &screen).map_err(drive_error)?;
        driver
            .send_turn(&format!("/model {model}"))
            .await
            .map_err(|error| driver.api_error(error))?;
        return Ok(Json(json!({
            "surface_id": entry.surface_id,
            "cli": entry.agent_cli,
            "delivered": true,
            "message": Value::Null,
            "session_only": false,
        }))
        .into_response());
    }
    let change = mobile_model::select_model(&driver, tui, &model, body.save_default)
        .await
        .map_err(|error| driver.api_error(error))?;
    Ok(Json(json!({
        "surface_id": entry.surface_id,
        "cli": entry.agent_cli,
        "delivered": true,
        "message": change.message,
        "session_only": change.session_only,
    }))
    .into_response())
}

pub(crate) fn mobile_claude_plugin_items(plugins: &Value) -> (Vec<MobileCommand>, Option<String>) {
    let mut items = HashMap::new();
    let mut budget = COMMAND_SCAN_LIMIT;
    let mut incomplete = false;
    if let Some(plugins) = plugins.as_array() {
        for plugin in plugins {
            if plugin.get("enabled").and_then(Value::as_bool) != Some(true)
                || plugin.get("projectEnabled").and_then(Value::as_bool) == Some(false)
            {
                continue;
            }
            let Some(id) = plugin.get("id").and_then(Value::as_str) else {
                incomplete = true;
                continue;
            };
            let Some(path) = plugin.get("installPath").and_then(Value::as_str) else {
                incomplete = true;
                continue;
            };
            let namespace = id.split('@').next().unwrap_or(id);
            let root = FsPath::new(path);
            let skills = if root.join("SKILL.md").is_file() {
                root.to_path_buf()
            } else {
                root.join("skills")
            };
            if scan_mobile_commands(
                &skills,
                "claude",
                "skill",
                "plugin",
                namespace,
                &mut budget,
                &mut items,
            )
            .is_err()
            {
                incomplete = true;
            }
            if scan_mobile_commands(
                &root.join("commands"),
                "claude",
                "command",
                "plugin",
                namespace,
                &mut budget,
                &mut items,
            )
            .is_err()
            {
                incomplete = true;
            }
        }
    } else {
        incomplete = true;
    }
    (
        items.into_values().collect(),
        incomplete.then(|| "Some plugin commands and skills could not be read.".to_string()),
    )
}

pub(crate) fn mobile_codex_skill_items(
    result: &Value,
) -> Result<(Vec<MobileCommand>, Option<String>), ApiError> {
    let data = result
        .get("data")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            ApiError::conflict("commands_unavailable", "Codex returned no skill catalog")
        })?;
    let mut items = Vec::new();
    let mut incomplete = false;
    for group in data {
        if group
            .get("errors")
            .and_then(Value::as_array)
            .is_some_and(|errors| !errors.is_empty())
        {
            incomplete = true;
        }
        let Some(skills) = group.get("skills").and_then(Value::as_array) else {
            incomplete = true;
            continue;
        };
        for skill in skills.iter().take(COMMAND_SCAN_LIMIT) {
            if skill.get("enabled").and_then(Value::as_bool) != Some(true) {
                continue;
            }
            let Some(name) = skill.get("name").and_then(Value::as_str) else {
                incomplete = true;
                continue;
            };
            if !command_name_valid(name) {
                incomplete = true;
                continue;
            }
            let scope = skill.get("scope").and_then(Value::as_str).unwrap_or("");
            let source = if skill.get("pluginId").is_some_and(|id| !id.is_null()) {
                "plugin"
            } else if scope == "repo" {
                "project"
            } else if scope == "system" {
                "builtin"
            } else {
                "user"
            };
            items.push(MobileCommand {
                name: name.to_string(),
                invocation: format!("${name}"),
                kind: "skill",
                source,
                description: skill
                    .get("description")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .chars()
                    .take(600)
                    .collect(),
                argument_hint: String::new(),
                selectable: true,
                action: None,
                reason: String::new(),
            });
        }
        if skills.len() > COMMAND_SCAN_LIMIT {
            incomplete = true;
        }
    }
    Ok((
        items,
        incomplete.then(|| "Some skills could not be read. Reopen the list to retry.".to_string()),
    ))
}

async fn codex_mobile_skills(cwd: &FsPath) -> Result<Value, ApiError> {
    use std::process::Stdio;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    let mut child = tokio::process::Command::new("codex")
        .env("PATH", spawn_path())
        .arg("app-server")
        .current_dir(cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|_| {
            ApiError::conflict(
                "commands_unavailable",
                "The Codex skill list is unavailable.",
            )
        })?;
    let result = tokio::time::timeout(Duration::from_secs(8), async {
        let mut input = child.stdin.take().ok_or_else(|| ApiError::conflict("commands_unavailable", "Codex input unavailable"))?;
        let output = child.stdout.take().ok_or_else(|| ApiError::conflict("commands_unavailable", "Codex output unavailable"))?;
        let mut output = BufReader::new(output);
        for request in [
            json!({"id":1,"method":"initialize","params":{"clientInfo":{"name":"term-mesh-mobile-catalog","version":"1.0"}}}),
            json!({"method":"initialized"}),
            json!({"id":2,"method":"skills/list","params":{"cwds":[cwd]}}),
        ] {
            let mut line = request.to_string(); line.push('\n');
            input.write_all(line.as_bytes()).await
                .map_err(|_| ApiError::conflict("commands_unavailable", "Codex catalog request failed"))?;
        }
        for _ in 0..128 {
            let mut line = String::new();
            if output.read_line(&mut line).await.map_err(|_| ApiError::conflict("commands_unavailable", "Codex catalog read failed"))? == 0 || line.len() > 2 * 1024 * 1024 { break; }
            let reply: Value = serde_json::from_str(&line)
                .map_err(|_| ApiError::conflict("commands_unavailable", "Codex catalog response is invalid"))?;
            if reply.get("error").is_some() { return Err(ApiError::conflict("commands_unavailable", "Codex could not list its skills.")); }
            if reply.get("id").and_then(Value::as_u64) == Some(2) {
                return reply.get("result").cloned().ok_or_else(|| ApiError::conflict("commands_unavailable", "Codex catalog response is empty"));
            }
        }
        Err(ApiError::conflict("commands_unavailable", "Codex catalog response is incomplete"))
    }).await;
    let _ = child.kill().await;
    let _ = child.wait().await;
    result.map_err(|_| {
        ApiError::conflict(
            "commands_unavailable",
            "Listing skills timed out. Try again.",
        )
    })?
}

const SESSION_SCAN_LINES: usize = 5_000;
const SESSION_SCAN_BYTES: u64 = 8 * 1024 * 1024;
const SESSION_TEXT_LIMIT: usize = 16 * 1024;
const SESSION_HEADLINE_LIMIT: usize = 500;

#[derive(Clone, Copy, PartialEq, Eq)]
struct FileIdentity {
    device: u64,
    inode: u64,
}

#[derive(Default)]
struct SessionTailState {
    identity: Option<FileIdentity>,
    offset: u64,
    carry: Vec<u8>,
    lines: VecDeque<Value>,
}

fn bounded_text(value: &str) -> String {
    let redacted = redact_session_text(value);
    if redacted.len() <= SESSION_TEXT_LIMIT {
        return redacted;
    }
    let mut end = SESSION_TEXT_LIMIT;
    while !redacted.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}\n… truncated", &redacted[..end])
}

fn bounded_headline(value: &str) -> String {
    let redacted = redact_session_text(value);
    let compact = redacted.split_whitespace().collect::<Vec<_>>().join(" ");
    if compact.chars().count() <= SESSION_HEADLINE_LIMIT {
        return compact;
    }
    compact
        .chars()
        .take(SESSION_HEADLINE_LIMIT)
        .collect::<String>()
        + "…"
}

fn without_terminal_controls(value: &str) -> String {
    let mut result = String::with_capacity(value.len());
    let mut chars = value.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\u{1b}' {
            match chars.next() {
                Some('[') => {
                    for next in chars.by_ref() {
                        if ('\u{40}'..='\u{7e}').contains(&next) {
                            break;
                        }
                    }
                }
                Some(']') => {
                    let mut escape = false;
                    for next in chars.by_ref() {
                        if next == '\u{7}' || (escape && next == '\\') {
                            break;
                        }
                        escape = next == '\u{1b}';
                    }
                }
                Some(_) | None => {}
            }
        } else if !ch.is_control() {
            result.push(ch);
        }
    }
    result
}

fn without_control_bytes(value: &str) -> String {
    value.chars().filter(|ch| !ch.is_control()).collect()
}

fn has_private_key_delimiter(value: &str, boundary: &str) -> bool {
    let prefix = format!("-----{boundary} ");
    value.match_indices(&prefix).any(|(start, _)| {
        let label_start = start + prefix.len();
        value[label_start..]
            .find("-----")
            .is_some_and(|end| value[label_start..label_start + end].contains("PRIVATE KEY"))
    })
}

pub(crate) fn redact_session_text(value: &str) -> String {
    const MARKERS: &[&str] = &[
        "API_KEY",
        "_KEY",
        "TOKEN",
        "SECRET",
        "PASSWORD",
        "PRIVATE_KEY",
        "AUTHORIZATION",
        "BEARER ",
        "COOKIE",
        "CREDENTIAL",
        "GHP_",
        "GSK_",
        "GLPAT-",
        "NVAPI-",
        "AKIA",
        "XOXB-",
        "HF_",
        "EYJ",
    ];
    fn has_secret_key_prefix(value: &str) -> bool {
        value.match_indices("SK-").any(|(index, _)| {
            index == 0
                || value[..index]
                    .chars()
                    .next_back()
                    .is_some_and(|ch| !ch.is_ascii_alphanumeric())
        })
    }

    let mut redacted = Vec::new();
    let mut private_key_block = false;
    for line in value.lines() {
        let upper = without_terminal_controls(line).to_ascii_uppercase();
        let raw_upper = without_control_bytes(line).to_ascii_uppercase();
        let begins_private_key = has_private_key_delimiter(&upper, "BEGIN")
            || has_private_key_delimiter(&raw_upper, "BEGIN");
        let ends_private_key = has_private_key_delimiter(&upper, "END")
            || has_private_key_delimiter(&raw_upper, "END");
        if begins_private_key {
            redacted.push("[credential redacted]".to_string());
            private_key_block = !ends_private_key;
            continue;
        }
        if private_key_block {
            if ends_private_key {
                private_key_block = false;
            }
            redacted.push("[credential redacted]".to_string());
            continue;
        }
        if MARKERS
            .iter()
            .any(|marker| upper.contains(marker) || raw_upper.contains(marker))
            || has_secret_key_prefix(&upper)
            || has_secret_key_prefix(&raw_upper)
        {
            redacted.push("[credential redacted]".to_string());
        } else {
            redacted.push(line.to_string());
        }
    }
    redacted.join("\n")
}

pub(crate) fn tail_json_lines(path: &FsPath) -> Result<Vec<Value>, ApiError> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, SessionTailState>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let mut file = File::open(path).map_err(|e| {
        ApiError::conflict(
            "session_unavailable",
            format!("cannot open session log: {e}"),
        )
    })?;
    let metadata = file.metadata().map_err(|e| {
        ApiError::conflict(
            "session_unavailable",
            format!("cannot stat session log: {e}"),
        )
    })?;
    let identity = FileIdentity {
        device: metadata.dev(),
        inode: metadata.ino(),
    };
    let len = metadata.len();
    let mut states = cache.lock().unwrap();
    let state = states.entry(path.to_path_buf()).or_default();
    let reset = state.identity != Some(identity) || len < state.offset;
    if reset {
        *state = SessionTailState {
            identity: Some(identity),
            ..SessionTailState::default()
        };
    }
    if len == state.offset {
        return Ok(state.lines.iter().cloned().collect());
    }
    let start = if state.offset == 0 {
        len.saturating_sub(SESSION_SCAN_BYTES)
    } else {
        state.offset
    };
    file.seek(SeekFrom::Start(start)).map_err(|e| {
        ApiError::conflict(
            "session_unavailable",
            format!("cannot seek session log: {e}"),
        )
    })?;
    let mut bytes = Vec::with_capacity((len - start) as usize);
    file.read_to_end(&mut bytes).map_err(|e| {
        ApiError::conflict(
            "session_unavailable",
            format!("cannot read session log: {e}"),
        )
    })?;
    if state.offset == 0 && start > 0 {
        if let Some(newline) = bytes.iter().position(|b| *b == b'\n') {
            bytes.drain(..=newline);
        } else {
            bytes.clear();
        }
    }
    let mut buffer = std::mem::take(&mut state.carry);
    buffer.extend_from_slice(&bytes);
    let mut consumed = 0;
    for (index, byte) in buffer.iter().enumerate() {
        if *byte != b'\n' {
            continue;
        }
        if let Ok(line) = std::str::from_utf8(&buffer[consumed..index]) {
            if let Ok(value) = serde_json::from_str::<Value>(line) {
                if state.lines.len() == SESSION_SCAN_LINES {
                    state.lines.pop_front();
                }
                state.lines.push_back(value);
            }
        }
        consumed = index + 1;
    }
    state.carry = buffer[consumed..].to_vec();
    state.offset = file.stream_position().unwrap_or(len);
    Ok(state.lines.iter().cloned().collect())
}

/// Whether a listed session is working and when it last said something.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub(crate) struct SessionActivity {
    pub state: Option<TurnState>,
    /// When the agent wrote its newest text, as its log dates it.
    pub answered_at: Option<String>,
}

fn session_activity(session: &PaneSession, cwd: &str) -> Option<SessionActivity> {
    let log = session.session_id.as_deref().and_then(|id| {
        match session.cli.as_str() {
            "claude" => claude_session_path_in(&home_dir().ok()?.join(".claude/projects"), cwd, id),
            "codex" => codex_session_path(id),
            _ => return None,
        }
        .ok()
    });
    let mut activity = log
        .map(|path| log_activity(&path, &session.cli))
        .unwrap_or_default();
    activity.state = session.turn.or(activity.state);
    (activity != SessionActivity::default()).then_some(activity)
}

const ACTIVITY_SCAN_BYTES: [u64; 2] = [256 * 1024, 4 * 1024 * 1024];
const ACTIVITY_CACHE_LOGS: usize = 512;

/// The newest answer in a session log, and for Codex whether its turn is open.
/// Claude's log cannot tell that: it keeps no mark of a cancelled turn.
///
/// The list asks this for every agent every two seconds and logs reach
/// hundreds of megabytes, so only the end of a log that grew is read, without
/// the parsed rows `tail_json_lines` keeps for an open chat.
pub(crate) fn log_activity(path: &FsPath, cli: &str) -> SessionActivity {
    type Seen = HashMap<PathBuf, (u64, SessionActivity)>;
    static CACHE: OnceLock<Mutex<Seen>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let Ok(len) = fs::metadata(path).map(|meta| meta.len()) else {
        return SessionActivity::default();
    };
    let before = cache.lock().unwrap().get(path).cloned();
    if let Some((_, activity)) = before.as_ref().filter(|(seen, _)| *seen == len) {
        return activity.clone();
    }
    let mut found = SessionActivity::default();
    for span in ACTIVITY_SCAN_BYTES {
        let Ok(scanned) = scan_log_end(path, len, span, cli) else {
            return SessionActivity::default();
        };
        found = scanned;
        if span >= len || is_complete(&found, cli) {
            break;
        }
    }
    // A turn ends with a mark near the end of the log, so a tail this long
    // without one is the output of a turn that is still open.
    if cli == "codex" && found.state.is_none() && len > ACTIVITY_SCAN_BYTES[1] {
        found.state = Some(TurnState::Working);
    }
    // One long tool result can push the last answer out of reach.
    if let Some((_, earlier)) = before.filter(|(seen, _)| *seen < len) {
        found.state = found.state.or(earlier.state);
        found.answered_at = found.answered_at.or(earlier.answered_at);
    }
    let mut cache = cache.lock().unwrap();
    // Sessions end without telling this cache; a listed one is read again.
    if cache.len() >= ACTIVITY_CACHE_LOGS {
        cache.clear();
    }
    cache.insert(path.to_path_buf(), (len, found.clone()));
    found
}

fn is_complete(found: &SessionActivity, cli: &str) -> bool {
    found.answered_at.is_some() && (cli != "codex" || found.state.is_some())
}

fn scan_log_end(path: &FsPath, len: u64, span: u64, cli: &str) -> std::io::Result<SessionActivity> {
    let mut file = File::open(path)?;
    file.seek(SeekFrom::Start(len.saturating_sub(span)))?;
    let mut bytes = Vec::new();
    file.take(span).read_to_end(&mut bytes)?;
    let mut found = SessionActivity::default();
    for line in bytes.rsplit(|byte| *byte == b'\n') {
        // The span can cut the first line, and the CLI can be mid-write.
        let Ok(row) = serde_json::from_slice::<Value>(line) else {
            continue;
        };
        if found.state.is_none() && cli == "codex" {
            found.state = codex_turn_in_flight(std::slice::from_ref(&row)).map(|open| match open {
                true => TurnState::Working,
                false => TurnState::Idle,
            });
        }
        if found.answered_at.is_none() && is_answer(&row) {
            found.answered_at = row
                .get("timestamp")
                .and_then(Value::as_str)
                .map(str::to_string);
        }
        if is_complete(&found, cli) {
            break;
        }
    }
    Ok(found)
}

/// A row in which the agent itself says something to the person.
fn is_answer(row: &Value) -> bool {
    let (content, text_kind) = match row.get("type").and_then(Value::as_str) {
        Some("assistant") if row.get("isSidechain") != Some(&Value::Bool(true)) => {
            (row.pointer("/message/content"), "text")
        }
        Some("response_item")
            if row.pointer("/payload/role").and_then(Value::as_str) == Some("assistant") =>
        {
            (row.pointer("/payload/content"), "output_text")
        }
        _ => return false,
    };
    content.is_some_and(|content| !content_text(content, &[text_kind]).trim().is_empty())
}

fn home_dir() -> Result<PathBuf, ApiError> {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or_else(|| ApiError::conflict("session_unavailable", "HOME is not set"))
}

/// Where claude keeps the transcript of `session_id`, started in `cwd`.
/// claude names the project directory after the cwd with every character
/// other than a letter or digit turned into `-`; when that guess misses, the
/// session id alone is unique across project directories. `None` until
/// claude writes the file.
pub(crate) fn claude_transcript_path(
    projects: &FsPath,
    cwd: &str,
    session_id: &str,
) -> Option<PathBuf> {
    if session_id.is_empty()
        || !session_id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return None;
    }
    let file_name = format!("{session_id}.jsonl");
    let encoded: String = cwd
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect();
    let guess = projects.join(encoded).join(&file_name);
    if guess.is_file() {
        return Some(guess);
    }
    std::fs::read_dir(projects)
        .ok()?
        .flatten()
        .map(|entry| entry.path().join(&file_name))
        .find(|path| path.is_file())
}

fn claude_session_path_in(
    projects: &FsPath,
    cwd: &str,
    session_id: &str,
) -> Result<PathBuf, ApiError> {
    claude_transcript_path(projects, cwd, session_id).ok_or_else(|| {
        ApiError::conflict(
            "session_unavailable",
            "the Claude session log was not found",
        )
    })
}

fn codex_session_path(session_id: &str) -> Result<PathBuf, ApiError> {
    static CACHE: OnceLock<Mutex<HashMap<String, PathBuf>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some(path) = cache.lock().unwrap().get(session_id).cloned() {
        if path.is_file() {
            return Ok(path);
        }
    }
    let root = home_dir()?.join(".codex/sessions");
    let mut stack = vec![root];
    while let Some(dir) = stack.pop() {
        let Ok(items) = fs::read_dir(dir) else {
            continue;
        };
        for item in items.flatten() {
            let path = item.path();
            if path.is_dir() {
                stack.push(path);
            } else if path.extension().and_then(|v| v.to_str()) == Some("jsonl")
                && path
                    .file_name()
                    .and_then(|v| v.to_str())
                    .is_some_and(|n| n.contains(session_id))
            {
                cache
                    .lock()
                    .unwrap()
                    .insert(session_id.to_string(), path.clone());
                return Ok(path);
            }
        }
    }
    Err(ApiError::conflict(
        "session_unavailable",
        "Codex session log was not found",
    ))
}

fn content_text(content: &Value, kinds: &[&str]) -> String {
    match content {
        Value::String(text) => bounded_text(text),
        Value::Array(blocks) => bounded_text(
            &blocks
                .iter()
                .filter(|block| {
                    block
                        .get("type")
                        .and_then(Value::as_str)
                        .is_some_and(|kind| kinds.contains(&kind))
                })
                .filter_map(|block| block.get("text").and_then(Value::as_str))
                .collect::<Vec<_>>()
                .join("\n"),
        ),
        _ => String::new(),
    }
}

/// Rows the CLI writes for what ran outside a turn: a slash command it handled
/// itself (`/model`) or a shell command the person ran with `!`. Neither is a
/// prompt, and neither starts a turn.
fn is_local_command_text(text: &str) -> bool {
    let text = text.trim_start();
    text.starts_with("<command-name>")
        || text.starts_with("<local-command-stdout>")
        || text.starts_with("<local-command-stderr>")
        || text.starts_with("<local-command-caveat>")
        || text.starts_with("<bash-input>")
        || text.starts_with("<bash-stdout>")
        || text.starts_with("<bash-stderr>")
}

/// A background job's completion the CLI hands to the model. It does start a
/// turn, but the person never typed it.
fn is_task_notification(row: &Value, text: &str) -> bool {
    if row.pointer("/origin/kind").and_then(Value::as_str) == Some("task-notification") {
        return true;
    }
    let text = text.trim();
    text.starts_with("<task-notification>") && text.ends_with("</task-notification>")
}

fn task_notification_notice(text: &str) -> Option<String> {
    let shown = tag_body(text, "summary")
        .filter(|summary| !summary.is_empty())
        .map(str::to_string)
        .or_else(|| {
            tag_body(text, "status")
                .filter(|status| !status.is_empty())
                .map(|status| format!("Background task {status}"))
        })?;
    Some(bounded_text(&shown))
}

/// Whether `text` opens with `<tag` as a whole tag name: `<tag>` or `<tag attr…>`.
fn opens_tag(text: &str, tag: &str) -> bool {
    text.strip_prefix('<')
        .and_then(|rest| rest.strip_prefix(tag))
        .and_then(|rest| rest.chars().next())
        .is_some_and(|c| c == '>' || c.is_whitespace())
}

/// `name="value"` from a tag's opening text.
fn tag_attr<'a>(open: &'a str, name: &str) -> Option<&'a str> {
    let key = format!(" {name}=\"");
    let start = open.find(&key)? + key.len();
    let end = open[start..].find('"')? + start;
    Some(&open[start..end]).filter(|value| !value.is_empty())
}

/// Messages the CLI delivers as a turn on someone else's behalf: another
/// session, a teammate, a plugin channel, a webhook. The person did not type
/// them, so they show as a notice naming the sender instead of raw markup.
fn incoming_message_notice(text: &str) -> Option<String> {
    const SENDERS: [(&str, &str, &str); 4] = [
        ("cross-session-message", "from", "another session"),
        ("teammate-message", "teammate_id", "a teammate"),
        ("channel", "source", "a channel"),
        ("webhook-payload", "", "a webhook"),
    ];
    let text = text.trim();
    let (tag, attr, fallback) = SENDERS
        .into_iter()
        .find(|(tag, _, _)| opens_tag(text, tag))?;
    let open_end = text.find('>')?;
    let close = format!("</{tag}>");
    let body_end = text.rfind(&close).filter(|end| *end > open_end)?;
    if !text[body_end + close.len()..].trim().is_empty() {
        // Text the person added after the message: theirs, leave it alone.
        return None;
    }
    let body = text[open_end + 1..body_end].trim();
    let sender = Some(attr)
        .filter(|attr| !attr.is_empty())
        .and_then(|attr| tag_attr(&text[..open_end], attr))
        .unwrap_or(fallback);
    let label = format!("Message from {sender}");
    Some(bounded_text(&if body.is_empty() {
        label
    } else {
        format!("{label}: {body}")
    }))
}

/// The CLI wraps pasted text as `<pasted_content id="…">…</pasted_content id="…">`
/// inside the person's own message. Keep what was pasted, drop the wrapper.
fn without_paste_markers(text: &str) -> String {
    without_markers(text, &["pasted_content"])
        .trim()
        .to_string()
}

/// A tool result the CLI wrapped: an error, or output it cut or saved to a
/// file. The wrapper says nothing the tool card does not already show.
fn without_tool_result_markers(text: &str) -> String {
    without_markers(
        text,
        &[
            "tool_use_error",
            "persisted-output",
            "truncated-output",
            "interrupted-output",
        ],
    )
}

/// Drop the opening and closing markers of `tags`, keeping what they wrap.
fn without_markers(text: &str, tags: &[&str]) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find('<') {
        let after = &rest[start + 1..];
        let name = after.strip_prefix('/').unwrap_or(after);
        let is_marker = tags.iter().any(|tag| {
            name.starts_with(tag)
                && name[tag.len()..]
                    .chars()
                    .next()
                    .is_some_and(|c| c == '>' || c.is_whitespace())
        });
        match (is_marker, after.find('>')) {
            (true, Some(end)) => {
                out.push_str(&rest[..start]);
                rest = &after[end + 1..];
            }
            _ => {
                out.push_str(&rest[..=start]);
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out
}

fn tag_body<'a>(text: &'a str, tag: &str) -> Option<&'a str> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    let start = text.find(&open)? + open.len();
    let end = text[start..].find(&close)? + start;
    Some(text[start..end].trim())
}

/// A slash command the CLI ran itself (`/model`, `/effort`, …) is logged as
/// tagged text, not a turn: show the command and its output as a notice so a
/// raw tag never reaches the page and the session does not read as waiting
/// for a reply.
fn local_command_notice(text: &str) -> Option<String> {
    if text.trim_start().starts_with("<local-command-caveat>") {
        return None;
    }
    let output = |stdout: &str, stderr: &str| {
        tag_body(text, stdout)
            .filter(|body| !body.is_empty())
            .or_else(|| tag_body(text, stderr))
    };
    let shown = if let Some(name) = tag_body(text, "command-name") {
        let args = tag_body(text, "command-args").unwrap_or("");
        if args.is_empty() {
            name.to_string()
        } else {
            format!("{name} {args}")
        }
    } else if let Some(command) = tag_body(text, "bash-input") {
        format!("! {command}")
    } else if text.trim_start().starts_with("<bash-") {
        output("bash-stdout", "bash-stderr")?.to_string()
    } else {
        output("local-command-stdout", "local-command-stderr")?.to_string()
    };
    (!shown.is_empty()).then(|| bounded_text(&shown))
}

fn user_visible_text(text: String) -> Option<String> {
    let trimmed = text.trim();
    if trimmed.is_empty()
        || trimmed.starts_with("# AGENTS.md instructions")
        || trimmed.starts_with("<skill>")
        || trimmed.starts_with("<environment_context>")
        || trimmed.starts_with("You are a team agent named \"")
    {
        return None;
    }
    Some(text)
}

/// Remove private-key blocks inside the bounded retained window. An unmatched
/// END means the window started inside a block; an unmatched BEGIN means it
/// ended inside one. Both edges fail closed without scanning the whole file.
fn without_private_key_rows(lines: &[Value]) -> Vec<&Value> {
    fn delimiter_in_value(value: &Value, boundary: &str) -> bool {
        match value {
            Value::String(text) => {
                let raw_upper = without_control_bytes(text).to_ascii_uppercase();
                has_private_key_delimiter(&raw_upper, boundary)
                    || has_private_key_delimiter(
                        &without_terminal_controls(text).to_ascii_uppercase(),
                        boundary,
                    )
            }
            Value::Array(items) => items.iter().any(|item| delimiter_in_value(item, boundary)),
            Value::Object(fields) => fields
                .values()
                .any(|item| delimiter_in_value(item, boundary)),
            _ => false,
        }
    }
    let mut redacted = vec![false; lines.len()];
    let mut block_start: Option<usize> = None;
    for (index, value) in lines.iter().enumerate() {
        let begins = delimiter_in_value(value, "BEGIN");
        let ends = delimiter_in_value(value, "END");
        if begins && block_start.is_none() {
            block_start = Some(index);
        }
        if ends {
            let start = block_start.take().unwrap_or(0);
            redacted[start..=index].fill(true);
        }
    }
    if let Some(start) = block_start {
        redacted[start..].fill(true);
    }
    lines
        .iter()
        .zip(redacted)
        .filter_map(|(row, hidden)| (!hidden).then_some(row))
        .collect()
}

/// An answer with the time its CLI logged it, when the row has one.
fn answered_entry(row: &Value, id: &str, text: &str) -> Value {
    let mut entry = json!({ "id": id, "kind": "answered", "text": text });
    if let Some(at) = row.get("timestamp").filter(|at| at.is_string()) {
        entry["at"] = at.clone();
    }
    entry
}

pub(crate) fn claude_entries(lines: &[Value]) -> Vec<Value> {
    let mut entries = Vec::new();
    let mut tools: HashMap<String, usize> = HashMap::new();
    for row in without_private_key_rows(lines) {
        let kind = row.get("type").and_then(Value::as_str).unwrap_or("");
        let id = row.get("uuid").and_then(Value::as_str).unwrap_or("");
        let message = row.get("message").unwrap_or(&Value::Null);
        let content = message.get("content").unwrap_or(&Value::Null);
        if kind == "system" && row.get("subtype").and_then(Value::as_str) == Some("local_command") {
            let text = row.get("content").and_then(Value::as_str).unwrap_or("");
            if let Some(text) = local_command_notice(text) {
                entries.push(json!({ "id": id, "kind": "notice", "text": text }));
            }
            continue;
        }
        if kind == "user" {
            let text = content_text(content, &["text"]);
            if is_local_command_text(&text) {
                if let Some(text) = local_command_notice(&text) {
                    entries.push(json!({ "id": id, "kind": "notice", "text": text }));
                }
                continue;
            }
            if is_task_notification(row, &text) {
                if let Some(text) = task_notification_notice(&text) {
                    entries.push(json!({ "id": id, "kind": "notice", "text": text }));
                }
                continue;
            }
            // `isMeta` rows are text the CLI injects for the model (skill
            // bodies, reminders), not something the person typed.
            let injected = row.get("isMeta").and_then(Value::as_bool) == Some(true);
            if let Some(notice) = incoming_message_notice(&text).filter(|_| !injected) {
                entries.push(json!({ "id": id, "kind": "notice", "text": notice }));
            } else if let Some(text) =
                user_visible_text(without_paste_markers(&text)).filter(|_| !injected)
            {
                entries
                    .push(json!({ "id": id, "kind": "said", "speaker": "person", "text": text }));
            }
            if let Some(blocks) = content.as_array() {
                for block in blocks {
                    if block.get("type").and_then(Value::as_str) != Some("tool_result") {
                        continue;
                    }
                    let Some(tool_id) = block.get("tool_use_id").and_then(Value::as_str) else {
                        continue;
                    };
                    if let Some(index) = tools.get(tool_id).copied() {
                        entries[index]["result"] = Value::String(without_tool_result_markers(
                            &content_text(block.get("content").unwrap_or(&Value::Null), &["text"]),
                        ));
                        entries[index]["running"] = Value::Bool(false);
                        entries[index]["failed"] = Value::Bool(
                            block
                                .get("is_error")
                                .and_then(Value::as_bool)
                                .unwrap_or(false),
                        );
                    }
                }
            }
        } else if kind == "assistant" {
            if let Some(blocks) = content.as_array() {
                for (index, block) in blocks.iter().enumerate() {
                    match block.get("type").and_then(Value::as_str) {
                        Some("text") => {
                            if let Some(text) = block
                                .get("text")
                                .and_then(Value::as_str)
                                .filter(|t| !t.trim().is_empty())
                            {
                                entries.push(answered_entry(
                                    row,
                                    &format!("{id}:{index}"),
                                    &bounded_text(text),
                                ));
                            }
                        }
                        Some("tool_use") => {
                            let tool_id = block.get("id").and_then(Value::as_str).unwrap_or(id);
                            let name = block.get("name").and_then(Value::as_str).unwrap_or("tool");
                            let headline = block
                                .get("input")
                                .and_then(|v| serde_json::to_string(v).ok())
                                .unwrap_or_default();
                            tools.insert(tool_id.to_string(), entries.len());
                            entries.push(json!({ "id": tool_id, "kind": "tool", "name": name, "headline": bounded_headline(&headline), "result": "", "running": true, "failed": false }));
                        }
                        _ => {}
                    }
                }
            }
        }
    }
    entries
}

pub(crate) fn codex_entries(lines: &[Value]) -> Vec<Value> {
    let mut entries = Vec::new();
    let mut tools: HashMap<String, usize> = HashMap::new();
    for row in without_private_key_rows(lines) {
        if row.get("type").and_then(Value::as_str) != Some("response_item") {
            continue;
        }
        let payload = row.get("payload").unwrap_or(&Value::Null);
        let kind = payload.get("type").and_then(Value::as_str).unwrap_or("");
        let id = payload
            .get("id")
            .and_then(Value::as_str)
            .or_else(|| payload.get("call_id").and_then(Value::as_str))
            .unwrap_or("event");
        if kind == "message" {
            let role = payload.get("role").and_then(Value::as_str).unwrap_or("");
            let text = content_text(
                payload.get("content").unwrap_or(&Value::Null),
                &["input_text", "output_text"],
            );
            if role == "user" {
                if let Some(text) = user_visible_text(text) {
                    entries.push(
                        json!({ "id": id, "kind": "said", "speaker": "person", "text": text }),
                    );
                }
            } else if role == "assistant" {
                if text.trim().is_empty() {
                    continue;
                }
                entries.push(answered_entry(row, id, &text));
            }
        } else if kind == "custom_tool_call" || kind == "function_call" {
            let call_id = payload.get("call_id").and_then(Value::as_str).unwrap_or(id);
            let name = payload
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("tool");
            let headline = payload
                .get("input")
                .or_else(|| payload.get("arguments"))
                .and_then(|v| {
                    if let Some(s) = v.as_str() {
                        Some(s.to_string())
                    } else {
                        serde_json::to_string(v).ok()
                    }
                })
                .unwrap_or_default();
            tools.insert(call_id.to_string(), entries.len());
            entries.push(json!({ "id": call_id, "kind": "tool", "name": name, "headline": bounded_headline(&headline), "result": "", "running": true, "failed": false }));
        } else if kind == "custom_tool_call_output" || kind == "function_call_output" {
            let call_id = payload.get("call_id").and_then(Value::as_str).unwrap_or(id);
            if let Some(index) = tools.get(call_id).copied() {
                let output = payload
                    .get("output")
                    .map(|v| content_text(v, &["input_text", "output_text"]))
                    .unwrap_or_default();
                entries[index]["result"] = Value::String(output);
                entries[index]["running"] = Value::Bool(false);
            }
        }
    }
    entries
}

pub(crate) fn codex_turn_in_flight(lines: &[Value]) -> Option<bool> {
    lines.iter().rev().find_map(|row| {
        if row.get("type").and_then(Value::as_str) != Some("event_msg") {
            return None;
        }
        match row
            .get("payload")
            .and_then(|payload| payload.get("type"))
            .and_then(Value::as_str)
        {
            Some("task_started") => Some(true),
            Some("task_complete") | Some("turn_aborted") => Some(false),
            _ => None,
        }
    })
}

fn entries_in_flight(entries: &[Value]) -> bool {
    entries.last().is_some_and(|entry| {
        entry.get("kind").and_then(Value::as_str) == Some("said")
            || (entry.get("kind").and_then(Value::as_str) == Some("tool")
                && entry.get("running").and_then(Value::as_bool) == Some(true))
    })
}

/// Whether Claude's log has a turn open: a prompt after the last turn end.
///
/// Claude writes `system/turn_duration` when a turn ends and nothing when one
/// is cancelled before it answers, so an open turn is only trusted while the
/// log is still being written (see `CLAUDE_OPEN_TURN_STALE`).
pub(crate) fn claude_turn_in_flight(lines: &[Value]) -> Option<bool> {
    lines
        .iter()
        .rev()
        .find_map(|row| match row.get("type").and_then(Value::as_str) {
            Some("system") => (row.get("subtype").and_then(Value::as_str) == Some("turn_duration"))
                .then_some(false),
            Some("user") => {
                if row.get("isMeta").and_then(Value::as_bool) == Some(true) {
                    return None;
                }
                let content = row.pointer("/message/content").unwrap_or(&Value::Null);
                if content.as_array().is_some_and(|blocks| {
                    blocks
                        .iter()
                        .any(|b| b.get("type").and_then(Value::as_str) == Some("tool_result"))
                }) {
                    return None;
                }
                let text = content_text(content, &["text"]);
                let text = text.trim_start();
                if text.starts_with(CLAUDE_INTERRUPTED) {
                    Some(false)
                } else if text.is_empty() || is_local_command_text(text) {
                    None
                } else {
                    Some(true)
                }
            }
            _ => None,
        })
}

const CLAUDE_INTERRUPTED: &str = "[Request interrupted";
/// A turn writes tool calls, results and messages as it goes; an open turn
/// with a log silent this long was most likely cancelled. The screen (its
/// spinner, or an approval question) still marks a quiet turn as running.
const CLAUDE_OPEN_TURN_STALE: Duration = Duration::from_secs(30);

fn log_is_fresh(path: &FsPath, within: Duration) -> bool {
    fs::metadata(path)
        .and_then(|meta| meta.modified())
        .ok()
        .and_then(|modified| modified.elapsed().ok())
        .is_some_and(|age| age <= within)
}

/// Read one agent session's transcript without an exposure record.
///
/// The peer-facing path has a surface, not an `Entry`: a host answering
/// `surface.transcript` resolves the CLI, the session and the directory from
/// its own state. Errors come back as text because they cross a peer link,
/// where this listener's HTTP error shape means nothing.
pub(crate) fn transcript_for_peer(
    agent_cli: &str,
    session_id: Option<&str>,
    cwd: &str,
    limit: usize,
) -> Result<Value, String> {
    session_transcript(agent_cli, session_id, cwd, limit).map_err(|e| e.message_for_peer())
}

/// What a session log says, as far as it depends on the log alone.
struct SessionLogRead {
    identity: FileIdentity,
    len: u64,
    modified: (i64, i64),
    limit: usize,
    entries: Vec<Value>,
    turn_open: Option<bool>,
}

const SESSION_READ_CACHE_LOGS: usize = 32;

/// An open chat asks every second or two, and the rows of a long log take tens
/// of milliseconds to turn into entries, so a log that did not change is not
/// read again.
fn read_session_log(
    path: &FsPath,
    agent_cli: &str,
    limit: usize,
) -> Result<Arc<SessionLogRead>, ApiError> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, Arc<SessionLogRead>>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    // Taken before the read: rows that land in between make the next length
    // differ, so they are never missed. The time catches a rewrite in place
    // that keeps the length.
    let meta = fs::metadata(path).map_err(|e| {
        ApiError::conflict(
            "session_unavailable",
            format!("cannot stat session log: {e}"),
        )
    })?;
    let identity = FileIdentity {
        device: meta.dev(),
        inode: meta.ino(),
    };
    let len = meta.len();
    let modified = (meta.mtime(), meta.mtime_nsec());
    let cached = cache.lock().unwrap().get(path).cloned();
    if let Some(read) = cached.filter(|read| {
        read.identity == identity
            && read.len == len
            && read.modified == modified
            && read.limit == limit
    }) {
        return Ok(read);
    }
    let lines = tail_json_lines(path)?;
    let (mut entries, turn_open) = if agent_cli == "codex" {
        (codex_entries(&lines), codex_turn_in_flight(&lines))
    } else {
        (claude_entries(&lines), claude_turn_in_flight(&lines))
    };
    if entries.len() > limit {
        entries = entries.split_off(entries.len() - limit);
    }
    let read = Arc::new(SessionLogRead {
        identity,
        len,
        modified,
        limit,
        entries,
        turn_open,
    });
    let mut cache = cache.lock().unwrap();
    if cache.len() >= SESSION_READ_CACHE_LOGS && !cache.contains_key(path) {
        cache.clear();
    }
    cache.insert(path.to_path_buf(), read.clone());
    Ok(read)
}

fn session_transcript(
    agent_cli: &str,
    session_id: Option<&str>,
    cwd: &str,
    limit: usize,
) -> Result<Value, ApiError> {
    let session_id = session_id.ok_or_else(|| {
        ApiError::conflict(
            "session_unavailable",
            "the CLI session id is not available yet",
        )
    })?;
    let path = match agent_cli {
        "claude" => claude_session_path_in(&home_dir()?.join(".claude/projects"), cwd, session_id)?,
        "codex" => codex_session_path(session_id)?,
        _ => {
            return Err(ApiError::conflict(
                "chat_unavailable",
                "chat supports Claude and Codex sessions",
            ))
        }
    };
    let read = read_session_log(&path, agent_cli, limit)?;
    let entries = &read.entries;
    let in_flight = if agent_cli == "codex" {
        read.turn_open
    } else {
        read.turn_open
            .map(|open| open && log_is_fresh(&path, CLAUDE_OPEN_TURN_STALE))
    }
    .unwrap_or_else(|| entries_in_flight(entries));
    Ok(json!({
        "running": true,
        "thinking": false,
        "in_flight": in_flight,
        "summary": format!("{agent_cli} · terminal"),
        "total": entries.len(),
        "entries": entries,
    }))
}

pub(crate) fn surface_roster_contains(result: &Value, surface_id: &str) -> bool {
    result
        .get("surfaces")
        .and_then(Value::as_array)
        .is_some_and(|items| {
            items
                .iter()
                .any(|item| item.get("id").and_then(Value::as_str) == Some(surface_id))
        })
}

#[derive(Deserialize)]
struct TargetsQuery {
    #[serde(default)]
    surface: Option<String>,
}

/// Every target, or only `?surface=<id>` for a page that has one open.
/// `attention` covers all of them either way, so an open session can still say
/// that another pane is waiting.
async fn targets_handler(
    State(state): State<SharedState>,
    Query(query): Query<TargetsQuery>,
) -> Response {
    let now = remote::now_unix();
    let entries = {
        let mut reg = state.registry.lock().await;
        let pruned = reg.prune(now, remote::app_socket_alive);
        if !pruned.is_empty() {
            tracing::info!("mobile: pruned {} stale exposure(s)", pruned.len());
        }
        reg.list()
    };
    let attention: Vec<Value> = entries
        .iter()
        .filter_map(|e| {
            let id = &e.attention.as_ref()?.id;
            Some(json!({ "surface_id": e.surface_id, "id": id }))
        })
        .collect();
    let total = entries.len();
    // Off the async workers: resolving a session reads files, and those
    // workers also carry terminal output.
    let resolving = state.clone();
    let targets = tokio::task::spawn_blocking(move || {
        entries
            .iter()
            .filter(|e| query.surface.as_ref().is_none_or(|id| *id == e.surface_id))
            .map(|e| target_json(&resolving, e))
            .collect::<Vec<Value>>()
    })
    .await;
    match targets {
        Ok(targets) => Json(json!({
            "targets": targets,
            "attention": attention,
            "total": total,
            "now": now,
        }))
        .into_response(),
        Err(error) => ApiError::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "targets_failed",
            format!("listing targets failed: {error}"),
        )
        .into_response(),
    }
}

/// Look up a live entry or fail with 404. Expired entries are 404 too.
async fn live_entry(state: &MobileState, surface_id: &str) -> Result<Entry, ApiError> {
    let now = remote::now_unix();
    let reg = state.registry.lock().await;
    reg.get_live(surface_id, now)
        .cloned()
        .ok_or_else(|| ApiError::not_found("not_exposed", "surface is not exposed"))
}

/// A GUI entry needs its app socket; a daemon-owned entry has none and is not
/// served by this phase (Phase 3 adds the in-process path).
fn app_socket_of(entry: &Entry) -> Result<&str, ApiError> {
    entry.app_socket.as_deref().ok_or_else(|| {
        ApiError::conflict(
            "not_readable",
            "daemon-owned surfaces are not served by this listener yet",
        )
    })
}

/// Serve one `surface.*` call from this daemon's own surfaces.
///
/// Without an accessor the listener keeps the answer it gave before this
/// path existed, so a build that cannot reach a surface registry still says
/// so plainly instead of pretending the call failed.
fn native_surface_call(
    state: &MobileState,
    method: &str,
    params: &Value,
) -> Result<Value, ApiError> {
    let Some(access) = state.surface_access.as_ref() else {
        return Err(ApiError::conflict(
            "not_readable",
            "daemon-owned surfaces are not served by this listener yet",
        ));
    };
    match access(method, params) {
        Some(Ok(value)) => Ok(value),
        Some(Err(message)) => Err(ApiError::conflict("surface_unavailable", message)),
        // Keeps `surface.read_screen_grid`'s documented fallback to plain text.
        None => Err(ApiError::conflict(
            "method_not_found",
            format!("{method} is not served for daemon-owned surfaces"),
        )),
    }
}

/// Run one app RPC for an entry. A `not_found` from the app means the surface
/// (or its team) is gone: drop the exposure so it stops being listed.
async fn app_call(
    state: &MobileState,
    entry: &Entry,
    method: &str,
    params: Value,
) -> Result<Value, ApiError> {
    // A surface this daemon owns has no app to ask. Serving it from the PTY
    // registry is what lets a peer host's own listener show its panes.
    if entry.app_socket.is_none() {
        return native_surface_call(state, method, &params);
    }
    let socket = app_socket_of(entry)?;
    match app_socket::call(socket, method, params).await {
        Ok(v) => Ok(v),
        Err(failure) => {
            if failure.code() == Some("not_found") {
                let mut reg = state.registry.lock().await;
                reg.remove(&entry.surface_id);
                tracing::info!(
                    "mobile: dropped exposure {} after app reported not_found on {method}",
                    entry.surface_id
                );
            }
            Err(ApiError::from_rpc(failure))
        }
    }
}

#[derive(Deserialize)]
struct ScreenQuery {
    #[serde(default)]
    lines: Option<u32>,
    /// `styled` asks for per-cell colors and attributes (needs an app with
    /// `surface.read_screen_grid`); anything else returns plain text.
    #[serde(default)]
    format: Option<String>,
}

/// One run of cells sharing a style. Colors are `null` (terminal default),
/// a 0–255 palette index, or `#rrggbb`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct StyledSpan {
    pub t: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fg: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bg: Option<Value>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub b: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub d: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub i: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub u: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub inv: bool,
}

/// What the page draws: rows of styled spans (scrollback first, then the
/// active area), the cursor cell, and the pane width.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct StyledScreen {
    pub rows: Vec<Vec<StyledSpan>>,
    pub cursor: Option<(usize, usize)>,
    pub columns: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
struct GridStyle {
    fg: Option<Value>,
    bg: Option<Value>,
    b: bool,
    d: bool,
    i: bool,
    u: bool,
    inv: bool,
    invisible: bool,
}

fn grid_color(style: &Value, key: &str) -> Option<Value> {
    // Ghostty resolves every color to RGB; `*_source` says whether it is
    // the terminal default, which the page renders with its own theme.
    if style.get(&format!("{key}_source")).and_then(Value::as_str) == Some("default") {
        return None;
    }
    style
        .get(key)
        .and_then(Value::as_str)
        .map(|c| json!(c.to_ascii_lowercase()))
}

fn grid_styles(grid: &Value) -> Vec<GridStyle> {
    let Some(list) = grid.get("styles").and_then(Value::as_array) else {
        return Vec::new();
    };
    let flag = |style: &Value, key: &str| style.get(key).and_then(Value::as_bool).unwrap_or(false);
    let mut table: Vec<GridStyle> = Vec::new();
    for style in list {
        let id = style
            .get("id")
            .and_then(Value::as_u64)
            .map(|v| v as usize)
            .unwrap_or(table.len());
        if table.len() <= id {
            table.resize(id + 1, GridStyle::default());
        }
        table[id] = GridStyle {
            fg: grid_color(style, "foreground"),
            bg: grid_color(style, "background"),
            b: flag(style, "bold"),
            d: flag(style, "faint"),
            i: flag(style, "italic"),
            u: flag(style, "underline"),
            inv: flag(style, "inverse"),
            invisible: flag(style, "invisible"),
        };
    }
    table
}

fn push_span(row: &mut Vec<StyledSpan>, next: StyledSpan) {
    match row.last_mut() {
        Some(prev)
            if prev.fg == next.fg
                && prev.bg == next.bg
                && prev.b == next.b
                && prev.d == next.d
                && prev.i == next.i
                && prev.u == next.u
                && prev.inv == next.inv =>
        {
            prev.t.push_str(&next.t)
        }
        _ => row.push(next),
    }
}

/// Place one span list (`row_spans` or `scrollback_spans`) into `rows`,
/// offsetting row numbers by `row_offset` and filling column gaps with
/// default-style spaces so text stays column-aligned.
fn place_spans(
    rows: &mut [Vec<StyledSpan>],
    spans: &Value,
    row_offset: usize,
    styles: &[GridStyle],
) {
    let Some(list) = spans.as_array() else {
        return;
    };
    let mut by_row: HashMap<usize, Vec<(usize, &Value)>> = HashMap::new();
    for span in list {
        let row = span.get("row").and_then(Value::as_u64).unwrap_or(0) as usize + row_offset;
        let column = span.get("column").and_then(Value::as_u64).unwrap_or(0) as usize;
        if row < rows.len() {
            by_row.entry(row).or_default().push((column, span));
        }
    }
    let default_style = GridStyle::default();
    for (row, mut entries) in by_row {
        entries.sort_by_key(|(column, _)| *column);
        let target = &mut rows[row];
        let mut col = 0usize;
        for (column, span) in entries {
            if column > col {
                push_span(
                    target,
                    StyledSpan {
                        t: " ".repeat(column - col),
                        fg: None,
                        bg: None,
                        b: false,
                        d: false,
                        i: false,
                        u: false,
                        inv: false,
                    },
                );
            }
            let text = span.get("text").and_then(Value::as_str).unwrap_or("");
            let chars = text.chars().count();
            // Without a width, count one cell per character.
            let width = span
                .get("cell_width")
                .and_then(Value::as_u64)
                .map_or(chars, |w| w as usize)
                .max(1);
            let style_id = span.get("style_id").and_then(Value::as_u64).unwrap_or(0) as usize;
            let style = styles.get(style_id).unwrap_or(&default_style);
            let shown = if style.invisible {
                " ".repeat(chars)
            } else {
                text.to_string()
            };
            push_span(
                target,
                StyledSpan {
                    t: shown,
                    fg: style.fg.clone(),
                    bg: style.bg.clone(),
                    b: style.b,
                    d: style.d,
                    i: style.i,
                    u: style.u,
                    inv: style.inv,
                },
            );
            // `cell_width` is the span's total width, so the next free column
            // is its start plus that width — not width per character.
            col = column + width;
        }
    }
}

/// Turn a render-grid frame (`surface.read_screen_grid`) into styled rows.
/// Scrollback rows come first, then the active area; blank rows below both
/// the last content and the cursor are dropped so a tall pane does not
/// render as a wall of empty lines.
pub fn styled_from_grid(grid: &Value) -> StyledScreen {
    let columns = grid.get("columns").and_then(Value::as_u64).unwrap_or(0);
    let active_rows = grid.get("rows").and_then(Value::as_u64).unwrap_or(0) as usize;
    let scrollback_rows = grid
        .get("scrollback_rows")
        .and_then(Value::as_u64)
        .unwrap_or(0) as usize;
    let styles = grid_styles(grid);
    let mut rows: Vec<Vec<StyledSpan>> = vec![Vec::new(); scrollback_rows + active_rows];
    if let Some(spans) = grid.get("scrollback_spans") {
        place_spans(&mut rows, spans, 0, &styles);
    }
    if let Some(spans) = grid.get("row_spans") {
        place_spans(&mut rows, spans, scrollback_rows, &styles);
    }
    let cursor = grid.get("cursor").and_then(|c| {
        let visible = c.get("visible").and_then(Value::as_bool).unwrap_or(false);
        let row = c.get("row").and_then(Value::as_u64)? as usize + scrollback_rows;
        let col = c.get("column").and_then(Value::as_u64)? as usize;
        (visible && row < rows.len()).then_some((row, col))
    });
    let last_content = rows.iter().rposition(|r| {
        r.iter()
            .any(|s| !s.t.trim().is_empty() || s.bg.is_some() || s.inv)
    });
    let keep = match (last_content, cursor) {
        (Some(l), Some((c, _))) => l.max(c) + 1,
        (Some(l), None) => l + 1,
        (None, Some((c, _))) => c + 1,
        (None, None) => 0,
    };
    rows.truncate(keep);
    StyledScreen {
        rows,
        cursor,
        columns,
    }
}

async fn screen_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
    Query(q): Query<ScreenQuery>,
) -> ApiResult {
    let lines = match q.lines {
        None => DEFAULT_SCREEN_LINES,
        Some(n) if (MIN_SCREEN_LINES..=MAX_SCREEN_LINES).contains(&n) => n,
        Some(_) => {
            return Err(ApiError::bad_request(
                "invalid_lines",
                format!("lines must be between {MIN_SCREEN_LINES} and {MAX_SCREEN_LINES}"),
            ))
        }
    };
    let entry = live_entry(&state, &surface_id).await?;
    if entry.kind == TargetKind::Agent {
        // A native pane has no grid; `team.read` returns its transcript text.
        let result = app_call(
            &state,
            &entry,
            "team.read",
            json!({ "team_name": entry.team_name, "agent_name": entry.agent_name, "lines": lines }),
        )
        .await?;
        let text = result.get("text").and_then(Value::as_str).unwrap_or("");
        return Ok(Json(json!({
            "surface_id": entry.surface_id,
            "kind": entry.kind,
            "lines": lines,
            "format": "text",
            "text": text,
            "captured_at": remote::now_unix(),
        }))
        .into_response());
    }
    let styled = q.format.as_deref() == Some("styled");
    // An app that predates `surface.read_screen_grid` answers method_not_found;
    // fall through to the plain read and say so in `format` so the page can
    // tell the two apart.
    let styled_result = if styled {
        match app_call(
            &state,
            &entry,
            "surface.read_screen_grid",
            json!({ "surface_id": entry.surface_id, "scrollback_lines": lines }),
        )
        .await
        {
            Ok(result) => Some(result),
            Err(err) if err.rpc_code.as_deref() == Some("method_not_found") => {
                tracing::info!(
                    "mobile: app has no surface.read_screen_grid, serving plain text for {}",
                    entry.surface_id
                );
                None
            }
            Err(err) => return Err(err),
        }
    } else {
        None
    };
    if let Some(result) = styled_result {
        // Both kinds are GUI surfaces here; the leader's durable board only
        // matters for writes.
        let empty = json!({});
        let screen = styled_from_grid(result.get("grid").unwrap_or(&empty));
        return Ok(Json(json!({
            "surface_id": entry.surface_id,
            "kind": entry.kind,
            "lines": lines,
            "format": "styled",
            "columns": screen.columns,
            "rows": screen.rows,
            "cursor": screen.cursor.map(|(row, col)| json!({ "row": row, "col": col })),
            "captured_at": remote::now_unix(),
        }))
        .into_response());
    }
    let result = match entry.kind {
        // Handled above; kept explicit so a new kind cannot fall through.
        TargetKind::Agent => {
            return Err(ApiError::conflict(
                "not_a_terminal",
                "native agent panes have no screen",
            ))
        }
        TargetKind::Leader => {
            app_call(
                &state,
                &entry,
                "team.read",
                json!({
                    "team_name": entry.team_name,
                    "agent_name": "leader",
                    "lines": lines,
                }),
            )
            .await?
        }
        TargetKind::Pane => {
            app_call(
                &state,
                &entry,
                "surface.read_text",
                json!({
                    "surface_id": entry.surface_id,
                    "lines": lines,
                    "scrollback": true,
                }),
            )
            .await?
        }
    };
    let text = result.get("text").and_then(Value::as_str).unwrap_or("");
    Ok(Json(json!({
        "surface_id": entry.surface_id,
        "kind": entry.kind,
        "lines": lines,
        "format": "text",
        "styled_unavailable": styled,
        "text": text,
        "captured_at": remote::now_unix(),
    }))
    .into_response())
}

async fn requests_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
) -> ApiResult {
    let entry = live_entry(&state, &surface_id).await?;
    if entry.kind != TargetKind::Leader {
        return Err(ApiError::conflict(
            "not_leader",
            "durable requests exist only for leader targets",
        ));
    }
    // The app gates the board behind the leader pane's capability token;
    // `tm-agent remote on --leader` captured it from the pane environment.
    let mut params = json!({ "team_name": entry.team_name });
    if let Some(token) = &entry.leader_request_token {
        params["leader_request_token"] = json!(token);
    }
    let result = app_call(&state, &entry, "team.leader.request.list", params).await?;
    Ok(Json(json!({
        "surface_id": entry.surface_id,
        "team_name": entry.team_name,
        "count": result.get("count").cloned().unwrap_or(Value::Null),
        "requests": result.get("requests").cloned().unwrap_or_else(|| json!([])),
    }))
    .into_response())
}

#[derive(Deserialize)]
struct TextBody {
    text: String,
    #[serde(default)]
    request_id: Option<String>,
    #[serde(default)]
    mode: Option<String>,
    /// Terminal mode only types unless the page asks to submit; then the text
    /// and its Return travel as one `surface.send_turn`, so a separate Enter
    /// cannot race the paste it belongs to.
    #[serde(default)]
    submit: bool,
}

fn text_receipt(
    surface_id: &str,
    kind: &str,
    request_id: Option<&str>,
    state: TextState,
    deduplicated: bool,
) -> Value {
    json!({
        "surface_id": surface_id, "kind": kind, "request_id": request_id,
        "state": state, "delivered": state == TextState::Delivered,
        "deduplicated": deduplicated,
    })
}

fn agent_text_state(result: &Value) -> Result<TextState, ApiError> {
    if result["delivery_scope"] == "peer_transport_failed"
        || result["text_delivered"] == false
        || result["sent"] == false
    {
        return Err(unconfirmed_text_error());
    }
    Ok(TextState::Submitted)
}

fn unconfirmed_text_error() -> ApiError {
    ApiError::new(
        StatusCode::BAD_GATEWAY,
        "text_submission_failed",
        "the app did not confirm submission to the agent transport",
    )
}

fn pane_text_state(chat_mode: bool, result: &Value) -> TextState {
    if chat_mode || result["queued"] == true {
        TextState::Submitted
    } else {
        TextState::Delivered
    }
}

fn matching_mesh_recipient(
    entry: &Entry,
    team_status: &Value,
    catalog: &Value,
) -> Result<Value, ApiError> {
    let unavailable = || {
        ApiError::conflict(
            "mesh_recipient_unavailable",
            "exposed pane has no exact mesh recipient",
        )
    };
    let surface_id = uuid::Uuid::parse_str(&entry.surface_id).map_err(|_| unavailable())?;
    let Some(agent_name) = entry.agent_name.as_deref() else {
        return Err(unavailable());
    };
    let Some(team_name) = entry.team_name.as_deref() else {
        return Err(unavailable());
    };
    let mut members = team_status["agents"]
        .as_array()
        .ok_or_else(unavailable)?
        .iter()
        .filter(|member| {
            member["name"] == agent_name
                && member["panel_id"]
                    .as_str()
                    .and_then(|id| uuid::Uuid::parse_str(id).ok())
                    == Some(surface_id)
        });
    let member = members.next().ok_or_else(unavailable)?;
    if members.next().is_some() {
        return Err(unavailable());
    }
    let agent_id = member["agent_instance_id"]
        .as_str()
        .filter(|id| !id.is_empty())
        .ok_or_else(unavailable)?;
    let mut recipients = catalog["recipients"]
        .as_array()
        .ok_or_else(unavailable)?
        .iter()
        .filter(|row| {
            row["agent_id"] == agent_id
                && row["team_name"] == team_name
                && row["agent_name"] == agent_name
                && row["role"] == "member"
        });
    let recipient = recipients.next().ok_or_else(unavailable)?;
    if recipients.next().is_some()
        || !recipient
            .get("host_key")
            .is_some_and(|key| key.is_null() || key.is_string())
    {
        return Err(unavailable());
    }
    Ok(recipient.clone())
}

async fn mesh_recipient(state: &MobileState, entry: &Entry) -> Result<Value, ApiError> {
    if entry.kind != TargetKind::Agent || entry.app_socket.is_none() {
        return Err(ApiError::conflict(
            "mesh_recipient_unavailable",
            "mesh requires an exposed managed agent",
        ));
    }
    let params = json!({"team_name": entry.team_name});
    let status = app_call(state, entry, "team.status", params.clone()).await?;
    let catalog = app_call(state, entry, "team.recipients", params).await?;
    let current = live_entry(state, &entry.surface_id).await?;
    if current.created_at != entry.created_at
        || current.kind != entry.kind
        || current.app_socket != entry.app_socket
        || current.team_name != entry.team_name
        || current.agent_name != entry.agent_name
    {
        return Err(ApiError::conflict(
            "mesh_recipient_unavailable",
            "exposure changed during lookup",
        ));
    }
    matching_mesh_recipient(&current, &status, &catalog)
}

async fn mesh_recipient_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
) -> ApiResult {
    let entry = live_entry(&state, &surface_id).await?;
    let recipient = mesh_recipient(&state, &entry).await?;
    Ok(Json(json!({
        "host": recipient["host"], "agent_name": recipient["agent_name"],
        "can_receive": recipient["can_receive"],
        "unavailable_reason": recipient["unavailable_reason"],
    }))
    .into_response())
}

fn mesh_receipt_state(result: &Value) -> Result<TextState, ApiError> {
    match result["state"].as_str() {
        Some("submitted") => Ok(TextState::Submitted),
        Some("delivered") => Ok(TextState::Delivered),
        _ => Err(unconfirmed_text_error()),
    }
}

async fn text_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
    axum::Extension(caller): axum::Extension<Caller>,
    Json(body): Json<TextBody>,
) -> Response {
    submit_text_detached(state, surface_id, caller, body, false).await
}

async fn mesh_text_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
    axum::Extension(caller): axum::Extension<Caller>,
    Json(body): Json<TextBody>,
) -> Response {
    submit_text_detached(state, surface_id, caller, body, true).await
}

async fn submit_text_detached(
    state: SharedState,
    surface_id: String,
    caller: Caller,
    body: TextBody,
    mesh: bool,
) -> Response {
    text_http_response(detached(submit_text(state, surface_id, caller, body, mesh)).await)
}

/// The app makes a send with a `once_id` once. This daemon's own record of it
/// ends when the daemon is replaced or stops waiting for the app.
fn with_once_id(mut params: Value, request_id: Option<&str>) -> Value {
    if let Some(id) = request_id {
        params["once_id"] = json!(id);
    }
    params
}

fn text_http_response(result: ApiResult) -> Response {
    match result {
        Ok(response) => response,
        Err(error) => (
            error.status,
            Json(json!({
                "state": "failed", "delivered": false,
                "error": { "code": error.code, "message": error.message },
            })),
        )
            .into_response(),
    }
}

async fn submit_text(
    state: SharedState,
    surface_id: String,
    caller: Caller,
    body: TextBody,
    mesh: bool,
) -> ApiResult {
    if body.text.trim().is_empty() {
        return Err(ApiError::bad_request(
            "empty_text",
            "text must not be empty",
        ));
    }
    let request_id = body
        .request_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    if let Some(id) = request_id.as_deref() {
        if id.len() > 128
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return Err(ApiError::bad_request(
                "invalid_request_id",
                "request_id must be alphanumeric, '-' or '_' (max 128)",
            ));
        }
    }
    let entry = live_entry(&state, &surface_id).await?;
    if mesh && entry.kind != TargetKind::Agent {
        return Err(ApiError::conflict(
            "mesh_recipient_unavailable",
            "mesh requires an exposed managed agent",
        ));
    }
    state.refuse_while_model_busy(&entry.surface_id)?;
    tracing::info!(
        "mobile: text by {} to {} ({:?}, {} bytes)",
        caller.0,
        entry.surface_id,
        entry.kind,
        body.text.len()
    );
    match entry.kind {
        TargetKind::Agent => {
            if let Some(id) = &request_id {
                match state.reserve_request(&entry.surface_id, id) {
                    DedupeAdmission::New => {}
                    DedupeAdmission::Accepted(receipt) => {
                        return Ok(Json(text_receipt(
                            &entry.surface_id,
                            "agent",
                            Some(id),
                            receipt,
                            true,
                        ))
                        .into_response())
                    }
                    DedupeAdmission::Unconfirmed => return Err(unconfirmed_text_error()),
                    DedupeAdmission::Pending => {
                        return Err(ApiError::conflict(
                            "request_in_flight",
                            "a request with this id is still being submitted",
                        ))
                    }
                }
            }
            let (method, params) = if mesh {
                let address = match mesh_recipient(&state, &entry).await {
                    Ok(address) => address,
                    Err(error) => {
                        if let Some(id) = request_id.as_deref() {
                            state.forget_request(&entry.surface_id, id);
                        }
                        return Err(error);
                    }
                };
                let mut params = json!({
                    "team_name": address["team_name"], "agent_id": address["agent_id"],
                    "host_key": address["host_key"], "text": body.text,
                });
                if let Some(id) = request_id
                    .as_deref()
                    .filter(|id| id.len() == 36 && uuid::Uuid::parse_str(id).is_ok())
                {
                    params["request_id"] = json!(id);
                }
                ("team.mesh.send", params)
            } else {
                (
                    "team.send",
                    json!({
                        "team_name": entry.team_name, "agent_name": entry.agent_name, "text": body.text,
                    }),
                )
            };
            let params = with_once_id(params, request_id.as_deref());
            let result = app_call(&state, &entry, method, params).await;
            let result = match result {
                Ok(result) => result,
                Err(error) => {
                    if let Some(id) = request_id.as_deref() {
                        let unconfirmed_mesh = mesh
                            && error.status == StatusCode::BAD_GATEWAY
                            && (error.rpc_code.is_none()
                                || matches!(
                                    error.message.as_str(),
                                    "mesh_send_failed: mesh_transport_unavailable"
                                        | "mesh_send_failed: invalid_mesh_receipt"
                                ));
                        if unconfirmed_mesh {
                            state.commit_request(&entry.surface_id, id, None);
                        } else {
                            state.forget_request(&entry.surface_id, id);
                        }
                    }
                    return Err(error);
                }
            };
            let receipt = if mesh {
                mesh_receipt_state(&result)
            } else {
                agent_text_state(&result)
            };
            // An unconfirmed write can already be at the receiving host. Keep
            // the request id reserved for its original result on a retry.
            if let Some(id) = request_id.as_deref() {
                if result["delivery_scope"] == "peer_transport_failed" {
                    state.forget_request(&entry.surface_id, id);
                } else {
                    state.commit_request(&entry.surface_id, id, receipt.as_ref().ok().copied());
                }
            }
            let mut response = text_receipt(
                &entry.surface_id,
                "agent",
                request_id.as_deref(),
                receipt?,
                result["already_done"] == true,
            );
            response["delivery_scope"] =
                result.get("delivery_scope").cloned().unwrap_or(Value::Null);
            Ok((StatusCode::ACCEPTED, Json(response)).into_response())
        }
        TargetKind::Leader => {
            let mut params = json!({ "team_name": entry.team_name, "text": body.text });
            if let Some(id) = &request_id {
                params["request_id"] = json!(id);
            }
            let result = app_call(&state, &entry, "team.leader.send", params).await?;
            let pick = |k: &str| result.get(k).cloned().unwrap_or(Value::Null);
            Ok((
                StatusCode::ACCEPTED,
                Json(json!({
                    "surface_id": entry.surface_id,
                    "kind": "leader",
                    "state": TextState::Submitted,
                    "delivered": false,
                    "request_id": pick("request_id"),
                    "stored": pick("stored"),
                    "wake_dispatched": pick("wake_dispatched"),
                    "request_replayed": pick("request_replayed"),
                    "claimed_by_leader": pick("claimed_by_leader"),
                })),
            )
                .into_response())
        }
        TargetKind::Pane => {
            let chat_mode = body.mode.as_deref() == Some("chat");
            if entry.keys == KeysPolicy::None {
                return Err(ApiError::forbidden(
                    "keys_disabled",
                    "terminal input is disabled with keys=none",
                ));
            }
            // Same capability answer the page was given by `target_json` and
            // that `transcript_handler` reads by: a pane exposed with `/rc on`
            // carries `chat_capable: false` on the record, and only the
            // resolved session says the CLI is there. Reading the raw field
            // here let the page show a Chat tab and a live transcript it could
            // not send a turn into.
            if chat_mode && !state.chat_capable(&entry) {
                return Err(ApiError::conflict(
                    "chat_unavailable",
                    "this terminal has no supported CLI session",
                ));
            }
            if let Some(id) = &request_id {
                match state.reserve_request(&entry.surface_id, id) {
                    DedupeAdmission::New => {}
                    DedupeAdmission::Accepted(receipt) => {
                        return Ok(Json(text_receipt(
                            &entry.surface_id,
                            "pane",
                            Some(id),
                            receipt,
                            true,
                        ))
                        .into_response())
                    }
                    DedupeAdmission::Unconfirmed => return Err(unconfirmed_text_error()),
                    DedupeAdmission::Pending => {
                        return Err(ApiError::conflict(
                            "request_in_flight",
                            "a request with this id is still being submitted",
                        ))
                    }
                }
            }
            let method = if chat_mode || body.submit {
                "surface.send_turn"
            } else {
                "surface.send_text"
            };
            let params = with_once_id(
                json!({ "surface_id": entry.surface_id, "text": body.text }),
                request_id.as_deref(),
            );
            let (receipt, already_done) = match app_call(&state, &entry, method, params).await {
                Ok(result) => (
                    pane_text_state(chat_mode, &result),
                    result["already_done"] == true,
                ),
                Err(error) => {
                    if let Some(id) = request_id.as_deref() {
                        state.forget_request(&entry.surface_id, id);
                    }
                    return Err(error);
                }
            };
            if let Some(id) = request_id.as_deref() {
                state.commit_request(&entry.surface_id, id, Some(receipt));
            }
            let mut response = text_receipt(
                &entry.surface_id,
                "pane",
                request_id.as_deref(),
                receipt,
                already_done,
            );
            response["mode"] = json!(if chat_mode { "chat" } else { "terminal" });
            Ok(Json(response).into_response())
        }
    }
}

impl MobileState {
    /// Keep retries within the request window tied to their original submission.
    fn reserve_request(&self, surface_id: &str, request_id: &str) -> DedupeAdmission {
        let key = format!("{surface_id}\u{0}{request_id}");
        let now = Instant::now();
        let mut seen = self.dedupe.lock().unwrap();
        seen.retain(|_, (first, _)| now.duration_since(*first) < DEDUPE_WINDOW);
        if let Some((_, state)) = seen.get(&key) {
            return match state {
                DedupeState::Accepted(receipt) => DedupeAdmission::Accepted(*receipt),
                DedupeState::Unconfirmed => DedupeAdmission::Unconfirmed,
                DedupeState::Pending => DedupeAdmission::Pending,
            };
        }
        seen.insert(key, (now, DedupeState::Pending));
        DedupeAdmission::New
    }

    fn commit_request(&self, surface_id: &str, request_id: &str, receipt: Option<TextState>) {
        let key = format!("{surface_id}\u{0}{request_id}");
        if let Some((_, state)) = self.dedupe.lock().unwrap().get_mut(&key) {
            *state = receipt.map_or(DedupeState::Unconfirmed, DedupeState::Accepted);
        }
    }

    fn forget_request(&self, surface_id: &str, request_id: &str) {
        let key = format!("{surface_id}\u{0}{request_id}");
        self.dedupe.lock().unwrap().remove(&key);
    }
}

#[cfg(test)]
mod text_receipt_tests {
    use super::*;

    #[test]
    fn chat_transport_acceptance_is_only_submission() {
        for scope in [
            "transport_write",
            "queued_local",
            "peer_transport_write",
            "peer_transport_queued",
        ] {
            let state = agent_text_state(&json!({"delivery_scope": scope, "text_delivered": true}))
                .unwrap();
            let receipt = text_receipt("agent", "agent", Some("r"), state, false);
            assert_eq!(receipt["state"], "submitted");
            assert_eq!(receipt["delivered"], false);
        }
        assert!(pane_text_state(true, &json!({"submitted": true})) == TextState::Submitted);
    }

    #[test]
    fn explicit_app_failure_has_an_error_and_terminal_queue_is_only_submission() {
        for result in [
            json!({"delivery_scope": "peer_transport_failed"}),
            json!({"text_delivered": false}),
            json!({"sent": false}),
        ] {
            let error = agent_text_state(&result).err().unwrap();
            assert_eq!(error.status, StatusCode::BAD_GATEWAY);
            assert_eq!(error.code, "text_submission_failed");
        }
        assert!(pane_text_state(false, &json!({"queued": true})) == TextState::Submitted);
        let state = pane_text_state(false, &json!({"queued": false}));
        let receipt = text_receipt("pane", "pane", Some("r"), state, false);
        assert_eq!(receipt["state"], "delivered");
        assert_eq!(receipt["delivered"], true);
    }

    #[test]
    fn repeated_request_keeps_its_original_receipt() {
        let state = new_state(
            MobileConfig {
                addr: "127.0.0.1:0".parse().unwrap(),
                auth: AuthMode::Loopback,
                allowed_logins: BTreeSet::new(),
            },
            remote::new_registry(),
            None,
            None,
        );
        assert!(matches!(
            state.reserve_request("pane", "r"),
            DedupeAdmission::New
        ));
        state.commit_request("pane", "r", Some(TextState::Submitted));
        let DedupeAdmission::Accepted(receipt) = state.reserve_request("pane", "r") else {
            panic!("expected cached submission");
        };
        assert_eq!(
            text_receipt("pane", "pane", Some("r"), receipt, true)["state"],
            "submitted"
        );
        assert!(matches!(
            state.reserve_request("pane", "unconfirmed"),
            DedupeAdmission::New
        ));
        state.commit_request("pane", "unconfirmed", None);
        assert!(matches!(
            state.reserve_request("pane", "unconfirmed"),
            DedupeAdmission::Unconfirmed
        ));
    }
}

#[derive(Deserialize)]
struct TranscriptQuery {
    #[serde(default)]
    limit: Option<u32>,
    /// The `revision` of the entries the caller already holds.
    #[serde(default)]
    have: Option<String>,
}

/// Names a list of entries by its content, so that it holds across a daemon
/// that restarts and for entries that the app or another host sent.
fn entries_revision(entries: &Value) -> String {
    let bytes = serde_json::to_vec(entries).unwrap_or_default();
    blake3::hash(&bytes).to_hex()[..32].to_string()
}

/// Structured conversation for a native agent or a terminal-backed Claude /
/// Codex session. The local pane stays a terminal; only this view is chat.
async fn transcript_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
    Query(q): Query<TranscriptQuery>,
) -> ApiResult {
    let mut entry = live_entry(&state, &surface_id).await?;
    if !state.chat_capable(&entry) {
        return Err(ApiError::conflict(
            "not_an_agent",
            "this target has no structured conversation; use /screen",
        ));
    }
    // Read the session back onto the entry so the blocking reader below needs
    // to know nothing about where it came from. A record that already carried
    // one is left exactly as it was.
    if entry.session_id.is_none() || entry.agent_cli.is_empty() {
        if let Some(session) = state.resolved_session(&entry) {
            entry.session_id = session.session_id.or(entry.session_id.take());
            entry.agent_cli = session.cli;
        }
    }
    let limit = q.limit.unwrap_or(200).clamp(1, 2000);
    let (result, terminal_running) = if entry.kind == TargetKind::Agent {
        let value = app_call(
            &state,
            &entry,
            "team.agent.transcript",
            json!({ "team_name": entry.team_name, "agent_name": entry.agent_name, "limit": limit }),
        )
        .await?;
        (value, None)
    } else {
        let surfaces = app_call(
            &state,
            &entry,
            "surface.list",
            json!({ "surface_id": entry.surface_id }),
        )
        .await?;
        let running = surface_roster_contains(&surfaces, &entry.surface_id);
        let session_entry = entry.clone();
        let mut value = if !session_entry.remote_pane {
            tokio::task::spawn_blocking(move || {
                session_transcript(
                    &session_entry.agent_cli,
                    session_entry.session_id.as_deref(),
                    &session_entry.cwd,
                    limit as usize,
                )
            })
            .await
            .map_err(|e| {
                ApiError::conflict("session_unavailable", format!("session reader failed: {e}"))
            })??
        } else {
            // A relay pane: the log lives on the host that owns the surface,
            // and the app can ask it over the pane's own peer session.
            app_call(
                &state,
                &entry,
                "peer.surface.transcript",
                json!({ "surface_id": entry.surface_id, "limit": limit }),
            )
            .await?
        };
        // The log reads idle between a finished tool and the next step; the
        // CLI's own working line on screen is the ground truth. A failed read
        // leaves the log's answer standing.
        if running && value.get("in_flight").and_then(Value::as_bool) == Some(false) {
            let driver = AppDriver::new(&state, &entry);
            if let Ok(screen) = driver.read_screen().await {
                // An approval question halts both the log and the spinner
                // while it waits for a person; it is still the same turn.
                if mobile_model::screen_busy(model_tui(&entry), &screen)
                    || mobile_model::approval_prompt(prompt_tui(&entry), &screen).is_some()
                {
                    value["in_flight"] = Value::Bool(true);
                }
            }
        }
        (value, Some(running))
    };
    let pick = |k: &str| result.get(k).cloned().unwrap_or(Value::Null);
    let entries = result.get("entries").cloned().unwrap_or_else(|| json!([]));
    let revision = entries_revision(&entries);
    let unchanged = q.have.as_deref() == Some(revision.as_str());
    let mut body = json!({
        "surface_id": entry.surface_id,
        "kind": "agent",
        "terminal_backed": entry.kind == TargetKind::Pane,
        "team_name": entry.team_name,
        "agent_name": entry.agent_name,
        "running": terminal_running.map(Value::Bool).unwrap_or_else(|| pick("running")),
        "thinking": pick("thinking"),
        "in_flight": pick("in_flight"),
        "summary": pick("summary"),
        "total": pick("total"),
        "revision": revision,
        "captured_at": remote::now_unix(),
    });
    if unchanged {
        body["unchanged"] = Value::Bool(true);
    } else {
        body["entries"] = entries;
    }
    Ok(Json(body).into_response())
}

/// `kind=agent`: stop the agent's current turn (`team.interrupt`).
async fn interrupt_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
    axum::Extension(caller): axum::Extension<Caller>,
) -> ApiResult {
    let entry = live_entry(&state, &surface_id).await?;
    // Same capability answer `/api/targets` and `/text` already use: a
    // terminal-backed pane running a hand-started CLI carries
    // `chat_capable: false` on the raw record, and only the resolved session
    // knows better. Reading the raw field here left the page's Interrupt
    // button, which `/api/targets` had just told it to show, come back
    // `not_an_agent` on every terminal-backed chat.
    if !state.chat_capable(&entry) {
        return Err(ApiError::conflict(
            "not_an_agent",
            "interrupt exists only for native agent targets; send the C-c key instead",
        ));
    }
    if entry.kind == TargetKind::Pane && entry.keys == KeysPolicy::None {
        return Err(ApiError::forbidden(
            "keys_disabled",
            "terminal-backed chat interrupt is disabled with keys=none",
        ));
    }
    tracing::info!("mobile: interrupt by {} to {}", caller.0, entry.surface_id);
    let result = if entry.kind == TargetKind::Agent {
        app_call(
            &state,
            &entry,
            "team.interrupt",
            json!({ "team_name": entry.team_name, "agent_name": entry.agent_name }),
        )
        .await?
    } else {
        app_call(
            &state,
            &entry,
            "surface.send_key",
            json!({ "surface_id": entry.surface_id, "key": "ctrl-c" }),
        )
        .await?
    };
    Ok(Json(json!({
        "surface_id": entry.surface_id,
        "interrupted": result.get("interrupted").cloned().unwrap_or(json!(true)),
    }))
    .into_response())
}

/// How a safe key reaches a GUI surface: a named key the app understands
/// (`surface.send_key`) or literal bytes typed as text (`surface.send_text`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GuiKey {
    Named(&'static str),
    Text(&'static str),
}

/// Exact-match mapping for the safe allowlist. Every non-printable key is a
/// named key event (`surface.send_key`) so Ghostty encodes it for the
/// keyboard protocol the pane negotiated; raw CSI bytes through the text
/// path reach a plain shell but not a kitty-protocol TUI such as Claude Code.
pub fn gui_key(key: &str) -> Option<GuiKey> {
    Some(match key {
        "Enter" => GuiKey::Named("enter"),
        "Escape" => GuiKey::Named("escape"),
        "Tab" => GuiKey::Named("tab"),
        "Backspace" => GuiKey::Named("backspace"),
        "C-c" => GuiKey::Named("ctrl-c"),
        "Up" => GuiKey::Named("up"),
        "Down" => GuiKey::Named("down"),
        "Right" => GuiKey::Named("right"),
        "Left" => GuiKey::Named("left"),
        "y" => GuiKey::Text("y"),
        "n" => GuiKey::Text("n"),
        "1" => GuiKey::Text("1"),
        "2" => GuiKey::Text("2"),
        "3" => GuiKey::Text("3"),
        "4" => GuiKey::Text("4"),
        "5" => GuiKey::Text("5"),
        "6" => GuiKey::Text("6"),
        "7" => GuiKey::Text("7"),
        "8" => GuiKey::Text("8"),
        "9" => GuiKey::Text("9"),
        _ => return None,
    })
}

#[derive(Deserialize)]
struct KeyBody {
    key: String,
}

async fn key_handler(
    State(state): State<SharedState>,
    Path(surface_id): Path<String>,
    axum::Extension(caller): axum::Extension<Caller>,
    Json(body): Json<KeyBody>,
) -> ApiResult {
    let key = body.key.trim();
    let entry = live_entry(&state, &surface_id).await?;
    state.refuse_while_model_busy(&entry.surface_id)?;
    if entry.kind == TargetKind::Agent {
        return Err(ApiError::conflict(
            "not_a_terminal",
            "native agent panes take turns, not keys; use /text or /interrupt",
        ));
    }
    if entry.keys == KeysPolicy::None {
        return Err(ApiError::forbidden(
            "keys_disabled",
            "this target was exposed with keys=none",
        ));
    }
    let Some(mapped) = gui_key(key) else {
        return Err(ApiError::forbidden(
            "key_not_allowed",
            format!("key is not in the safe allowlist: {}", SAFE_KEYS.join(" ")),
        ));
    };
    tracing::info!("mobile: key {key} by {} to {}", caller.0, entry.surface_id);
    match mapped {
        GuiKey::Named(name) => {
            app_call(
                &state,
                &entry,
                "surface.send_key",
                json!({ "surface_id": entry.surface_id, "key": name }),
            )
            .await?;
        }
        GuiKey::Text(text) => {
            app_call(
                &state,
                &entry,
                "surface.send_text",
                json!({ "surface_id": entry.surface_id, "text": text }),
            )
            .await?;
        }
    }
    Ok(Json(json!({
        "surface_id": entry.surface_id,
        "key": key,
        "delivered": true,
    }))
    .into_response())
}

#[cfg(test)]
mod claude_session_path_tests {
    use super::*;

    /// Claude names a project directory by turning every character that is
    /// not an ASCII letter or digit into `-`, so `fab_refactoring` is stored
    /// as `fab-refactoring`.
    #[test]
    fn a_session_in_a_directory_with_an_underscore_is_found() {
        let projects = tempfile::tempdir().expect("tempdir");
        let dir = projects.path().join("-w-fab-refactoring-loop-ctl");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("s1.jsonl"), b"{}\n").unwrap();
        let path = claude_session_path_in(projects.path(), "/w/fab_refactoring/loop-ctl", "s1")
            .expect("the session log is found");
        assert_eq!(path, dir.join("s1.jsonl"));
    }

    /// A session whose log Claude has not written yet stays the fresh-session
    /// answer the phone shows as "send the first message".
    #[test]
    fn a_session_without_a_log_is_unavailable() {
        let projects = tempfile::tempdir().expect("tempdir");
        let err = claude_session_path_in(projects.path(), "/w/app", "s1")
            .and_then(|path| tail_json_lines(&path).map(|_| path))
            .expect_err("nothing to read");
        assert_eq!(err.code, "session_unavailable");
    }
}
