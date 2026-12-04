//! The tail of a backgrounded shell's output, read for a viewer on another
//! machine.
//!
//! claude writes each backgrounded shell's output to
//! `/tmp/claude-<uid>/<project>/<session>/tasks/<id>.output` and reports that
//! path in its stream. A viewer that is attached to the agent's surface sees
//! the path but not the file, which lives here. The path comes from the peer,
//! so nothing outside claude's task directory is opened. This mirrors the
//! app's local reader, `BackgroundTaskLogTail.read`.
//!
//! The list of jobs comes from the same session's transcript, which also
//! lives here: `read_transcript_events` sends the lines that report jobs, and
//! the app folds them as it folds a local transcript.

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

/// What a viewer gets of a Claude transcript: the lines that may report a
/// background job, and where to continue.
#[derive(Debug, PartialEq, Eq, serde::Serialize)]
pub struct TranscriptChunk {
    /// Byte offset just past the last line looked at. A line still being
    /// written is not looked at, so the next read starts at it.
    pub offset: u64,
    pub lines: Vec<String>,
    /// The file holds more past `offset`: ask again without waiting.
    pub more: bool,
}

/// A resumed session can bring a long transcript; its newest part holds any
/// job still running. The app's local watcher reads the same amount.
pub const TRANSCRIPT_INITIAL_BYTES: u64 = 16 << 20;
pub const TRANSCRIPT_READ_BYTES: u64 = 4 << 20;
/// Kept well under the frame limit, since JSON escaping can grow a line.
pub const TRANSCRIPT_ANSWER_BYTES: usize = 2 << 20;

/// The app's `ClaudeTranscriptBackgroundTracker` reads only lines holding one
/// of these; the rest of a transcript (replies, tool output) stays here.
const EVENT_MARKERS: [&[u8]; 5] = [
    b"\"Bash\"",
    b"run_in_background",
    b"backgroundTaskId",
    b"isAsync",
    b"task-notification",
];

/// The app's `CodexRolloutEvent.parse` looks only at rollout lines holding
/// one of these.
pub const CODEX_EVENT_MARKERS: [&[u8]; 3] = [b"exec_command", b"session_id", b"CommandExecution"];

/// Read the transcript from `from`, or from its tail when `from` is `None`
/// or past the end (claude rewrote the file). Blocking file I/O.
pub fn read_transcript_events(
    path: &Path,
    from: Option<u64>,
    initial_bytes: u64,
    read_bytes: u64,
    answer_bytes: usize,
) -> std::io::Result<TranscriptChunk> {
    read_marked_lines(
        path,
        from,
        initial_bytes,
        read_bytes,
        answer_bytes,
        &EVENT_MARKERS,
    )
}

/// The lines of an append-only JSONL file that hold one of `markers`, read
/// as `read_transcript_events` reads a Claude transcript.
pub fn read_marked_lines(
    path: &Path,
    from: Option<u64>,
    initial_bytes: u64,
    read_bytes: u64,
    answer_bytes: usize,
    markers: &[&[u8]],
) -> std::io::Result<TranscriptChunk> {
    let mut file = File::open(path)?;
    let size = file.metadata()?.len();
    let (start, drop_first) = match from {
        Some(offset) if offset <= size => (offset, false),
        Some(_) => (0, false),
        None if size > initial_bytes => (size - initial_bytes, true),
        None => (0, false),
    };
    file.seek(SeekFrom::Start(start))?;
    let mut data = Vec::new();
    (&mut file).take(read_bytes).read_to_end(&mut data)?;

    let mut pos = 0;
    let mut found_newline = false;
    if drop_first {
        // The read started inside a line.
        if let Some(newline) = data.iter().position(|b| *b == b'\n') {
            pos = newline + 1;
            found_newline = true;
        }
    }
    let mut consumed = pos;
    let mut lines = Vec::new();
    let mut answered = 0;
    while let Some(length) = data[pos..].iter().position(|b| *b == b'\n') {
        found_newline = true;
        let line = &data[pos..pos + length];
        if markers.iter().any(|marker| contains(line, marker)) {
            if !lines.is_empty() && answered + line.len() > answer_bytes {
                break;
            }
            answered += line.len();
            lines.push(String::from_utf8_lossy(line).into_owned());
        }
        pos += length + 1;
        consumed = pos;
    }
    // A line longer than a whole read would hold every later read at its
    // start. Its pieces do not parse as JSON, so the app drops them.
    if !found_newline && data.len() as u64 == read_bytes {
        consumed = data.len();
    }
    let offset = start + consumed as u64;
    Ok(TranscriptChunk {
        offset,
        lines,
        more: offset < size,
    })
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle)
}

