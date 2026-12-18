//! Shutdown instrumentation and the watchdog that bounds teardown.
//!
//! Restarts used to hand the daemon to `systemd`'s `TimeoutStopSec`: the
//! teardown stopped somewhere past `agent sessions terminated` with no log
//! naming the step, and on another host the SIGTERM receipt itself never
//! appeared. Neither shape was diagnosable, because every step was unnamed
//! and unbounded, and every bound that did exist lived on the same runtime
//! that had stopped making progress.
//!
//! So the bound lives on a plain OS thread instead. It learns that a stop
//! was requested from a raw signal handler rather than from the runtime,
//! reports which named step was in flight, and exits on its own once the
//! budget is spent. The relay is then unavailable for the budget rather than
//! for `TimeoutStopSec`, and the journal names the step to fix.

use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

pub(crate) const FORCED_EXIT_CODE: i32 = 2;

/// Teardown steps, in the order `main` runs them. `STEP_NAMES` is indexed by
/// the values below, so the two must stay in sync.
pub const STEP_IDLE: usize = 0;
pub const STEP_HEADLESS: usize = 1;
pub const STEP_AGENTS: usize = 2;
pub const STEP_RESUME: usize = 3;
pub const STEP_SERVERS: usize = 4;
pub const STEP_DONE: usize = 5;

const STEP_NAMES: [&str; 6] = [
    "idle",
    "headless agent termination",
    "agent session termination",
    "stopped process resume",
    "server join",
    "complete",
];

fn step_name(step: usize) -> &'static str {
    STEP_NAMES.get(step).copied().unwrap_or("unknown")
}

/// Monotonic base for every timestamp this module stores. Storing millis
/// since this instant keeps the shared state lock-free, which is what lets
/// the watchdog thread read it while the runtime is wedged.
static BASE: OnceLock<Instant> = OnceLock::new();

/// Current teardown step, or `STEP_IDLE` before a stop is requested.
static STEP: AtomicUsize = AtomicUsize::new(STEP_IDLE);
/// When the current step started, in millis since `BASE`.
static STEP_AT: AtomicU64 = AtomicU64::new(0);
/// When teardown began, in millis since `BASE`. Zero means it has not begun.
static SHUTDOWN_AT: AtomicU64 = AtomicU64::new(0);
/// Last runtime heartbeat, in millis since `BASE`.
static HEARTBEAT: AtomicU64 = AtomicU64::new(0);
/// Set by the raw SIGTERM/SIGINT handler. The watchdog trusts this even when
/// the runtime never delivers the signal to its own listener.
static SIGNALLED: AtomicBool = AtomicBool::new(false);
/// The first stop signal and the pid that sent it, for the exit record. One
/// word holds both so a reader never sees the signal without its sender.
static STOP_SIGNAL: AtomicU64 = AtomicU64::new(0);
static EXITING: AtomicBool = AtomicBool::new(false);
/// Teardown fault injection, read once at `install`.
static STALL: OnceLock<Option<Stall>> = OnceLock::new();

/// What `TERMMESH_SHUTDOWN_STALL` wedges.
///
/// A teardown bound is only worth what it does when a step stops returning,
/// and no ordinary daemon state produces that. This names the two shapes the
/// production hangs took, so a test can reproduce each one.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Stall {
    /// The named step's future never completes. The step's own limit ends it
    /// and teardown carries on, which is the 2026-08-25 shape: the log stopped
    /// after one step and the rest never ran.
    Step(usize),
    /// The thread running teardown blocks past the budget. Other workers keep
    /// polling — the runtime is multi-threaded, so timers elsewhere still fire
    /// — but nothing advances teardown itself, so none of its own per-step
    /// bounds is ever reached. This is the 2026-08-27 shape, where not even
    /// the SIGTERM receipt was logged: only an off-runtime bound can end it.
    Teardown,
}

