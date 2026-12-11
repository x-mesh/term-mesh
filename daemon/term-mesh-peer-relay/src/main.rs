//! term-mesh-peer-relay — PTY relay shim for peer-federation remote panes.
//!
//! Ghostty spawns this binary as the "shell" for a remote pane.
//! The binary connects to a Unix socket managed by PeerRelaySession (Swift),
//! then bidirectionally relays:
//!   socket type=0x01 (PtyData) → write to stdout → Ghostty renders
//!   stdin (keystrokes from Ghostty) → socket type=0x02 → PeerSession Input
//!   SIGWINCH → ioctl(TIOCGWINSZ) on stdin → socket type=0x03 → PeerSession Resize
//!
//! Socket framing (both directions):
//!   [type: u8][len: u32 LE][payload: len bytes]
//!
//! Types:
//!   0x01  PtyData   host→relay (app sends this to relay)
//!   0x02  KeyInput  relay→host (relay sends keystrokes to app)
//!   0x03  Resize    relay→host (cols: u16 LE, rows: u16 LE)
//!   0xFF  Goodbye   either direction — teardown

use std::env;
use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::mpsc;
use std::time::{Duration, Instant};

const TYPE_PTY_DATA: u8 = 0x01;
const TYPE_KEY_INPUT: u8 = 0x02;
const TYPE_RESIZE: u8 = 0x03;
// Relay → app telemetry: our stdout write to the local Ghostty PTY stalled.
// The app logs it; an app that predates the type ignores it (`default:` in
// its frame switch), and this side never expects a reply.
const TYPE_STALL: u8 = 0x04;
const TYPE_GOODBYE: u8 = 0xFF;
const TYPE_AUTH: u8 = 0xFE;
const TEST_READ_DELAY_ENV: &str = "TERMMESH_E2E_PEER_RELAY_READ_DELAY_MS";
const MAX_TEST_READ_DELAY_MS: u64 = 100;
const MAX_FRAME_BYTES: usize = 1024 * 1024;
const MAX_RESPONSE_PENDING: usize = 256;
const RESIZE_COALESCE_MS: u64 = 16;
// A stdout write below this is scheduling jitter; at or above it the local
// renderer visibly failed to drain. Mirrors the app's RelayStallLogGate
// threshold so the two sides of the timeline use the same definition.
const STALL_REPORT_THRESHOLD_MS: u64 = 200;
// At most one report per interval, so a renderer that stays wedged is one
// line per 5s in the app log, not one per chunk.
const STALL_REPORT_MIN_INTERVAL: Duration = Duration::from_secs(5);

// ── Debug logging (measurement instrumentation) ─────────────────────
//
// Zero-plumbing on/off: touch `/tmp/term-mesh-relay-debug.on` (or set
// TERMMESH_PEER_RELAY_DEBUG) and every relay process — no matter which
// spawn path (owned pane / workspace mirror / relay window) launched it —
// appends its lifecycle + exit cause (with errno) to a shared log file.
// Used to pin down the "heavy input → truncate → pane closes" symptom:
// the exit-cause line says whether the relay died on a GOODBYE from the
// app (app tore us down), a socket EOF/EPIPE, or a stray EAGAIN.
const RELAY_DEBUG_MARKER: &str = "/tmp/term-mesh-relay-debug.on";
const RELAY_DEBUG_LOG: &str = "/tmp/term-mesh-relay-debug.log";

fn relay_debug_enabled() -> bool {
    static ENABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ENABLED.get_or_init(|| {
        std::path::Path::new(RELAY_DEBUG_MARKER).exists()
            || env::var("TERMMESH_PEER_RELAY_DEBUG").is_ok()
    })
}

/// Hex-dump a stdin chunk, but only when it is not ordinary typed text.
///
/// Two reasons for the filter. A relay carries everything a person types, and
/// a debug log that records all of it is a keylog. And the case worth seeing
/// is the one that should not be there at all — a stray control or high byte
/// arriving with no one at the keyboard, which is how `ÿ` (0xFF) came to sit
/// in a remote prompt after the pane was left idle.
/// Whether a chunk is nothing but text a person could have typed. Such a chunk
/// is never logged: printable ASCII plus tab/CR/LF is the shape of ordinary
/// keystrokes, and recording those would make the debug log a keylog.
fn is_ordinary_typed_text(bytes: &[u8]) -> bool {
    bytes
        .iter()
        .all(|&b| (0x20..0x7F).contains(&b) || b == b'\n' || b == b'\r' || b == 0x09)
}

fn rlog_stdin_bytes(label: &str, bytes: &[u8]) {
    if bytes.is_empty() || !relay_debug_enabled() || is_ordinary_typed_text(bytes) {
        return;
    }
    let hex: Vec<String> = bytes.iter().map(|b| format!("{b:02x}")).collect();
    rlog(&format!(
        "{label}: {} bytes [{}]",
        bytes.len(),
        hex.join(" ")
    ));
}

/// Where the socket reader's time goes, for the debug log only.
///
/// `read_wait` is the time spent waiting for the next PtyData frame from the
/// app, and `write` is the time spent writing it to the Ghostty PTY. When the
/// relay is the slow stage, `write` is most of the wall time; when the
/// sender is, `read_wait` is.
#[derive(Default)]
struct OutputTiming {
    frames: u64,
    bytes: u64,
    read_wait: Duration,
    write: Duration,
    max_write: Duration,
}

impl OutputTiming {
    fn record(&mut self, read_wait: Duration, write: Duration, bytes: usize) {
        self.frames += 1;
        self.bytes += bytes as u64;
        self.read_wait += read_wait;
        self.write += write;
        self.max_write = self.max_write.max(write);
    }

    fn summary(&self) -> String {
        format!(
            "frames={} bytes={} read_wait_us={} write_us={} max_write_us={}",
            self.frames,
            self.bytes,
            self.read_wait.as_micros(),
            self.write.as_micros(),
            self.max_write.as_micros()
        )
    }
}

fn rlog(msg: &str) {
    if !relay_debug_enabled() {
        return;
    }
    let path =
        env::var("TERMMESH_PEER_RELAY_DEBUG_PATH").unwrap_or_else(|_| RELAY_DEBUG_LOG.to_string());
    // Format first, then ONE write.
    //
    // `writeln!` on a `File` is unbuffered, so it issues a syscall per format
    // fragment — `"[relay pid="`, the pid, `"] "`, the message, the newline.
    // Every relay process on this machine appends to this same file, and
    // O_APPEND makes each individual write atomic but says nothing about five
    // of them in a row. Concurrent relays therefore shredded each other's
    // lines, which is visible in a recorded log as the prefix appearing
    // twice in a row with two pids spliced together:
    //
    //     [relay pid=[relay pid=4084640846] [relay pid=…stdin exit: …0x1140024
    //
    // Half the lines in that log were unreadable — in a file whose whole
    // purpose is telling one process's bytes from another's.
    let line = format!("[relay pid={}] {}\n", std::process::id(), msg);
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
    {
        let _ = f.write_all(line.as_bytes());
    }
}

fn errno_of(e: &io::Error) -> String {
    match e.raw_os_error() {
        Some(code) => format!("errno={code}"),
        None => "errno=none".to_string(),
    }
}

// ── SIGWINCH self-pipe ─────────────────────────────────────────────

static SIGWINCH_PIPE_WRITE: AtomicI32 = AtomicI32::new(-1);
static STOPPING: AtomicBool = AtomicBool::new(false);

extern "C" fn sigwinch_handler(_: libc::c_int) {
    let fd = SIGWINCH_PIPE_WRITE.load(Ordering::Relaxed);
    if fd >= 0 {
        let b = [1u8];
        unsafe {
            libc::write(fd, b.as_ptr() as *const _, 1);
        }
    }
}

fn install_sigwinch_pipe() -> io::Result<libc::c_int> {
    let mut fds = [0i32; 2];
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    set_fd_nonblocking(fds[0]);
    set_fd_nonblocking(fds[1]);
    SIGWINCH_PIPE_WRITE.store(fds[1], Ordering::Relaxed);
    let mut sa: libc::sigaction = unsafe { std::mem::zeroed() };
    sa.sa_sigaction = sigwinch_handler as *const () as usize;
    sa.sa_flags = libc::SA_RESTART;
    unsafe {
        libc::sigemptyset(&mut sa.sa_mask);
        libc::sigaction(libc::SIGWINCH, &sa, std::ptr::null_mut());
    }
    Ok(fds[0])
}

