//! Intercepts terminal-control queries inside PTY output bytes.
//!
//! Why this exists: in the relay path, PTY output travels remote daemon →
//! SSH tunnel → local Ghostty. When the remote shell or a TUI emits a
//! query like `CSI 6n` ("where's the cursor?") or `OSC 11 ?` ("what's
//! the background color?"), the local Ghostty answers per spec. The
//! answer then has to make the round trip back: local Ghostty → relay
//! binary stdin → SSH tunnel → daemon → remote PTY master. Over a
//! 50–500 ms link, the originating program has long since exited by the
//! time the answer arrives, so the bytes land in zsh's prompt and zsh
//! tries to execute them as commands ("zsh: command not found: 11").
//!
//! Fix: the daemon — which sits between PTY and clients — answers the
//! queries itself with synthesized responses written straight back to
//! the PTY master, and strips the queries from the broadcast so the
//! local terminal never sees them and never replies.

const MAX_PENDING: usize = 256;

/// DEC private modes the peer relay cares about (mouse-tracking
/// protocols). `CSI ? Pm h` (DECSET) and `CSI ? Pm l` (DECRST) toggle
/// these; every other private mode is ignored.
fn is_tracked_mode(mode: u16) -> bool {
    matches!(mode, 1000 | 1002 | 1003 | 1005 | 1006 | 1015 | 1016)
}

/// A DECSET/DECRST transition for a mode the relay tracks (mouse
/// reporting). Surfaced from `process()` alongside the filtered bytes
/// so callers can mirror mouse-mode state without re-parsing the
/// stream themselves.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ModeEvent {
    /// `CSI ? Pm h` — mode `Pm` enabled.
    Set(u16),
    /// `CSI ? Pm l` — mode `Pm` disabled.
    Reset(u16),
}

#[derive(Debug)]
enum State {
    Ground,
    Escape,
    Csi,
    Osc,
    OscEsc,
}

/// A live query records its position among both filtered bytes and static replies.
pub(super) struct LiveQuery {
    pub output_offset: usize,
    pub reply_offset: usize,
    pub kind: LiveQueryKind,
}

#[derive(Clone, Copy)]
pub(super) enum LiveQueryKind {
    KittyKeyboard,
    CursorColor,
    PaletteColor(u8),
}

/// Streaming filter for PTY output. State persists across `process()`
/// calls so a query split across read boundaries is still recognised.
#[derive(Debug)]
pub struct QueryFilter {
    state: State,
    pending: Vec<u8>,
    /// The last window title (`OSC 0` or `OSC 2`) seen since
    /// [`QueryFilter::take_title`]. Empty means the program cleared it.
    title: Option<String>,
}

impl Default for QueryFilter {
    fn default() -> Self {
        Self {
            state: State::Ground,
            pending: Vec::with_capacity(64),
            title: None,
        }
    }
}

impl QueryFilter {
    /// The filter's position inside a sequence it has not seen the end of,
    /// for a reader that stops here and another that carries on:
    /// `(state, held bytes)`. Rebuild with [`QueryFilter::from_parts`].
    pub fn into_parts(self) -> (u8, Vec<u8>) {
        let state = match self.state {
            State::Ground => 0,
            State::Escape => 1,
            State::Csi => 2,
            State::Osc => 3,
            State::OscEsc => 4,
        };
        (state, self.pending)
    }

    /// `None` for a state number [`QueryFilter::into_parts`] never returns.
    pub fn from_parts(state: u8, pending: Vec<u8>) -> Option<Self> {
        let state = match state {
            0 => State::Ground,
            1 => State::Escape,
            2 => State::Csi,
            3 => State::Osc,
            4 => State::OscEsc,
            _ => return None,
        };
        Some(Self {
            state,
            pending,
            title: None,
        })
    }

    /// The window title the output set since the last call, if it set one.
    /// The sequence itself still reaches viewers, so their own terminals
    /// title the pane as before.
    pub fn take_title(&mut self) -> Option<String> {
        self.title.take()
    }