/// Read `TERMMESH_SHUTDOWN_STALL`. An unrecognized value injects nothing, so a
/// typo cannot silently wedge a production daemon.
///
/// A release build never injects at all, whatever the variable says. Rejecting
/// typos is not enough protection for a correctly spelled one: the daemon
/// inherits its GUI owner's environment, so a variable left over from a test
/// run would make every later shutdown spend the whole budget and exit with a
/// failure status, and nothing in normal operation would explain why.
#[cfg(not(debug_assertions))]
fn parse_stall(_value: &str) -> Option<Stall> {
    None
}

#[cfg(debug_assertions)]
fn parse_stall(value: &str) -> Option<Stall> {
    match value.trim() {
        "" | "0" | "off" => None,
        "teardown" | "runtime" => Some(Stall::Teardown),
        "headless" => Some(Stall::Step(STEP_HEADLESS)),
        "agents" => Some(Stall::Step(STEP_AGENTS)),
        "resume" => Some(Stall::Step(STEP_RESUME)),
        "servers" => Some(Stall::Step(STEP_SERVERS)),
        _ => None,
    }
}

/// The injected stall, or None. Always None unless the environment asked.
pub fn stall() -> Option<Stall> {
    STALL.get().copied().flatten()
}

/// Block the thread running teardown past `budget`.
///
/// Reproduces a teardown that makes no progress at all. It does not stop the
/// runtime — other workers keep polling, and the heartbeat keeps ticking — it
/// stops the one path that would reach a per-step bound, so the process may
/// only end through the off-runtime hard-exit thread.
pub fn wedge_teardown(budget: Duration) {
    let hold = budget.saturating_mul(3);
    tracing::warn!(
        "teardown wedged for {}s by TERMMESH_SHUTDOWN_STALL",
        hold.as_secs()
    );
    std::thread::sleep(hold);
}

fn now_ms() -> u64 {
    BASE.get()
        .map(|base| base.elapsed().as_millis() as u64)
        .unwrap_or(0)
}

/// Install the raw signal observer, the runtime heartbeat, and the watchdog
/// thread. Call once, from `main`, before the servers start.
///
/// `budget` is how long teardown may take before the watchdog exits the
/// process itself. Keep it below the unit's `TimeoutStopSec` so the daemon,
/// not `systemd`, decides when to stop waiting.
///
/// `stall_threshold` is how far the runtime heartbeat may fall behind before
/// the watchdog reports the runtime as stalled.
pub fn install(budget: Duration, stall_threshold: Duration) -> bool {
    let base = *BASE.get_or_init(Instant::now);
    HEARTBEAT.store(base.elapsed().as_millis() as u64, Ordering::Relaxed);

    STALL.get_or_init(|| {
        std::env::var("TERMMESH_SHUTDOWN_STALL")
            .ok()
            .as_deref()
            .and_then(parse_stall)
    });
    match stall() {
        Some(injected) => tracing::warn!("teardown fault injection active: {injected:?}"),
        // Say so rather than ignoring it: a caller that set the variable is
        // about to conclude the bound it was testing does not work. Name which
        // of the two reasons applies — blaming the build for a misspelt value
        // sends them to rebuild something that was never the problem.
        None if std::env::var_os("TERMMESH_SHUTDOWN_STALL").is_some() => {
            if cfg!(debug_assertions) {
                tracing::warn!(
                    "TERMMESH_SHUTDOWN_STALL names no known fault; expected one of \
                     headless, agents, resume, servers, teardown"
                );
            } else {
                tracing::warn!(
                    "TERMMESH_SHUTDOWN_STALL is set but a release build injects no teardown fault"
                );
            }
        }
        None => {}
    }

    let signals_installed = observe_stop_signals();
    spawn_heartbeat();
    spawn_hard_exit(budget);
    spawn_watchdog(budget, stall_threshold);
    signals_installed
}

