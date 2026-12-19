//! Keep the daemon's file log bounded while it runs.
//!
//! The app rotates `/tmp/term-meshd.log` only when it spawns a daemon, so a
//! daemon that ran for days wrote one file without limit: on 2026-12-18 the
//! previous generation was 1.4 GB when the disk filled. This checks the file
//! behind stdout periodically and moves it to `<log>.1` past the same cap,
//! following the app's rules (`TermMeshDaemon.rotateDaemonLog`): one previous
//! generation, an exclusive `flock` so a spawning app and this daemon never
//! both rename, and no rename when the path already names another file.

use std::ffi::{CString, OsString};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::time::Duration;

/// Same cap as the app's `daemonLogMaxBytes`.
pub const MAX_BYTES: u64 = 50 * 1024 * 1024;
const CHECK_INTERVAL: Duration = Duration::from_secs(15);
const LOG_FLAGS: libc::c_int =
    libc::O_WRONLY | libc::O_APPEND | libc::O_CREAT | libc::O_NOFOLLOW | libc::O_CLOEXEC;

#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    UnderCap,
    /// The log was moved to `<log>.1`; it held this many bytes.
    Rotated(u64),
    /// Another process had already rotated; the fds now append to the new log.
    Reopened,
    /// Not a regular file with a path: a journal, a pipe, /dev/null.
    NotAFile,
    Failed(String),
}

/// Rotate the regular file that `fds[0]` writes to when it is over `max_bytes`,
/// then point every fd in `fds` at a fresh file at `path`.
///
/// `path` is the log's name, read once at startup: after a rename, macOS
/// reports the fd's new name (`<log>.1`), so reading it again here would
/// rotate the previous generation instead of the log.
pub fn rotate_if_over(fds: &[libc::c_int], path: &Path, max_bytes: u64) -> Outcome {
    let Some(&fd) = fds.first() else {
        return Outcome::NotAFile;
    };
    let Some(opened) = fstat(fd) else {
        return Outcome::NotAFile;
    };
    if opened.st_mode & libc::S_IFMT != libc::S_IFREG {
        return Outcome::NotAFile;
    }
    let size = opened.st_size as u64;
    if size <= max_bytes {
        return Outcome::UnderCap;
    }
    let Ok(c_path) = CString::new(path.as_os_str().as_bytes()) else {
        return Outcome::Failed("log path contains NUL".to_string());
    };
    let mut generation = path.as_os_str().to_owned();
    generation.push(".1");
    let Ok(c_generation) = CString::new(generation.into_vec()) else {
        return Outcome::Failed("log path contains NUL".to_string());
    };

    // SAFETY: plain syscalls on fds this process owns and NUL-terminated paths.
    unsafe {
        if libc::flock(fd, libc::LOCK_EX) != 0 {
            return Outcome::Failed(format!("flock: {}", std::io::Error::last_os_error()));
        }
        let mut current: libc::stat = std::mem::zeroed();
        let still_current = libc::lstat(c_path.as_ptr(), &mut current) == 0
            && current.st_dev == opened.st_dev
            && current.st_ino == opened.st_ino;
        if still_current && libc::rename(c_path.as_ptr(), c_generation.as_ptr()) != 0 {
            let error = std::io::Error::last_os_error();
            libc::flock(fd, libc::LOCK_UN);
            return Outcome::Failed(format!("rename: {error}"));
        }
        let fresh = libc::open(c_path.as_ptr(), LOG_FLAGS, 0o644 as libc::c_uint);
        let open_error = std::io::Error::last_os_error();
        // Before dup2: stdout and stderr share one open file, so closing fd 1
        // alone would keep the lock held through fd 2 and block the app's
        // spawn-time rotation for as long as this daemon runs.
        libc::flock(fd, libc::LOCK_UN);
        if fresh < 0 {
            // A full disk can refuse the new inode. The old file stays the log.
            return Outcome::Failed(format!("open: {open_error}"));
        }
        let mut redirect_error = None;
        for &target in fds {
            while libc::dup2(fresh, target) < 0 {
                let error = std::io::Error::last_os_error();
                if error.kind() != std::io::ErrorKind::Interrupted {
                    redirect_error.get_or_insert(format!("dup2 fd {target}: {error}"));
                    break;
                }
            }
        }
        libc::close(fresh);
        if let Some(error) = redirect_error {
            // An fd left on the moved file escapes the cap check, which
            // only stats the first fd.
            return Outcome::Failed(error);
        }
        if still_current {
            Outcome::Rotated(size)
        } else {
            Outcome::Reopened
        }
    }
}

