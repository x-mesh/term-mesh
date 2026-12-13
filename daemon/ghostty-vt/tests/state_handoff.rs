//! A terminal rebuilt from another's encoded state must be the same terminal:
//! now, after more output, after a resize, and after leaving the alternate
//! screen. Each of those reads state a screen render does not carry.

use ghostty_vt::{CompressStep, Error, Options, Terminal};

const OPTS: Options = Options {
    scrollback_lines: 2000,
    kitty_image_storage_limit: 0,
};
const CONTINUATION_MAX_BYTES: usize = 1 << 20;

fn terminal(cols: u16, rows: u16) -> Terminal {
    let t = Terminal::new(cols, rows, OPTS).expect("create terminal");
    t.track_continuation(CONTINUATION_MAX_BYTES)
        .expect("track continuation");
    t
}

/// Feed in chunks whose edges land inside escape sequences and codepoints.
fn feed(t: &mut Terminal, bytes: &[u8]) {
    for chunk in bytes.chunks(4093) {
        t.write(chunk);
    }
}

fn corpus(from: usize, to: usize, cols: usize) -> Vec<u8> {
    let mut out = Vec::new();
    for i in from..to {
        out.extend_from_slice(
            format!("\x1b[38;5;{}m{i:06} 한글 테스트 가나다 {i}\x1b[0m", i % 256).as_bytes(),
        );
        if i % 7 == 0 {
            out.push(b' ');
            out.extend((0..cols * 3).map(|k| b'a' + ((i + k) % 26) as u8));
        }
        if i % 11 == 0 {
            out.extend_from_slice("\t\x1b[1;4mbold-under\x1b[0m\t全角ワイド".as_bytes());
        }
        out.extend_from_slice(b"\r\n");
    }
    out
}

/// More than the scrollback limit, with a resize in the middle.
fn history() -> Terminal {
    let mut t = terminal(80, 24);
    feed(&mut t, &corpus(0, 3000, 80));
    t.resize(100, 30).expect("resize");
    feed(&mut t, &corpus(3000, 6000, 100));
    t
}

fn alternate_screen() -> Terminal {
    let mut t = history();
    let mut bytes = b"\x1b[?1049h\x1b[2J\x1b[H\x1b[?1h\x1b[?2004h\x1b[?25l".to_vec();
    for row in 1..=30 {
        bytes.extend_from_slice(
            format!(
                "\x1b[{row};{}H\x1b[48;5;{}m alt row {row} 편집기 화면 \x1b[0m",
                (row % 9) + 1,
                16 + row
            )
            .as_bytes(),
        );
    }
    bytes.extend_from_slice(b"\x1b[5;20r\x1b[12;7H\x1b[7m");
    feed(&mut t, &bytes);
    t
}

fn cut_inside_csi() -> Terminal {
    let mut t = history();
    feed(&mut t, b"before\x1b[38;5;1");
    t
}

fn cut_inside_utf8() -> Terminal {
    let mut t = history();
    feed(&mut t, b"cut:");
    feed(&mut t, &"한".as_bytes()[..2]);
    t
}

fn cut_inside_osc() -> Terminal {
    let mut t = history();
    feed(&mut t, b"\x1b]0;hello wor");
    t
}

/// A pen, a scroll region, a saved cursor, and a cursor waiting to wrap.
fn pen_and_region() -> Terminal {
    let mut t = history();
    let mut bytes = b"\x1b[6;9H\x1b7\x1b[1;4;38;2;10;200;30m\x1b[3;10r\x1b[10;1H".to_vec();
    bytes.extend((0..100).map(|k| b'A' + (k % 26) as u8));
    feed(&mut t, &bytes);
    t
}

fn compressed() -> Terminal {
    let mut t = history();
    for _ in 0..100_000 {
        if t.compress_step() != CompressStep::Pending {
            break;
        }
    }
    t
}

