//! The daemon's open-file limit.
//!
//! Each PTY surface holds its master and three pipes, seven fds in all. A
//! process started with the common macOS soft limit of 256 runs out at about
//! 35 surfaces, below `PeerHost::MAX_PEER_SURFACES`. The daemon raises its
//! own soft limit once and gives the children it starts the limit it had
//! before, as Ghostty does for the shells it starts.

use std::io;
use std::sync::OnceLock;

/// The soft limit the daemon asks for. macOS refuses `RLIM_INFINITY` and
/// anything above `kern.maxfilesperproc`, so the target is a number.
const TARGET_SOFT_LIMIT: libc::rlim_t = 10_240;

static ORIGINAL: OnceLock<Option<libc::rlimit>> = OnceLock::new();
static INHERITED_SOFT_LIMIT: OnceLock<libc::rlim_t> = OnceLock::new();

/// Take over the soft limit an earlier image of this process started with.
/// The limit that image raised survived the `exec`, so it is not the one to
/// give children. Call before the first `ensure_raised`.
pub(crate) fn inherit_original(soft: libc::rlim_t) {
    let _ = INHERITED_SOFT_LIMIT.set(soft);
}

/// Raise the soft open-file limit, once per process. Returns the limit the
/// process had before, for children to restore, or `None` when the limit
/// did not change. A failure is logged and the process keeps its limit.
pub(crate) fn ensure_raised() -> Option<libc::rlimit> {
    *ORIGINAL.get_or_init(|| {
        let raised = raise_once();
        match INHERITED_SOFT_LIMIT.get() {
            Some(&soft) => current().ok().map(|now| libc::rlimit {
                rlim_cur: soft.min(now.rlim_max),
                rlim_max: now.rlim_max,
            }),
            None => raised,
        }
    })
}

fn raise_once() -> Option<libc::rlimit> {
    match raise() {
        Ok(Some((old, new))) => {
            tracing::info!(
                old = old.rlim_cur,
                new = new.rlim_cur,
                hard = new.rlim_max,
                "raised the open-file soft limit"
            );
            Some(old)
        }
        Ok(None) => None,
        Err(e) => {
            tracing::warn!(error = %e, "could not raise the open-file soft limit");
            None
        }
    }
}

/// Give a forked child the limit the daemon started with. Only
/// `setrlimit`, so it can run between fork and exec.
///
/// # Safety
/// Call only in a forked child before exec, or in a `pre_exec` hook.
pub(crate) unsafe fn restore_in_child(original: Option<&libc::rlimit>) {
    if let Some(limit) = original {
        libc::setrlimit(libc::RLIMIT_NOFILE, limit);
    }
}

fn current() -> io::Result<libc::rlimit> {
    let mut limit = libc::rlimit {
        rlim_cur: 0,
        rlim_max: 0,
    };
    // Safety: getrlimit writes one rlimit through a valid pointer.
    if unsafe { libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(limit)
}

fn raise() -> io::Result<Option<(libc::rlimit, libc::rlimit)>> {
    let old = current()?;
    let target = target_soft_limit(old.rlim_max);
    if old.rlim_cur >= target {
        return Ok(None);
    }
    let new = libc::rlimit {
        rlim_cur: target,
        rlim_max: old.rlim_max,
    };
    // Safety: setrlimit reads one rlimit through a valid pointer.
    if unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &new) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(Some((old, new)))
}

fn target_soft_limit(hard: libc::rlim_t) -> libc::rlim_t {
    let target = TARGET_SOFT_LIMIT.min(hard);
    #[cfg(target_os = "macos")]
    let target = max_files_per_proc().map_or(target, |max| target.min(max));
    target
}

#[cfg(target_os = "macos")]
fn max_files_per_proc() -> Option<libc::rlim_t> {
    let mut value: libc::c_int = 0;
    let mut size = std::mem::size_of::<libc::c_int>();
    // Safety: a NUL-terminated name and an int-sized output buffer.
    let rc = unsafe {
        libc::sysctlbyname(
            c"kern.maxfilesperproc".as_ptr(),
            &mut value as *mut libc::c_int as *mut libc::c_void,
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    (rc == 0 && value > 0).then_some(value as libc::rlim_t)
}

/// Run one test of this test binary in a child process whose soft
/// open-file limit is `soft`, with `envs` added.
#[cfg(test)]
pub(crate) fn run_test_with_soft_limit(
    test: &str,
    soft: libc::rlim_t,
    envs: &[(&str, &str)],
) -> std::process::Output {
    use std::os::unix::process::CommandExt;
    let mut cmd = std::process::Command::new(std::env::current_exe().expect("test binary"));
    cmd.args([test, "--exact", "--test-threads=1", "--nocapture"]);
    cmd.envs(envs.iter().copied());
    // Safety: getrlimit and setrlimit only, between fork and exec.
    unsafe {
        cmd.pre_exec(move || {
            let mut limit = libc::rlimit {
                rlim_cur: 0,
                rlim_max: 0,
            };
            if libc::getrlimit(libc::RLIMIT_NOFILE, &mut limit) != 0 {
                return Err(io::Error::last_os_error());
            }
            limit.rlim_cur = soft.min(limit.rlim_max);
            if libc::setrlimit(libc::RLIMIT_NOFILE, &limit) != 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    cmd.output().expect("run the test binary")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_target_never_exceeds_the_hard_limit() {
        assert_eq!(target_soft_limit(512), 512);
        assert!(target_soft_limit(libc::RLIM_INFINITY) <= TARGET_SOFT_LIMIT);
        assert!(target_soft_limit(libc::RLIM_INFINITY) > 256);
    }
}