    /// Process PTY output bytes. Returns:
    /// - `out`: bytes safe to broadcast to clients (queries removed).
    /// - `responses`: bytes to write back to the PTY master so the
    ///   originating program sees a synthesized reply on its stdin.
    /// - `mode_events`: DECSET/DECRST transitions for tracked mouse
    ///   modes, in the order their terminating `h`/`l` byte completed
    ///   reassembly. A sequence split across `process()` calls only
    ///   yields its event(s) once the final byte lands.
    #[cfg(test)]
    pub fn process(&mut self, input: &[u8]) -> (Vec<u8>, Vec<u8>, Vec<ModeEvent>) {
        self.process_live(input, None)
    }

    pub(super) fn process_live(
        &mut self,
        input: &[u8],
        mut live_queries: Option<&mut Vec<LiveQuery>>,
    ) -> (Vec<u8>, Vec<u8>, Vec<ModeEvent>) {
        let mut out = Vec::with_capacity(input.len());
        let mut responses = Vec::new();
        let mut mode_events = Vec::new();

        let mut rest = input;
        while let Some((&b, tail)) = rest.split_first() {
            if matches!(self.state, State::Ground) && b != 0x1B {
                // Ground passes every byte but ESC through unchanged, so copy
                // the run before the next ESC in one step. This runs on every
                // byte of PTY output a host serves.
                let run = rest.iter().position(|&b| b == 0x1B).unwrap_or(rest.len());
                out.extend_from_slice(&rest[..run]);
                rest = &rest[run..];
                continue;
            }
            self.step(
                b,
                &mut out,
                &mut responses,
                &mut mode_events,
                &mut live_queries,
            );
            rest = tail;
        }

        (out, responses, mode_events)
    }

    /// Advance the state machine by one byte.
    fn step(
        &mut self,
        b: u8,
        out: &mut Vec<u8>,
        responses: &mut Vec<u8>,
        mode_events: &mut Vec<ModeEvent>,
        live_queries: &mut Option<&mut Vec<LiveQuery>>,
    ) {
        match self.state {
            State::Ground => {
                if b == 0x1B {
                    self.pending.clear();
                    self.pending.push(b);
                    self.state = State::Escape;
                } else {
                    out.push(b);
                }
            }
            State::Escape => {
                self.pending.push(b);
                match b {
                    b'[' => self.state = State::Csi,
                    b']' => self.state = State::Osc,
                    _ => {
                        // ESC followed by something we don't model
                        // (keypad mode, charset select, etc.). Pass
                        // it through unchanged.
                        out.extend_from_slice(&self.pending);
                        self.pending.clear();
                        self.state = State::Ground;
                    }
                }
            }
            State::Csi => {
                self.pending.push(b);
                if (0x40..=0x7E).contains(&b) {
                    if let Some(queries) = live_queries
                        .as_deref_mut()
                        .filter(|_| self.pending == b"\x1b[?u")
                    {
                        queries.push(LiveQuery {
                            output_offset: out.len(),
                            reply_offset: responses.len(),
                            kind: LiveQueryKind::KittyKeyboard,
                        });
                    } else if let Some(reply) = csi_query_reply(&self.pending) {
                        responses.extend_from_slice(reply);
                    } else {
                        out.extend_from_slice(&self.pending);
                        // DECSET/DECRST are never intercepted above
                        // (csi_query_reply only matches 'c'/'n'), so
                        // this is the one place a fully-reassembled
                        // mode toggle can be recognised — never on
                        // the overflow-flush path below, which is
                        // not a complete sequence.
                        parse_mode_events(&self.pending, mode_events);
                    }
                    self.pending.clear();
                    self.state = State::Ground;
                } else if !(0x20..=0x3F).contains(&b) || self.pending.len() > MAX_PENDING {
                    // Invalid byte inside CSI parameter region, or
                    // sequence is suspiciously long. Flush so we
                    // don't silently swallow content.
                    out.extend_from_slice(&self.pending);
                    self.pending.clear();
                    self.state = State::Ground;
                }
            }
            State::Osc => {
                if b == 0x07 {
                    self.finish_osc(b"\x07", out, responses, live_queries);
                } else if b == 0x1B {
                    self.state = State::OscEsc;
                } else {
                    self.pending.push(b);
                    if self.pending.len() > MAX_PENDING {
                        out.extend_from_slice(&self.pending);
                        self.pending.clear();
                        self.state = State::Ground;
                    }
                }
            }
            State::OscEsc => {
                if b == b'\\' {
                    self.finish_osc(b"\x1B\\", out, responses, live_queries);
                } else {
                    // ESC inside OSC was not a String Terminator.
                    // Flush what we have and let the next iteration
                    // re-evaluate `b` (don't try to recover further).
                    out.extend_from_slice(&self.pending);
                    out.push(0x1B);
                    out.push(b);
                    self.pending.clear();
                    self.state = State::Ground;
                }
            }
        }
    }

