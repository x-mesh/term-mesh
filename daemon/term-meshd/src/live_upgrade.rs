//! Replace this daemon's image with another binary and keep the shells.
//!
//! The daemon `exec`s the new binary in place. The pid does not change, so
//! every shell stays its child; the PTY masters stay open because their
//! close-on-exec flag is cleared for the moment of the `exec`; and what the
//! shells print meanwhile waits in the kernel's PTY buffers. What lived in
//! memory travels in a file (`peer::handoff`).
//!
//! The order is what makes it safe to try:
//!
//! 1. Write a trial handoff while everything still runs, and have the new
//!    binary read it (`--check-handoff`). A binary that cannot read this
//!    daemon's state is found out here, with nothing given up.
//! 2. Stop the readers, write the real handoff, `exec`.
//! 3. If the `exec` itself fails, start the readers again. The old image
//!    carries on with no byte lost.
//!
//! After step 2 succeeds there is no old image to fall back to, which is why
//! step 1 exists.

use std::ffi::{CString, OsString};
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use crate::peer::handoff::{self, DaemonHandoff, ManagerHandoff};
use crate::peer::input_handoff;
use crate::peer::layout::{PeerHost, ResumeOnDrop};
use crate::peer::surface::{inherited_pipe, PtyManager};

/// Path of the handoff file, set by the image that `exec`ed this one.
const FILE_ENV: &str = "TERMMESH_DAEMON_HANDOFF";
/// The PTY master fds that image left open, comma separated. Separate from
/// the file so they can be closed even when the file cannot be read.
const FDS_ENV: &str = "TERMMESH_DAEMON_HANDOFF_FDS";
/// `pid:process group` of each agent child that image handed over, comma
/// separated. Separate from the file for the same reason: an image that
/// cannot use the handoff still has to end them.
const AGENTS_ENV: &str = "TERMMESH_DAEMON_HANDOFF_AGENTS";
/// Headless teams whose agents were all parked, as a JSON list of
/// `[team name, team uuid]`. Their state is on disk; the next image only
/// needs to know to take them over.
const PARKED_TEAMS_ENV: &str = "TERMMESH_DAEMON_PARKED_TEAMS";
/// `(team name, agent name)` of the agents the previous image parked only
/// to be replaced. The next image unparks them.
const RESUME_AGENTS_ENV: &str = "TERMMESH_DAEMON_RESUME_AGENTS";

/// The open-file soft limit the first image started with, for the shells of
/// the next one: the limit an image raised for itself survives the exec.
const OPEN_FILE_LIMIT_ENV: &str = "TERMMESH_DAEMON_ORIGINAL_NOFILE";

/// How long the new binary gets to read the trial handoff.
const CHECK_TIMEOUT: Duration = Duration::from_secs(60);
/// How long an agent child that no image will run gets to exit on SIGTERM
/// before its process group is killed.
const ORPHAN_AGENT_GRACE: Duration = Duration::from_secs(2);

/// The E2E runner's state directory. Only a socket E2E run sets it, so the
/// hold below never applies outside one.
const E2E_STATE_DIR_ENV: &str = "TERMMESH_E2E_STATE_DIR";
/// A file in that directory holding a number of milliseconds to wait with
/// surface admission closed before the new image starts. It lets a test
/// overlap an app's restore with the replacement deterministically.
const E2E_HOLD_FILE: &str = "handoff-hold-ms";
const E2E_HOLD_LIMIT: Duration = Duration::from_secs(10);

struct Inherited {
    path: PathBuf,
    fds: Vec<i32>,
    agents: Vec<(libc::pid_t, libc::pid_t)>,
}

static INHERITED: OnceLock<Mutex<Option<Inherited>>> = OnceLock::new();
static ADOPTED_SURFACES: OnceLock<usize> = OnceLock::new();
static PARKED_TEAMS: Mutex<Vec<(String, String)>> = Mutex::new(Vec::new());
static RESUME_AGENTS: Mutex<Vec<(String, String)>> = Mutex::new(Vec::new());

/// The parked teams the previous image handed over, once. Empty for a
/// daemon that was started rather than `exec`ed into.
pub fn take_parked_teams() -> Vec<(String, String)> {
    PARKED_TEAMS
        .lock()
        .map(|mut teams| std::mem::take(&mut *teams))
        .unwrap_or_default()
}

/// The agents the previous image parked for this replacement, once.
pub fn take_resume_agents() -> Vec<(String, String)> {
    RESUME_AGENTS
        .lock()
        .map(|mut agents| std::mem::take(&mut *agents))
        .unwrap_or_default()
}

fn encode_parked_teams(teams: &[(String, String)]) -> String {
    serde_json::to_string(teams).unwrap_or_else(|_| "[]".into())
}

fn encode_agents(agents: &[(libc::pid_t, libc::pid_t)]) -> String {
    agents
        .iter()
        .map(|(pid, group)| format!("{pid}:{group}"))
        .collect::<Vec<_>>()
        .join(",")
}