fn set_fd_nonblocking(fd: libc::c_int) {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags >= 0 {
        unsafe {
            libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }
    }
}

fn current_winsize() -> Option<(u16, u16)> {
    let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::ioctl(libc::STDIN_FILENO, libc::TIOCGWINSZ, &mut ws) };
    if rc == 0 && ws.ws_col > 0 && ws.ws_row > 0 {
        Some((ws.ws_col, ws.ws_row))
    } else {
        None
    }
}

fn resize_payload(cols: u16, rows: u16) -> [u8; 4] {
    let mut payload = [0u8; 4];
    payload[..2].copy_from_slice(&cols.to_le_bytes());
    payload[2..4].copy_from_slice(&rows.to_le_bytes());
    payload
}

fn resize_frame(cols: u16, rows: u16) -> Vec<u8> {
    let payload = resize_payload(cols, rows);
    let mut frame = Vec::with_capacity(5 + payload.len());
    frame.push(TYPE_RESIZE);
    frame.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    frame.extend_from_slice(&payload);
    frame
}

fn send_current_resize(tx: &mpsc::Sender<Vec<u8>>, last_sent: &mut Option<(u16, u16)>) -> bool {
    send_resize_if_changed(tx, last_sent, current_winsize())
}

fn send_resize_if_changed(
    tx: &mpsc::Sender<Vec<u8>>,
    last_sent: &mut Option<(u16, u16)>,
    size: Option<(u16, u16)>,
) -> bool {
    let Some((cols, rows)) = size else {
        return true;
    };
    if last_sent.is_some_and(|prev| prev == (cols, rows)) {
        return true;
    }
    *last_sent = Some((cols, rows));
    tx.send(resize_frame(cols, rows)).is_ok()
}

fn drain_sigwinch_pipe(fd: libc::c_int) -> bool {
    let mut scratch = [0u8; 64];
    loop {
        let n = unsafe { libc::read(fd, scratch.as_mut_ptr() as *mut _, scratch.len()) };
        if n > 0 {
            continue;
        }
        if n == 0 {
            return false;
        }
        let err = io::Error::last_os_error();
        match err.raw_os_error() {
            Some(libc::EINTR) => continue,
            Some(code) if code == libc::EAGAIN || code == libc::EWOULDBLOCK => return true,
            _ => return false,
        }
    }
}

// ── Raw stdin ──────────────────────────────────────────────────────
//
// Without raw mode, stdin is line-buffered: Tab / Ctrl-C / arrow keys
// stay queued in the kernel line buffer until Enter is pressed, so the
// host never sees them. cfmakeraw + tcsetattr makes every keystroke
// visible to read(2) immediately. The original termios is captured at
// startup and restored on exit.

struct RawStdinGuard {
    original: Option<libc::termios>,
}

impl RawStdinGuard {
    fn enable() -> Self {
        let mut original: libc::termios = unsafe { std::mem::zeroed() };
        let got = unsafe { libc::tcgetattr(libc::STDIN_FILENO, &mut original) };
        if got != 0 {
            return Self { original: None };
        }
        let mut raw = original;
        unsafe { libc::cfmakeraw(&mut raw) };
        // VMIN=1, VTIME=0 → read returns as soon as one byte is available.
        raw.c_cc[libc::VMIN] = 1;
        raw.c_cc[libc::VTIME] = 0;
        let set = unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, &raw) };
        if set != 0 {
            return Self { original: None };
        }
        Self {
            original: Some(original),
        }
    }
}

impl Drop for RawStdinGuard {
    fn drop(&mut self) {
        if let Some(ref tio) = self.original {
            unsafe { libc::tcsetattr(libc::STDIN_FILENO, libc::TCSANOW, tio) };
        }
    }
}

// ── Framing ────────────────────────────────────────────────────────

fn write_frame(sock: &mut UnixStream, typ: u8, payload: &[u8]) -> io::Result<()> {
    if payload.len() > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "relay frame length {} exceeds {}",
                payload.len(),
                MAX_FRAME_BYTES
            ),
        ));
    }
    let mut header = [0u8; 5];
    header[0] = typ;
    let len = payload.len() as u32;
    header[1..5].copy_from_slice(&len.to_le_bytes());
    sock.write_all(&header)?;
    sock.write_all(payload)?;
    sock.flush()
}

fn read_frame(sock: &mut UnixStream) -> io::Result<(u8, Vec<u8>)> {
    let mut header = [0u8; 5];
    sock.read_exact(&mut header)?;
    let typ = header[0];
    let len = u32::from_le_bytes(header[1..5].try_into().unwrap()) as usize;
    if len > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("relay frame length {len} exceeds {MAX_FRAME_BYTES}"),
        ));
    }
    let mut payload = vec![0u8; len];
    if len > 0 {
        sock.read_exact(&mut payload)?;
    }
    Ok((typ, payload))
}

fn parse_test_read_delay_ms(value: Option<&str>) -> Result<u64, String> {
    let Some(value) = value else {
        return Ok(0);
    };
    let delay_ms = value
        .parse::<u64>()
        .map_err(|_| "value must be an integer from 0 to 100".to_string())?;
    if delay_ms > MAX_TEST_READ_DELAY_MS {
        return Err("value must be an integer from 0 to 100".to_string());
    }
    Ok(delay_ms)
}

// ── Terminal-response filter ───────────────────────────────────────
//
// Ghostty writes terminal query replies (for example OSC 11 color
// reports and CSI cursor-position reports) to the child process stdin.
// In a normal local terminal that child is the program that asked the
// query. In peer relay mode, this binary is the child; forwarding those
// replies as "user input" makes them arrive late at the remote shell,
// where zsh tries to execute fragments such as `11;rgb:...` and `2;1R`.
//
// The host daemon already strips and answers known queries before they
// reach local Ghostty. This is a second, narrow safety net for older
// hosts, replayed output, and any missed query path. It drops only known
// terminal-generated responses; ordinary key input and navigation CSI
// sequences still pass through unchanged.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ResponseFilterState {
    Ground,
    Escape,
    Csi,
    Osc,
    OscEsc,
    ControlString,
    ControlStringEsc,
}

#[derive(Debug)]
struct TerminalResponseFilter {
    state: ResponseFilterState,
    pending: Vec<u8>,
}

impl Default for TerminalResponseFilter {
    fn default() -> Self {
        Self {
            state: ResponseFilterState::Ground,
            pending: Vec::with_capacity(64),
        }
    }
}