    fn finish_osc(
        &mut self,
        terminator: &[u8],
        out: &mut Vec<u8>,
        responses: &mut Vec<u8>,
        live_queries: &mut Option<&mut Vec<LiveQuery>>,
    ) {
        let color_query = || {
            if self.pending == b"\x1b]12;?" {
                return Some(LiveQueryKind::CursorColor);
            }
            let digits = self.pending.strip_prefix(b"\x1b]4;")?.strip_suffix(b";?")?;
            if !digits.iter().all(u8::is_ascii_digit) {
                return None;
            }
            std::str::from_utf8(digits)
                .ok()?
                .parse::<u8>()
                .ok()
                .map(LiveQueryKind::PaletteColor)
        };
        if let Some((queries, kind)) = live_queries.as_deref_mut().zip(color_query()) {
            queries.push(LiveQuery {
                output_offset: out.len(),
                reply_offset: responses.len(),
                kind,
            });
        } else if let Some(reply) = osc_query_reply(&self.pending, terminator) {
            responses.extend_from_slice(&reply);
        } else {
            if let Some(title) = window_title(&self.pending) {
                self.title = Some(title);
            }
            out.extend_from_slice(&self.pending);
            out.extend_from_slice(terminator);
        }
        self.pending.clear();
        self.state = State::Ground;
    }
}

/// Recognises `CSI ? Pm h|l` (DECSET/DECRST) in a fully-reassembled CSI
/// sequence and pushes a [`ModeEvent`] for each tracked mode among the
/// (possibly `;`-separated) parameters. `pending` holds the full
/// sequence: ESC '[' params... final. Non-DEC-private sequences
/// (missing the leading `?`), non-`h`/`l` finals, and untracked modes
/// are silently ignored — this only adds events, it never changes what
/// the caller does with the bytes themselves.
fn parse_mode_events(pending: &[u8], events: &mut Vec<ModeEvent>) {
    if pending.len() < 3 {
        return;
    }
    let final_byte = pending[pending.len() - 1];
    let is_set = match final_byte {
        b'h' => true,
        b'l' => false,
        _ => return,
    };
    let body = &pending[2..pending.len() - 1];
    let Some(params) = body.strip_prefix(b"?") else {
        return; // not a DEC private-mode sequence
    };
    for param in params.split(|&b| b == b';') {
        // Non-numeric or out-of-u16-range parameters are ignored rather
        // than treated as errors — a malformed/unknown param shouldn't
        // stop the rest of the (independent) params from being parsed.
        if let Ok(mode) = std::str::from_utf8(param)
            .unwrap_or_default()
            .parse::<u16>()
        {
            if is_tracked_mode(mode) {
                events.push(if is_set {
                    ModeEvent::Set(mode)
                } else {
                    ModeEvent::Reset(mode)
                });
            }
        }
    }
}