fn decode_agents(raw: &str) -> Vec<(libc::pid_t, libc::pid_t)> {
    raw.split(',')
        .filter_map(|pair| {
            let (pid, group) = pair.split_once(':')?;
            Some((pid.parse().ok()?, group.parse().ok()?))
        })
        .collect()
}

/// End agent children that a handoff named and that no image will run.
/// A shell gets a hangup when its PTY master closes; an agent child on
/// pipes need not notice that its pipes closed, and nothing would reach or
/// reap it again. SIGTERM to its process group, then SIGKILL after
/// [`ORPHAN_AGENT_GRACE`].
pub(crate) fn end_orphaned_agents(agents: &[(libc::pid_t, libc::pid_t)]) {
    // `waitpid` answers only for this process's own children, so a number
    // that is no longer one of them is never signalled; it also reaps a
    // child that has exited. A group of 0 or 1 would signal far more than
    // one agent.
    let running = |pid: libc::pid_t| {
        let mut status = 0;
        // Safety: waitpid on a pid into a local status word.
        unsafe { libc::waitpid(pid, &mut status, libc::WNOHANG) == 0 }
    };
    let mut left: Vec<_> = agents
        .iter()
        .copied()
        .filter(|&(pid, group)| pid > 1 && group > 1 && running(pid))
        .collect();
    if left.is_empty() {
        return;
    }
    tracing::warn!(
        "ending {} agent child(ren) that no daemon image will run",
        left.len()
    );
    for &(_, group) in &left {
        // Safety: kill on a process group checked above.
        unsafe { libc::kill(-group, libc::SIGTERM) };
    }
    let deadline = std::time::Instant::now() + ORPHAN_AGENT_GRACE;
    while !left.is_empty() && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
        left.retain(|&(pid, _)| running(pid));
    }
    for &(pid, group) in &left {
        // Safety: as above; the blocking waitpid reaps the child it killed.
        unsafe {
            libc::kill(-group, libc::SIGKILL);
            libc::waitpid(pid, std::ptr::null_mut(), 0);
        }
    }
}

fn decode_parked_teams(raw: &str) -> Vec<(String, String)> {
    serde_json::from_str(raw).unwrap_or_else(|error| {
        tracing::error!("parked teams from the previous image are unreadable: {error}");
        Vec::new()
    })
}

/// Surfaces this image adopted from the one before it. `None` for a daemon
/// that was started rather than `exec`ed into.
pub fn adopted_surfaces() -> Option<usize> {
    ADOPTED_SURFACES.get().copied()
}

/// Take the handoff out of the environment. Call first thing in `main`,
/// while this is the only thread.
///
/// The variables are removed so the shells this daemon spawns do not inherit
/// them, and the fds are made close-on-exec again so nothing this daemon
/// forks inherits a pane's PTY master.
pub fn take_inherited_env() {
    input_handoff::take_inherited_env();
    let path = std::env::var_os(FILE_ENV);
    let fds = std::env::var(FDS_ENV).ok();
    let agents = std::env::var(AGENTS_ENV).ok();
    let parked = std::env::var(PARKED_TEAMS_ENV).ok();
    let resume = std::env::var(RESUME_AGENTS_ENV).ok();
    std::env::remove_var(FILE_ENV);
    std::env::remove_var(FDS_ENV);
    std::env::remove_var(AGENTS_ENV);
    std::env::remove_var(PARKED_TEAMS_ENV);
    std::env::remove_var(RESUME_AGENTS_ENV);
    if let Some(soft) = std::env::var(OPEN_FILE_LIMIT_ENV)
        .ok()
        .and_then(|soft| soft.parse().ok())
    {
        crate::peer::fd_limit::inherit_original(soft);
    }
    std::env::remove_var(OPEN_FILE_LIMIT_ENV);
    if let (Some(raw), Ok(mut teams)) = (parked, PARKED_TEAMS.lock()) {
        *teams = decode_parked_teams(&raw);
    }
    if let (Some(raw), Ok(mut agents)) = (resume, RESUME_AGENTS.lock()) {
        *agents = decode_parked_teams(&raw);
    }
    let fds: Vec<i32> = fds
        .iter()
        .flat_map(|list| list.split(','))
        .filter_map(|fd| fd.parse().ok())
        .filter(|fd| *fd > 2)
        .collect();
    for &fd in &fds {
        // No logger runs yet; adoption checks every number again.
        let _ = set_inheritable(fd, false);
    }
    if let Some(path) = path.filter(|path| !path.is_empty()) {
        let _ = INHERITED.set(Mutex::new(Some(Inherited {
            path: PathBuf::from(path),
            fds,
            agents: agents.as_deref().map(decode_agents).unwrap_or_default(),
        })));
    }
}

