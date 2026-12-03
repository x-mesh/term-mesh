//! The tail of a backgrounded shell's output, read for a viewer on another
//! machine.
//!
//! claude writes each backgrounded shell's output to
//! `/tmp/claude-<uid>/<project>/<session>/tasks/<id>.output` and reports that
//! path in its stream. A viewer that is attached to the agent's surface sees
//! the path but not the file, which lives here. The path comes from the peer,
//! so nothing outside claude's task directory is opened. This mirrors the
//! app's local reader, `BackgroundTaskLogTail.read`.

use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

/// The most a single read returns.
pub const MAX_BYTES: u64 = 65_536;

const OUTSIDE: &str = "the output path is outside claude's task directory";
const CANNOT_OPEN: &str = "cannot open the output file";
const NOT_TASK_OUTPUT: &str = "the output path is not a task output file";

#[derive(Debug, PartialEq, Eq, serde::Serialize)]
pub struct LogTail {
    pub text: String,
    pub truncated: bool,
}

/// claude's task directory for the user this daemon runs as.
pub fn claude_task_output_root() -> PathBuf {
    // SAFETY: getuid has no preconditions and cannot fail.
    PathBuf::from(format!("/tmp/claude-{}", unsafe { libc::getuid() }))
}

/// Blocking file I/O: call it off the connection's reader task.
pub fn read(path: &str, root: &Path, max_bytes: u64) -> Result<LogTail, String> {
    if !Path::new(path).is_absolute() {
        return Err("the output path is not absolute".into());
    }
    let root = std::fs::canonicalize(root)
        .map_err(|_| "claude's task directory does not exist".to_string())?;
    let resolved = std::fs::canonicalize(path).map_err(|_| CANNOT_OPEN.to_string())?;
    if !is_inside(&resolved, &root) {
        return Err(OUTSIDE.into());
    }
    // The root also holds every session's scratchpad. A backgrounded shell's
    // output sits directly in a `tasks` directory; nothing else is served.
    if resolved.parent().and_then(Path::file_name) != Some(std::ffi::OsStr::new("tasks")) {
        return Err(NOT_TASK_OUTPUT.into());
    }
    // O_NONBLOCK: opening a FIFO for reading would otherwise wait for a
    // writer, and a viewer polls this every second.
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(&resolved)
        .map_err(|_| CANNOT_OPEN.to_string())?;
    let meta = file.metadata().map_err(|_| CANNOT_OPEN.to_string())?;
    if !meta.file_type().is_file() {
        return Err("the output path is not a regular file".into());
    }
    // A path component swapped between the check and the open would point
    // the descriptor elsewhere; ask the descriptor where it points.
    match opened_path(&file) {
        Some(opened) if is_inside(&opened, &root) => {}
        _ => return Err(OUTSIDE.into()),
    }
    tail(file, meta.len(), max_bytes).map_err(|_| "cannot read the output file".to_string())
}

fn is_inside(path: &Path, root: &Path) -> bool {
    path != root && path.starts_with(root)
}

#[cfg(target_os = "macos")]
fn opened_path(file: &File) -> Option<PathBuf> {
    use std::ffi::CStr;
    use std::os::fd::AsRawFd;
    let mut buffer = [0 as libc::c_char; libc::PATH_MAX as usize];
    // SAFETY: F_GETPATH writes at most MAXPATHLEN (== PATH_MAX) bytes,
    // NUL-terminated, into the buffer.
    if unsafe { libc::fcntl(file.as_raw_fd(), libc::F_GETPATH, buffer.as_mut_ptr()) } != 0 {
        return None;
    }
    // SAFETY: fcntl succeeded, so the buffer holds a NUL-terminated string.
    let text = unsafe { CStr::from_ptr(buffer.as_ptr()) };
    Some(PathBuf::from(text.to_str().ok()?))
}