/// Everything the wrapper can read back, named so a failure says what differs.
fn state(t: &Terminal) -> Vec<(&'static str, Vec<u8>)> {
    let total = t.scrollback_rows();
    let step = usize::from(t.rows());
    let mut windows = Vec::new();
    let mut offset = step;
    loop {
        let window = t
            .scrollback_ansi(offset.min(total) as u32)
            .expect("scrollback window");
        windows.extend_from_slice(&window.ansi);
        windows.extend_from_slice(b"\n--window--\n");
        if offset >= total {
            break;
        }
        offset += step;
    }
    vec![
        ("size", format!("{}x{}", t.cols(), t.rows()).into_bytes()),
        ("cursor", format!("{:?}", t.cursor_position()).into_bytes()),
        ("alternate_screen", vec![u8::from(t.alternate_screen())]),
        ("application_cursor", vec![u8::from(t.application_cursor())]),
        ("vt_ground", vec![u8::from(t.vt_ground())]),
        ("scrollback_rows", total.to_string().into_bytes()),
        (
            "screen_text",
            t.screen_text().expect("screen text").into_bytes(),
        ),
        ("snapshot_ansi", t.snapshot_ansi().expect("snapshot")),
        ("scrollback_windows", windows),
    ]
}

fn differing(a: &Terminal, b: &Terminal) -> Vec<&'static str> {
    state(a)
        .into_iter()
        .zip(state(b))
        .filter(|((_, left), (_, right))| left != right)
        .map(|((name, _), _)| name)
        .collect()
}

fn rebuilt(source: &Terminal) -> Terminal {
    let bytes = source.encode_state().expect("encode state");
    Terminal::decode_state(&bytes, OPTS, CONTINUATION_MAX_BYTES).expect("decode state")
}

fn follow_up() -> Vec<u8> {
    let mut bytes = "Z-wraps-here\r\nplain 한글 follow\r\n\x1b8restored-cursor\r\n"
        .as_bytes()
        .to_vec();
    bytes.extend_from_slice(&corpus(9000, 9060, 100));
    bytes
}

/// `finish` completes whatever `build` left unfinished.
fn assert_survives_handoff(build: fn() -> Terminal, finish: &[u8]) {
    let more = follow_up();

    let (original, copy) = (build(), rebuilt(&build()));
    assert_eq!(differing(&original, &copy), [""; 0], "right after");

    let (mut original, mut copy) = (build(), rebuilt(&build()));
    for t in [&mut original, &mut copy] {
        feed(t, finish);
        feed(t, &more);
    }
    assert_eq!(differing(&original, &copy), [""; 0], "after more output");

    let (mut original, mut copy) = (build(), rebuilt(&build()));
    for t in [&mut original, &mut copy] {
        t.resize(60, 20).expect("resize");
    }
    assert_eq!(
        differing(&original, &copy),
        [""; 0],
        "after a narrower resize"
    );
    for t in [&mut original, &mut copy] {
        t.resize(132, 40).expect("resize");
        feed(t, finish);
        feed(t, &more);
    }
    assert_eq!(differing(&original, &copy), [""; 0], "after a wider resize");

    let (mut original, mut copy) = (build(), rebuilt(&build()));
    for t in [&mut original, &mut copy] {
        feed(t, finish);
        feed(t, b"\x1b[?1049l");
        feed(t, &more);
    }
    assert_eq!(
        differing(&original, &copy),
        [""; 0],
        "after leaving the alternate screen"
    );

    // A copy of a copy, with output between the two handoffs.
    let (mut original, mut copy) = (build(), rebuilt(&build()));
    let (head, tail) = more.split_at(more.len() - 5);
    for t in [&mut original, &mut copy] {
        feed(t, finish);
        feed(t, head);
    }
    let mut second = rebuilt(&copy);
    for t in [&mut original, &mut second] {
        feed(t, tail);
    }
    assert_eq!(
        differing(&original, &second),
        [""; 0],
        "after a second handoff"
    );
}

#[test]
fn history_with_a_resize_survives_handoff() {
    assert_survives_handoff(history, b"");
}

#[test]
fn an_active_alternate_screen_survives_handoff() {
    assert_survives_handoff(alternate_screen, b"");
}

#[test]
fn an_unfinished_csi_survives_handoff() {
    assert!(!cut_inside_csi().vt_ground());
    assert_survives_handoff(cut_inside_csi, b"96mGREEN\x1b[0m\r\n");
}