impl TerminalResponseFilter {
    fn process(&mut self, input: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(input.len());

        for &b in input {
            match self.state {
                ResponseFilterState::Ground => {
                    if b == 0x1B {
                        self.pending.clear();
                        self.pending.push(b);
                        self.state = ResponseFilterState::Escape;
                    } else {
                        out.push(b);
                    }
                }
                ResponseFilterState::Escape => {
                    self.pending.push(b);
                    match b {
                        b'[' => self.state = ResponseFilterState::Csi,
                        b']' => self.state = ResponseFilterState::Osc,
                        b'P' | b'_' => {
                            out.extend_from_slice(&self.pending);
                            self.pending.clear();
                            self.state = ResponseFilterState::ControlString;
                        }
                        _ => {
                            out.extend_from_slice(&self.pending);
                            self.pending.clear();
                            self.state = ResponseFilterState::Ground;
                        }
                    }
                }
                ResponseFilterState::Csi => {
                    self.pending.push(b);
                    if (0x40..=0x7E).contains(&b) {
                        if let Some(replacement) = translate_terminal_csi_input(&self.pending) {
                            out.extend_from_slice(&replacement);
                        } else if !is_terminal_csi_response(&self.pending) {
                            out.extend_from_slice(&self.pending);
                        }
                        self.pending.clear();
                        self.state = ResponseFilterState::Ground;
                    } else if !(0x20..=0x3F).contains(&b)
                        || self.pending.len() > MAX_RESPONSE_PENDING
                    {
                        out.extend_from_slice(&self.pending);
                        self.pending.clear();
                        self.state = ResponseFilterState::Ground;
                    }
                }
                ResponseFilterState::Osc => {
                    if b == 0x07 {
                        if !is_terminal_osc_response(&self.pending) {
                            out.extend_from_slice(&self.pending);
                            out.push(0x07);
                        }
                        self.pending.clear();
                        self.state = ResponseFilterState::Ground;
                    } else if b == 0x1B {
                        self.state = ResponseFilterState::OscEsc;
                    } else {
                        self.pending.push(b);
                        if self.pending.len() > MAX_RESPONSE_PENDING {
                            out.extend_from_slice(&self.pending);
                            self.pending.clear();
                            self.state = ResponseFilterState::Ground;
                        }
                    }
                }
                ResponseFilterState::ControlString | ResponseFilterState::ControlStringEsc => {
                    // Stream DCS/APC without inspecting the payload or buffering it.
                    out.push(b);
                    self.state = match (self.state, b) {
                        (_, 0x18 | 0x1A) | (ResponseFilterState::ControlStringEsc, b'\\') => {
                            ResponseFilterState::Ground
                        }
                        (ResponseFilterState::ControlString, 0x1B) => {
                            ResponseFilterState::ControlStringEsc
                        }
                        _ => ResponseFilterState::ControlString,
                    };
                }
                ResponseFilterState::OscEsc => {
                    if b == b'\\' {
                        if !is_terminal_osc_response(&self.pending) {
                            out.extend_from_slice(&self.pending);
                            out.extend_from_slice(b"\x1B\\");
                        }
                        self.pending.clear();
                        self.state = ResponseFilterState::Ground;
                    } else {
                        out.extend_from_slice(&self.pending);
                        out.push(0x1B);
                        out.push(b);
                        self.pending.clear();
                        self.state = ResponseFilterState::Ground;
                    }
                }
            }
        }

        out
    }

    /// True while an escape sequence still needs its completion window.
    ///
    /// A terminal response can be truncated between PTY reads (or lose its
    /// terminator when a mirrored TUI changes modes). Waiting forever in Csi /
    /// Osc would then absorb every later user key, making an interactive trust
    /// or permission prompt look frozen. The read loop gives every incomplete
    /// sequence the same short completion window as a lone Escape.
    fn has_pending_sequence(&self) -> bool {
        !self.pending.is_empty()
            || matches!(
                self.state,
                ResponseFilterState::ControlString | ResponseFilterState::ControlStringEsc
            )
    }

    /// Drain an incomplete sequence after its completion window expires.
    /// DCS/APC bytes already went out, so expiration only resets their state.
    ///
    /// `OscEsc` has consumed the possible ST-leading Escape without placing it
    /// in `pending`, so preserve that byte as well. Returning the bytes rather
    /// than dropping them is the conservative choice for user-generated Alt /
    /// Escape input; known complete terminal responses are still removed by
    /// `process`.
    fn flush_pending_sequence(&mut self) -> Vec<u8> {
        if !self.has_pending_sequence() {
            return Vec::new();
        }
        let mut drained = std::mem::take(&mut self.pending);
        if self.state == ResponseFilterState::OscEsc {
            drained.push(0x1B);
        }
        self.state = ResponseFilterState::Ground;
        drained
    }
}

fn is_terminal_csi_response(seq: &[u8]) -> bool {
    if seq.len() < 3 || seq[0] != 0x1B || seq[1] != b'[' {
        return false;
    }
    let body = &seq[2..seq.len() - 1];
    let final_byte = seq[seq.len() - 1];

    match final_byte {
        // FocusIn / FocusOut. These are generated by the local relay
        // terminal when a remote full-screen app enables focus tracking.
        // Forwarding them through the peer input path makes "[I"/"[O"
        // appear as literal text in shells and CLIs that do not expect
        // them on the host-side terminal.
        b'I' | b'O' => body.is_empty(),
        // Cursor Position Report: ESC [ row ; col R
        b'R' => !body.is_empty() && body.iter().all(|b| b.is_ascii_digit() || *b == b';'),
        // Device Status Report: ESC [ 0 n, ESC [ 3 n, etc.
        b'n' => {
            !body.is_empty()
                && body
                    .iter()
                    .all(|b| b.is_ascii_digit() || *b == b';' || *b == b'?')
        }
        // Primary/secondary Device Attributes replies.
        b'c' => {
            if body.starts_with(b"?") || body.starts_with(b">") {
                body[1..].iter().all(|b| b.is_ascii_digit() || *b == b';')
            } else {
                false
            }
        }
        // Kitty keyboard protocol state report: ESC [ ? flags u.
        // Codex enables the protocol in modern terminals; if the local
        // relay terminal answers a mirrored query, forwarding the reply
        // back to the host injects visible "[?7u" into Codex's input.
        b'u' => {
            body.starts_with(b"?")
                && !body[1..].is_empty()
                && body[1..].iter().all(|b| b.is_ascii_digit() || *b == b';')
        }
        // Window-manipulation reports: ESC [ 8 ; rows ; cols t and friends
        // (3;x;y position, 4;h;w pixel size, 9;h;w screen size). Same shape
        // as every case above — a query the host asked, answered by the
        // relay's own terminal, arriving on the input path where the host
        // reads it as something to run.
        //
        // Only the REPORT shape is dropped. `CSI 22t` / `CSI 23t` push and
        // pop the title, but those are commands and travel host → viewer,
        // never up this path; requiring at least one `;` keeps them out of
        // scope anyway. Digits and semicolons only, matching the `R` and `n`
        // cases, which accept the same vanishingly small risk of swallowing
        // a user who types the sequence by hand.
        b't' => body.contains(&b';') && body.iter().all(|b| b.is_ascii_digit() || *b == b';'),
        _ => false,
    }
}

fn translate_terminal_csi_input(seq: &[u8]) -> Option<Vec<u8>> {
    if seq.len() < 4 || seq[0] != 0x1B || seq[1] != b'[' {
        return None;
    }
    let final_byte = *seq.last()?;
    if final_byte != b'u' {
        // Ghostty uses xterm's modifyOtherKeys encoding when the kitty
        // keyboard protocol is not active. In that mode Shift+Enter is
        // `CSI 27;2;13~` rather than `CSI 13;2u`. Normalize both forms so
        // remote multiline editors receive the same LF.
        if seq == b"\x1B[27;2;13~" {
            return Some(vec![b'\n']);
        }
        return translate_kitty_special_csi_input(seq);
    }

    let body = &seq[2..seq.len() - 1];
    let mut parts = body.split(|b| *b == b';');
    let codepoint = parse_ascii_u32(first_colon_part(parts.next()?))?;
    let (modifiers, event_type) = parse_csi_u_modifiers_and_event(parts.next())?;
    if matches!(event_type, Some(3)) {
        // The local relay terminal can enter kitty report-events mode
        // after mirrored host output. Key release events are not text and
        // become visible "[27;1:3u" / "[97;1:3u" tails in non-kitty hosts.
        return Some(Vec::new());
    }
    if event_type.is_some_and(|event| event != 1 && event != 2) {
        return None;
    }
    if modifiers == 1 {
        if let Some(byte) = csi_u_control_key_byte(codepoint) {
            return Some(vec![byte]);
        }
    }
    // Shift+Enter is the universal "insert literal newline" keybinding for
    // multi-line input fields (codex, claude code, jupyter, …). When the
    // local terminal is in kitty mode it emits `CSI 13 ; 2 u`; the host
    // shell / TUI rarely shares that mode and prints the escape verbatim.
    // Forward an LF instead so the receiving text field sees a newline.
    if modifiers == 2 && codepoint == 13 {
        return Some(vec![b'\n']);
    }
    // Kitty keyboard protocol uses 1-based modifier flags. Ctrl is bit 2
    // after subtracting 1, so Ctrl-only is ";5".
    if modifiers == 0 || ((modifiers - 1) & 0b100) == 0 {
        return None;
    }
    let letter = ctrl_letter_from_codepoint(codepoint)?;
    Some(vec![ctrl_byte_for_ascii_letter(letter)])
}