fn fstat(fd: libc::c_int) -> Option<libc::stat> {
    // SAFETY: fstat writes into a zeroed stat buffer.
    unsafe {
        let mut info: libc::stat = std::mem::zeroed();
        (libc::fstat(fd, &mut info) == 0).then_some(info)
    }
}

#[cfg(target_os = "macos")]
fn fd_path(fd: libc::c_int) -> Option<PathBuf> {
    let mut buffer = vec![0u8; libc::PATH_MAX as usize];
    // SAFETY: F_GETPATH writes at most PATH_MAX bytes including the NUL.
    if unsafe { libc::fcntl(fd, libc::F_GETPATH, buffer.as_mut_ptr()) } != 0 {
        return None;
    }
    let length = buffer.iter().position(|byte| *byte == 0)?;
    buffer.truncate(length);
    Some(PathBuf::from(OsString::from_vec(buffer)))
}

#[cfg(not(target_os = "macos"))]
fn fd_path(fd: libc::c_int) -> Option<PathBuf> {
    let path = std::fs::read_link(format!("/proc/self/fd/{fd}")).ok()?;
    // An unlinked file reads as "<path> (deleted)"; there is nothing to rotate.
    (!path.as_os_str().as_bytes().ends_with(b" (deleted)")).then_some(path)
}

/// Check stdout every few seconds for the life of the process. Does nothing
/// when stdout is not a regular file.
pub fn spawn() {
    let regular =
        fstat(libc::STDOUT_FILENO).is_some_and(|info| info.st_mode & libc::S_IFMT == libc::S_IFREG);
    let Some(path) = regular.then(|| fd_path(libc::STDOUT_FILENO)).flatten() else {
        return;
    };
    let fds = fds_on_same_file(libc::STDOUT_FILENO, libc::STDERR_FILENO);
    let spawned = std::thread::Builder::new()
        .name("log-rotation".to_string())
        .spawn(move || loop {
            std::thread::sleep(CHECK_INTERVAL);
            match rotate_if_over(&fds, &path, MAX_BYTES) {
                Outcome::Rotated(bytes) => {
                    tracing::info!(
                        "daemon log rotated: kept {bytes} bytes in the previous generation"
                    )
                }
                Outcome::Reopened => tracing::info!("daemon log reopened after another rotation"),
                Outcome::Failed(error) => {
                    tracing::warn!("daemon log rotation failed: {error}")
                }
                Outcome::UnderCap | Outcome::NotAFile => {}
            }
        });
    if let Err(error) = spawned {
        tracing::warn!("daemon log rotation thread did not start: {error}");
    }
}

