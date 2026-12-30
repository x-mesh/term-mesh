//! Resumes the app after macOS suspends it for lack of swap.
//!
//! When swap runs out, the kernel suspends the largest process that AppKit
//! marked for it, which can be the app even when a pane's job used the memory.
//! Nothing resumes the app once memory is back. The daemon carries no such
//! mark and keeps running, so it sends the SIGCONT.

use std::time::{Duration, Instant};

/// `PROC_FLAG_PA_SUSP` from `<sys/proc_info.h>`; the libc crate lacks it.
/// It stays set after SIGCONT, so it cannot tell a suspended process from a
/// resumed one.
const PROC_FLAG_PA_SUSP: u32 = 0x1000;
/// `kern.memorystatus_vm_pressure_level` while memory is critically low.
const PRESSURE_CRITICAL: i32 = 4;
/// Pressure can stay critical for as long as the job runs. The app is small
/// next to that job, and the kernel does not suspend a process twice.
const MAX_WAIT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Identity {
    pid: u32,
    started_at: (u64, u64),
}

#[derive(Debug, Clone, Copy)]
struct Sample {
    identity: Identity,
    swap_suspended: bool,
    /// Stopped by a signal, which is a person's or a debugger's doing.
    signal_stopped: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    Clear,
    Suspended { since: Instant },
    Resumed,
}

#[derive(Debug, Default)]
pub(crate) struct AppResumer {
    current: Option<(Identity, State)>,
}

impl AppResumer {
    /// Resume the app at `owner_pid` if the kernel suspended it.
    pub(crate) fn tick(&mut self, owner_pid: Option<u32>) {
        self.act(owner_pid.and_then(sample), pressure_level);
    }

    /// The result of the SIGCONT, when it was time to send one.
    fn act(
        &mut self,
        sample: Option<Sample>,
        pressure: impl FnOnce() -> Option<i32>,
    ) -> Option<std::io::Result<()>> {
        let waited = self.observe(sample, pressure, Instant::now())?;
        let pid = sample?.identity.pid;
        // SAFETY: kill has no memory-safety preconditions.
        if unsafe { libc::kill(pid as libc::pid_t, libc::SIGCONT) } == 0 {
            tracing::warn!(
                "macOS suspended the app (PID {pid}) for lack of swap; sent SIGCONT after {:.1}s",
                waited.as_secs_f64()
            );
            Some(Ok(()))
        } else {
            let error = std::io::Error::last_os_error();
            tracing::error!(
                "macOS suspended the app (PID {pid}) for lack of swap; SIGCONT failed: {error}"
            );
            Some(Err(error))
        }
    }

    /// How long the app has been suspended, when it is time to resume it.
    fn observe(
        &mut self,
        sample: Option<Sample>,
        pressure: impl FnOnce() -> Option<i32>,
        now: Instant,
    ) -> Option<Duration> {
        let Some(sample) = sample else {
            self.current = None;
            return None;
        };
        let state = match self.current {
            Some((identity, state)) if identity == sample.identity => state,
            _ => State::Clear,
        };
        let (next, resume) = if !sample.swap_suspended {
            (State::Clear, None)
        } else if state == State::Resumed {
            (State::Resumed, None)
        } else {
            let since = match state {
                State::Suspended { since } => since,
                _ => now,
            };
            let waited = now.saturating_duration_since(since);
            let due = !sample.signal_stopped
                && (waited >= MAX_WAIT || pressure() != Some(PRESSURE_CRITICAL));
            if due {
                (State::Resumed, Some(waited))
            } else {
                (State::Suspended { since }, None)
            }
        };
        self.current = Some((sample.identity, next));
        resume
    }
}

fn sample(pid: u32) -> Option<Sample> {
    let info = crate::proc_children::bsd_info(pid)?;
    Some(Sample {
        identity: Identity {
            pid,
            started_at: (info.pbi_start_tvsec, info.pbi_start_tvusec),
        },
        swap_suspended: info.pbi_flags & PROC_FLAG_PA_SUSP != 0,
        signal_stopped: info.pbi_status == libc::SSTOP,
    })
}