fn translate_kitty_special_csi_input(seq: &[u8]) -> Option<Vec<u8>> {
    let final_byte = *seq.last()?;
    let body = &seq[2..seq.len() - 1];
    let mut parts = body.split(|b| *b == b';');
    let key = parse_ascii_u32(first_colon_part(parts.next()?))?;
    let (_, event_type) = parse_csi_u_modifiers_and_event(parts.next())?;
    if !is_kitty_special_key(final_byte, key) {
        return None;
    }
    if matches!(event_type, Some(3)) {
        // Special keys such as arrows use final A/B/C/D instead of final u.
        // Release events are not text; forwarding them makes Codex selection
        // UIs move once for press and again for release.
        return Some(Vec::new());
    }
    None
}

fn is_kitty_special_key(final_byte: u8, key: u32) -> bool {
    match final_byte {
        b'A' | b'B' | b'C' | b'D' | b'F' | b'H' | b'P' | b'Q' | b'S' => key == 1,
        b'~' => matches!(
            key,
            2 | 3 | 5 | 6 | 13 | 15 | 17 | 18 | 19 | 20 | 21 | 23 | 24
        ),
        _ => false,
    }
}

fn first_colon_part(bytes: &[u8]) -> &[u8] {
    match bytes.iter().position(|b| *b == b':') {
        Some(idx) => &bytes[..idx],
        None => bytes,
    }
}

fn parse_csi_u_modifiers_and_event(bytes: Option<&[u8]>) -> Option<(u32, Option<u32>)> {
    let Some(bytes) = bytes else {
        return Some((1, None));
    };
    let (modifier_bytes, event_type) = match bytes.iter().position(|b| *b == b':') {
        Some(idx) => (&bytes[..idx], Some(parse_ascii_u32(&bytes[idx + 1..])?)),
        None => (bytes, None),
    };
    Some((parse_ascii_u32(modifier_bytes)?, event_type))
}

fn csi_u_control_key_byte(codepoint: u32) -> Option<u8> {
    match codepoint {
        9 => Some(b'\t'),  // Tab
        13 => Some(b'\r'), // Enter
        27 => Some(0x1B),  // Escape
        127 => Some(0x7F), // Backspace / Delete
        _ => None,
    }
}

fn parse_ascii_u32(bytes: &[u8]) -> Option<u32> {
    if bytes.is_empty() || !bytes.iter().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let mut value = 0u32;
    for &b in bytes {
        value = value.checked_mul(10)?.checked_add(u32::from(b - b'0'))?;
    }
    Some(value)
}

fn ctrl_byte_for_ascii_letter(letter: u8) -> u8 {
    letter.to_ascii_lowercase() - b'a' + 1
}

fn ctrl_letter_from_codepoint(codepoint: u32) -> Option<u8> {
    const ASCII_LOWER_A: u32 = b'a' as u32;
    const ASCII_LOWER_Z: u32 = b'z' as u32;
    const ASCII_UPPER_A: u32 = b'A' as u32;
    const ASCII_UPPER_Z: u32 = b'Z' as u32;

    match codepoint {
        ASCII_LOWER_A..=ASCII_LOWER_Z => Some(codepoint as u8),
        ASCII_UPPER_A..=ASCII_UPPER_Z => Some((codepoint as u8).to_ascii_lowercase()),
        // Korean 2-set IME can make Ghostty encode the physical Ctrl+key
        // as the Hangul jamo produced by that key. Map those jamo back to
        // their QWERTY physical letters so Ctrl+C still becomes ETX.
        0x3142 | 0x3143 => Some(b'q'), // ㅂ / ㅃ
        0x3148 | 0x3149 => Some(b'w'), // ㅈ / ㅉ
        0x3137 | 0x3138 => Some(b'e'), // ㄷ / ㄸ
        0x3131 | 0x3132 => Some(b'r'), // ㄱ / ㄲ
        0x3145 | 0x3146 => Some(b't'), // ㅅ / ㅆ
        0x315B => Some(b'y'),          // ㅛ
        0x3155 => Some(b'u'),          // ㅕ
        0x3151 => Some(b'i'),          // ㅑ
        0x3150 | 0x3152 => Some(b'o'), // ㅐ / ㅒ
        0x3154 | 0x3156 => Some(b'p'), // ㅔ / ㅖ
        0x3141 => Some(b'a'),          // ㅁ
        0x3134 => Some(b's'),          // ㄴ
        0x3147 => Some(b'd'),          // ㅇ
        0x3139 => Some(b'f'),          // ㄹ
        0x314E => Some(b'g'),          // ㅎ
        0x3157 => Some(b'h'),          // ㅗ
        0x3153 => Some(b'j'),          // ㅓ
        0x314F => Some(b'k'),          // ㅏ
        0x3163 => Some(b'l'),          // ㅣ
        0x314B => Some(b'z'),          // ㅋ
        0x314C => Some(b'x'),          // ㅌ
        0x314A => Some(b'c'),          // ㅊ
        0x314D => Some(b'v'),          // ㅍ
        0x3160 => Some(b'b'),          // ㅠ
        0x315C => Some(b'n'),          // ㅜ
        0x3161 => Some(b'm'),          // ㅡ
        _ => None,
    }
}

fn is_terminal_osc_response(seq_without_terminator: &[u8]) -> bool {
    if seq_without_terminator.len() < 4
        || seq_without_terminator[0] != 0x1B
        || seq_without_terminator[1] != b']'
    {
        return false;
    }
    let payload = &seq_without_terminator[2..];
    // Title and icon-label reports: `OSC l <title> ST` and `OSC L <label> ST`,
    // the answers to `CSI 21 t` / `CSI 20 t`. They are the reason this case
    // has to come before the `;` split below — their Ps is a bare letter with
    // no semicolon after it, so the split returns None and the whole reply
    // used to fall through as ordinary user input.
    //
    // These carry the most text of any reply here. A terminal title is set
    // from whatever is running, so a title report hands the host a line of
    // screen-derived text on its INPUT path — and the host shell runs it. A
    // live machine showed that as `zsh: command not found: OH*thinking`,
    // which is a status line from a different pane arriving as a command.
    // The OSC 52 case below already accepts a broad drop for a narrower
    // version of this risk.
    if payload.first().is_some_and(|&b| b == b'l' || b == b'L') {
        return true;
    }
    let Some(semi) = payload.iter().position(|&b| b == b';') else {
        return false;
    };
    let ps = &payload[..semi];
    let value = &payload[semi + 1..];

    match ps {
        // Color reports for fg / bg / cursor / mouse / etc. (OSC 10..19).
        // Ghostty replies `OSC Ps ; rgb:RRRR/GGGG/BBBB` to `OSC Ps ; ?`
        // queries. Restrict the drop to payloads that actually look like
        // a colour value so a user legitimately typing
        // `printf '\e]11;custom\e\\'` is not silently swallowed.
        b"10" | b"11" | b"12" | b"13" | b"14" | b"15" | b"16" | b"17" | b"18" | b"19" => {
            value.starts_with(b"rgb:") || value.starts_with(b"rgba:")
        }
        // Palette colour query reply: `OSC 4 ; n ; rgb:...`. The
        // colour value lives after the *second* semicolon, not the
        // first, so we have to look one level deeper than the
        // 10..19 case.
        b"4" => {
            if let Some(second_semi) = value.iter().position(|&b| b == b';') {
                let v = &value[second_semi + 1..];
                v.starts_with(b"rgb:") || v.starts_with(b"rgba:")
            } else {
                false
            }
        }
        // Clipboard read reply. Ghostty answers a host-issued
        // `OSC 52 ; <Pc> ; ?` query with `OSC 52 ; <Pc> ; <BASE64>`,
        // and the bytes flow back here on the relay's stdin. Without
        // this drop the relay would forward the BASE64 payload as
        // ordinary user input — a clipboard exfiltration channel for
        // any peer host that asks. The reply and the user-typed set
        // form (`OSC 52 ; c ; data`) are byte-identical, so we drop
        // every OSC 52 the relay sees rather than risk leaking. Users
        // who need clipboard manipulation in the remote pane should
        // route it through an explicit channel, not raw OSC.
        b"52" => true,
        // Kitty's clipboard / file extension. Same shape, same risk.
        b"5522" => true,
        _ => false,
    }
}

// ── Main ────────────────────────────────────────────────────────────