/// Where claude keeps the transcript of `session_id`, started in `cwd`.
/// claude names the project directory after the cwd with every character
/// other than a letter or digit turned into `-`; when that guess misses, the
/// session id alone is unique across project directories. `None` until
/// claude writes the file.
pub fn claude_transcript_path(projects: &Path, cwd: &str, session_id: &str) -> Option<PathBuf> {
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

    fn transcript(contents: &[u8]) -> (tempfile::TempDir, PathBuf) {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("s.jsonl");
        std::fs::write(&path, contents).expect("write");
        (dir, path)
    }

    #[test]
    fn only_lines_that_may_report_a_job_are_sent() {
        let body = b"{\"type\":\"assistant\",\"text\":\"hi\"}\n\
{\"name\":\"Bash\",\"input\":{}}\n\
{\"toolUseResult\":{\"backgroundTaskId\":\"b1\"}}\n\
{\"partial\":\"Bash";
        let (_dir, path) = transcript(body);
        let chunk = read_transcript_events(&path, None, 1 << 20, 1 << 20, 1 << 20).unwrap();
        assert_eq!(
            chunk.lines,
            vec![
                "{\"name\":\"Bash\",\"input\":{}}".to_string(),
                "{\"toolUseResult\":{\"backgroundTaskId\":\"b1\"}}".to_string(),
            ]
        );
        // The line still being written is left for the next read.
        let partial = body.len() - b"{\"partial\":\"Bash".len();
        assert_eq!(chunk.offset, partial as u64);
        assert!(chunk.more);
        let again =
            read_transcript_events(&path, Some(chunk.offset), 1 << 20, 1 << 20, 1 << 20).unwrap();
        assert_eq!(again.offset, chunk.offset);
        assert!(again.lines.is_empty());
    }

    #[test]
    fn a_notification_recorded_as_a_queued_command_attachment_is_sent() {
        let attachment = "{\"type\":\"attachment\",\"attachment\":{\"type\":\"queued_command\",\
\"origin\":{\"kind\":\"task-notification\"},\"prompt\":\"<task-id>b1</task-id>\"}}";
        let (_dir, path) = transcript(format!("{attachment}\n").as_bytes());
        let chunk = read_transcript_events(&path, None, 1 << 20, 1 << 20, 1 << 20).unwrap();
        assert_eq!(chunk.lines, vec![attachment.to_string()]);
    }

    #[test]
    fn the_first_read_of_a_long_transcript_starts_at_a_line_inside_its_tail() {
        let (_dir, path) = transcript(b"{\"isAsync\":1}\n{\"isAsync\":2}\n{\"isAsync\":3}\n");
        let chunk = read_transcript_events(&path, None, 20, 1 << 20, 1 << 20).unwrap();
        assert_eq!(chunk.lines, vec!["{\"isAsync\":3}".to_string()]);
        assert_eq!(chunk.offset, 42);
        assert!(!chunk.more);
    }

    #[test]
    fn an_offset_past_the_end_reads_a_rewritten_file_from_its_start() {
        let (_dir, path) = transcript(b"{\"isAsync\":1}\n");
        let chunk = read_transcript_events(&path, Some(999), 1 << 20, 1 << 20, 1 << 20).unwrap();
        assert_eq!(chunk.lines, vec!["{\"isAsync\":1}".to_string()]);
        assert_eq!(chunk.offset, 14);
    }

    #[test]
    fn a_full_answer_stops_before_the_line_that_does_not_fit() {
        let (_dir, path) = transcript(b"{\"isAsync\":1}\n{\"isAsync\":2}\n");
        let chunk = read_transcript_events(&path, Some(0), 1 << 20, 1 << 20, 15).unwrap();
        assert_eq!(chunk.lines, vec!["{\"isAsync\":1}".to_string()]);
        assert_eq!(chunk.offset, 14);
        assert!(chunk.more);
    }

    #[test]
    fn a_line_longer_than_a_read_is_stepped_over() {
        let mut body = vec![b'x'; 64];
        body.extend_from_slice(b"\n{\"isAsync\":1}\n");
        let (_dir, path) = transcript(&body);
        let first = read_transcript_events(&path, Some(0), 1 << 20, 32, 1 << 20).unwrap();
        assert_eq!(first.offset, 32);
        assert!(first.lines.is_empty());
        let mut offset = first.offset;
        let mut lines = Vec::new();
        for _ in 0..4 {
            let chunk = read_transcript_events(&path, Some(offset), 1 << 20, 32, 1 << 20).unwrap();
            offset = chunk.offset;
            lines.extend(chunk.lines);
        }
        assert_eq!(lines, vec!["{\"isAsync\":1}".to_string()]);
        assert_eq!(offset, body.len() as u64);
    }

    #[test]
    fn a_transcript_is_found_by_its_cwd_or_by_its_session_id() {
        let projects = tempfile::tempdir().expect("tempdir");
        let by_cwd = projects.path().join("-app-my-repo");
        std::fs::create_dir_all(&by_cwd).unwrap();
        std::fs::write(by_cwd.join("s1.jsonl"), b"").unwrap();
        assert_eq!(
            claude_transcript_path(projects.path(), "/app/my.repo", "s1"),
            Some(by_cwd.join("s1.jsonl"))
        );
        let elsewhere = projects.path().join("-somewhere");
        std::fs::create_dir_all(&elsewhere).unwrap();
        std::fs::write(elsewhere.join("s2.jsonl"), b"").unwrap();
        assert_eq!(
            claude_transcript_path(projects.path(), "/app", "s2"),
            Some(elsewhere.join("s2.jsonl"))
        );
        assert_eq!(
            claude_transcript_path(projects.path(), "/app", "none"),
            None
        );
        assert_eq!(
            claude_transcript_path(projects.path(), "/app", "../s1"),
            None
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