/// The handoff the previous image left, if this image was `exec`ed by one.
/// The file is removed whether or not it could be read.
///
/// When it cannot be read, the inherited PTY masters and agent pipes are
/// closed and the agent children ended. The shells then get a hangup, which
/// is what an ordinary restart does to them. Keeping them would instead
/// leave shells and agents nobody can reach.
pub fn adopt_inherited() -> Option<DaemonHandoff> {
    let inherited = INHERITED.get()?.lock().ok()?.take()?;
    let read = map_file(&inherited.path);
    let _ = std::fs::remove_file(&inherited.path);
    let decoded = read
        .map_err(|error| error.to_string())
        .and_then(|bytes| handoff::decode(&bytes).map_err(|error| error.to_string()));
    match decoded {
        Ok(mut handoff) => {
            input_handoff::restore_unread(std::mem::take(&mut handoff.manager.viewer_unread));
            tracing::info!(
                "carrying on from the previous daemon image: {} surface(s), {} agent surface(s), {} workspace(s)",
                handoff.manager.surfaces.len(),
                handoff.manager.agents.len(),
                handoff.workspaces.len()
            );
            Some(handoff)
        }
        Err(error) => {
            tracing::error!(
                "handoff {} is unusable ({error}); closing {} inherited fd(s) and starting fresh",
                inherited.path.display(),
                inherited.fds.len()
            );
            for fd in inherited.fds {
                // Safety: these numbers were PTY masters and agent pipes the
                // previous image of this process left open for us, and nothing here has
                // opened them as anything else: this runs before any surface
                // is created.
                unsafe { libc::close(fd) };
            }
            end_orphaned_agents(&inherited.agents);
            None
        }
    }
}

/// Close what [`adopt_inherited`] returned when this daemon has no peer
/// server to give it to.
pub fn discard(handoff: DaemonHandoff) {
    input_handoff::discard();
    let fds = handoff.manager.fds();
    tracing::error!(
        "no peer server is configured; closing {} inherited fd(s)",
        fds.len()
    );
    for fd in fds {
        // Safety: as in `adopt_inherited`.
        unsafe { libc::close(fd) };
    }
    end_orphaned_agents(&agent_groups(&handoff));
}

fn agent_groups(handoff: &DaemonHandoff) -> Vec<(libc::pid_t, libc::pid_t)> {
    handoff
        .manager
        .agents
        .iter()
        .map(|agent| (agent.pid, agent.process_group))
        .collect()
}

pub fn note_adopted(surfaces: usize) {
    let _ = ADOPTED_SURFACES.set(surfaces);
}

/// A handoff file's contents. Mapped, so that hundreds of megabytes of
/// history are copied once, into the surfaces, and not into a buffer first.
fn map_file(path: &Path) -> std::io::Result<memmap2::Mmap> {
    let file = std::fs::File::open(path)?;
    // Safety: the daemon that wrote this private file waits for this process
    // or has become it, so nothing changes the file while it is mapped.
    unsafe { memmap2::Mmap::map(&file) }
}

/// `term-meshd --check-handoff <file>`: can this binary carry on from that
/// file? Reads only; starts nothing.
pub fn check_file(path: &Path) -> Result<String, String> {
    let bytes = map_file(path).map_err(|error| format!("{}: {error}", path.display()))?;
    let handoff = handoff::decode(&bytes).map_err(|error| error.to_string())?;
    let version = handoff::version_of(&bytes).map_err(|error| error.to_string())?;
    crate::peer::surface::init_screen_engine_from_env()?;
    PtyManager::check_handoff(&handoff.manager)?;
    Ok(format!(
        "{}{}: {} surface(s), {} agent surface(s), {} workspace(s) viewer-input-v1 unwritten-input-v1 viewer-unread-v1 control-listener-v1",
        handoff::CHECK_OK,
        version,
        handoff.manager.surfaces.len(),
        handoff.manager.agents.len(),
        handoff.workspaces.len()
    ))
}

