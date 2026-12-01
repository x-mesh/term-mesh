//! Does libghostty-vt hand a viewer the same screen vt100 did?
//!
//! Byte equality between the two engines' output is not the question: they
//! serialize differently. What a viewer ends up showing is. So each engine's
//! snapshot is applied to a viewer that already has content on it, and the
//! two viewers are compared — including styles and modes, by serializing both
//! viewers with one engine.

use ghostty_vt::{Options, Terminal};

const SCROLLBACK: usize = 2000;

fn ghostty(cols: u16, rows: u16) -> Terminal {
    Terminal::new(
        cols,
        rows,
        Options {
            scrollback_lines: SCROLLBACK,
            kitty_image_storage_limit: 0,
        },
    )
    .expect("create terminal")
}

/// A viewer that already shows something, so a snapshot that fails to clear
/// leaves evidence.
fn dirty_viewer(cols: u16, rows: u16) -> Terminal {
    let mut viewer = ghostty(cols, rows);
    for row in 0..rows {
        viewer.write(format!("\x1b[{};1H\x1b[7mSTALE-{row}\x1b[0m", row + 1).as_bytes());
    }
    viewer
}

enum Step {
    Write(&'static [u8]),
    Resize(u16, u16),
}
use Step::{Resize, Write};

struct Case {
    name: &'static str,
    cols: u16,
    rows: u16,
    steps: &'static [Step],
}

/// What a viewer shows, in the terms the daemon's callers read.
#[derive(Debug, PartialEq, Eq)]
struct Shown {
    text: String,
    cursor: (u16, u16),
    alternate_screen: bool,
    application_cursor: bool,
    /// Cells, styles and modes together.
    full_state: String,
}

fn shown(viewer: &Terminal) -> Shown {
    Shown {
        text: viewer.screen_text().unwrap(),
        cursor: viewer.cursor_position(),
        alternate_screen: viewer.alternate_screen(),
        application_cursor: viewer.application_cursor(),
        full_state: String::from_utf8_lossy(&viewer.snapshot_ansi().unwrap()).into_owned(),
    }
}

struct Engines {
    vt: vt100::Parser,
    gh: Terminal,
    cols: u16,
    rows: u16,
}

fn run(case: &Case) -> Engines {
    let mut vt = vt100::Parser::new(case.rows, case.cols, SCROLLBACK);
    let mut gh = ghostty(case.cols, case.rows);
    let (mut cols, mut rows) = (case.cols, case.rows);
    for step in case.steps {
        match step {
            Write(bytes) => {
                vt.process(bytes);
                gh.write(bytes);
            }
            Resize(c, r) => {
                vt.screen_mut().set_size(*r, *c);
                gh.resize(*c, *r).unwrap();
                (cols, rows) = (*c, *r);
            }
        }
    }
    Engines { vt, gh, cols, rows }
}

/// The snapshot the daemon builds from vt100 today (`screen_snapshot`).
fn vt100_snapshot(vt: &vt100::Parser) -> Vec<u8> {
    let screen = vt.screen();
    let mut out = Vec::new();
    if screen.alternate_screen() {
        out.extend_from_slice(b"\x1b[?1049h");
    }
    out.extend_from_slice(&screen.state_formatted());
    out
}

fn viewers(engines: &Engines) -> (Shown, Shown) {
    let mut from_vt = dirty_viewer(engines.cols, engines.rows);
    from_vt.write(&vt100_snapshot(&engines.vt));
    let mut from_gh = dirty_viewer(engines.cols, engines.rows);
    from_gh.write(&engines.gh.snapshot_ansi().unwrap());
    (shown(&from_vt), shown(&from_gh))
}

const CASES: &[Case] = &[
    Case { name: "plain lines", cols: 40, rows: 6, steps: &[Write(b"one\r\ntwo\r\nthree")] },
    Case {
        name: "sgr colors and attributes",
        cols: 60,
        rows: 6,
        steps: &[Write(
            b"\x1b[1mbold\x1b[0m \x1b[3mitalic\x1b[0m \x1b[4munder\x1b[0m \x1b[7minverse\x1b[0m\r\n\
              \x1b[31mred\x1b[0m \x1b[92mbright green\x1b[0m \x1b[38;5;208mindexed\x1b[0m \x1b[38;2;10;20;30mrgb\x1b[0m\r\n\
              \x1b[44mblue bg\x1b[0m \x1b[48;5;17mindexed bg\x1b[0m \x1b[1;4;33mcombined\x1b[0m",
        )],
    },
    Case {
        name: "wide characters",
        cols: 40,
        rows: 6,
        steps: &[Write("한글 텍스트\r\n日本語 mixed ascii\r\ne\u{301} combining".as_bytes())],
    },
    Case {
        name: "wide character at the right edge, then resize (#646)",
        cols: 10,
        rows: 4,
        steps: &[
            Write("abcdefghi한\r\n한글한글한글\r\n".as_bytes()),
            Resize(9, 4),
            Write(b"alive"),
            Resize(12, 4),
            Write(b"!"),
        ],
    },
    Case {
        name: "alternate screen entered",
        cols: 40,
        rows: 6,
        steps: &[Write(b"primary content\r\n\x1b[?1049h\x1b[2J\x1b[H\x1b[32mALT\x1b[0m screen\x1b[3;5Hmid")],
    },
    Case {
        name: "alternate screen entered and left",
        cols: 40,
        rows: 6,
        steps: &[Write(b"primary content\r\n\x1b[?1049h\x1b[2J\x1b[HALT\x1b[?1049lback")],
    },
    Case {
        name: "cursor movement and erase",
        cols: 40,
        rows: 6,
        steps: &[Write(b"0123456789\r\nabcdefghij\r\nKLMNOPQRST\x1b[2;4H\x1b[K\x1b[1;3H\x1b[1K\x1b[3;6HX\x1b[A\x1b[2DY")],
    },
    Case {
        name: "scroll region with insert and delete lines",
        cols: 40,
        rows: 8,
        steps: &[Write(b"l1\r\nl2\r\nl3\r\nl4\r\nl5\r\nl6\r\nl7\x1b[2;5r\x1b[2;1H\x1b[L\x1b[4;1H\x1b[M\x1b[5;1Hin\r\nregion\r\nscrolls")],
    },
    Case {
        name: "input modes",
        cols: 40,
        rows: 6,
        steps: &[Write(b"\x1b[?1h\x1b=\x1b[?2004hmodes on")],
    },
    Case {
        name: "mouse tracking 1000 with sgr encoding",
        cols: 40,
        rows: 6,
        steps: &[Write(b"\x1b[?1000h\x1b[?1006hmouse")],
    },
    Case {
        name: "mouse tracking 1002 and 1003",
        cols: 40,
        rows: 6,
        steps: &[Write(b"\x1b[?1002h\x1b[?1003h\x1b[?1006hmouse")],
    },
    Case {
        name: "mouse encodings 1015 and 1016",
        cols: 40,
        rows: 6,
        steps: &[Write(b"\x1b[?1000h\x1b[?1015h\x1b[?1016hmouse")],
    },
    Case {
        name: "long line that wraps",
        cols: 20,
        rows: 6,
        steps: &[Write(b"this line is much longer than twenty columns and wraps twice\r\nnext")],
    },
    Case {
        name: "line that exactly fills the width",
        cols: 10,
        rows: 4,
        steps: &[Write(b"0123456789")],
    },
    Case {
        name: "full screen with output scrolled off",
        cols: 30,
        rows: 5,
        steps: &[Write(b"r1\r\nr2\r\nr3\r\nr4\r\nr5\r\nr6\r\nr7\r\nr8")],
    },
    Case {
        name: "tabs",
        cols: 40,
        rows: 4,
        steps: &[Write(b"a\tb\tc\r\n\x1b[3g\x1b[1;10H\x1bH\r\nx\ty")],
    },
    Case {
        name: "cursor hidden",
        cols: 40,
        rows: 4,
        steps: &[Write(b"hidden cursor\x1b[?25l")],
    },
    Case {
        name: "unterminated osc, then terminated",
        cols: 40,
        rows: 4,
        steps: &[Write(b"before\r\n\x1b]0;a title that"), Write(b" arrives in two writes\x07after")],
    },
    Case {
        name: "tui redraw",
        cols: 40,
        rows: 8,
        steps: &[Write(
            b"\x1b[?1049h\x1b[?25l\x1b[2J\x1b[H\x1b[7m status bar                             \x1b[0m\
              \x1b[2;1H\x1b[1;34m> \x1b[0mitem one\x1b[3;1H  item two\x1b[4;1H  item three\
              \x1b[8;1H\x1b[2mhelp: q quit\x1b[0m\x1b[2;3H",
        )],
    },
    Case {
        name: "emoji",
        cols: 40,
        rows: 4,
        steps: &[Write("ok \u{2705} done \u{1F600} \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} family".as_bytes())],
    },
];

/// Where the two engines are known to differ, and why that is acceptable.
/// A case that is not listed here must match exactly.
enum Known {
    /// libghostty-vt carries state vt100 does not model. Everything a viewer
    /// shows is equal, and removing these sequences from the libghostty-vt
    /// viewer's state leaves the vt100 viewer's.
    ExtraState(&'static [&'static str]),
    /// The engines interpret the input differently. The libghostty-vt result
    /// is pinned here so a change in it is noticed.
    Interprets {
        text: &'static str,
        cursor: (u16, u16),
    },
}