/// `primary`, plus `other` only when it writes to the same file. A stderr
/// sent to a terminal, pipe or separate log keeps its own destination.
fn fds_on_same_file(primary: libc::c_int, other: libc::c_int) -> Vec<libc::c_int> {
    let same = match (fstat(primary), fstat(other)) {
        (Some(a), Some(b)) => a.st_dev == b.st_dev && a.st_ino == b.st_ino,
        _ => false,
    };
    if same {
        vec![primary, other]
    } else {
        vec![primary]
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::os::fd::AsRawFd;

    fn write_fd(fd: libc::c_int, bytes: &[u8]) {
        // SAFETY: writes a live buffer to an fd the test opened.
        let written = unsafe { libc::write(fd, bytes.as_ptr().cast(), bytes.len()) };
        assert_eq!(written, bytes.len() as isize);
    }

    #[test]
    fn a_log_over_the_cap_moves_to_the_previous_generation() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("daemon.log");
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .unwrap();
        file.write_all(&[b'a'; 64]).unwrap();
        let fd = file.as_raw_fd();

        assert_eq!(rotate_if_over(&[fd], &path, 32), Outcome::Rotated(64));
        write_fd(fd, b"after");

        assert_eq!(
            std::fs::read(dir.path().join("daemon.log.1"))
                .unwrap()
                .len(),
            64
        );
        assert_eq!(std::fs::read(&path).unwrap(), b"after");
    }

    #[test]
    fn a_failed_redirect_is_reported_instead_of_a_rotation() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("daemon.log");
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .unwrap();
        file.write_all(&[b'a'; 64]).unwrap();

        // dup2 refuses a negative target with EBADF.
        let outcome = rotate_if_over(&[file.as_raw_fd(), -1], &path, 32);

        assert!(
            matches!(&outcome, Outcome::Failed(message) if message.starts_with("dup2 fd -1")),
            "{outcome:?}"
        );
    }

    #[test]
    fn stderr_follows_the_log_only_when_it_shares_the_file() {
        let dir = tempfile::tempdir().unwrap();
        let log = std::fs::File::create(dir.path().join("daemon.log")).unwrap();
        let shared = log.try_clone().unwrap();
        let separate = std::fs::File::create(dir.path().join("errors.log")).unwrap();
        let mut pipe = [0; 2];
        // SAFETY: pipe fills two fds that the test closes below.
        assert_eq!(unsafe { libc::pipe(pipe.as_mut_ptr()) }, 0);

        let fd = log.as_raw_fd();
        assert_eq!(
            fds_on_same_file(fd, shared.as_raw_fd()),
            vec![fd, shared.as_raw_fd()]
        );
        assert_eq!(fds_on_same_file(fd, separate.as_raw_fd()), vec![fd]);
        assert_eq!(fds_on_same_file(fd, pipe[1]), vec![fd]);

        // SAFETY: closes the pipe fds opened above.
        unsafe {
            libc::close(pipe[0]);
            libc::close(pipe[1]);
        }
    }

    #[test]
    fn a_log_under_the_cap_is_left_alone() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("daemon.log");
        let mut file = std::fs::File::create(&path).unwrap();
        file.write_all(b"small").unwrap();

        assert_eq!(
            rotate_if_over(&[file.as_raw_fd()], &path, 32),
            Outcome::UnderCap
        );
        assert!(!dir.path().join("daemon.log.1").exists());
    }

    #[test]
    fn a_log_another_process_rotated_is_reopened_without_a_second_rename() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("daemon.log");
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .unwrap();
        file.write_all(&[b'a'; 64]).unwrap();
        std::fs::rename(&path, dir.path().join("daemon.log.1")).unwrap();
        std::fs::write(&path, b"newer").unwrap();
        let fd = file.as_raw_fd();

        assert_eq!(rotate_if_over(&[fd], &path, 32), Outcome::Reopened);
        write_fd(fd, b"+after");

        assert_eq!(
            std::fs::read(dir.path().join("daemon.log.1"))
                .unwrap()
                .len(),
            64
        );
        assert_eq!(std::fs::read(&path).unwrap(), b"newer+after");
    }

    #[test]
    fn a_pipe_is_not_rotated() {
        let mut fds = [0; 2];
        // SAFETY: pipe fills two fds that the test closes below.
        assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
        assert_eq!(
            rotate_if_over(&[fds[1]], Path::new("/nonexistent"), 0),
            Outcome::NotAFile
        );
        // SAFETY: closing the fds pipe returned.
        unsafe {
            libc::close(fds[0]);
            libc::close(fds[1]);
        }
    }
}
