//! Ends a test's daemon when the test process dies without dropping it.
//!
//! A daemon whose owner is gone still stays while a peer surface is live, so
//! a test that is killed mid-run (a harness timeout, `kill -9`, a crashed
//! runner) leaves its daemon and the daemon's shells behind. A `Drop` impl
//! never runs in that case, so a separate process does the cleanup.

use std::os::unix::process::CommandExt;
use std::process::{Child, Command, Stdio};

/// `$1` is the test's pid, `$2` the daemon's. The loop runs while this shell
/// is still the test's child, which a reused test pid cannot fake, and while
/// the daemon is alive. A replacement `exec`s in the same pid, so the daemon
/// pid stays valid across it. Only a test that is gone gets a signal sent on
/// its behalf, and before each signal the pid must still name a `term-meshd`
/// image: nothing reaps the daemon then, but its pid may already belong to
/// another process.
const WATCH: &str = r#"
t=$1 d=$2
while [ "$(ps -o ppid= -p $$ | tr -d ' ')" = "$t" ] && kill -0 "$d" 2>/dev/null; do
    sleep 1
done
# The daemon ended first while the test lives on. The test reaps it, and its
# pid may already name another test's daemon, so nothing is left to do here.
[ "$(ps -o ppid= -p $$ | tr -d ' ')" = "$t" ] && exit 0
is_daemon() {
    case "$(ps -o comm= -p "$d" 2>/dev/null)" in
        term-meshd | */term-meshd) return 0 ;;
    esac
    return 1
}
is_daemon || exit 0
kill "$d"
i=0
while [ $i -lt 40 ] && kill -0 "$d" 2>/dev/null; do
    sleep 1
    i=$((i + 1))
done
if is_daemon; then kill -9 "$d"; fi
"#;

/// Watches one daemon for the life of the test. Dropping it stops the watch;
/// the test's own cleanup ends the daemon on that path.
pub struct DaemonGuard(Child);

impl DaemonGuard {
    pub fn watch(daemon: &Child) -> Self {
        let watcher = Command::new("/bin/sh")
            .args(["-c", WATCH, "daemon-guard"])
            .arg(std::process::id().to_string())
            .arg(daemon.id().to_string())
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            // Its own group, so a signal sent to the test's group (Ctrl-C in
            // a terminal) does not take the watcher down with the test.
            .process_group(0)
            .spawn()
            .expect("daemon guard did not start");
        Self(watcher)
    }
}

impl Drop for DaemonGuard {
    fn drop(&mut self) {
        // The whole group, so the watcher's `sleep` goes with it.
        // SAFETY: the group was created by this guard's spawn and is still
        // ours: the leader is not reaped until the `wait` below.
        unsafe { libc::kill(-(self.0.id() as libc::pid_t), libc::SIGKILL) };
        let _ = self.0.wait();
    }
}
