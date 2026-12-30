//! Measures the panes, pauses what [`judge`](super::judge) names, and keeps the
//! record that a resume or a kill is checked against.

use super::{judge, pane_memory, ProcessId, ProcessMemory, SystemMemory, Verdict, PRESSURE_WARN};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

const INTERVAL: Duration = Duration::from_secs(2);
/// How long a process gets to exit on SIGTERM before SIGKILL.
const TERMINATE_GRACE: Duration = Duration::from_secs(5);
/// How long ended processes keep the guard from acting again: their memory is
/// about to come back, and the next pane must not pay for the wait. One that
/// outlives even SIGKILL is stuck in the kernel and holds up nothing more.
const TERMINATE_WAIT: Duration = Duration::from_secs(10);
/// Checks without pressure before warnings end (one minute). Pressure flaps
/// around a level, and each end would show the same warning again.
const CALM_TICKS: u32 = 30;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Action {
    /// Only report.
    Warn,
    Pause,
    /// End the processes instead of pausing them. Loses their work.
    Terminate,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub(crate) struct PaneAlert {
    pub surface_id: String,
    pub footprint_bytes: u64,
    pub action: Action,
    /// Rises with every pause or first warning, so a reader can tell a new
    /// alert from one it has shown.
    pub sequence: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Paused {
    surface_id: String,
    process: ProcessId,
}

#[derive(Debug)]
struct State {
    action: Action,
    /// The app that set `action`. Without it nobody can offer a resume.
    app: Option<ProcessId>,
    calm_ticks: u32,
    stopping: bool,
    sequence: u64,
    paused: Vec<Paused>,
    /// Resumed by the user: left alone until the pressure ends.
    resumed: Vec<ProcessId>,
    /// Asked to exit by the guard, and when: not asked or reported again.
    terminating: Vec<(ProcessId, Instant)>,
    alerts: Vec<PaneAlert>,
}

#[derive(Debug, Serialize)]
pub(crate) struct Status {
    pub supported: bool,
    pub action: Action,
    pub app_pid: Option<u32>,
    pub alerts: Vec<PaneAlert>,
    pub paused: Vec<PausedPane>,
}

#[derive(Debug, PartialEq, Serialize)]
pub(crate) struct PausedPane {
    pub surface_id: String,
    pub pids: Vec<u32>,
}

/// What the guard needs from the system, so a test can stand in for it.
pub(super) trait Host {
    fn process(&self, pid: u32) -> Option<ProcessState>;
    fn signal(&self, pid: u32, signal: i32) -> bool;
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub(super) struct ProcessState {
    pub started_at: f64,
    pub stopped: bool,
}

pub(crate) struct Guard {
    state: Mutex<State>,
    /// Lists the paused processes, so the next daemon can continue them if
    /// this one dies.
    record: Option<PathBuf>,
}

static GUARD: LazyLock<Guard> = LazyLock::new(|| {
    Guard::new(Some(
        crate::peer::persist::default_workspaces_path().with_file_name("peer-memory-guard.json"),
    ))
});

pub(crate) fn guard() -> &'static Guard {
    &GUARD
}

/// Whether `id` still names the process it was read from.
fn current(host: &impl Host, id: ProcessId) -> Option<ProcessState> {
    host.process(id.pid)
        .filter(|state| state.started_at == id.started_at)
}

fn signal_checked(host: &impl Host, id: ProcessId, signal: i32) -> bool {
    current(host, id).is_some() && host.signal(id.pid, signal)
}

impl State {
    fn is_paused(&self, surface_id: &str) -> bool {
        self.paused.iter().any(|p| p.surface_id == surface_id)
    }
}

impl Guard {
    fn new(record: Option<PathBuf>) -> Self {
        Self {
            record,
            state: Mutex::new(State {
                action: Action::Warn,
                app: None,
                calm_ticks: 0,
                stopping: false,
                sequence: 0,
                paused: Vec::new(),
                resumed: Vec::new(),
                terminating: Vec::new(),
                alerts: Vec::new(),
            }),
        }
    }

    pub(crate) fn configure(&self, action: Action, app_pid: Option<u32>) {
        self.configure_on(&platform::System, action, app_pid);
    }

    fn configure_on(&self, host: &impl Host, action: Action, app_pid: Option<u32>) {
        let app = app_pid.and_then(|pid| {
            host.process(pid).map(|state| ProcessId {
                pid,
                started_at: state.started_at,
            })
        });
        let mut state = self.state.lock().unwrap();
        state.action = action;
        state.app = app;
    }

    fn save(&self, paused: &[Paused]) {
        let Some(path) = &self.record else { return };
        let bytes = serde_json::to_vec(paused).expect("plain data");
        if let Err(error) = crate::headless::meta::atomic_write(path, &bytes, 0o600) {
            tracing::warn!("memory guard: cannot record paused processes: {error}");
        }
    }

    /// Continue what a daemon that died left paused.
    fn recover_on(&self, host: &impl Host) -> usize {
        let Some(bytes) = self.record.as_ref().and_then(|p| std::fs::read(p).ok()) else {
            return 0;
        };
        let left: Vec<Paused> = match serde_json::from_slice(&bytes) {
            Ok(left) => left,
            Err(error) => {
                tracing::warn!("memory guard: cannot read paused processes: {error}");
                return 0;
            }
        };
        let resumed = left
            .iter()
            .filter(|p| {
                // JSON can round the last bit of a start time, 0.2 us here.
                host.process(p.process.pid).is_some_and(|state| {
                    state.stopped && (state.started_at - p.process.started_at).abs() < 1e-6
                })
            })
            .filter(|p| host.signal(p.process.pid, libc::SIGCONT))
            .count();
        if !left.is_empty() {
            tracing::warn!("memory guard: continued {resumed} process(es) left paused");
            self.save(&[]);
        }
        resumed
    }

    pub(crate) fn paused_count(&self) -> usize {
        self.state.lock().unwrap().paused.len()
    }

    pub(crate) fn status(&self) -> Status {
        let state = self.state.lock().unwrap();
        let mut paused: Vec<PausedPane> = Vec::new();
        for entry in &state.paused {
            match paused.iter_mut().find(|p| p.surface_id == entry.surface_id) {
                Some(pane) => pane.pids.push(entry.process.pid),
                None => paused.push(PausedPane {
                    surface_id: entry.surface_id.clone(),
                    pids: vec![entry.process.pid],
                }),
            }
        }
        Status {
            supported: cfg!(target_os = "macos"),
            action: state.action,
            app_pid: state.app.map(|app| app.pid),
            // Once nothing is paused, a reader has nothing left to offer.
            alerts: state
                .alerts
                .iter()
                .filter(|a| a.action != Action::Pause || state.is_paused(&a.surface_id))
                .cloned()
                .collect(),
            paused,
        }
    }

    /// Let go of paused processes that exited, and of those something else
    /// continued, such as `fg` in the pane: that is the user's answer too.
    fn release_continued(&self, host: &impl Host) {
        let mut state = self.state.lock().unwrap();
        let before = state.paused.len();
        for entry in std::mem::take(&mut state.paused) {
            match current(host, entry.process) {
                Some(process) if process.stopped => state.paused.push(entry),
                Some(_) => state.resumed.push(entry.process),
                None => {}
            }
        }
        if state.paused.len() != before {
            self.save(&state.paused);
        }
    }

    /// One check without pressure. The alert of a pane that is still paused
    /// stays: it is the only sign of why its processes do not run.
    fn calm(&self) {
        let mut state = self.state.lock().unwrap();
        state.calm_ticks = state.calm_ticks.saturating_add(1);
        if state.calm_ticks < CALM_TICKS {
            return;
        }
        state.resumed.clear();
        let alerts = std::mem::take(&mut state.alerts);
        state.alerts = alerts
            .into_iter()
            .filter(|a| state.is_paused(&a.surface_id))
            .collect();
    }

    fn mark_exempt(&self, processes: &mut [ProcessMemory]) {
        let state = self.state.lock().unwrap();
        for process in processes {
            process.exempt |= state
                .resumed
                .iter()
                .chain(state.terminating.iter().map(|(id, _)| id))
                .any(|r| r.pid == process.pid && r.started_at == process.started_at);
        }
    }

    /// Act on a verdict. Returns the processes that need a SIGKILL if they
    /// outlive the grace period.
    fn apply(&self, host: &impl Host, verdict: Verdict) -> Vec<ProcessId> {
        // Held across the signals, so a shutdown that drains `paused` cannot
        // miss a process stopped but not yet recorded.
        let mut state = self.state.lock().unwrap();
        if state.stopping {
            return Vec::new();
        }
        state.calm_ticks = 0;
        let (surface_id, footprint_bytes, processes) = match verdict {
            Verdict::Ok => return Vec::new(),
            Verdict::Warn {
                surface_id,
                footprint_bytes,
            } => (surface_id, footprint_bytes, Vec::new()),
            Verdict::Pause {
                surface_id,
                footprint_bytes,
                processes,
            } => (surface_id, footprint_bytes, processes),
        };
        state
            .terminating
            .retain(|(id, _)| current(host, *id).is_some());
        if !processes.is_empty()
            && state
                .terminating
                .iter()
                .any(|(_, since)| since.elapsed() < TERMINATE_WAIT)
        {
            return Vec::new();
        }
        let app_runs = state.app.is_some_and(|app| current(host, app).is_some());
        let action = match state.action {
            Action::Pause if !app_runs => Action::Warn,
            action => action,
        };
        if action == Action::Pause && !processes.is_empty() {
            // Before the signals: a death in between must not lose them.
            let mut planned = state.paused.clone();
            planned.extend(processes.iter().map(|process| Paused {
                surface_id: surface_id.clone(),
                process: *process,
            }));
            self.save(&planned);
        }
        let signalled: Vec<ProcessId> = match action {
            Action::Warn => Vec::new(),
            Action::Pause => processes
                .into_iter()
                .filter(|id| signal_checked(host, *id, libc::SIGSTOP))
                .collect(),
            Action::Terminate => processes
                .into_iter()
                .filter(|id| signal_checked(host, *id, libc::SIGTERM))
                .collect(),
        };
        let reported = if signalled.is_empty() {
            Action::Warn
        } else {
            action
        };
        let known = state.alerts.iter().position(|a| a.surface_id == surface_id);
        if reported == Action::Warn && known.is_some() {
            return Vec::new();
        }
        if let Some(index) = known {
            state.alerts.remove(index);
        }
        state.sequence += 1;
        let alert = PaneAlert {
            surface_id: surface_id.clone(),
            footprint_bytes,
            action: reported,
            sequence: state.sequence,
        };
        tracing::warn!(
            "memory guard: pane {surface_id} uses {:.1} GB; action={reported:?} pids={:?}",
            footprint_bytes as f64 / 1e9,
            signalled.iter().map(|id| id.pid).collect::<Vec<_>>()
        );
        state.alerts.push(alert);
        if reported == Action::Terminate {
            let now = Instant::now();
            state
                .terminating
                .extend(signalled.iter().map(|id| (*id, now)));
            return signalled;
        }
        state
            .paused
            .extend(signalled.into_iter().map(|process| Paused {
                surface_id: surface_id.clone(),
                process,
            }));
        Vec::new()
    }

    fn take_paused(&self, surface_id: &str) -> Vec<ProcessId> {
        let mut state = self.state.lock().unwrap();
        let (taken, kept) = std::mem::take(&mut state.paused)
            .into_iter()
            .partition(|p| p.surface_id == surface_id);
        state.paused = kept;
        let taken: Vec<ProcessId> = Vec::<Paused>::into_iter(taken).map(|p| p.process).collect();
        state.resumed.extend(&taken);
        self.save(&state.paused);
        taken
    }

    /// Continue the pane's paused processes. Returns how many continued.
    fn resume_on(&self, host: &impl Host, surface_id: &str) -> usize {
        self.take_paused(surface_id)
            .into_iter()
            .filter(|id| signal_checked(host, *id, libc::SIGCONT))
            .count()
    }

    /// Ask the pane's paused processes to exit. SIGCONT follows because a
    /// stopped process does not act on SIGTERM.
    fn terminate_on(&self, host: &impl Host, surface_id: &str) -> Vec<ProcessId> {
        self.take_paused(surface_id)
            .into_iter()
            .filter(|id| {
                signal_checked(host, *id, libc::SIGTERM) && signal_checked(host, *id, libc::SIGCONT)
            })
            .collect()
    }

    /// Continue everything and pause nothing more: once the daemon is gone,
    /// nothing else would continue them.
    fn stop_on(&self, host: &impl Host) -> usize {
        let paused = {
            let mut state = self.state.lock().unwrap();
            state.stopping = true;
            std::mem::take(&mut state.paused)
        };
        let resumed = paused
            .iter()
            .filter(|p| signal_checked(host, p.process, libc::SIGCONT))
            .count();
        if !paused.is_empty() {
            self.save(&[]);
        }
        resumed
    }

    pub(crate) fn resume(&self, surface_id: &str) -> usize {
        self.resume_on(&platform::System, surface_id)
    }

    pub(crate) fn terminate(&self, surface_id: &str) -> usize {
        let ids = self.terminate_on(&platform::System, surface_id);
        let count = ids.len();
        kill_after_grace(ids);
        count
    }

    pub(crate) fn stop(&self) -> usize {
        self.stop_on(&platform::System)
    }

    fn tick(&self) {
        let host = platform::System;
        self.release_continued(&host);
        let Some(system) = platform::system_memory() else {
            return;
        };
        if system.pressure_level < PRESSURE_WARN {
            self.calm();
            return;
        }
        let Some(peer) = crate::peer::layout::PeerHost::active_host() else {
            return;
        };
        let mut processes = platform::processes();
        self.mark_exempt(&mut processes);
        let panes = pane_memory(&peer.live_surface_roots(), &processes);
        kill_after_grace(self.apply(&host, judge(system, &panes)));
    }
}

fn kill_after_grace(ids: Vec<ProcessId>) {
    if ids.is_empty() {
        return;
    }
    std::thread::spawn(move || {
        std::thread::sleep(TERMINATE_GRACE);
        for id in ids {
            if signal_checked(&platform::System, id, libc::SIGKILL) {
                tracing::warn!("memory guard: PID {} ignored SIGTERM; sent SIGKILL", id.pid);
            }
        }
    });
}

/// Run the guard on a thread of its own, so a slow process scan on a machine
/// that is swapping does not hold a runtime worker.
pub(crate) fn start() {
    if !cfg!(target_os = "macos") {
        return;
    }
    let spawned = std::thread::Builder::new()
        .name("memory-guard".into())
        .spawn(|| {
            guard().recover_on(&platform::System);
            if platform::system_memory().is_none() {
                tracing::error!("memory guard is off: this macOS does not report its limits");
                return;
            }
            loop {
                std::thread::sleep(INTERVAL);
                guard().tick();
            }
        });
    if let Err(error) = spawned {
        tracing::error!("memory guard did not start: {error}");
    }
}

mod platform {
    use super::{Host, ProcessMemory, ProcessState, SystemMemory};

    pub(super) struct System;

    impl Host for System {
        #[cfg(target_os = "macos")]
        fn process(&self, pid: u32) -> Option<ProcessState> {
            let info = crate::proc_children::bsd_info(pid)?;
            Some(ProcessState {
                started_at: crate::proc_children::started_at(&info),
                stopped: info.pbi_status == libc::SSTOP,
            })
        }

        #[cfg(not(target_os = "macos"))]
        fn process(&self, _pid: u32) -> Option<ProcessState> {
            None
        }

        fn signal(&self, pid: u32, signal: i32) -> bool {
            // SAFETY: kill has no memory-safety preconditions.
            unsafe { libc::kill(pid as libc::pid_t, signal) == 0 }
        }
    }

    #[cfg(target_os = "macos")]
    pub(super) fn system_memory() -> Option<SystemMemory> {
        let pressure: i32 = sysctl(c"kern.memorystatus_vm_pressure_level")?;
        let used: i32 = sysctl(c"vm.compressor.segment.total")?;
        let limit: i32 = sysctl(c"vm.compressor.segment.limit")?;
        Some(SystemMemory {
            ram_bytes: sysctl(c"hw.memsize")?,
            compressor_share: f64::from(used) / f64::from(limit.max(1)),
            disk_free_bytes: free_bytes(c"/System/Volumes/VM")?,
            pressure_level: u32::try_from(pressure).ok()?,
        })
    }

    #[cfg(target_os = "macos")]
    fn free_bytes(volume: &std::ffi::CStr) -> Option<u64> {
        let mut info = std::mem::MaybeUninit::<libc::statfs>::zeroed();
        // SAFETY: `volume` is NUL-terminated and `info` is the struct statfs fills.
        let result = unsafe { libc::statfs(volume.as_ptr(), info.as_mut_ptr()) };
        // SAFETY: an all-zero statfs is valid, filled or not.
        let info = unsafe { info.assume_init() };
        (result == 0).then(|| info.f_bavail * u64::from(info.f_bsize))
    }

    #[cfg(not(target_os = "macos"))]
    pub(super) fn system_memory() -> Option<SystemMemory> {
        None
    }

    /// Read a sysctl whose value is the plain C type `T`.
    #[cfg(target_os = "macos")]
    fn sysctl<T: Copy>(name: &std::ffi::CStr) -> Option<T> {
        let mut value = std::mem::MaybeUninit::<T>::zeroed();
        let mut size = std::mem::size_of::<T>();
        // SAFETY: `name` is NUL-terminated and `value` is `size` writable bytes.
        let result = unsafe {
            libc::sysctlbyname(
                name.as_ptr(),
                value.as_mut_ptr().cast(),
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        // SAFETY: the kernel filled all of `T`, an integer or a C struct of them.
        (result == 0 && size == std::mem::size_of::<T>()).then(|| unsafe { value.assume_init() })
    }

    #[cfg(target_os = "macos")]
    pub(super) fn processes() -> Vec<ProcessMemory> {
        crate::proc_children::ProcessTable::scan()
            .entries()
            .iter()
            .filter_map(|entry| {
                let state = System.process(entry.pid)?;
                Some(ProcessMemory {
                    pid: entry.pid,
                    ppid: entry.ppid,
                    session: entry.session,
                    started_at: state.started_at,
                    // Another user's process: not readable, and not a pane's.
                    footprint_bytes: footprint(entry.pid).unwrap_or(0),
                    exempt: state.stopped,
                })
            })
            .collect()
    }

    #[cfg(not(target_os = "macos"))]
    pub(super) fn processes() -> Vec<ProcessMemory> {
        Vec::new()
    }

    #[cfg(target_os = "macos")]
    pub(super) fn footprint(pid: u32) -> Option<u64> {
        let mut info = std::mem::MaybeUninit::<libc::rusage_info_v2>::zeroed();
        // SAFETY: `info` is the struct that RUSAGE_INFO_V2 fills.
        let result = unsafe {
            libc::proc_pid_rusage(
                libc::c_int::try_from(pid).ok()?,
                libc::RUSAGE_INFO_V2,
                info.as_mut_ptr().cast(),
            )
        };
        // SAFETY: an all-zero rusage_info_v2 is valid, filled or not.
        (result == 0).then(|| unsafe { info.assume_init() }.ri_phys_footprint)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::collections::HashMap;

    #[derive(Default)]
    struct FakeHost {
        processes: RefCell<HashMap<u32, ProcessState>>,
        sent: RefCell<Vec<(u32, i32)>>,
    }

    impl FakeHost {
        fn with(pids: &[u32]) -> Self {
            let host = Self::default();
            host.start(APP, APP as f64);
            for pid in pids {
                host.start(*pid, *pid as f64);
            }
            host
        }

        fn start(&self, pid: u32, started_at: f64) {
            self.processes.borrow_mut().insert(
                pid,
                ProcessState {
                    started_at,
                    stopped: false,
                },
            );
        }

        fn sent(&self) -> Vec<(u32, i32)> {
            std::mem::take(&mut self.sent.borrow_mut())
        }
    }

    impl Host for FakeHost {
        fn process(&self, pid: u32) -> Option<ProcessState> {
            self.processes.borrow().get(&pid).copied()
        }

        fn signal(&self, pid: u32, signal: i32) -> bool {
            self.sent.borrow_mut().push((pid, signal));
            if let Some(process) = self.processes.borrow_mut().get_mut(&pid) {
                match signal {
                    libc::SIGSTOP => process.stopped = true,
                    libc::SIGCONT => process.stopped = false,
                    _ => {}
                }
            }
            true
        }
    }

    const APP: u32 = 900;

    fn guard_with_app() -> Guard {
        let guard = Guard::new(None);
        let mut state = guard.state.lock().unwrap();
        state.action = Action::Pause;
        state.app = Some(ProcessId {
            pid: APP,
            started_at: APP as f64,
        });
        drop(state);
        guard
    }

    fn end_pressure(guard: &Guard) {
        for _ in 0..CALM_TICKS {
            guard.calm();
        }
    }

    fn pause(surface_id: &str, pids: &[u32]) -> Verdict {
        Verdict::Pause {
            surface_id: surface_id.into(),
            footprint_bytes: 40 << 30,
            processes: pids
                .iter()
                .map(|pid| ProcessId {
                    pid: *pid,
                    started_at: *pid as f64,
                })
                .collect(),
        }
    }

    fn warn(surface_id: &str) -> Verdict {
        Verdict::Warn {
            surface_id: surface_id.into(),
            footprint_bytes: 20 << 30,
        }
    }

    #[test]
    fn a_pause_is_recorded_and_resumed_for_its_pane_only() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[1, 2, 3]));
        guard.apply(&host, pause("a", &[1, 2]));
        guard.apply(&host, pause("b", &[3]));
        assert_eq!(guard.paused_count(), 3);
        host.sent();

        assert_eq!(guard.resume_on(&host, "a"), 2);
        assert_eq!(host.sent(), vec![(1, libc::SIGCONT), (2, libc::SIGCONT)]);
        assert_eq!(
            guard.status().paused,
            vec![PausedPane {
                surface_id: "b".into(),
                pids: vec![3]
            }]
        );
    }

    #[test]
    fn a_reused_pid_is_never_signalled() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[1, 2]));
        host.start(2, 99.0);
        guard.apply(&host, pause("a", &[1, 2]));
        assert_eq!(host.sent(), vec![(1, libc::SIGSTOP)]);

        host.start(1, 100.0);
        assert_eq!(guard.resume_on(&host, "a"), 0);
        assert_eq!(host.sent(), vec![]);
    }

    #[test]
    fn a_process_the_user_resumed_is_exempt_until_pressure_ends() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[1]));
        guard.apply(&host, pause("a", &[1]));
        guard.resume_on(&host, "a");
        let sample = ProcessMemory {
            pid: 1,
            ppid: 0,
            session: 1,
            started_at: 1.0,
            footprint_bytes: 0,
            exempt: false,
        };
        let mut processes = [sample];
        guard.mark_exempt(&mut processes);
        assert!(processes[0].exempt);

        end_pressure(&guard);
        let mut processes = [sample];
        guard.mark_exempt(&mut processes);
        assert!(!processes[0].exempt);
    }

    #[test]
    fn a_job_continued_in_the_pane_is_released_and_exempt() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[1, 2]));
        guard.apply(&host, pause("a", &[1, 2]));
        host.signal(1, libc::SIGCONT);
        host.processes.borrow_mut().remove(&2);
        guard.release_continued(&host);
        assert_eq!(guard.paused_count(), 0);
        assert_eq!(
            guard.state.lock().unwrap().resumed,
            vec![ProcessId {
                pid: 1,
                started_at: 1.0
            }]
        );
    }

    #[test]
    fn stopping_resumes_everything_and_pauses_nothing_more() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[1, 2]));
        guard.apply(&host, pause("a", &[1]));
        assert_eq!(guard.stop_on(&host), 1);
        host.sent();
        guard.apply(&host, pause("a", &[2]));
        assert_eq!(host.sent(), vec![]);
    }

    #[test]
    fn a_warning_is_reported_once_and_a_pause_replaces_it() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[1]));
        guard.apply(&host, warn("a"));
        guard.apply(&host, warn("a"));
        assert_eq!(guard.status().alerts[0].sequence, 1);
        guard.apply(&host, pause("a", &[1]));
        let alerts = guard.status().alerts;
        assert_eq!(alerts.len(), 1);
        assert_eq!((alerts[0].action, alerts[0].sequence), (Action::Pause, 2));
    }

    #[test]
    fn warn_only_signals_nothing() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[1]));
        guard.configure_on(&host, Action::Warn, Some(APP));
        guard.apply(&host, pause("a", &[1]));
        assert_eq!(host.sent(), vec![]);
        assert_eq!(guard.status().alerts[0].action, Action::Warn);
    }

    fn terminating_guard(host: &FakeHost) -> Guard {
        let guard = guard_with_app();
        guard.configure_on(host, Action::Terminate, Some(APP));
        guard
    }

    #[test]
    fn a_process_asked_to_exit_is_asked_and_reported_once() {
        let host = FakeHost::with(&[1, 2]);
        let guard = terminating_guard(&host);
        let asked = guard.apply(&host, pause("a", &[1, 2]));
        assert_eq!(asked.iter().map(|id| id.pid).collect::<Vec<_>>(), [1, 2]);
        assert_eq!(host.sent(), vec![(1, libc::SIGTERM), (2, libc::SIGTERM)]);
        assert_eq!(guard.paused_count(), 0);

        // The next checks come before the processes are gone.
        for _ in 0..2 {
            assert_eq!(guard.apply(&host, pause("a", &[1, 2])), vec![]);
        }
        assert_eq!(host.sent(), vec![]);
        let alerts = guard.status().alerts;
        assert_eq!(alerts.len(), 1);
        assert_eq!(
            (alerts[0].action, alerts[0].sequence),
            (Action::Terminate, 1)
        );
    }

    #[test]
    fn another_pane_is_not_ended_while_the_first_is_still_exiting() {
        let host = FakeHost::with(&[1, 2]);
        let guard = terminating_guard(&host);
        guard.apply(&host, pause("a", &[1]));
        host.sent();
        guard.apply(&host, pause("b", &[2]));
        assert_eq!(host.sent(), vec![]);

        host.processes.borrow_mut().remove(&1);
        guard.apply(&host, pause("b", &[2]));
        assert_eq!(host.sent(), vec![(2, libc::SIGTERM)]);
        assert_eq!(guard.status().alerts.len(), 2);
    }

    #[test]
    fn a_process_that_cannot_exit_gives_way_to_the_next_pane() {
        let host = FakeHost::with(&[1, 2]);
        let guard = terminating_guard(&host);
        guard.apply(&host, pause("a", &[1]));
        host.sent();
        let long_ago = Instant::now().checked_sub(TERMINATE_WAIT).unwrap();
        guard.state.lock().unwrap().terminating[0].1 = long_ago;

        let mut stuck = [ProcessMemory {
            pid: 1,
            ppid: 0,
            session: 1,
            started_at: 1.0,
            footprint_bytes: 0,
            exempt: false,
        }];
        guard.mark_exempt(&mut stuck);
        assert!(stuck[0].exempt);
        guard.apply(&host, pause("b", &[2]));
        assert_eq!(host.sent(), vec![(2, libc::SIGTERM)]);
    }

    #[test]
    fn a_later_job_in_an_ended_pane_is_ended_and_reported_again() {
        let host = FakeHost::with(&[1, 2]);
        let guard = terminating_guard(&host);
        guard.apply(&host, pause("a", &[1]));
        host.processes.borrow_mut().remove(&1);
        host.sent();
        guard.apply(&host, pause("a", &[2]));
        assert_eq!(host.sent(), vec![(2, libc::SIGTERM)]);
        let alerts = guard.status().alerts;
        assert_eq!((alerts.len(), alerts[0].sequence), (1, 2));
    }

    #[test]
    fn terminating_a_paused_pane_continues_it_so_it_can_exit() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[1]));
        guard.apply(&host, pause("a", &[1]));
        host.sent();
        assert_eq!(guard.terminate_on(&host, "a").len(), 1);
        assert_eq!(host.sent(), vec![(1, libc::SIGTERM), (1, libc::SIGCONT)]);
        assert_eq!(guard.paused_count(), 0);
    }

    #[test]
    fn a_paused_pane_keeps_its_alert_after_the_pressure_ends() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[1]));
        guard.apply(&host, pause("a", &[1]));
        guard.apply(&host, Verdict::Ok);
        end_pressure(&guard);
        assert_eq!(guard.status().alerts[0].action, Action::Pause);

        guard.resume_on(&host, "a");
        assert_eq!(guard.status().alerts, vec![]);
    }

    #[test]
    fn a_warning_outlives_a_short_dip_in_pressure() {
        let (guard, host) = (guard_with_app(), FakeHost::with(&[]));
        guard.apply(&host, warn("a"));
        guard.calm();
        guard.apply(&host, warn("a"));
        assert_eq!(guard.status().alerts[0].sequence, 1);
        end_pressure(&guard);
        assert_eq!(guard.status().alerts, vec![]);
    }

    #[test]
    fn nothing_is_paused_without_an_app_to_report_it() {
        let host = FakeHost::with(&[1]);
        let guard = Guard::new(None);
        guard.apply(&host, pause("a", &[1]));
        assert_eq!(guard.status().alerts[0].action, Action::Warn);

        let guard = guard_with_app();
        host.start(APP, 1234.0);
        guard.apply(&host, pause("a", &[1]));
        assert_eq!(host.sent(), vec![]);
    }

    #[test]
    fn a_record_that_cannot_be_written_does_not_stop_the_pause() {
        let dir = tempfile::tempdir().unwrap();
        let blocked = dir.path().join("file");
        std::fs::write(&blocked, "").unwrap();
        let host = FakeHost::with(&[1]);
        let mut guard = guard_with_app();
        guard.record = Some(blocked.join("guard.json"));
        guard.apply(&host, pause("a", &[1]));
        assert_eq!(guard.paused_count(), 1);
        assert_eq!(guard.resume_on(&host, "a"), 1);
    }

    #[test]
    fn the_next_daemon_continues_what_a_dead_one_left_paused() {
        let dir = tempfile::tempdir().unwrap();
        let record = Some(dir.path().join("guard.json"));
        let host = FakeHost::with(&[1, 2, 3]);
        let mut guard = guard_with_app();
        guard.record = record.clone();
        guard.apply(&host, pause("a", &[1, 2, 3]));
        host.start(2, 77.0);
        host.signal(3, libc::SIGCONT);
        host.sent();

        let next = Guard::new(record);
        assert_eq!(next.recover_on(&host), 1);
        assert_eq!(host.sent(), vec![(1, libc::SIGCONT)]);
        assert_eq!(next.recover_on(&host), 0);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_real_process_is_measured_stopped_and_continued() {
        let system = platform::system_memory().expect("system memory");
        assert!(system.ram_bytes > 1 << 30);
        assert!([1, 2, 4].contains(&system.pressure_level), "{system:?}");
        assert!(platform::footprint(std::process::id()).unwrap() > 0);

        let mut child = std::process::Command::new("sleep")
            .arg("30")
            .spawn()
            .expect("sleep");
        let host = platform::System;
        let pid = child.id();
        let id = ProcessId {
            pid,
            started_at: host.process(pid).expect("child").started_at,
        };
        assert!(platform::processes().iter().any(|p| p.pid == pid));
        let guard = guard_with_app();
        guard.configure_on(&host, Action::Pause, Some(std::process::id()));
        guard.apply(
            &host,
            Verdict::Pause {
                surface_id: "a".into(),
                footprint_bytes: 1,
                processes: vec![id],
            },
        );
        let until = |stopped: bool| {
            (0..100).any(|_| {
                std::thread::sleep(Duration::from_millis(10));
                host.process(pid).is_some_and(|s| s.stopped == stopped)
            })
        };
        let paused = until(true);
        let resumed = guard.resume_on(&host, "a");
        let running = until(false);
        let _ = child.kill();
        let _ = child.wait();
        assert!(paused && running);
        assert_eq!(resumed, 1);
    }
}