fn main() {
    let delay_value = match env::var(TEST_READ_DELAY_ENV) {
        Ok(value) => Some(value),
        Err(env::VarError::NotPresent) => None,
        Err(error) => {
            eprintln!("[relay] cannot read {TEST_READ_DELAY_ENV}: {error}");
            std::process::exit(2);
        }
    };
    let test_read_delay_ms = match parse_test_read_delay_ms(delay_value.as_deref()) {
        Ok(value) => value,
        Err(error) => {
            eprintln!("[relay] invalid {TEST_READ_DELAY_ENV}: {error}");
            std::process::exit(2);
        }
    };

    let socket_path = env::var("TERMMESH_PEER_RELAY_SOCKET").unwrap_or_else(|_| {
        eprintln!("[relay] TERMMESH_PEER_RELAY_SOCKET not set");
        std::process::exit(1);
    });

    let mut sock = UnixStream::connect(&socket_path).unwrap_or_else(|e| {
        eprintln!("[relay] connect {socket_path}: {e}");
        std::process::exit(1);
    });
    let relay_secret = env::var("TERMMESH_PEER_RELAY_SECRET").unwrap_or_else(|_| {
        eprintln!("[relay] TERMMESH_PEER_RELAY_SECRET not set");
        std::process::exit(1);
    });
    if let Err(e) = write_frame(&mut sock, TYPE_AUTH, relay_secret.as_bytes()) {
        eprintln!("[relay] auth handshake failed: {e}");
        std::process::exit(1);
    }
    rlog(&format!("started: connected + authed to {socket_path}"));
    if test_read_delay_ms > 0 {
        rlog(&format!("test-read-delay active ms={test_read_delay_ms}"));
    }

    // Put stdin in raw mode so each keystroke (Tab, Ctrl-C, arrow keys)
    // is forwarded immediately instead of waiting for a newline flush.
    // Restored automatically on drop at the end of main().
    let _raw_guard = RawStdinGuard::enable();

    // Install SIGWINCH before sampling the initial size. Ghostty may resize
    // the PTY immediately after spawn; sampling first left a window where
    // that one transition was lost forever. The self-pipe safely retains an
    // event until the reader thread starts below.
    let sigwinch_rx_fd = install_sigwinch_pipe().ok();

    // Send initial Resize so the host knows our terminal size.
    let initial_resize = current_winsize();
    if let Some((cols, rows)) = initial_resize {
        let payload = resize_payload(cols, rows);
        let _ = write_frame(&mut sock, TYPE_RESIZE, &payload);
    }

    let (tx, rx) = mpsc::channel::<Vec<u8>>();
    let tx_stop = tx.clone();

    // Writer thread: receives frames from channel, writes to socket.
    //
    // Blocks on `rx.recv()` instead of polling with a 100ms timeout, so an
    // idle relay parks this thread with zero wakeups instead of waking it
    // 10x/second just to re-check `STOPPING`. Shutdown no longer depends on
    // that periodic check: `main()` sends an empty `Vec` as a "stop"
    // sentinel through `tx_stop` once `STOPPING` is set. An empty payload
    // is safe to use as a sentinel because every real frame pushed onto
    // this channel (`resize_frame`, `send_frame`'s TYPE_KEY_INPUT payloads)
    // is non-empty by construction — `send_frame` itself never forwards an
    // empty payload (see its `if payload.is_empty() { return true; }`
    // early-out below).
    let mut sock_write = sock.try_clone().unwrap();
    let writer_handle = std::thread::spawn(move || {
        loop {
            match rx.recv() {
                Ok(frame) if frame.is_empty() => {
                    rlog("writer exit: stop sentinel");
                    break;
                }
                Ok(frame) => {
                    if let Err(e) = sock_write.write_all(&frame) {
                        rlog(&format!("writer exit: write_all err={e} {}", errno_of(&e)));
                        break;
                    }
                    let _ = sock_write.flush();
                }
                Err(_) => {
                    rlog("writer exit: channel closed (all senders dropped)");
                    break;
                }
            }
        }
        let _ = write_frame(&mut sock_write, TYPE_GOODBYE, b"relay-eof");
    });

    // SIGWINCH thread
    let sigwinch_handle = sigwinch_rx_fd.map(|fd| {
        let tx = tx.clone();
        std::thread::spawn(move || {
            let mut last_sent = initial_resize;
            loop {
                let mut pfd = libc::pollfd {
                    fd,
                    events: libc::POLLIN,
                    revents: 0,
                };
                let ret = unsafe { libc::poll(&mut pfd, 1, -1) };
                if STOPPING.load(Ordering::Relaxed) {
                    break;
                }
                if ret < 0 {
                    let err = io::Error::last_os_error();
                    if err.raw_os_error() == Some(libc::EINTR) {
                        continue;
                    }
                    break;
                }
                if ret == 0 {
                    continue;
                }
                if pfd.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0 {
                    break;
                }
                if pfd.revents & libc::POLLIN == 0 {
                    continue;
                }
                if !drain_sigwinch_pipe(fd) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(RESIZE_COALESCE_MS));
                if !drain_sigwinch_pipe(fd) {
                    break;
                }
                if !send_current_resize(&tx, &mut last_sent) {
                    break;
                }
            }
            unsafe {
                libc::close(fd);
            }
        })
    });

    // stdin reader thread: sends keystrokes to socket. Uses poll(2)
    // so any incomplete sequence held by `TerminalResponseFilter` can
    // be flushed after a short timeout. This is both the standard
    // Escape-key disambiguation trick and a recovery boundary for a
    // truncated CSI/OSC terminal response; without it that filter state
    // can absorb every later key and freeze an interactive prompt.
    let tx_stdin = tx.clone();
    let stdin_handle = std::thread::spawn(move || {
        // Bounded delay between seeing an incomplete sequence and forwarding
        // it as user input. 100 ms is well above same-burst PTY
        // read-fragmentation jitter and well below human Escape perception
        // latency.
        const SEQUENCE_FLUSH_TIMEOUT_MS: i32 = 100;

        let stdin_fd = libc::STDIN_FILENO;
        let mut buf = [0u8; 1024];
        let mut response_filter = TerminalResponseFilter::default();

        let send_frame = |tx: &mpsc::Sender<Vec<u8>>, payload: &[u8]| -> bool {
            if payload.is_empty() {
                return true;
            }
            let mut frame = Vec::with_capacity(5 + payload.len());
            frame.push(TYPE_KEY_INPUT);
            frame.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            frame.extend_from_slice(payload);
            tx.send(frame).is_ok()
        };

        loop {
            let timeout_ms = if response_filter.has_pending_sequence() {
                SEQUENCE_FLUSH_TIMEOUT_MS
            } else {
                -1
            };
            let mut pfd = libc::pollfd {
                fd: stdin_fd,
                events: libc::POLLIN,
                revents: 0,
            };
            let ret = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
            if ret < 0 {
                let err = io::Error::last_os_error();
                if err.raw_os_error() == Some(libc::EINTR) {
                    continue;
                }
                rlog(&format!("stdin exit: poll err={err} {}", errno_of(&err)));
                break;
            }
            if ret == 0 {
                let flushed = response_filter.flush_pending_sequence();
                rlog_stdin_bytes("stdin flushed-incomplete", &flushed);
                if !send_frame(&tx_stdin, &flushed) {
                    rlog("stdin exit: send_frame failed (channel closed) after sequence flush");
                    break;
                }
                continue;
            }
            // POLLHUP can arrive with POLLIN still set: the writer closed its
            // end, but bytes it wrote before that are still in the buffer.
            // Leaving on the hangup alone discarded them — the last keystrokes
            // before a pane closes. Read while POLLIN stands; read() returning
            // 0 is the real end of stream and already breaks below.
            let hangup = pfd.revents & (libc::POLLHUP | libc::POLLERR | libc::POLLNVAL) != 0;
            if pfd.revents & libc::POLLIN == 0 {
                if hangup {
                    rlog(&format!("stdin exit: poll revents={:#x}", pfd.revents));
                    break;
                }
                continue;
            }
            let n = unsafe { libc::read(stdin_fd, buf.as_mut_ptr() as *mut _, buf.len()) };
            if n == 0 {
                rlog("stdin exit: read EOF (n=0)");
                break;
            }
            if n < 0 {
                let err = io::Error::last_os_error();
                match err.raw_os_error() {
                    Some(libc::EINTR) | Some(libc::EAGAIN) => continue,
                    _ => {
                        rlog(&format!("stdin exit: read err={err} {}", errno_of(&err)));
                        break;
                    }
                }
            }
            let chunk = &buf[..n as usize];
            rlog_stdin_bytes("stdin raw", chunk);
            let filtered = response_filter.process(chunk);
            rlog_stdin_bytes("stdin forwarded", &filtered);
            if !send_frame(&tx_stdin, &filtered) {
                rlog("stdin exit: send_frame failed (channel closed)");
                break;
            }
        }
    });

    // Socket reader (main thread): receives PtyData and writes to stdout.
    let stdout = io::stdout();
    let mut total_out: u64 = 0;
    let mut next_mark: u64 = 1 << 20; // log cumulative throughput every 1 MiB
    let mut last_stall_report: Option<Instant> = None;
    let mut timing = OutputTiming::default();
    loop {
        if test_read_delay_ms > 0 {
            std::thread::sleep(Duration::from_millis(test_read_delay_ms));
        }
        let read_started = Instant::now();
        match read_frame(&mut sock) {
            Err(e) => {
                rlog(&format!(
                    "socket-reader exit: read_frame err={e} {} total_out={total_out}",
                    errno_of(&e)
                ));
                break;
            }
            Ok((TYPE_PTY_DATA, payload)) => {
                let write_started = Instant::now();
                let read_wait = write_started.duration_since(read_started);
                let mut out = stdout.lock();
                if let Err(e) = out.write_all(&payload) {
                    rlog(&format!(
                        "socket-reader exit: stdout write_all err={e} {} total_out={total_out}",
                        errno_of(&e)
                    ));
                    break;
                }
                if let Err(e) = out.flush() {
                    rlog(&format!(
                        "socket-reader exit: stdout flush err={e} {} total_out={total_out}",
                        errno_of(&e)
                    ));
                    break;
                }
                drop(out);
                total_out += payload.len() as u64;
                timing.record(read_wait, write_started.elapsed(), payload.len());
                // A slow write here means the LOCAL side (Ghostty's PTY /
                // renderer) is not draining — the one segment of the chain
                // the app cannot observe on its own. Report the episode back
                // over the socket so it lands in the app's production log
                // with the rest of the stall timeline. The report rides the
                // writer channel, so it never interleaves with a concurrent
                // resize/key frame mid-write.
                let stall_ms = write_started.elapsed().as_millis().min(u64::MAX as u128) as u64;
                if stall_ms >= STALL_REPORT_THRESHOLD_MS {
                    rlog(&format!(
                        "stdout write stalled {stall_ms}ms bytes={} total_out={total_out}",
                        payload.len()
                    ));
                    let due = last_stall_report
                        .map_or(true, |at| at.elapsed() >= STALL_REPORT_MIN_INTERVAL);
                    if due {
                        last_stall_report = Some(Instant::now());
                        let mut frame = Vec::with_capacity(1 + 4 + 16);
                        frame.push(TYPE_STALL);
                        frame.extend_from_slice(&16u32.to_le_bytes());
                        frame.extend_from_slice(&stall_ms.to_le_bytes());
                        frame.extend_from_slice(&total_out.to_le_bytes());
                        let _ = tx.send(frame);
                    }
                }
                if total_out >= next_mark {
                    rlog(&format!(
                        "pty out cumulative={total_out} bytes {}",
                        timing.summary()
                    ));
                    next_mark += 1 << 20;
                }
            }
            Ok((TYPE_GOODBYE, _)) => {
                rlog(&format!(
                    "socket-reader exit: received GOODBYE from app total_out={total_out}"
                ));
                break;
            }
            Ok((_, _)) => {}
        }
    }

    rlog(&format!("socket-reader timing {}", timing.summary()));
    STOPPING.store(true, Ordering::Relaxed);

    // Close SIGWINCH pipe write end so the sigwinch thread unblocks.
    let wfd = SIGWINCH_PIPE_WRITE.swap(-1, Ordering::Relaxed);
    if wfd >= 0 {
        unsafe {
            libc::close(wfd);
        }
    }

    // Wake the writer thread out of its blocking `rx.recv()` immediately —
    // an empty frame is the stop sentinel (see writer_handle above). This is
    // what makes the plain shutdown fast even though the writer no longer
    // polls: without it, the writer would only wake once every Sender clone
    // (including the stdin thread's, which may be stuck in a blocking PTY
    // read) has dropped.
    let _ = tx_stop.send(Vec::new());

    // The stdin reader may be blocked inside the PTY read. Let process exit
    // tear it down instead of joining forever during relay shutdown.
    drop(tx_stop);
    drop(tx);

    drop(stdin_handle);
    let _ = writer_handle.join();
    if let Some(h) = sigwinch_handle {
        let _ = h.join();
    }
    rlog("main exit: process terminating");
}

