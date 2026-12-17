//! Property tests for the surface admission gate a daemon replacement closes.
//!
//! tear-pbt generates sequences of ensures over the three admission paths, an
//! admission close, and races that start an ensure and the close together on
//! two threads, and runs them against a real `PeerHost`. Invariants:
//! - an ensure before the close is admitted, and one after it is refused
//!   with `EnsureError::Closing`, which an app retries against the next
//!   daemon; a race gets one of the two;
//! - no surface appears after the close: the live set equals the set the close
//!   saw while it held the admission lock, which is what a handoff carries.
//!
//! tear does not order tokio tasks or OS threads, so a race's interleaving is
//! the OS's: a race failure replays from its token only some of the time.

use std::collections::BTreeSet;
use std::sync::{Arc, Mutex, OnceLock};

use tear_pbt::prelude::*;

use super::layout::{PeerHost, USER_SHELL_KEY_PREFIX};
use super::surface::{EnsureError, EnsureRestartPolicy, PtyManager, SurfaceKind, SurfaceSpec};

#[derive(Clone, Copy, Debug, Arbitrary)]
enum Path {
    Plain,
    WithEnv,
    /// The agent path in connection.rs: admission is checked around the pty call.
    Guarded,
}

#[derive(Clone, Copy, Debug, Arbitrary)]
enum Action {
    Ensure(Path),
    Close,
    /// An ensure and the close started together on two threads.
    Race(Path),
}

type Seen = Mutex<Option<BTreeSet<Vec<u8>>>>;

fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| tokio::runtime::Runtime::new().unwrap())
}

fn spec() -> SurfaceSpec {
    SurfaceSpec {
        cwd: "/tmp".into(),
        executable: "/bin/cat".into(),
        args: Vec::new(),
        restart_policy: EnsureRestartPolicy::Never,
        kind: SurfaceKind::Pty,
        agent_cli: String::new(),
    }
}

fn ensure(host: &Arc<PeerHost>, path: Path, step: usize) -> Result<(), EnsureError> {
    let key = format!("{USER_SHELL_KEY_PREFIX}admission-{step}");
    let env = vec![("TERMMESH_ADMISSION_STEP".to_string(), step.to_string())];
    match path {
        Path::Plain => host.ensure_surface(&key, &spec()).map(|_| ()),
        Path::WithEnv => host
            .ensure_surface_with_env(&key, &spec(), &env)
            .map(|_| ()),
        Path::Guarded => host
            .with_open_surface_admission(|| host.pty.ensure_with_env(&key, &spec(), &env))
            .unwrap_or(Err(EnsureError::Closing))
            .map(|_| ()),
    }
}

fn live(host: &PeerHost) -> BTreeSet<Vec<u8>> {
    host.pty
        .list()
        .iter()
        .map(|s| s.surface_id.clone())
        .collect()
}

fn close(host: &PeerHost, seen: &Seen) {
    host.evaluate_surface_admission(|| {
        seen.lock().unwrap().get_or_insert_with(|| live(host));
        true
    });
}

fn violation(host: &Arc<PeerHost>, actions: &[Action]) -> Option<String> {
    let seen: Seen = Mutex::new(None);
    for (step, action) in actions.iter().enumerate() {
        let closed_before = seen.lock().unwrap().is_some();
        let result = match *action {
            Action::Ensure(path) => ensure(host, path, step),
            Action::Close => {
                close(host, &seen);
                continue;
            }
            Action::Race(path) => std::thread::scope(|scope| {
                let seen = &seen;
                let ensured = scope.spawn(move || {
                    let _rt = runtime().enter();
                    ensure(host, path, step)
                });
                scope.spawn(move || close(host, seen));
                ensured.join().unwrap()
            }),
        };
        // A spawn failure (the exec handshake timing out on a loaded machine)
        // is the pty's answer, not the gate's, so it passes while admission
        // is open. A race may land on either side of the close.
        let allowed = match (*action, closed_before) {
            (_, true) => matches!(result, Err(EnsureError::Closing)),
            (Action::Race(_), false) => matches!(
                result,
                Ok(()) | Err(EnsureError::Closing) | Err(EnsureError::Spawn(_))
            ),
            _ => matches!(result, Ok(()) | Err(EnsureError::Spawn(_))),
        };
        if !allowed {
            let when = if closed_before { "after" } else { "before" };
            return Some(format!(
                "step {step} {action:?} {when} the close got {result:?}"
            ));
        }
    }
    let at_close = seen.lock().unwrap().clone()?;
    let now = live(host);
    (now != at_close).then(|| {
        format!(
            "{} surface(s) appeared after the close (the close saw {}, {} live)",
            now.difference(&at_close).count(),
            at_close.len(),
            now.len()
        )
    })
}

fn run(actions: &[Action]) -> Option<String> {
    let _rt = runtime().enter();
    let host = Arc::new(PeerHost::new(Arc::new(PtyManager::new())));
    let found = violation(&host, actions);
    for surface in host.pty.list() {
        let _ = host.terminate_surface(&surface.surface_id);
    }
    found
}

#[test]
fn no_surface_is_admitted_after_the_admission_closes() {
    property(
        gens::vec(Action::arbitrary(), 1..=6),
        |_cx, actions: Vec<Action>| {
            if let Some(message) = run(&actions) {
                panic!("{message}");
            }
        },
    )
    .runs(100)
    .failure_dir("none")
    .check();
}