fn pressure_level() -> Option<i32> {
    let mut level: i32 = 0;
    let mut size = std::mem::size_of::<i32>();
    // SAFETY: the name is NUL-terminated and `level` is `size` writable bytes.
    let result = unsafe {
        libc::sysctlbyname(
            c"kern.memorystatus_vm_pressure_level".as_ptr(),
            (&mut level as *mut i32).cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    (result == 0 && size == std::mem::size_of::<i32>()).then_some(level)
}

#[cfg(test)]
mod tests {
    use super::*;

    const NORMAL: i32 = 1;

    fn app(started: u64, swap_suspended: bool) -> Option<Sample> {
        Some(Sample {
            identity: Identity {
                pid: 42,
                started_at: (started, 0),
            },
            swap_suspended,
            signal_stopped: false,
        })
    }

    #[test]
    fn a_running_app_is_left_alone() {
        let mut resumer = AppResumer::default();
        let now = Instant::now();
        assert_eq!(resumer.observe(app(1, false), || Some(NORMAL), now), None);
        assert_eq!(resumer.observe(None, || Some(NORMAL), now), None);
    }

    #[test]
    fn the_app_resumes_once_when_pressure_ends() {
        let mut resumer = AppResumer::default();
        let start = Instant::now();
        let later = start + Duration::from_secs(5);
        assert_eq!(
            resumer.observe(app(1, true), || Some(PRESSURE_CRITICAL), start),
            None
        );
        assert_eq!(
            resumer.observe(app(1, true), || Some(NORMAL), later),
            Some(Duration::from_secs(5))
        );
        // The kernel keeps the flag set after SIGCONT.
        assert_eq!(resumer.observe(app(1, true), || Some(NORMAL), later), None);
    }

    #[test]
    fn lasting_pressure_delays_the_resume_only_so_long() {
        let mut resumer = AppResumer::default();
        let start = Instant::now();
        let critical = || Some(PRESSURE_CRITICAL);
        assert_eq!(resumer.observe(app(1, true), critical, start), None);
        assert_eq!(
            resumer.observe(app(1, true), critical, start + MAX_WAIT / 2),
            None
        );
        assert_eq!(
            resumer.observe(app(1, true), critical, start + MAX_WAIT),
            Some(MAX_WAIT)
        );
    }

    #[test]
    fn an_unreadable_pressure_level_does_not_strand_the_app() {
        let mut resumer = AppResumer::default();
        assert_eq!(
            resumer.observe(app(1, true), || None, Instant::now()),
            Some(Duration::ZERO)
        );
    }

    #[test]
    fn a_second_suspension_or_a_new_app_resumes_again() {
        let mut resumer = AppResumer::default();
        let now = Instant::now();
        let normal = || Some(NORMAL);
        let resumed = Some(Duration::ZERO);
        assert_eq!(resumer.observe(app(1, true), normal, now), resumed);
        assert_eq!(resumer.observe(app(1, false), normal, now), None);
        assert_eq!(resumer.observe(app(1, true), normal, now), resumed);
        // Same pid, another process.
        assert_eq!(resumer.observe(app(2, true), normal, now), resumed);
    }

    #[test]
    fn an_app_stopped_by_a_signal_waits_for_whoever_stopped_it() {
        let mut resumer = AppResumer::default();
        let start = Instant::now();
        let stopped = app(1, true).map(|s| Sample {
            signal_stopped: true,
            ..s
        });
        assert_eq!(resumer.observe(stopped, || Some(NORMAL), start), None);
        assert_eq!(
            resumer.observe(stopped, || Some(NORMAL), start + MAX_WAIT * 2),
            None
        );
    }

    #[test]
    fn a_process_stopped_by_a_signal_is_read_as_such() {
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let pid = child.id();
        let running = sample(pid).unwrap();
        unsafe { libc::kill(pid as libc::pid_t, libc::SIGSTOP) };
        let mut stopped = sample(pid).unwrap();
        for _ in 0..200 {
            if stopped.signal_stopped {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
            stopped = sample(pid).unwrap();
        }
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(!running.signal_stopped && !running.swap_suspended);
        assert!(stopped.signal_stopped && !stopped.swap_suspended);
        assert_eq!(running.identity, stopped.identity);
    }

    /// A stopped process stands in for the app. Only the kernel can set the
    /// suspension flag, so the test sets it in the sample.
    #[test]
    fn a_suspended_process_is_continued_and_a_gone_one_is_an_error() {
        let mut child = std::process::Command::new("/bin/sleep")
            .arg("30")
            .spawn()
            .unwrap();
        let pid = child.id();
        unsafe { libc::kill(pid as libc::pid_t, libc::SIGSTOP) };
        let reaches = |stopped: bool| {
            (0..200).any(|_| {
                std::thread::sleep(Duration::from_millis(10));
                sample(pid).is_some_and(|s| s.signal_stopped == stopped)
            })
        };
        let stopped = reaches(true);
        let suspended = sample(pid).map(|s| Sample {
            swap_suspended: true,
            signal_stopped: false,
            ..s
        });
        let mut resumer = AppResumer::default();
        let waiting = resumer.act(suspended, || Some(PRESSURE_CRITICAL));
        let still_stopped = sample(pid).is_some_and(|s| s.signal_stopped);
        let sent = resumer.act(suspended, || Some(NORMAL));
        let continued = reaches(false);
        let again = resumer.act(suspended, || Some(NORMAL));
        child.kill().unwrap();
        child.wait().unwrap();
        let mut resumer = AppResumer::default();
        let gone = resumer.act(suspended, || Some(NORMAL));
        let after_error = resumer.act(suspended, || Some(NORMAL));
        resumer.act(None, || Some(NORMAL));
        let after_exit = resumer.act(suspended, || Some(NORMAL));

        assert!(stopped && waiting.is_none() && still_stopped);
        assert!(matches!(sent, Some(Ok(()))) && continued);
        assert!(again.is_none());
        let error = gone.unwrap().unwrap_err();
        assert_eq!(error.raw_os_error(), Some(libc::ESRCH));
        assert!(after_error.is_none(), "a failed send is not repeated");
        assert!(after_exit.is_some(), "a missing process clears the state");
    }

    #[test]
    fn the_pressure_level_is_readable() {
        assert!(matches!(pressure_level(), Some(1 | 2 | 4)));
    }
}