#[cfg(test)]
mod tests {
    #[test]
    fn control_string_payload_does_not_filter_responses() {
        for introducer in [b'P', b'_'] {
            for end in [b"\x1b\\".as_slice(), b"\x18", b"\x1a"] {
                let mut input = vec![0x1B, introducer];
                input.extend_from_slice(
                    b"payload\x1b[1;1R\x1b]11;rgb:1010/1414/1818\x07\x1b\x1b\\\x1b[1;1R",
                );
                input.extend_from_slice(end);
                let mut filter = super::TerminalResponseFilter::default();
                let mut actual = Vec::new();
                for byte in &input {
                    actual.extend(filter.process(&[*byte]));
                }
                assert_eq!(actual, input);
                assert!(!filter.has_pending_sequence());
                assert_eq!(filter.process(b"\x1b[1;1Rx"), b"x");
            }
        }
    }

    #[test]
    fn an_unterminated_control_string_expires_without_resending_bytes() {
        let mut filter = super::TerminalResponseFilter::default();
        let input = b"\x1bPpartial\x1b";
        assert_eq!(filter.process(input), input);
        assert!(filter.has_pending_sequence());
        assert!(filter.flush_pending_sequence().is_empty());
        assert!(!filter.has_pending_sequence());
        assert_eq!(filter.process(b"\x1b[1;1Rx"), b"x");
    }

    #[test]
    fn output_timing_sums_each_side_and_keeps_the_longest_write() {
        let mut timing = super::OutputTiming::default();
        timing.record(Duration::from_micros(900), Duration::from_micros(150), 4096);
        timing.record(
            Duration::from_micros(100),
            Duration::from_micros(2_500),
            65536,
        );
        assert_eq!(
            timing.summary(),
            "frames=2 bytes=69632 read_wait_us=1000 write_us=2650 max_write_us=2500"
        );
    }

    #[test]
    fn test_read_delay_defaults_to_disabled() {
        assert_eq!(super::parse_test_read_delay_ms(None), Ok(0));
    }

    #[test]
    fn test_read_delay_accepts_bounded_milliseconds() {
        assert_eq!(super::parse_test_read_delay_ms(Some("5")), Ok(5));
        assert_eq!(super::parse_test_read_delay_ms(Some("100")), Ok(100));
    }

    #[test]
    fn test_read_delay_rejects_invalid_or_unbounded_values() {
        assert!(super::parse_test_read_delay_ms(Some("five")).is_err());
        assert!(super::parse_test_read_delay_ms(Some("101")).is_err());
    }