const KNOWN: &[(&str, &str, Known)] = &[
    (
        "wide character at the right edge, then resize (#646)",
        "vt100 truncates rows on resize; libghostty-vt reflows them, as the viewer's own engine does. \
         The #646 regression was a panic, and reaching the assertions shows there is none.",
        Known::Interprets {
            text: "abcdefghi한\n한글한글한글\nalive!",
            cursor: (6, 2),
        },
    ),
    (
        "scroll region with insert and delete lines",
        "vt100's snapshot drops DECSTBM, so a viewer attaching mid-program scrolled the whole screen.",
        Known::ExtraState(&["\x1b[2;5r"]),
    ),
    (
        "mouse tracking 1002 and 1003",
        "vt100 keeps one mouse protocol; libghostty-vt keeps each DECSET flag the program set.",
        Known::ExtraState(&["\x1b[?1002h"]),
    ),
    (
        "mouse encodings 1015 and 1016",
        "vt100 does not model these encodings; the daemon replays them separately today.",
        Known::ExtraState(&["\x1b[?1015h", "\x1b[?1016h"]),
    ),
    (
        "tabs",
        "vt100 has fixed 8-column tab stops; libghostty-vt honors TBC and HTS.",
        Known::Interprets {
            text: "a       b       c\nx        y",
            cursor: (10, 1),
        },
    ),
];