fn fd_call(mut call: impl FnMut() -> i32) -> std::io::Result<i32> {
    loop {
        let rc = call();
        if rc >= 0 {
            return Ok(rc);
        }
        let error = std::io::Error::last_os_error();
        if error.kind() != std::io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

pub(crate) fn set_inheritable(fd: i32, inherit: bool) -> std::io::Result<()> {
    unsafe {
        let flags = fd_call(|| libc::fcntl(fd, libc::F_GETFD))?;
        let wanted = if inherit {
            flags & !libc::FD_CLOEXEC
        } else {
            flags | libc::FD_CLOEXEC
        };
        if flags != wanted {
            fd_call(|| libc::fcntl(fd, libc::F_SETFD, wanted))?;
        }
        if fd_call(|| libc::fcntl(fd, libc::F_GETFD))? != wanted {
            return Err(std::io::Error::other(
                "descriptor flags changed during handoff",
            ));
        }
    }
    Ok(())
}

/// Whether every descriptor `manager` names is what the next image will take
/// it for. That image closes or loses a surface whose number is wrong, so
/// this is asked while this image can still carry on.
fn check_handed_fds(manager: &ManagerHandoff) -> Result<(), String> {
    let mut seen = std::collections::HashSet::new();
    if let Some(fd) = manager
        .fds()
        .iter()
        .find(|fd| **fd <= 2 || !seen.insert(**fd))
    {
        return Err(format!("handoff fd {fd} is reserved or named twice"));
    }
    for surface in &manager.surfaces {
        // Safety: isatty on an integer; a closed number fails.
        if unsafe { libc::isatty(surface.master_fd) } != 1 {
            return Err(format!("handoff fd {} is not a PTY", surface.master_fd));
        }
    }
    for agent in &manager.agents {
        // Stdin is -1 once writing to the child failed and it was closed.
        let stdin = (agent.stdin_fd >= 0).then_some(agent.stdin_fd);
        for fd in [agent.stdout_fd, agent.stderr_fd].into_iter().chain(stdin) {
            inherited_pipe(fd).map_err(|error| error.to_string())?;
        }
    }
    Ok(())
}

/// The handoff file of a replacement under way, removed however it ends.
struct HandoffFile(PathBuf);

impl Drop for HandoffFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

fn handoff_path() -> PathBuf {
    crate::peer::persist::default_workspaces_path()
        .with_file_name(format!("daemon-handoff-{}.bin", std::process::id()))
}

/// The file holds terminal contents, so it is the owner's alone.
///
/// The system must take all of it, so that a full disk shows here. It need
/// not survive a power loss, which ends the shells too: `sync_all` would
/// also wait for the drive on macOS, with every shell stopped.
pub(crate) fn write_private(path: &Path, parts: &[impl AsRef<[u8]>]) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::fd::AsRawFd;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let _ = std::fs::remove_file(path);
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;
    for part in parts {
        file.write_all(part.as_ref())?;
    }
    // Safety: fsync on a descriptor this function owns.
    fd_call(|| unsafe { libc::fsync(file.as_raw_fd()) }).map(drop)
}

/// What tells one file at a path from another put there later: a rename
/// over the path changes the inode, a rewrite in place the size or mtime.
#[derive(Debug, PartialEq, Eq)]
struct FileIdentity {
    dev: u64,
    ino: u64,
    size: u64,
    mtime: i64,
    mtime_nsec: i64,
}

fn file_identity(path: &Path) -> Result<FileIdentity, String> {
    use std::os::unix::fs::MetadataExt;
    let meta = std::fs::metadata(path).map_err(|error| format!("{}: {error}", path.display()))?;
    Ok(FileIdentity {
        dev: meta.dev(),
        ino: meta.ino(),
        size: meta.size(),
        mtime: meta.mtime(),
        mtime_nsec: meta.mtime_nsec(),
    })
}

/// Whether the file at `binary` is still the one that passed the check.
/// exec resolves the path again, and an update that writes the binary in
/// the meantime would otherwise be run unchecked, with the readers already
/// stopped.
fn changed_since_check(binary: &Path, checked: &FileIdentity) -> Option<String> {
    match file_identity(binary) {
        Ok(now) if now == *checked => None,
        Ok(_) => Some(format!(
            "{} changed after it was checked; not replaced",
            binary.display()
        )),
        Err(error) => Some(error),
    }
}

/// What the new image can take over besides the handoff file.
struct Supports {
    control_listener: bool,
    viewer_input: bool,
    unwritten_input: bool,
    viewer_unread: bool,
}

async fn check_with(binary: &Path, file: &Path) -> Result<Supports, String> {
    let mut command = tokio::process::Command::new(binary);
    command
        .arg("--check-handoff")
        .arg(file)
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true);
    let output = tokio::time::timeout(CHECK_TIMEOUT, command.output())
        .await
        .map_err(|_| format!("{} did not answer --check-handoff", binary.display()))?
        .map_err(|error| format!("{}: {error}", binary.display()))?;
    if output.status.success() && confirms_this_format(&output.stdout) {
        let said = String::from_utf8_lossy(&output.stdout);
        let line = said
            .lines()
            .find(|line| confirms_this_format(line.as_bytes()))
            .unwrap_or_default();
        return Ok(Supports {
            // Last on the line: an older image looks for it there.
            control_listener: line.ends_with(" control-listener-v1"),
            viewer_input: line.contains(" viewer-input-v1"),
            unwritten_input: line.contains(" unwritten-input-v1"),
            viewer_unread: line.contains(" viewer-unread-v1"),
        });
    }
    let said = if output.status.success() {
        "it did not confirm the handoff format".into()
    } else {
        String::from_utf8_lossy(&output.stderr)
    };
    Err(format!(
        "{} cannot read this daemon's handoff ({}): {}",
        binary.display(),
        output.status,
        said.trim()
    ))
}

/// Whether `stdout` is `--check-handoff` saying it read a file of the format
/// this daemon writes.
fn confirms_this_format(stdout: &[u8]) -> bool {
    let expected = format!("{}{}:", handoff::CHECK_OK, handoff::VERSION);
    String::from_utf8_lossy(stdout)
        .lines()
        .any(|line| line.starts_with(&expected))
}