    /// Concurrent writers must not shred each other's lines.
    ///
    /// Every relay process on the machine appends to one shared file, and the
    /// file exists to tell one process's bytes from another's — a spliced line
    /// destroys exactly the thing it is read for. `writeln!` on an unbuffered
    /// `File` issues one syscall per format fragment, so O_APPEND's per-write
    /// atomicity did not cover a line; half the lines in a recorded log came
    /// out unreadable.
    ///
    /// Threads reproduce it as faithfully as processes: `rlog` opens its own
    /// handle per call either way.
    #[test]
    fn concurrent_writers_produce_whole_lines() {
        use std::io::Read;
        let path = std::env::temp_dir().join(format!(
            "term-mesh-relay-log-atomicity-{}.log",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&path);
        std::env::set_var("TERMMESH_PEER_RELAY_DEBUG", "1");
        std::env::set_var("TERMMESH_PEER_RELAY_DEBUG_PATH", &path);

        const THREADS: usize = 8;
        const PER_THREAD: usize = 200;
        let handles: Vec<_> = (0..THREADS)
            .map(|t| {
                std::thread::spawn(move || {
                    for i in 0..PER_THREAD {
                        super::rlog(&format!("writer={t} line={i}"));
                    }
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap();
        }

        let mut text = String::new();
        std::fs::File::open(&path)
            .unwrap()
            .read_to_string(&mut text)
            .unwrap();
        let _ = std::fs::remove_file(&path);

        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(
            lines.len(),
            THREADS * PER_THREAD,
            "line count changed — writes were split or merged"
        );
        for line in lines {
            assert!(
                line.starts_with("[relay pid=") && line.matches("[relay pid=").count() == 1,
                "spliced line: {line:?}"
            );
            assert!(line.contains("] writer="), "truncated line: {line:?}");
        }
    }

    // ── Window-op and title reports on the input path ───────────────
    //
    // A query the host asked, answered by the RELAY's terminal, arriving on
    // the path the host reads as typing. Every case in
    // `is_terminal_csi_response` exists for that; these two shapes were
    // missing, and they are the ones carrying the most text.

    #[test]
    fn drops_text_area_size_report() {
        use super::TerminalResponseFilter;
        let mut f = TerminalResponseFilter::default();
        assert_eq!(f.process(b"\x1b[8;46;120t"), b"");
    }

    #[test]
    fn drops_window_position_and_pixel_size_reports() {
        use super::TerminalResponseFilter;
        let mut f = TerminalResponseFilter::default();
        assert_eq!(f.process(b"\x1b[3;0;25t"), b"");
        assert_eq!(f.process(b"\x1b[4;1080;1920t"), b"");
    }

    #[test]
    fn keeps_a_window_op_command_that_carries_no_parameters() {
        // `CSI 22t` / `CSI 23t` push and pop the title. They are commands,
        // not reports, and requiring a `;` is what keeps them out of scope —
        // a filter that swallowed every `t` would silently eat them.
        use super::TerminalResponseFilter;
        let mut f = TerminalResponseFilter::default();
        assert_eq!(f.process(b"\x1b[22t"), b"\x1b[22t");
        assert_eq!(f.process(b"\x1b[23t"), b"\x1b[23t");
    }

    #[test]
    fn drops_the_title_report_that_carried_another_panes_status_line() {
        // Observed on a live machine as `zsh: command not found: OH*thinking`
        // — a status line from a Codex pane arriving in a different pane's
        // shell and being RUN. A title is set from whatever is running, so a
        // title report hands the host a line of screen text on its input
        // path. `OSC l <title> ST` has no semicolon after its Ps, which is
        // exactly why it fell through the payload split.
        use super::TerminalResponseFilter;
        let mut f = TerminalResponseFilter::default();
        assert_eq!(f.process(b"\x1b]lthinking with xhigh effort\x1b\\"), b"");
    }

    #[test]
    fn drops_the_icon_label_report() {
        use super::TerminalResponseFilter;
        let mut f = TerminalResponseFilter::default();
        assert_eq!(f.process(b"\x1b]Lsome icon\x07"), b"");
    }

    #[test]
    fn keeps_a_title_the_user_sets() {
        // `OSC 0 ; title` and `OSC 2 ; title` SET the title and are ordinary
        // traffic. Only the lowercase/uppercase `l` reply form is a report,
        // and confusing the two would stop a remote pane naming itself.
        use super::TerminalResponseFilter;
        let mut f = TerminalResponseFilter::default();
        assert_eq!(f.process(b"\x1b]0;my title\x07"), b"\x1b]0;my title\x07");
        assert_eq!(f.process(b"\x1b]2;my title\x07"), b"\x1b]2;my title\x07");
    }

    #[test]
    fn ordinary_typing_is_never_logged() {
        use super::is_ordinary_typed_text;
        assert!(is_ordinary_typed_text(b"ls -la"));
        assert!(is_ordinary_typed_text(b"hello\n"));
        assert!(is_ordinary_typed_text(b"a\tb\r\n"));
        assert!(is_ordinary_typed_text(b""));
    }

    /// The bytes worth seeing: a stray high byte with nobody at the keyboard
    /// (0xFF turning up as an idle remote prompt's stray glyph), and escape
    /// sequences, which are terminal traffic rather than typing.
    #[test]
    fn control_and_high_bytes_are_logged() {
        use super::is_ordinary_typed_text;
        assert!(!is_ordinary_typed_text(&[0xFF]));
        assert!(!is_ordinary_typed_text(&[0x1B, b'[', b'A']));
        assert!(!is_ordinary_typed_text(&[0x00]));
        assert!(!is_ordinary_typed_text(&[0x7F]));
        // Non-ASCII text is logged too; that is deliberate — a chunk that is
        // not plain ASCII typing is exactly what this exists to show.
        assert!(!is_ordinary_typed_text("\u{d55c}".as_bytes()));
        // One stray byte in an otherwise ordinary chunk still counts.
        assert!(!is_ordinary_typed_text(&[b'a', b'b', 0xFF, b'c']));
    }

    use super::*;

    fn filter(input: &[u8]) -> Vec<u8> {
        let mut f = TerminalResponseFilter::default();
        f.process(input)
    }

    #[test]
    fn resize_payload_is_cols_rows_little_endian() {
        assert_eq!(resize_payload(0x1234, 0xABCD), [0x34, 0x12, 0xCD, 0xAB]);
    }

    #[test]
    fn send_resize_if_changed_skips_duplicate_size() {
        let (tx, rx) = mpsc::channel();
        let mut last_sent = None;

        assert!(send_resize_if_changed(&tx, &mut last_sent, Some((80, 24))));
        assert!(send_resize_if_changed(&tx, &mut last_sent, Some((80, 24))));
        assert!(send_resize_if_changed(&tx, &mut last_sent, Some((100, 30))));

        let first = rx.recv().unwrap();
        let second = rx.recv().unwrap();
        assert!(rx.try_recv().is_err());
        assert_eq!(first, resize_frame(80, 24));
        assert_eq!(second, resize_frame(100, 30));
    }

    #[test]
    fn passes_plain_user_input() {
        assert_eq!(filter(b"gk pull\r"), b"gk pull\r");
    }

    #[test]
    fn passes_arrow_key_input() {
        assert_eq!(filter(b"\x1B[A"), b"\x1B[A");
    }

    #[test]
    fn passes_kitty_arrow_press_and_repeat_events() {
        assert_eq!(filter(b"\x1B[1;1:1B"), b"\x1B[1;1:1B");
        assert_eq!(filter(b"\x1B[1;1:2A"), b"\x1B[1;1:2A");
    }

    #[test]
    fn drops_kitty_arrow_release_events() {
        assert!(filter(b"\x1B[1;1:3A").is_empty());
        assert!(filter(b"\x1B[1;1:3B").is_empty());
        assert!(filter(b"\x1B[1;2:3A").is_empty());
        assert!(filter(b"\x1B[1;5:3P").is_empty());
    }

    #[test]
    fn drops_kitty_tilde_special_release_events() {
        assert!(filter(b"\x1B[5;1:3~").is_empty());
        assert!(filter(b"\x1B[13;2:3~").is_empty());
    }

    #[test]
    fn translates_ascii_csi_u_ctrl_c_to_etx() {
        assert_eq!(filter(b"\x1B[99;5u"), b"\x03");
    }

    #[test]
    fn translates_csi_u_escape_to_escape() {
        assert_eq!(filter(b"\x1B[27u"), b"\x1B");
        assert_eq!(filter(b"\x1B[27;1u"), b"\x1B");
        assert_eq!(filter(b"\x1B[27;1:1u"), b"\x1B");
        assert_eq!(filter(b"\x1B[27;1:2u"), b"\x1B");
    }

    #[test]
    fn translates_shift_enter_to_newline() {
        assert_eq!(filter(b"\x1B[13;2u"), b"\n");
        assert_eq!(filter(b"\x1B[13;2:1u"), b"\n");
        assert_eq!(filter(b"\x1B[13;2:2u"), b"\n");
        assert_eq!(filter(b"\x1B[27;2;13~"), b"\n");
    }

    #[test]
    fn translates_modify_other_keys_shift_enter_split_across_reads() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B[27;2;").is_empty());
        assert_eq!(f.process(b"13~"), b"\n");
    }

    #[test]
    fn passes_other_modify_other_keys_sequences_unchanged() {
        assert_eq!(filter(b"\x1B[27;5;99~"), b"\x1B[27;5;99~");
        assert_eq!(filter(b"\x1B[27;2;9~"), b"\x1B[27;2;9~");
    }

    #[test]
    fn drops_shift_enter_release_event() {
        assert!(filter(b"\x1B[13;2:3u").is_empty());
    }

    #[test]
    fn drops_csi_u_escape_release_event() {
        assert!(filter(b"\x1B[27;1:3u").is_empty());
    }

    #[test]
    fn drops_csi_u_printable_release_event() {
        assert!(filter(b"\x1B[97;1:3u").is_empty());
        assert!(filter(b"\x1B[106:74;2:3u").is_empty());
        assert!(filter(b"\x1B[127;1:3;65u").is_empty());
        assert!(filter(b"\x1B[337::91;5:3u").is_empty());
    }

    #[test]
    fn drops_csi_u_modifier_release_event() {
        assert!(filter(b"\x1B[57442;5:3u").is_empty());
    }

    #[test]
    fn translates_csi_u_basic_control_keys() {
        assert_eq!(filter(b"\x1B[9u"), b"\t");
        assert_eq!(filter(b"\x1B[13u"), b"\r");
        assert_eq!(filter(b"\x1B[127u"), b"\x7f");
    }

    #[test]
    fn translates_korean_ime_csi_u_ctrl_c_to_etx() {
        // 0x314A / 12618 is "ㅊ", the Korean 2-set jamo on the
        // physical C key. Ghostty may emit it when Ctrl+C is pressed
        // while the Korean IME layout is active.
        assert_eq!(filter(b"\x1B[12618;5u"), b"\x03");
    }

    #[test]
    fn translates_reported_korean_ime_csi_u_ctrl_a() {
        // 0x3141 / 12609 is "ㅁ", the Korean 2-set jamo on physical A.
        assert_eq!(filter(b"\x1B[12609;5u"), b"\x01");
    }

    #[test]
    fn holds_lone_escape_pending_for_followup() {
        let mut f = TerminalResponseFilter::default();
        // A lone ESC must NOT be flushed inside `process` — that would
        // turn a CSI/OSC reply split across read boundaries (ESC, then
        // `[2;1R` on the next read) into ordinary input. The read loop
        // arms a poll timeout to flush these via `flush_pending_sequence`.
        assert!(f.process(b"\x1B").is_empty());
        assert!(f.has_pending_sequence());
        assert_eq!(f.flush_pending_sequence(), b"\x1B");
        assert!(!f.has_pending_sequence());
    }

    #[test]
    fn flush_pending_sequence_is_noop_when_idle() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.flush_pending_sequence().is_empty());
    }

    #[test]
    fn flushes_truncated_csi_before_it_can_absorb_later_keys() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B[13;").is_empty());
        assert!(f.has_pending_sequence());
        assert_eq!(f.flush_pending_sequence(), b"\x1B[13;");
        assert_eq!(f.process(b"\r"), b"\r");
    }

    #[test]
    fn flushes_truncated_osc_and_preserves_possible_st_escape() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B]11;rgb:ffff\x1B").is_empty());
        assert!(f.has_pending_sequence());
        assert_eq!(f.flush_pending_sequence(), b"\x1B]11;rgb:ffff\x1B");
        assert_eq!(f.process(b"\r"), b"\r");
    }