/// Wait for the raw signal observer rather than registering a second, late
/// Tokio listener. The atomic latch preserves a signal received during daemon
/// initialization until the runtime reaches its shutdown select.
pub async fn stop_requested() {
    while !SIGNALLED.load(Ordering::SeqCst) {
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

/// Whether a stop has been asked for or teardown has begun.
pub fn stopping() -> bool {
    SIGNALLED.load(Ordering::SeqCst) || SHUTDOWN_AT.load(Ordering::SeqCst) != 0
}

/// Register the early stop-signal observer.
///
/// The handler only stores into atomics, which is async-signal-safe. Returns
/// false when either registration fails so main can retain a Tokio fallback.
fn observe_stop_signals() -> bool {
    let mut installed = true;
    for signal in [libc::SIGTERM, libc::SIGINT] {
        // SAFETY: the callback touches nothing but atomics, so it is safe to
        // run from a signal handler.
        let registered = unsafe {
            signal_hook_registry::register_sigaction(signal, move |info| {
                let _ = STOP_SIGNAL.compare_exchange(
                    0,
                    pack_stop_signal(signal, signal_sender(info)),
                    Ordering::SeqCst,
                    Ordering::SeqCst,
                );
                SIGNALLED.store(true, Ordering::SeqCst);
            })
        };
        if let Err(error) = registered {
            installed = false;
            tracing::warn!("shutdown watchdog could not observe signal {signal}: {error}");
        }
    }
    installed
}

#[cfg(target_os = "macos")]
fn signal_sender(info: &libc::siginfo_t) -> i32 {
    info.si_pid
}

#[cfg(not(target_os = "macos"))]
fn signal_sender(info: &libc::siginfo_t) -> i32 {
    // SAFETY: SIGTERM and SIGINT carry a sender pid in siginfo.
    unsafe { info.si_pid() }
}

/// The first stop signal received and the pid that sent it.
pub fn stop_signal() -> Option<(i32, i32)> {
    unpack_stop_signal(STOP_SIGNAL.load(Ordering::SeqCst))
}

fn pack_stop_signal(signal: i32, sender: i32) -> u64 {
    (u64::from(signal as u32) << 32) | u64::from(sender as u32)
}

fn unpack_stop_signal(packed: u64) -> Option<(i32, i32)> {
    match (packed >> 32) as u32 as i32 {
        0 => None,
        signal => Some((signal, packed as u32 as i32)),
    }
}

/// Stamp a heartbeat every second so the watchdog can tell a slow teardown
/// apart from a runtime that has stopped polling altogether.
fn spawn_heartbeat() {
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(1));
        loop {
            tick.tick().await;
            HEARTBEAT.store(now_ms(), Ordering::Relaxed);
        }
    });
}

fn spawn_watchdog(budget: Duration, stall_threshold: Duration) {
    let budget_ms = budget.as_millis() as u64;
    let stall_ms = stall_threshold.as_millis() as u64;

    std::thread::Builder::new()
        .name("shutdown-watchdog".to_string())
        .spawn(move || {
            let mut stall_reported = false;
            loop {
                std::thread::sleep(Duration::from_millis(200));
                let now = now_ms();

                // A stop was requested but the runtime never reached the
                // teardown path: record the start here so the budget still
                // applies. This is the shape where no shutdown log appeared
                // at all.
                if SIGNALLED.load(Ordering::SeqCst) {
                    let _ = SHUTDOWN_AT.compare_exchange(
                        0,
                        now.max(1),
                        Ordering::SeqCst,
                        Ordering::SeqCst,
                    );
                }

                let lag = now.saturating_sub(HEARTBEAT.load(Ordering::Relaxed));
                if lag >= stall_ms {
                    if !stall_reported {
                        tracing::error!(
                            "runtime stalled: no heartbeat for {}ms while in '{}'",
                            lag,
                            step_name(STEP.load(Ordering::SeqCst))
                        );
                        stall_reported = true;
                    }
                } else {
                    stall_reported = false;
                }

                let started = SHUTDOWN_AT.load(Ordering::SeqCst);
                if started == 0 {
                    continue;
                }
                let elapsed = now.saturating_sub(started);
                if elapsed < budget_ms {
                    continue;
                }

                let step = STEP.load(Ordering::SeqCst);
                if step == STEP_DONE {
                    continue;
                }
                tracing::error!(
                    "shutdown budget of {}ms spent in '{}' ({}ms in that step, runtime heartbeat {}ms behind); exiting now",
                    budget_ms,
                    step_name(step),
                    now.saturating_sub(STEP_AT.load(Ordering::SeqCst)),
                    lag
                );
                // Leaving the rest of teardown undone is the point: the
                // socket is already closed, so every extra second is relay
                // downtime a restart cannot recover.
                // `shutdown-hard-exit` owns termination. This thread only
                // reports diagnostics and is allowed to block in a writer.
            }
        })
        .expect("failed to spawn the shutdown watchdog thread");
}