/// Remove handoff files an earlier daemon left behind, for instance one
/// killed between writing the file and the `exec`. They hold terminal
/// contents and nothing will read them. The file of a daemon that still runs
/// stays: its next image may be about to read it.
pub fn sweep_stale_files() {
    let ours = INHERITED
        .get()
        .and_then(|inherited| inherited.lock().ok()?.as_ref().map(|i| i.path.clone()));
    let Some(dir) = handoff_path().parent().map(Path::to_path_buf) else {
        return;
    };
    sweep_stale_files_in(&dir, ours.as_deref(), |pid| {
        pid != std::process::id() && crate::process_exists(pid)
    });
}

fn sweep_stale_files_in(dir: &Path, ours: Option<&Path>, other_daemon_runs: impl Fn(u32) -> bool) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name = name.to_string_lossy();
        let Some(writer) = name
            .strip_prefix("daemon-handoff-")
            .and_then(|rest| rest.strip_suffix(".bin"))
        else {
            continue;
        };
        if Some(entry.path().as_path()) != ours && !writer.parse().is_ok_and(&other_daemon_runs) {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

fn c_string(value: OsString) -> Result<CString, String> {
    CString::new(value.into_vec()).map_err(|_| "an argument contains a NUL byte".to_string())
}

/// The `PATH` the new image starts with: this one, with this binary's own
/// directory swapped for the new binary's.
///
/// The app puts its bundle's `Resources/bin`, where this binary lives, at the
/// front of the daemon's `PATH`, so agents and shells find the bundled
/// helpers. The environment carries over the exec unchanged, so an app that
/// moved or was installed elsewhere left the new image naming the old
/// bundle: helpers from a bundle that may be gone or a version behind.
/// `None` when nothing changes.
fn path_for_image(
    path: Option<OsString>,
    from: Option<&Path>,
    to: Option<&Path>,
) -> Option<OsString> {
    let (path, from, to) = (path?, from?, to?);
    if from == to {
        return None;
    }
    let mut changed = false;
    let dirs: Vec<std::path::PathBuf> = std::env::split_paths(&path)
        .map(|dir| {
            if dir == from {
                changed = true;
                to.to_path_buf()
            } else {
                dir
            }
        })
        .collect();
    if !changed {
        return None;
    }
    std::env::join_paths(dirs).ok()
}

/// The hold an E2E run asked for in `<state_dir>/handoff-hold-ms`, capped at
/// [`E2E_HOLD_LIMIT`]. None without a state directory, a file, or a number.
fn e2e_handoff_hold(state_dir: Option<&std::ffi::OsStr>) -> Option<Duration> {
    let path = Path::new(state_dir?).join(E2E_HOLD_FILE);
    let millis: u64 = std::fs::read_to_string(path).ok()?.trim().parse().ok()?;
    Some(Duration::from_millis(millis).min(E2E_HOLD_LIMIT))
}

/// `execve(binary)` with this process's arguments and environment plus
/// `extra`. Returns only on failure.
fn exec(binary: &Path, extra: &[(&str, OsString)]) -> std::io::Error {
    #[cfg(debug_assertions)]
    if std::env::var_os("TERMMESH_HANDOFF_FAIL_EXEC").is_some() {
        // Fault injection for the test of step 3 above; a release build
        // has no such switch.
        return std::io::Error::from_raw_os_error(libc::ENOEXEC);
    }
    let prepared = (|| {
        let path = c_string(binary.as_os_str().to_os_string())?;
        let mut argv = vec![path.clone()];
        for arg in std::env::args_os().skip(1) {
            argv.push(c_string(arg)?);
        }
        let mut envp = Vec::new();
        for (name, value) in std::env::vars_os() {
            if extra.iter().any(|(key, _)| name == *key) {
                continue;
            }
            let mut pair = name;
            pair.push("=");
            pair.push(value);
            envp.push(c_string(pair)?);
        }
        for (name, value) in extra {
            let mut pair = OsString::from(name);
            pair.push("=");
            pair.push(value);
            envp.push(c_string(pair)?);
        }
        Ok::<_, String>((path, argv, envp))
    })();
    let (path, argv, envp) = match prepared {
        Ok(prepared) => prepared,
        Err(error) => return std::io::Error::other(error),
    };
    let mut argv: Vec<*const libc::c_char> = argv.iter().map(|arg| arg.as_ptr()).collect();
    argv.push(std::ptr::null());
    let mut envp: Vec<*const libc::c_char> = envp.iter().map(|pair| pair.as_ptr()).collect();
    envp.push(std::ptr::null());
    // Safety: the pointers outlive the call, and both arrays end in null.
    // The signal mask is inherited across exec, so it is emptied first; the
    // new image expects to start with none blocked.
    unsafe {
        let mut none: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut none);
        libc::pthread_sigmask(libc::SIG_SETMASK, &none, std::ptr::null_mut());
        libc::execve(path.as_ptr(), argv.as_ptr(), envp.as_ptr());
    }
    std::io::Error::last_os_error()
}