/// `pending` holds the full CSI sequence: ESC '[' params... final.
fn csi_query_reply(pending: &[u8]) -> Option<&'static [u8]> {
    if pending.len() < 3 {
        return None;
    }
    let body = &pending[2..pending.len() - 1];
    let final_byte = pending[pending.len() - 1];

    match final_byte {
        b'c' => {
            // Device Attributes.
            if body.is_empty() || body == b"0" {
                // DA1 — VT100 with Advanced Video Option. Minimal reply
                // that every reasonable TUI accepts.
                Some(b"\x1B[?1;2c")
            } else if body.starts_with(b">") {
                // DA2 — xterm patch level 95 is widely accepted as
                // "modern xterm-compatible".
                Some(b"\x1B[>1;95;0c")
            } else if body.starts_with(b"=") {
                // DA3 — report a fixed all-zero unit ID via DECRPTUI.
                Some(b"\x1BP!|00000000\x1B\\")
            } else {
                None
            }
        }
        b'n' => match body {
            b"5" => Some(b"\x1B[0n"),   // Status: OK
            b"6" => Some(b"\x1B[1;1R"), // Cursor Position Report: row 1, col 1
            _ => None,
        },
        b'q' if body == b">" || body == b">0" => {
            // XTVERSION. Claude queries this while starting up. If it reaches
            // the relay renderer, local Ghostty answers with its own version
            // and that DCS reply travels back as ordinary remote input.
            Some(b"\x1BP>|term-mesh\x1B\\")
        }
        _ => None,
    }
}

/// The title an `OSC 0` (icon name and title) or `OSC 2` (title) sets.
/// `body` holds the OSC introducer plus its payload, as in
/// [`osc_query_reply`]. Control characters are dropped: the title is shown
/// in another machine's sidebar, not interpreted by a terminal.
fn window_title(body: &[u8]) -> Option<String> {
    let payload = body.strip_prefix(b"\x1b]")?;
    let text = payload
        .strip_prefix(b"0;")
        .or_else(|| payload.strip_prefix(b"2;"))?;
    let title: String = String::from_utf8_lossy(text)
        .chars()
        .filter(|c| !c.is_control())
        .collect();
    Some(title.trim().to_string())
}