fn budget_expired(started: u64, now: u64, step: usize, budget_ms: u64) -> bool {
    started != 0 && now.saturating_sub(started) >= budget_ms && step != STEP_DONE
}

/// Enforce the absolute deadline without logging, allocating, or depending on
/// Tokio. The diagnostic watchdog may block in a tracing writer; this separate
/// thread still exits the process at the budget with a failure status.
fn spawn_hard_exit(budget: Duration) {
    std::thread::Builder::new()
        .name("shutdown-hard-exit".to_string())
        .spawn(move || {
            let mut signalled_at: Option<Instant> = None;
            loop {
                std::thread::sleep(Duration::from_millis(25));
                if signalled_at.is_none() && SIGNALLED.load(Ordering::SeqCst) {
                    signalled_at = Some(Instant::now());
                }
                let signal_expired = signalled_at.is_some_and(|at| at.elapsed() >= budget);
                let teardown_expired = budget_expired(
                    SHUTDOWN_AT.load(Ordering::SeqCst),
                    now_ms(),
                    STEP.load(Ordering::SeqCst),
                    budget.as_millis() as u64,
                );
                if (signal_expired || teardown_expired)
                    && STEP.load(Ordering::SeqCst) != STEP_DONE
                    && EXITING
                        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
                        .is_ok()
                {
                    crate::exit_record::record(&format!(
                        "term-meshd[{}] shutdown budget spent in '{}'; forced exit {FORCED_EXIT_CODE}",
                        std::process::id(),
                        step_name(STEP.load(Ordering::SeqCst))
                    ));
                    std::process::exit(FORCED_EXIT_CODE);
                }
            }
        })
        .expect("failed to spawn the shutdown hard-exit thread");
}

/// Mark teardown as started. Safe to call after the watchdog already noticed
/// the signal; the earlier timestamp wins.
pub fn begin() {
    let _ = SHUTDOWN_AT.compare_exchange(0, now_ms().max(1), Ordering::SeqCst, Ordering::SeqCst);
}

/// Mark teardown as finished so the watchdog stops applying the budget.
fn finish() {
    STEP.store(STEP_DONE, Ordering::SeqCst);
}

/// Exit before the `#[tokio::main]` runtime is dropped. Tokio waits forever
/// for a stuck `spawn_blocking` task during normal drop; an explicit exit is
/// therefore part of the shutdown bound, not merely an optimization.
pub fn exit_success() -> ! {
    while EXITING
        .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
        .is_err()
    {
        std::thread::yield_now();
    }
    finish();
    std::process::exit(0)
}