/// vt100's `contents()` keeps trailing spaces a program wrote with a
/// non-default style; libghostty-vt's plain text drops all trailing spaces.
/// Nothing reads those spaces, so the comparison ignores them.
fn without_trailing_spaces(text: &str) -> String {
    text.lines()
        .map(str::trim_end)
        .collect::<Vec<_>>()
        .join("\n")
}

#[test]
fn a_viewer_sees_the_same_screen_from_either_engine() {
    for case in CASES {
        let engines = run(case);
        let (vt, gh) = viewers(&engines);
        let name = case.name;

        // What the daemon's `screen_text` callers read.
        let direct = engines.gh.screen_text().unwrap();

        match KNOWN.iter().find(|(known, _, _)| *known == name) {
            None => {
                assert_eq!(gh, vt, "{name}: viewers differ");
                assert_eq!(
                    direct,
                    without_trailing_spaces(&engines.vt.screen().contents()),
                    "{name}: plain text differs"
                );
            }
            Some((_, why, Known::ExtraState(extra))) => {
                assert_eq!(gh.text, vt.text, "{name}");
                assert_eq!(gh.cursor, vt.cursor, "{name}");
                assert_eq!(gh.alternate_screen, vt.alternate_screen, "{name}");
                assert_eq!(gh.application_cursor, vt.application_cursor, "{name}");
                let mut stripped = gh.full_state.clone();
                for sequence in *extra {
                    assert!(
                        stripped.contains(sequence),
                        "{name}: expected {sequence:?} ({why})"
                    );
                    stripped = stripped.replacen(sequence, "", 1);
                }
                assert_eq!(
                    stripped, vt.full_state,
                    "{name}: differs beyond the known extra state ({why})"
                );
            }
            Some((_, why, Known::Interprets { text, cursor })) => {
                assert_ne!(
                    gh, vt,
                    "{name}: no longer differs, remove it from KNOWN ({why})"
                );
                assert_eq!(gh.text, *text, "{name}");
                assert_eq!(gh.cursor, *cursor, "{name}");
                assert_eq!(direct, *text, "{name}");
                // The snapshot still has to reproduce the source faithfully.
                assert_eq!(gh.text, engines.gh.screen_text().unwrap(), "{name}");
                assert_eq!(gh.cursor, engines.gh.cursor_position(), "{name}");
            }
        }
    }
}