#[test]
fn an_unfinished_codepoint_survives_handoff() {
    assert!(!cut_inside_utf8().vt_ground());
    assert_survives_handoff(cut_inside_utf8, &[0x9c, b'!', b'\r', b'\n']);
}

#[test]
fn an_unfinished_osc_survives_handoff() {
    assert!(!cut_inside_osc().vt_ground());
    assert_survives_handoff(cut_inside_osc, b"ld\x07after-osc\r\n");
}

#[test]
fn pen_region_and_saved_cursor_survive_handoff() {
    assert_survives_handoff(pen_and_region, b"");
}

#[test]
fn compressed_scrollback_survives_handoff() {
    assert_survives_handoff(compressed, b"");
}

/// The comparison above has to be able to fail. A screen render carries the
/// visible cells only, so a copy made from one loses the primary screen that
/// sits under an alternate one.
#[test]
fn a_screen_render_is_not_a_handoff() {
    let mut original = alternate_screen();
    let mut copy = terminal(original.cols(), original.rows());
    copy.write(&original.snapshot_ansi().expect("snapshot"));
    for t in [&mut original, &mut copy] {
        t.write(b"\x1b[?1049l");
    }
    let lost = differing(&original, &copy);
    assert!(lost.contains(&"scrollback_rows"), "{lost:?}");
    assert!(lost.contains(&"screen_text"), "{lost:?}");
}

/// A terminal cut inside a sequence can only be encoded if it was tracking
/// the sequence's bytes. Without tracking the caller gets an error, never a
/// state that silently drops the unfinished bytes.
#[test]
fn an_unfinished_sequence_needs_tracking_to_encode() {
    let mut t = Terminal::new(80, 24, OPTS).expect("create terminal");
    t.write(b"\x1b[38;5;1");
    assert_eq!(t.encode_state(), Err(Error::InvalidValue));
    t.write(b"96m");
    assert!(t.encode_state().is_ok(), "at ground it needs no tracking");
}

#[test]
fn damaged_state_is_refused() {
    let state = alternate_screen().encode_state().expect("encode state");
    let decode = |bytes: &[u8]| Terminal::decode_state(bytes, OPTS, CONTINUATION_MAX_BYTES);
    assert!(decode(&state).is_ok());

    for cut in [0, 5, 10, 11, 100, state.len() / 2, state.len() - 1] {
        assert!(decode(&state[..cut]).is_err(), "truncated at {cut}");
    }
    for at in [0, 8, 12, 64, 1000, state.len() / 2, state.len() - 1] {
        let mut flipped = state.clone();
        flipped[at] ^= 0x5a;
        assert!(decode(&flipped).is_err(), "byte {at} flipped");
    }
    // Bytes 8..10 are the format version.
    let mut newer = state.clone();
    newer[8..10].copy_from_slice(&2u16.to_le_bytes());
    assert!(decode(&newer).is_err(), "unknown format version");
}

/// A daemon replaced by an image with a larger scrollback limit decodes the
/// old state under the new options: no row is lost, the history then grows to
/// the new limit, and it stops there.
#[test]
fn state_decoded_under_a_larger_limit_keeps_its_rows_and_grows() {
    let source = history();
    let before = source.scrollback_rows();
    assert!(before >= OPTS.scrollback_lines, "{before}");
    let larger = Options {
        scrollback_lines: 10_000,
        ..OPTS
    };
    let bytes = source.encode_state().expect("encode state");
    let mut t =
        Terminal::decode_state(&bytes, larger, CONTINUATION_MAX_BYTES).expect("decode state");
    assert_eq!(t.scrollback_rows(), before);
    feed(&mut t, &corpus(6000, 16000, 100));
    let after = t.scrollback_rows();
    assert!(after >= larger.scrollback_lines, "{after}");
    // Far more output than the limit holds. The limit rounds up to whole
    // pages (2,400 rows here for 2,000), so allow a quarter over it; a
    // terminal that decoded with no line limit grows past 50,000 rows.
    feed(&mut t, &corpus(16000, 40000, 100));
    let saturated = t.scrollback_rows();
    assert!(
        saturated <= larger.scrollback_lines * 5 / 4,
        "{saturated} rows kept under a {} row limit",
        larger.scrollback_lines
    );
}