/// Run one teardown step under a bound, logging entry and exit with the time
/// it took. Returns `None` when the step ran out of time.
///
/// A timeout does not cancel work already handed to the blocking pool; it
/// only stops teardown from waiting on it. That is the intended trade: the
/// process is about to exit either way.
pub async fn step<F, T>(index: usize, limit: Duration, work: F) -> Option<T>
where
    F: std::future::Future<Output = T>,
{
    let name = step_name(index);
    STEP.store(index, Ordering::SeqCst);
    STEP_AT.store(now_ms(), Ordering::SeqCst);
    tracing::info!("shutdown step '{name}' started");

    let began = Instant::now();
    let bounded = async move {
        if stall() == Some(Stall::Step(index)) {
            tracing::warn!("shutdown step '{name}' stalled by TERMMESH_SHUTDOWN_STALL");
            std::future::pending::<()>().await;
        }
        work.await
    };
    match tokio::time::timeout(limit, bounded).await {
        Ok(value) => {
            tracing::info!(
                "shutdown step '{name}' finished in {}ms",
                began.elapsed().as_millis()
            );
            Some(value)
        }
        Err(_) => {
            tracing::error!(
                "shutdown step '{name}' timed out after {}ms",
                limit.as_millis()
            );
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stop_signal_keeps_signal_and_sender_together() {
        assert_eq!(unpack_stop_signal(0), None);
        for (signal, sender) in [
            (libc::SIGTERM, 57678),
            (libc::SIGINT, 0),
            (libc::SIGTERM, -1),
        ] {
            assert_eq!(
                unpack_stop_signal(pack_stop_signal(signal, sender)),
                Some((signal, sender))
            );
        }
    }

    #[test]
    fn every_step_index_has_a_name() {
        assert_eq!(step_name(STEP_IDLE), "idle");
        assert_eq!(step_name(STEP_HEADLESS), "headless agent termination");
        assert_eq!(step_name(STEP_AGENTS), "agent session termination");
        assert_eq!(step_name(STEP_RESUME), "stopped process resume");
        assert_eq!(step_name(STEP_SERVERS), "server join");
        assert_eq!(step_name(STEP_DONE), "complete");
    }

    #[test]
    fn an_unknown_step_index_still_prints() {
        assert_eq!(step_name(STEP_NAMES.len()), "unknown");
    }

    #[tokio::test]
    async fn a_step_that_finishes_returns_its_value() {
        BASE.get_or_init(Instant::now);
        let value = step(STEP_HEADLESS, Duration::from_secs(5), async { 7 }).await;
        assert_eq!(value, Some(7));
    }

    #[tokio::test]
    async fn a_step_that_overruns_reports_no_value() {
        BASE.get_or_init(Instant::now);
        let value: Option<()> = step(STEP_AGENTS, Duration::from_millis(10), async {
            tokio::time::sleep(Duration::from_secs(30)).await;
        })
        .await;
        assert!(value.is_none());
    }

    #[tokio::test]
    async fn an_early_raw_signal_is_observed_later() {
        SIGNALLED.store(true, Ordering::SeqCst);
        tokio::time::timeout(Duration::from_millis(50), stop_requested())
            .await
            .expect("latched signal was not observed");
        SIGNALLED.store(false, Ordering::SeqCst);
    }

    // Both parser tests describe the debug-build parser. A release build has
    // no injection to describe.
    #[cfg(debug_assertions)]
    #[test]
    fn only_a_named_shape_injects_a_stall() {
        assert_eq!(parse_stall("agents"), Some(Stall::Step(STEP_AGENTS)));
        assert_eq!(parse_stall(" servers "), Some(Stall::Step(STEP_SERVERS)));
        assert_eq!(parse_stall("teardown"), Some(Stall::Teardown));
        assert_eq!(parse_stall("runtime"), Some(Stall::Teardown));
    }

    #[cfg(debug_assertions)]
    #[test]
    fn an_unrecognized_stall_wedges_nothing() {
        for value in ["", "0", "off", "agent", "yes", "1", "STEP_AGENTS"] {
            assert_eq!(parse_stall(value), None, "{value:?} must not inject");
        }
    }

    #[test]
    fn forced_shutdown_is_not_reported_as_success() {
        assert_ne!(FORCED_EXIT_CODE, 0);
    }

    #[test]
    fn hard_deadline_ignores_logging_and_stops_after_completion() {
        assert!(!budget_expired(0, 1_000, STEP_IDLE, 100));
        assert!(!budget_expired(100, 199, STEP_AGENTS, 100));
        assert!(budget_expired(100, 200, STEP_AGENTS, 100));
        assert!(!budget_expired(100, 500, STEP_DONE, 100));
    }
}