/// `body` holds the OSC introducer plus its payload: ESC ']' Ps ; Pt.
fn osc_query_reply(body: &[u8], terminator: &[u8]) -> Option<Vec<u8>> {
    if body.len() < 4 {
        return None;
    }
    let payload = &body[2..];
    let semi = payload.iter().position(|&b| b == b';')?;
    let ps = &payload[..semi];
    let pt = &payload[semi + 1..];
    if pt != b"?" {
        return None;
    }
    match ps {
        b"10" => Some(b"\x1B]10;rgb:e5e5/e5e5/e5e5\x07".to_vec()),
        b"11" => Some(b"\x1B]11;rgb:1010/1414/1818\x07".to_vec()),
        // Program status support. Claude Code sends DA1 right after this and
        // reports no status if the DA1 answer, which this filter gives at
        // once, comes first. The answer is the query itself.
        b"7501" => Some([body, terminator].concat()),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn process(filter: &mut QueryFilter, input: &[u8]) -> (Vec<u8>, Vec<u8>, Vec<ModeEvent>) {
        filter.process(input)
    }

    #[test]
    fn window_title_is_recorded_and_still_passed_through() {
        for (input, title) in [
            (
                b"\x1b]0;build \xe2\x9c\xb3\x07".as_slice(),
                "build \u{2733}",
            ),
            (b"\x1b]2;  spaced  \x1b\\", "spaced"),
            (b"\x1b]2;\x07", ""),
        ] {
            for split in 0..=input.len() {
                let mut filter = QueryFilter::default();
                let (mut out, replies, _) = filter.process(&input[..split]);
                let (tail, more_replies, _) = filter.process(&input[split..]);
                out.extend(tail);
                assert_eq!(out, input, "split at {split}");
                assert!(replies.is_empty() && more_replies.is_empty());
                assert_eq!(
                    filter.take_title().as_deref(),
                    Some(title),
                    "split at {split}"
                );
                assert_eq!(filter.take_title(), None, "a title is taken once");
            }
        }
    }

    #[test]
    fn other_osc_and_control_bytes_do_not_set_a_title() {
        let mut filter = QueryFilter::default();
        filter.process(b"\x1b]1;icon\x07\x1b]7;file:///tmp\x07\x1b]11;?\x07plain");
        assert_eq!(filter.take_title(), None);

        filter.process(b"\x1b]2;a\x01b\x07\x1b]0;last\x07");
        assert_eq!(
            filter.take_title().as_deref(),
            Some("last"),
            "the latest title in one pass wins"
        );
    }

    #[test]
    fn escape_ends_dcs_or_apc_before_a_new_query() {
        // Ghostty's anywhere transition ends the string and enters Escape.
        for prefix in [b"\x1bP1$qm".as_slice(), b"\x1b_Gi=1,a=q;AAAA"] {
            let input = [prefix, b"\x1b[6n\x1b]11;?\x07tail"].concat();
            for split in 0..=input.len() {
                let mut filter = QueryFilter::default();
                let (mut out, mut replies, events) = filter.process(&input[..split]);
                let (tail, more_replies, more_events) = filter.process(&input[split..]);
                out.extend(tail);
                replies.extend(more_replies);
                assert_eq!(out, [prefix, b"tail"].concat(), "split at {split}");
                assert_eq!(replies, b"\x1b[1;1R\x1b]11;rgb:1010/1414/1818\x07");
                assert!(events.is_empty() && more_events.is_empty());
            }
        }
    }

    #[test]
    fn program_status_query_is_answered_before_da1_with_its_own_terminator() {
        for query in [b"\x1b]7501;?\x07".as_slice(), b"\x1b]7501;?\x1b\\"] {
            let input = [query, b"\x1b[c"].concat();
            for split in 0..=input.len() {
                let mut filter = QueryFilter::default();
                let (mut out, mut replies, _) = filter.process(&input[..split]);
                let (tail, more_replies, _) = filter.process(&input[split..]);
                out.extend(tail);
                replies.extend(more_replies);
                assert!(out.is_empty(), "the viewer must not answer too: {out:?}");
                assert_eq!(replies, [query, b"\x1b[?1;2c"].concat(), "split at {split}");
            }
        }
    }

    #[test]
    fn program_status_reports_pass_through() {
        let long = format!("\x1b]7501;state=blocked:msg={}\x07", "QUJD".repeat(200));
        for report in ["\x1b]7501;state=working:app=claude-code\x1b\\", &long] {
            let mut filter = QueryFilter::default();
            let (out, replies, _) = filter.process(report.as_bytes());
            assert_eq!(out, report.as_bytes());
            assert!(replies.is_empty());
        }
    }

    #[test]
    fn passes_plain_text_unchanged() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"hello world\n");
        assert_eq!(out, b"hello world\n");
        assert!(resp.is_empty());
    }

    #[test]
    fn passes_non_query_csi_through() {
        let mut f = QueryFilter::default();
        // Cursor up — not a query.
        let (out, resp, _events) = process(&mut f, b"\x1B[2A");
        assert_eq!(out, b"\x1B[2A");
        assert!(resp.is_empty());
    }

    #[test]
    fn intercepts_da1_no_param() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B[c");
        assert!(out.is_empty(), "DA1 should be stripped");
        assert_eq!(resp, b"\x1B[?1;2c");
    }

    #[test]
    fn intercepts_da1_zero_param() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B[0c");
        assert!(out.is_empty());
        assert_eq!(resp, b"\x1B[?1;2c");
    }

    #[test]
    fn intercepts_da2() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B[>c");
        assert!(out.is_empty());
        assert_eq!(resp, b"\x1B[>1;95;0c");
    }

    #[test]
    fn intercepts_dsr_status() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B[5n");
        assert!(out.is_empty());
        assert_eq!(resp, b"\x1B[0n");
    }

    #[test]
    fn intercepts_dsr_cpr() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B[6n");
        assert!(out.is_empty());
        assert_eq!(resp, b"\x1B[1;1R");
    }

    #[test]
    fn intercepts_xtversion() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B[>q");
        assert!(out.is_empty(), "XTVERSION should be stripped");
        assert_eq!(resp, b"\x1BP>|term-mesh\x1B\\");
    }

    #[test]
    fn intercepts_xtversion_zero_param_across_chunks() {
        let mut f = QueryFilter::default();
        let (o1, r1, _events) = process(&mut f, b"\x1B[>");
        assert!(o1.is_empty());
        assert!(r1.is_empty());
        let (o2, r2, _events) = process(&mut f, b"0q");
        assert!(o2.is_empty());
        assert_eq!(r2, b"\x1BP>|term-mesh\x1B\\");
    }

    #[test]
    fn passes_non_xtversion_q_through() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B[>1q");
        assert_eq!(out, b"\x1B[>1q");
        assert!(resp.is_empty());
    }

    #[test]
    fn intercepts_osc_11_with_bel() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B]11;?\x07");
        assert!(out.is_empty(), "OSC 11 query should be stripped");
        assert_eq!(resp, b"\x1B]11;rgb:1010/1414/1818\x07");
    }

    #[test]
    fn intercepts_osc_10_with_st() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B]10;?\x1B\\");
        assert!(out.is_empty());
        assert_eq!(resp, b"\x1B]10;rgb:e5e5/e5e5/e5e5\x07");
    }

    #[test]
    fn passes_osc_set_through() {
        let mut f = QueryFilter::default();
        // Window title set — OSC 0;title BEL — should not be stripped.
        let (out, resp, _events) = process(&mut f, b"\x1B]0;hello\x07");
        assert_eq!(out, b"\x1B]0;hello\x07");
        assert!(resp.is_empty());
    }

    #[test]
    fn handles_query_split_across_chunks() {
        let mut f = QueryFilter::default();
        let (o1, r1, _events) = process(&mut f, b"abc\x1B[");
        assert_eq!(o1, b"abc");
        assert!(r1.is_empty());
        let (o2, r2, _events) = process(&mut f, b"6n def");
        assert_eq!(o2, b" def");
        assert_eq!(r2, b"\x1B[1;1R");
    }

    #[test]
    fn handles_osc_split_across_chunks() {
        let mut f = QueryFilter::default();
        let (o1, r1, _events) = process(&mut f, b"\x1B]11;");
        assert!(o1.is_empty());
        assert!(r1.is_empty());
        let (o2, r2, _events) = process(&mut f, b"?\x07");
        assert!(o2.is_empty());
        assert_eq!(r2, b"\x1B]11;rgb:1010/1414/1818\x07");
    }

    #[test]
    fn intercepts_back_to_back_queries() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1B[c\x1B[6n");
        assert!(out.is_empty());
        assert_eq!(resp, b"\x1B[?1;2c\x1B[1;1R");
    }

    #[test]
    fn flushes_long_csi_without_swallowing() {
        let mut f = QueryFilter::default();
        let mut input = vec![0x1B, b'['];
        input.extend(std::iter::repeat(b'9').take(MAX_PENDING + 10));
        input.push(b'c');
        let (out, _resp, _events) = process(&mut f, &input);
        // Either flushed mid-stream or recognised; just ensure nothing
        // is silently lost (length must be at least the param run).
        assert!(out.len() >= MAX_PENDING);
    }

    #[test]
    fn esc_alone_is_not_swallowed() {
        let mut f = QueryFilter::default();
        let (out, resp, _events) = process(&mut f, b"\x1Bc");
        // ESC c is "Reset to Initial State" — emit unchanged.
        assert_eq!(out, b"\x1Bc");
        assert!(resp.is_empty());
    }

    #[test]
    fn tracks_decset_mouse_modes() {
        let mut f = QueryFilter::default();
        // SGR mouse reporting (1006) alongside button-event tracking
        // (1002) — a common pair TUIs enable together. Each `;`-separated
        // parameter must be judged independently.
        let (out, resp, events) = process(&mut f, b"\x1B[?1002;1006h");
        assert_eq!(
            out, b"\x1B[?1002;1006h",
            "DECSET is not a query reply — bytes must still pass through"
        );
        assert!(resp.is_empty());
        assert_eq!(events, vec![ModeEvent::Set(1002), ModeEvent::Set(1006)]);
    }

    #[test]
    fn tracks_decrst_mouse_mode() {
        let mut f = QueryFilter::default();
        let (out, resp, events) = process(&mut f, b"\x1B[?1000l");
        assert_eq!(
            out, b"\x1B[?1000l",
            "DECRST is not a query reply — bytes must still pass through"
        );
        assert!(resp.is_empty());
        assert_eq!(events, vec![ModeEvent::Reset(1000)]);
    }

    #[test]
    fn tracks_mode_split_across_chunks() {
        let mut f = QueryFilter::default();
        // Split mid-parameter, mirroring handles_query_split_across_chunks:
        // no event may surface until the final `h`/`l` byte reassembles
        // the whole sequence.
        let (o1, r1, e1) = process(&mut f, b"\x1B[?100");
        assert!(o1.is_empty());
        assert!(r1.is_empty());
        assert!(
            e1.is_empty(),
            "must not report an event before reassembly completes"
        );
        let (o2, r2, e2) = process(&mut f, b"6h");
        assert_eq!(o2, b"\x1B[?1006h", "reassembled bytes still pass through");
        assert!(r2.is_empty());
        assert_eq!(e2, vec![ModeEvent::Set(1006)]);
    }

    /// The old byte-at-a-time walk, kept as the reference the fast path in
    /// `process` must match.
    fn process_bytewise(
        filter: &mut QueryFilter,
        input: &[u8],
    ) -> (Vec<u8>, Vec<u8>, Vec<ModeEvent>) {
        let (mut out, mut responses, mut events) = (Vec::new(), Vec::new(), Vec::new());
        for &b in input {
            filter.step(b, &mut out, &mut responses, &mut events, &mut None);
        }
        (out, responses, events)
    }

    #[test]
    fn fast_path_matches_the_byte_at_a_time_walk_across_read_splits() {
        let pieces: &[&[u8]] = &[
            b"plain ascii text ",
            b"\r\n",
            "한글 출력 ".as_bytes(),
            b"\x1B[31m",
            b"\x1B[0m",
            b"\x1B[2A",
            b"\x1B[6n",
            b"\x1B[c",
            b"\x1B[>c",
            b"\x1B[5n",
            b"\x1B[?1000h",
            b"\x1B[?1002;1006h",
            b"\x1B[?1000l",
            b"\x1B]11;?\x07",
            b"\x1B]10;?\x1B\\",
            b"\x1B]0;window title\x07",
            b"\x1B]2;title\x1B\\",
            b"\x1B]8;;https://example.com\x1B\\",
            b"\x1B=",
            b"\x1B(B",
            b"\x1B[12\x01x",
            b"\x1B]unterminated\x1Bz",
            b"\x1B",
            b"\x07",
        ];
        let long_osc: Vec<u8> = [b"\x1B]0;".as_slice(), &[b'x'; 300], b"\x07"].concat();
        let mut seed = 0x9E37_79B9_7F4A_7C15u64;
        let mut next = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        for _ in 0..300 {
            let mut stream = Vec::new();
            for _ in 0..(next() % 60) {
                match next() % 40 {
                    0 => stream.extend_from_slice(&long_osc),
                    n => stream.extend_from_slice(pieces[(n as usize) % pieces.len()]),
                }
            }
            let (mut fast, mut reference) = (QueryFilter::default(), QueryFilter::default());
            let (mut fast_all, mut ref_all) = (
                (Vec::new(), Vec::new(), Vec::new()),
                (Vec::new(), Vec::new(), Vec::new()),
            );
            let mut rest = stream.as_slice();
            while !rest.is_empty() {
                let cut = 1 + (next() as usize) % rest.len().min(17);
                let (chunk, tail) = rest.split_at(cut);
                let (o, r, e) = fast.process(chunk);
                fast_all.0.extend(o);
                fast_all.1.extend(r);
                fast_all.2.extend(e);
                let (o, r, e) = process_bytewise(&mut reference, chunk);
                ref_all.0.extend(o);
                ref_all.1.extend(r);
                ref_all.2.extend(e);
                assert_eq!(
                    fast_all, ref_all,
                    "diverged after a read split in {stream:?}"
                );
                assert_eq!(
                    format!("{fast:?}"),
                    format!("{reference:?}"),
                    "filter state diverged after a read split in {stream:?}"
                );
                rest = tail;
            }
        }
    }
}