#[cfg(target_os = "linux")]
fn opened_path(file: &File) -> Option<PathBuf> {
    use std::os::fd::AsRawFd;
    std::fs::read_link(format!("/proc/self/fd/{}", file.as_raw_fd())).ok()
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn opened_path(_file: &File) -> Option<PathBuf> {
    None
}

/// At most `max_bytes` (plus one byte of look-behind) of whatever the file
/// has grown to since `size` was measured.
fn tail(mut file: File, size: u64, max_bytes: u64) -> std::io::Result<LogTail> {
    if size <= max_bytes {
        let mut data = Vec::new();
        (&mut file).take(max_bytes + 1).read_to_end(&mut data)?;
        if data.len() as u64 <= max_bytes {
            return Ok(LogTail {
                text: String::from_utf8_lossy(&data).into_owned(),
                truncated: false,
            });
        }
        // It grew past the cap after it was measured: a tail view does not
        // show the head of the file, so cut at its new size.
        let grown = file.seek(SeekFrom::End(0))?;
        return truncated_tail(&mut file, grown.max(max_bytes + 1), max_bytes);
    }
    truncated_tail(&mut file, size, max_bytes)
}

fn truncated_tail(file: &mut File, size: u64, max_bytes: u64) -> std::io::Result<LogTail> {
    // One byte of look-behind tells whether the cut landed on a line start.
    file.seek(SeekFrom::Start(size - max_bytes - 1))?;
    let mut data = Vec::new();
    file.take(max_bytes + 1).read_to_end(&mut data)?;
    let kept: &[u8] = if data.first() == Some(&b'\n') {
        &data[1..]
    } else if let Some(cut) = data.iter().position(|b| *b == b'\n') {
        &data[cut + 1..]
    } else {
        &[]
    };
    Ok(LogTail {
        text: String::from_utf8_lossy(kept).into_owned(),
        truncated: true,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn root_with(name: &str, contents: &[u8]) -> (tempfile::TempDir, String) {
        let dir = tempfile::tempdir().expect("tempdir");
        let tasks = dir.path().join("proj/session/tasks");
        std::fs::create_dir_all(&tasks).expect("tasks dir");
        let path = tasks.join(name);
        std::fs::write(&path, contents).expect("write");
        (dir, path.to_string_lossy().into_owned())
    }

    #[test]
    fn a_small_file_is_read_whole() {
        let (root, path) = root_with("b1.output", b"one\ntwo\n");
        assert_eq!(
            read(&path, root.path(), MAX_BYTES),
            Ok(LogTail {
                text: "one\ntwo\n".into(),
                truncated: false
            })
        );
    }

    #[test]
    fn a_long_file_is_cut_at_the_next_line_start() {
        let (root, path) = root_with("b1.output", b"aaaa\nbbbb\ncccc\n");
        assert_eq!(
            read(&path, root.path(), 8),
            Ok(LogTail {
                text: "cccc\n".into(),
                truncated: true
            })
        );
        // The cut falls exactly on a line start, so that line is kept.
        assert_eq!(
            read(&path, root.path(), 10),
            Ok(LogTail {
                text: "bbbb\ncccc\n".into(),
                truncated: true
            })
        );
    }

    #[test]
    fn a_file_inside_the_root_but_outside_a_tasks_directory_is_not_read() {
        let (root, _) = root_with("b1.output", b"");
        let scratch = root.path().join("proj/session/scratchpad");
        std::fs::create_dir_all(&scratch).expect("scratchpad");
        let notes = scratch.join("notes.txt");
        std::fs::write(&notes, b"private\n").expect("write");
        assert_eq!(
            read(&notes.to_string_lossy(), root.path(), MAX_BYTES),
            Err(NOT_TASK_OUTPUT.into())
        );
    }

    #[test]
    fn invalid_utf8_is_decoded_lossily() {
        let (root, path) = root_with("b1.output", &[0x61, 0xFF, 0x62, 0x0A]);
        assert_eq!(
            read(&path, root.path(), MAX_BYTES).map(|t| t.text),
            Ok("a\u{FFFD}b\n".into())
        );
    }

    #[test]
    fn a_path_outside_the_root_is_not_read() {
        let (_outside_root, outside) = root_with("secret.output", b"secret\n");
        let (root, _) = root_with("b1.output", b"");
        assert_eq!(read(&outside, root.path(), MAX_BYTES), Err(OUTSIDE.into()));
    }

    #[test]
    fn a_dot_dot_path_is_judged_by_where_it_resolves() {
        let (outer, path) = root_with("b1.output", b"tick\n");
        let session = Path::new(&path)
            .parent()
            .and_then(Path::parent)
            .expect("session")
            .to_path_buf();
        std::fs::write(outer.path().join("secret.output"), b"secret\n").expect("write");
        let back_inside = format!("{}/tasks/../tasks/b1.output", session.display());
        assert!(read(&back_inside, &session, MAX_BYTES).is_ok());
        let escape = format!("{}/tasks/../../../secret.output", session.display());
        assert_eq!(read(&escape, &session, MAX_BYTES), Err(OUTSIDE.into()));
    }

    #[test]
    fn a_symlink_inside_the_root_pointing_out_is_not_read() {
        let (_outside_root, outside) = root_with("secret.output", b"secret\n");
        let (root, inside) = root_with("b1.output", b"");
        std::fs::remove_file(&inside).expect("remove");
        std::os::unix::fs::symlink(&outside, &inside).expect("symlink");
        assert_eq!(read(&inside, root.path(), MAX_BYTES), Err(OUTSIDE.into()));
    }

    #[test]
    fn the_root_itself_and_a_directory_are_not_read() {
        let (root, path) = root_with("b1.output", b"");
        let tasks = Path::new(&path).parent().expect("parent");
        assert_eq!(
            read(&root.path().to_string_lossy(), root.path(), MAX_BYTES),
            Err(OUTSIDE.into())
        );
        assert_eq!(
            read(&tasks.to_string_lossy(), root.path(), MAX_BYTES),
            Err(NOT_TASK_OUTPUT.into())
        );
        let nested = tasks.join("dir");
        std::fs::create_dir(&nested).expect("dir in tasks");
        assert_eq!(
            read(&nested.to_string_lossy(), root.path(), MAX_BYTES),
            Err("the output path is not a regular file".into())
        );
    }

    #[test]
    fn a_fifo_is_refused_without_blocking() {
        let (root, path) = root_with("b1.output", b"");
        std::fs::remove_file(&path).expect("remove");
        let c_path = std::ffi::CString::new(path.clone()).expect("cstring");
        // SAFETY: a valid NUL-terminated path and mode.
        assert_eq!(unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) }, 0);
        assert_eq!(
            read(&path, root.path(), MAX_BYTES),
            Err("the output path is not a regular file".into())
        );
    }

    #[test]
    fn a_relative_or_missing_path_is_refused() {
        let (root, _) = root_with("b1.output", b"");
        assert_eq!(
            read("proj/session/tasks/b1.output", root.path(), MAX_BYTES),
            Err("the output path is not absolute".into())
        );
        let missing = root.path().join("proj/session/tasks/none.output");
        assert_eq!(
            read(&missing.to_string_lossy(), root.path(), MAX_BYTES),
            Err(CANNOT_OPEN.into())
        );
    }
}