/// Replace this daemon with `binary`, keeping every PTY surface. Returns
/// only when it did not happen; the daemon is then as it was.
///
/// `owner_pid` is the GUI process this daemon answers to. A claim made at
/// run time is in memory only, so it is passed on the way a start passes it.
///
/// `blocker` names anything running that the replacement would lose. The
/// caller has asked it once already; it is asked again here with the readers
/// stopped, because reading the trial handoff can take the new binary a
/// while and the answer may have changed.
pub async fn replace_image(
    binary: PathBuf,
    owner_pid: Option<u32>,
    blocker: impl Fn() -> Option<String>,
    parked_teams: impl Fn() -> Vec<(String, String)>,
    resume_agents: &[(String, String)],
) -> String {
    // Two replacements would write and remove the same handoff file, and the
    // image that `exec`s first would read what the other left there.
    static REPLACING: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let Ok(_only) = REPLACING.try_lock() else {
        return "another daemon replacement is in progress".into();
    };
    let Some(host) = PeerHost::active_host() else {
        return "this daemon runs no peer server, so it has no surfaces to hand over".into();
    };
    if !binary.is_absolute() {
        return format!("{} is not an absolute path", binary.display());
    }
    let handoff_file = HandoffFile(handoff_path());
    let file = &handoff_file.0;

    let trial_started = std::time::Instant::now();
    let trial = match host.handoff_trial() {
        Ok(trial) => trial,
        Err(refusal) => return refusal.to_string(),
    };
    if let Err(error) = write_private(file, &handoff::encode_parts(&trial)) {
        return format!("handoff file {}: {error}", file.display());
    }
    drop(trial);
    let checked = match file_identity(&binary) {
        Ok(identity) => identity,
        Err(error) => return error,
    };
    let supports = match check_with(&binary, file).await {
        Ok(s) => s,
        Err(error) => return error,
    };
    let trial_took = trial_started.elapsed();

    // A surface removed from here on keeps its PTY open, so the number in the
    // handoff cannot come to name something else before the `exec`.
    let _surfaces = host.pty.list();
    let mut handoff = match host.park_for_handoff().await {
        Ok(handoff) => handoff,
        Err(refusal) => return refusal.to_string(),
    };
    let _resume = ResumeOnDrop(&host);
    if let Some(hold) = e2e_handoff_hold(std::env::var_os(E2E_STATE_DIR_ENV).as_deref()) {
        tracing::warn!("E2E handoff hold: waiting {hold:?} with surface admission closed");
        tokio::time::sleep(hold).await;
    }
    // First, or a connection whose shell takes no input would not stop in time.
    host.pty.park_input();
    let mut viewers = if supports.viewer_input {
        Some(input_handoff::hold().await)
    } else {
        None
    };
    if let Some(viewers) = viewers.as_mut().filter(|_| supports.viewer_unread) {
        handoff.manager.viewer_unread = viewers.take_unread();
    }
    let unwritten = host.pty.unwritten_input();
    if supports.unwritten_input {
        handoff.manager.unwritten_input = unwritten;
    } else if !unwritten.is_empty() {
        tracing::warn!(
            "{} does not take over input that {} shell(s) have not read; it is lost",
            binary.display(),
            unwritten.len()
        );
    }
    let fds = handoff.manager.fds();
    let stopped_at = std::time::Instant::now();
    let written = match blocker().or_else(|| changed_since_check(&binary, &checked)) {
        Some(blocker) => Err(blocker),
        None => write_private(file, &handoff::encode_parts(&handoff))
            .map_err(|error| format!("handoff file {}: {error}", file.display())),
    };
    let error = match written {
        Err(error) => error,
        Ok(()) => {
            tracing::info!(
                "replacing this daemon with {}: {} surface(s) and {} agent surface(s) handed over, trial took {trial_took:?}, readers stopped {:?} ago",
                binary.display(),
                handoff.manager.surfaces.len(),
                handoff.manager.agents.len(),
                stopped_at.elapsed()
            );
            let mut extra = vec![
                (FILE_ENV, file.clone().into_os_string()),
                (
                    FDS_ENV,
                    fds.iter()
                        .map(i32::to_string)
                        .collect::<Vec<_>>()
                        .join(",")
                        .into(),
                ),
                (AGENTS_ENV, encode_agents(&agent_groups(&handoff)).into()),
            ];
            if let Some(pid) = owner_pid {
                extra.push(("TERMMESH_OWNER_PID", pid.to_string().into()));
            }
            for (name, value) in crate::remote::applied_environment() {
                extra.push((name, value.into()));
            }
            let parked = parked_teams();
            if !parked.is_empty() {
                extra.push((PARKED_TEAMS_ENV, encode_parked_teams(&parked).into()));
            }
            if !resume_agents.is_empty() {
                extra.push((RESUME_AGENTS_ENV, encode_parked_teams(resume_agents).into()));
            }
            if let Some(limit) = crate::peer::fd_limit::ensure_raised() {
                extra.push((OPEN_FILE_LIMIT_ENV, limit.rlim_cur.to_string().into()));
            }
            if let Some(path) = path_for_image(
                std::env::var_os("PATH"),
                std::env::current_exe()
                    .ok()
                    .as_deref()
                    .and_then(Path::parent),
                binary.parent(),
            ) {
                extra.push(("PATH", path));
            }
            let error = (|| -> std::io::Result<std::io::Error> {
                use std::os::fd::AsRawFd;
                check_handed_fds(&handoff.manager).map_err(std::io::Error::other)?;
                for &fd in &fds {
                    set_inheritable(fd, true)?;
                }
                let _listener = if supports.control_listener {
                    let (fd, record) = crate::socket::copy_control_listener()?;
                    extra.push((crate::socket::CONTROL_ENV, record.into()));
                    set_inheritable(fd.as_raw_fd(), true)?;
                    Some(fd)
                } else {
                    None
                };
                if let Some(record) = viewers.as_ref().and_then(|viewers| viewers.pass_on()) {
                    extra.push((input_handoff::VIEWERS_ENV, record.into()));
                }
                Ok(exec(&binary, &extra))
            })()
            .unwrap_or_else(|e| e);
            for &fd in &fds {
                if let Err(error) = set_inheritable(fd, false) {
                    tracing::error!(fd, %error, "a child process may inherit this descriptor");
                }
            }
            format!("exec {}: {error}", binary.display())
        }
    };
    tracing::error!("daemon replacement did not happen: {error}; carrying on unchanged");
    error
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_e2e_hold_needs_a_state_dir_and_a_number_and_is_capped() {
        assert_eq!(e2e_handoff_hold(None), None);
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(e2e_handoff_hold(Some(dir.path().as_os_str())), None);
        std::fs::write(dir.path().join(E2E_HOLD_FILE), "1500\n").unwrap();
        assert_eq!(
            e2e_handoff_hold(Some(dir.path().as_os_str())),
            Some(Duration::from_millis(1500))
        );
        std::fs::write(dir.path().join(E2E_HOLD_FILE), "999999").unwrap();
        assert_eq!(
            e2e_handoff_hold(Some(dir.path().as_os_str())),
            Some(E2E_HOLD_LIMIT)
        );
        std::fs::write(dir.path().join(E2E_HOLD_FILE), "soon").unwrap();
        assert_eq!(e2e_handoff_hold(Some(dir.path().as_os_str())), None);
    }

    #[test]
    fn a_binary_put_over_the_checked_one_is_noticed() {
        let dir = tempfile::tempdir().unwrap();
        let binary = dir.path().join("term-meshd");
        std::fs::write(&binary, b"checked").unwrap();
        let checked = file_identity(&binary).unwrap();
        assert_eq!(changed_since_check(&binary, &checked), None);

        // An update renames a new file over the path.
        let update = dir.path().join("term-meshd.new");
        std::fs::write(&update, b"checked").unwrap();
        std::fs::rename(&update, &binary).unwrap();
        assert!(changed_since_check(&binary, &checked).is_some());

        std::fs::remove_file(&binary).unwrap();
        assert!(changed_since_check(&binary, &checked).is_some(), "gone");
    }

    #[test]
    fn a_sweep_keeps_the_handoff_of_a_daemon_that_still_runs() {
        let dir = tempfile::tempdir().unwrap();
        let file = |name: &str| {
            let path = dir.path().join(name);
            std::fs::write(&path, b"x").unwrap();
            path
        };
        let ours = file("daemon-handoff-10.bin");
        let running = file("daemon-handoff-20.bin");
        let dead = file("daemon-handoff-30.bin");
        let unnamed = file("daemon-handoff-x.bin");
        let other = file("peer-workspaces.json");

        sweep_stale_files_in(dir.path(), Some(&ours), |pid| pid == 20);

        assert!(ours.exists(), "the one this image is about to read");
        assert!(running.exists(), "another daemon's");
        assert!(!dead.exists());
        assert!(!unnamed.exists());
        assert!(other.exists());
    }

    #[test]
    fn a_file_that_is_not_a_handoff_fails_the_check() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("handoff.bin");
        assert!(check_file(&path).is_err(), "missing file");
        std::fs::write(&path, b"not a handoff").unwrap();
        assert!(check_file(&path).is_err());
    }

    #[test]
    fn the_agent_list_reads_back_and_skips_damage() {
        let agents = [(4242, 4242), (77, 70)];
        assert_eq!(decode_agents(&encode_agents(&agents)), agents);
        assert_eq!(decode_agents(""), []);
        assert_eq!(decode_agents("12:12,x:3,9,5:5"), [(12, 12), (5, 5)]);
    }

    #[test]
    fn only_this_process_s_own_children_are_ended() {
        use std::io::BufRead;
        use std::os::unix::process::CommandExt;
        let mut child = std::process::Command::new("/bin/sh")
            .args(["-c", "trap '' TERM; echo ready; sleep 30"])
            .process_group(0)
            .stdout(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let pid = child.id() as libc::pid_t;
        let mut ready = String::new();
        std::io::BufReader::new(child.stdout.take().unwrap())
            .read_line(&mut ready)
            .unwrap();
        // Not a child of this process: never signalled.
        end_orphaned_agents(&[(1, 1), (std::process::id() as libc::pid_t, 0)]);
        let started = std::time::Instant::now();
        end_orphaned_agents(&[(pid, pid)]);
        assert!(
            started.elapsed() >= ORPHAN_AGENT_GRACE,
            "SIGTERM was ignored, so SIGKILL ended it"
        );
        assert!(child.try_wait().is_err(), "ended and already reaped");
    }

    #[test]
    fn only_the_check_line_for_this_format_is_a_yes() {
        let yes = format!(
            "{}{}: 2 surface(s), 1 workspace(s)\n",
            handoff::CHECK_OK,
            handoff::VERSION
        );
        assert!(confirms_this_format(yes.as_bytes()));
        let other = format!(
            "{}{}: 2 surface(s)\n",
            handoff::CHECK_OK,
            handoff::VERSION + 1
        );
        assert!(!confirms_this_format(other.as_bytes()));
        let longer = format!("{}{}0: 2 surface(s)\n", handoff::CHECK_OK, handoff::VERSION);
        assert!(!confirms_this_format(longer.as_bytes()));
        assert!(!confirms_this_format(b""));
        assert!(!confirms_this_format(b"ok\n"));
    }

    #[test]
    fn a_descriptor_the_next_image_could_not_use_is_found_before_the_exec() {
        use std::os::fd::AsRawFd;
        let (read, write) = std::io::pipe().unwrap();
        let file = tempfile::tempfile().unwrap();
        let agent = |stdin_fd, stdout_fd, stderr_fd| {
            let mut manager = handoff::tests::sample().manager;
            manager.surfaces.clear();
            manager.agents.truncate(1);
            let agent = &mut manager.agents[0];
            (agent.stdin_fd, agent.stdout_fd, agent.stderr_fd) = (stdin_fd, stdout_fd, stderr_fd);
            manager
        };
        let (read, write, file) = (read.as_raw_fd(), write.as_raw_fd(), file.as_raw_fd());
        assert_eq!(check_handed_fds(&agent(-1, read, write)), Ok(()));
        assert!(check_handed_fds(&agent(-1, read, read)).is_err());
        assert!(check_handed_fds(&agent(-1, read, 2)).is_err());
        assert!(check_handed_fds(&agent(-1, read, file)).is_err());
        assert!(check_handed_fds(&agent(-1, read, -1)).is_err());
        assert!(check_handed_fds(&agent(-1, read, i32::MAX)).is_err());

        let mut shell = handoff::tests::sample().manager;
        shell.agents.clear();
        shell.surfaces.truncate(1);
        shell.surfaces[0].master_fd = read;
        assert!(check_handed_fds(&shell).unwrap_err().contains("not a PTY"));
    }

    #[test]
    fn the_handoff_file_is_private() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state").join("handoff.bin");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, b"left by an earlier attempt").unwrap();
        write_private(&path, &[b"contents"]).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"contents");
        let mode = std::fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    #[test]
    fn the_new_image_finds_helpers_in_its_own_bundle() {
        let old = Path::new("/Applications/old.app/Contents/Resources/bin");
        let new = Path::new("/Applications/new.app/Contents/Resources/bin");
        let path = OsString::from(format!("{}:/usr/bin:/bin", old.display()));
        assert_eq!(
            path_for_image(Some(path.clone()), Some(old), Some(new)),
            Some(OsString::from(format!("{}:/usr/bin:/bin", new.display())))
        );
        assert_eq!(
            path_for_image(Some(path.clone()), Some(old), Some(old)),
            None
        );
        assert_eq!(
            path_for_image(Some("/usr/bin:/bin".into()), Some(old), Some(new)),
            None,
            "a PATH without this binary's directory is left as it is"
        );
        assert_eq!(path_for_image(None, Some(old), Some(new)), None);
    }

    #[test]
    fn parked_teams_survive_the_environment_round_trip() {
        let teams = vec![
            (
                "alpha".to_string(),
                "0b7c7f2e-0000-4000-8000-000000000001".to_string(),
            ),
            (
                "팀 \"β\"".to_string(),
                "0b7c7f2e-0000-4000-8000-000000000002".to_string(),
            ),
        ];
        assert_eq!(decode_parked_teams(&encode_parked_teams(&teams)), teams);
        assert!(decode_parked_teams("not json").is_empty());
    }

    #[test]
    fn os_strings_with_a_nul_are_refused() {
        use std::os::unix::ffi::OsStrExt;
        assert!(c_string(OsString::from("a\0b")).is_err());
        assert_eq!(
            c_string(OsString::from("abc")).unwrap().as_bytes(),
            std::ffi::OsStr::new("abc").as_bytes()
        );
    }
}