#[test]
fn every_known_difference_names_a_case() {
    for (name, _, _) in KNOWN {
        assert!(
            CASES.iter().any(|case| case.name == *name),
            "KNOWN entry {name:?} matches no case"
        );
    }
}

/// A viewer's full state with the final cursor placement removed.
fn cells_and_styles(viewer: &Terminal) -> String {
    let state = String::from_utf8_lossy(&viewer.snapshot_ansi().unwrap()).into_owned();
    let cursor = state
        .rfind("\x1b[")
        .and_then(|reset| state[..reset].rfind("\x1b["));
    let Some(cursor) = cursor else {
        panic!("snapshot does not end with a cursor placement: {state:?}");
    };
    assert!(
        state[cursor..].ends_with("H\x1b[0m"),
        "snapshot does not end with a cursor placement: {state:?}"
    );
    state[..cursor].to_string()
}

#[test]
fn scrollback_windows_show_the_same_rows() {
    let (cols, rows) = (40u16, 10u16);
    let mut vt = vt100::Parser::new(rows, cols, SCROLLBACK);
    let mut gh = ghostty(cols, rows);
    for k in 0..300 {
        let line = match k % 4 {
            0 => format!("\x1b[32m{k:04}\x1b[0m plain\r\n"),
            1 => format!("{k:04} 한글 wide\r\n"),
            2 => format!("{k:04} a line long enough to wrap past forty columns once\r\n"),
            _ => format!("{k:04}\r\n"),
        };
        vt.process(line.as_bytes());
        gh.write(line.as_bytes());
    }

    vt.screen_mut().set_scrollback(usize::MAX);
    let vt_total = vt.screen().scrollback();
    vt.screen_mut().set_scrollback(0);
    assert_eq!(gh.scrollback_rows(), vt_total);

    for offset in [1usize, 5, 10, 37, 150, vt_total, vt_total + 50] {
        vt.screen_mut().set_scrollback(offset);
        let effective = vt.screen().scrollback();
        let vt_window = vt.screen().contents_formatted();
        vt.screen_mut().set_scrollback(0);
        let gh_window = gh.scrollback_ansi(offset as u32).unwrap();
        assert_eq!(
            gh_window.effective_offset as usize, effective,
            "offset {offset}"
        );
        assert_eq!(gh_window.total_rows as usize, vt_total, "offset {offset}");

        let mut from_vt = dirty_viewer(cols, rows);
        from_vt.write(&vt_window);
        let mut from_gh = dirty_viewer(cols, rows);
        from_gh.write(&gh_window.ansi);
        assert_eq!(
            from_gh.screen_text().unwrap(),
            from_vt.screen_text().unwrap(),
            "offset {offset}"
        );
        // Cells with their styles, not just the text: a window that lost its
        // colors would still read the same. Where the cursor rests after a
        // history window is drawn is left out: vt100 parks it at the start of
        // the last row and libghostty-vt after the last character, and a
        // history window has no live cursor for either to be right about.
        assert_eq!(
            cells_and_styles(&from_gh),
            cells_and_styles(&from_vt),
            "offset {offset}: styles differ"
        );
    }
}