    #[test]
    fn drops_osc_11_rgb_response_with_st() {
        assert!(filter(b"\x1B]11;rgb:f8f8/efef/e7e7\x1B\\").is_empty());
    }

    #[test]
    fn drops_osc_10_rgb_response_with_bel() {
        assert!(filter(b"\x1B]10;rgb:ffff/ffff/ffff\x07").is_empty());
    }

    #[test]
    fn keeps_non_color_osc_input() {
        assert_eq!(filter(b"\x1B]0;title\x07"), b"\x1B]0;title\x07");
    }

    #[test]
    fn drops_cursor_position_report() {
        assert!(filter(b"\x1B[2;1R").is_empty());
    }

    #[test]
    fn drops_status_and_device_attribute_responses() {
        assert!(filter(b"\x1B[0n").is_empty());
        assert!(filter(b"\x1B[?1;2c").is_empty());
        assert!(filter(b"\x1B[>1;95;0c").is_empty());
    }

    #[test]
    fn drops_focus_in_out_events() {
        assert!(filter(b"\x1B[I").is_empty());
        assert!(filter(b"\x1B[O").is_empty());
    }

    #[test]
    fn drops_kitty_keyboard_state_response() {
        assert!(filter(b"\x1B[?7u").is_empty());
        assert!(filter(b"\x1B[?31u").is_empty());
    }

    #[test]
    fn drops_mixed_response_burst_without_touching_user_text() {
        let mut f = TerminalResponseFilter::default();
        let out = f.process(b"ok\x1B]11;rgb:f8f8/efef/e7e7\x1B\\\x1B[2;1R\r");
        assert_eq!(out, b"ok\r");
    }

    #[test]
    fn handles_split_osc_response() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B]11;rgb:f8").is_empty());
        assert!(f.process(b"f8/efef/e7e7\x1B\\").is_empty());
    }

    #[test]
    fn handles_split_cpr_response() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B[2;").is_empty());
        assert!(f.process(b"1R").is_empty());
    }

    /// Regression for the Codex finding: an OSC/CSI reply split as
    /// `ESC` then `[2;1R` (or `]11;...`) used to slip through because
    /// `process` flushed the lone ESC at the end of each read,
    /// resetting state to Ground. The fix holds ESC pending across
    /// reads so the second chunk completes the sequence and is
    /// dropped intact.
    #[test]
    fn drops_csi_response_split_after_escape() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B").is_empty());
        assert!(f.process(b"[2;1R").is_empty());
    }

    #[test]
    fn drops_kitty_keyboard_state_response_split_after_escape() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B").is_empty());
        assert!(f.process(b"[?7u").is_empty());
    }

    #[test]
    fn drops_csi_u_escape_release_split_after_escape() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B").is_empty());
        assert!(f.process(b"[27;1:3u").is_empty());
    }

    #[test]
    fn drops_kitty_arrow_release_split_after_escape() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B").is_empty());
        assert!(f.process(b"[1;1:3B").is_empty());
    }

    #[test]
    fn drops_osc_response_split_after_escape() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B").is_empty());
        assert!(f.process(b"]11;rgb:f8f8/efef/e7e7\x1B\\").is_empty());
    }

    /// Regression for the Codex high finding: OSC 52 clipboard read
    /// replies (`\x1b]52;c;BASE64\x07`) used to be forwarded as user
    /// input because the filter only matched OSC 10..19 colours.
    /// Forwarding leaks the local clipboard to the remote host.
    #[test]
    fn drops_osc_52_clipboard_read_reply_with_bel() {
        assert!(filter(b"\x1B]52;c;SGVsbG8gd29ybGQ=\x07").is_empty());
    }

    #[test]
    fn drops_osc_52_clipboard_read_reply_with_st() {
        assert!(filter(b"\x1B]52;c;SGVsbG8gd29ybGQ=\x1B\\").is_empty());
    }

    #[test]
    fn drops_osc_52_split_after_escape() {
        let mut f = TerminalResponseFilter::default();
        assert!(f.process(b"\x1B").is_empty());
        assert!(f.process(b"]52;c;SGVsbG8=\x07").is_empty());
    }

    #[test]
    fn drops_osc_4_palette_response() {
        assert!(filter(b"\x1B]4;5;rgb:8080/8080/8080\x07").is_empty());
    }

    #[test]
    fn drops_osc_5522_kitty_extension_response() {
        assert!(filter(b"\x1B]5522;c;ZGF0YQ==\x07").is_empty());
    }

    #[test]
    fn keeps_osc_0_title_set() {
        // Title set is not a Ghostty-generated reply — user / shell
        // may legitimately send it. Must continue to pass through.
        assert_eq!(filter(b"\x1B]0;hello\x07"), b"\x1B]0;hello\x07");
    }
}
