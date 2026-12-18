//! Why this daemon stopped, written where a full disk cannot take it away.
//!
//! On 2026-12-18 a full disk ended the prod daemon. Its file log stopped
//! mid-stream, no crash report could be written, and nothing said whether it
//! shut down on its own, aborted, or was killed. The unified log (journald on
//! Linux) kept recording through the whole incident, so the few lines that
//! answer that question go to syslog instead of stdout.

use std::ffi::CString;

/// Write one line at error priority, so macOS persists it.
pub fn record(message: &str) {
    let Ok(text) = CString::new(message.replace('\0', " ")) else {
        return;
    };
    // SAFETY: a constant "%s" format with one NUL-terminated argument.
    unsafe { libc::syslog(libc::LOG_ERR, c"%s".as_ptr(), text.as_ptr()) };
}

/// Record every panic before the default hook prints it to stderr, which is
/// the file log. A panic that cannot unwind aborts right after the hook, so
/// this is the only trace such a panic leaves on a full disk.
pub fn install_panic_hook() {
    let previous = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let thread = std::thread::current();
        let name = thread.name().unwrap_or("<unnamed>");
        record(&format!(
            "term-meshd[{}] panic on thread '{name}': {info}",
            std::process::id()
        ));
        previous(info);
    }));
}

/// The line recorded once a shutdown reason is chosen.
pub fn shutdown_line(reason: &str, signal: Option<(i32, i32)>) -> String {
    let pid = std::process::id();
    match signal {
        Some((signal, sender)) => {
            format!("term-meshd[{pid}] shutting down: {reason} (signal {signal} from pid {sender})")
        }
        None => format!("term-meshd[{pid}] shutting down: {reason}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_signalled_shutdown_names_the_sender() {
        let line = shutdown_line("SIGTERM/SIGINT", Some((libc::SIGTERM, 4242)));
        assert!(line.ends_with("shutting down: SIGTERM/SIGINT (signal 15 from pid 4242)"));
    }

    #[test]
    fn an_unsignalled_shutdown_names_only_the_reason() {
        let line = shutdown_line("control socket task panic", None);
        assert!(line.ends_with("shutting down: control socket task panic"));
    }
}
