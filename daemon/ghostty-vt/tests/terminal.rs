use ghostty_vt::{CompressStep, Options, Terminal};

fn terminal(cols: u16, rows: u16, scrollback_lines: usize) -> Terminal {
    Terminal::new(
        cols,
        rows,
        Options {
            scrollback_lines,
            kitty_image_storage_limit: 0,
        },
    )
    .expect("create terminal")
}

fn log_line(k: usize) -> String {
    format!(
        "\x1b[32m{k:08}\x1b[0m compiling crate-{} (src/module_{}/handler.rs) warning\r\n",
        k % 977,
        k % 131
    )
}

#[test]
fn ground_follows_sequence_boundaries() {
    let mut t = terminal(80, 24, 0);
    t.write(b"plain text\r\n");
    assert!(t.vt_ground());
    t.write(b"\x1b[3");
    assert!(!t.vt_ground(), "inside a CSI sequence");
    t.write(b"1m");
    assert!(t.vt_ground());
    t.write(b"\x1b]0;title");
    assert!(!t.vt_ground(), "inside an OSC string");
    t.write(b"\x07");
    assert!(t.vt_ground());
}

#[test]
fn snapshot_reproduces_the_screen_on_a_dirty_terminal() {
    let mut source = terminal(40, 6, 100);
    source.write(b"hello \x1b[1;31mred\x1b[0m\r\nsecond\r\n\x1b[?1h\x1b[?2004hXY");
    let snapshot = source.snapshot_ansi().expect("snapshot");
    assert!(snapshot.starts_with(b"\x1b[?1049l\x1b[?6l\x1b[r\x1b[H\x1b[J"));

    let mut viewer = terminal(40, 6, 100);
    viewer.write(b"stale 1\r\nstale 2\r\nstale 3\r\nstale 4\r\nstale 5");
    viewer.write(&snapshot);

    assert_eq!(viewer.screen_text().unwrap(), source.screen_text().unwrap());
    assert_eq!(viewer.screen_text().unwrap(), "hello red\nsecond\nXY");
    assert_eq!(viewer.cursor_position(), source.cursor_position());
    assert!(viewer.application_cursor());
    assert!(
        viewer.vt_ground(),
        "a snapshot must not end inside a sequence"
    );
}

#[test]
fn snapshot_leaves_scrollback_out() {
    let mut source = terminal(40, 4, 100);
    for k in 0..20 {
        source.write(format!("row {k}\r\n").as_bytes());
    }
    let mut viewer = terminal(40, 4, 100);
    viewer.write(&source.snapshot_ansi().unwrap());
    assert_eq!(viewer.scrollback_rows(), 0);
    assert_eq!(viewer.screen_text().unwrap(), source.screen_text().unwrap());
}

#[test]
fn snapshot_of_the_alternate_screen_leads_with_the_switch() {
    let mut source = terminal(40, 6, 100);
    source.write(b"primary\r\n\x1b[?1049h\x1b[2J\x1b[HALT");
    assert!(source.alternate_screen());
    let snapshot = source.snapshot_ansi().unwrap();
    assert!(snapshot.starts_with(b"\x1b[?1049h"));

    let mut viewer = terminal(40, 6, 100);
    viewer.write(b"viewer primary");
    viewer.write(&snapshot);
    assert!(viewer.alternate_screen());
    assert_eq!(viewer.screen_text().unwrap(), "ALT");
    viewer.write(b"\x1b[?1049l");
    assert_eq!(viewer.screen_text().unwrap(), "viewer primary");
}

#[test]
fn snapshot_of_the_primary_screen_brings_a_viewer_back_from_the_alternate_one() {
    let mut source = terminal(40, 6, 100);
    source.write(b"primary now");

    // A viewer that never saw the program leave the alternate screen.
    let mut viewer = terminal(40, 6, 100);
    viewer.write(b"old primary\x1b[?1049h\x1b[2J\x1b[Hstale tui");
    assert!(viewer.alternate_screen());
    viewer.write(&source.snapshot_ansi().unwrap());

    assert!(!viewer.alternate_screen());
    assert_eq!(viewer.screen_text().unwrap(), "primary now");
    assert_eq!(viewer.cursor_position(), source.cursor_position());
}

#[test]
fn snapshot_clears_the_whole_screen_of_a_viewer_left_in_origin_mode() {
    let mut source = terminal(40, 6, 100);
    source.write(b"top\r\nsecond");

    // A viewer that never saw the program undo its scroll region and origin
    // mode: there, CSI H homes to the region's first row, not the screen's.
    let mut viewer = terminal(40, 6, 100);
    viewer.write(b"stale 1\r\nstale 2\r\nstale 3\r\nstale 4\r\nstale 5");
    viewer.write(b"\x1b[2;5r\x1b[?6h");
    viewer.write(&source.snapshot_ansi().unwrap());

    assert_eq!(viewer.screen_text().unwrap(), "top\nsecond");
    assert_eq!(viewer.cursor_position(), source.cursor_position());
    // The region and the mode are gone too, not only painted over: output
    // that follows scrolls the whole screen and addresses absolute rows.
    viewer.write(b"\x1b[6;1Hlast row");
    assert_eq!(viewer.cursor_position().1, 5);
    assert_eq!(viewer.snapshot_ansi().unwrap(), {
        source.write(b"\x1b[6;1Hlast row");
        source.snapshot_ansi().unwrap()
    });
}

/// One 1x1 RGB pixel through the Kitty graphics protocol, transmit and
/// display.
const KITTY_PIXEL: &[u8] = b"\x1b_Ga=T,f=24,s=1,v=1;/wAA\x1b\\";

#[test]
fn a_zero_image_limit_stores_no_kitty_graphics() {
    let mut t = terminal(40, 6, 100);
    t.write(b"before ");
    t.write(KITTY_PIXEL);
    t.write(b"after");
    assert!(t.vt_ground());
    assert_eq!(t.memory_usage().image_bytes, 0);
    assert!(t.screen_text().unwrap().starts_with("before"));
    assert!(t.screen_text().unwrap().contains("after"));

    // The same bytes are stored once the limit allows it, so the zero above
    // comes from the limit and not from an image the parser never accepted.
    let mut storing = Terminal::new(
        40,
        6,
        Options {
            scrollback_lines: 100,
            kitty_image_storage_limit: 1024 * 1024,
        },
    )
    .unwrap();
    storing.write(KITTY_PIXEL);
    assert!(storing.memory_usage().image_bytes > 0);
}

#[test]
fn scrollback_keeps_at_least_the_requested_rows() {
    for cols in [40u16, 80, 120, 250] {
        for lines in [500usize, 2000] {
            let mut t = terminal(cols, 40, lines);
            let mut fewest = usize::MAX;
            for k in 0..lines * 4 {
                t.write(log_line(k).as_bytes());
                if k > lines * 2 {
                    fewest = fewest.min(t.scrollback_rows());
                }
            }
            assert!(
                fewest >= lines,
                "{cols} columns, {lines} lines requested, only {fewest} kept"
            );
        }
    }
}

#[test]
fn scrollback_survives_a_resize_to_a_narrower_width() {
    let mut t = terminal(250, 40, 2000);
    t.resize(40, 40).unwrap();
    let mut fewest = usize::MAX;
    for k in 0..8000 {
        t.write(format!("{k:08} short\r\n").as_bytes());
        if k > 4000 {
            fewest = fewest.min(t.scrollback_rows());
        }
    }
    assert!(fewest >= 2000, "only {fewest} rows kept after the resize");
}

#[test]
fn zero_scrollback_keeps_no_history() {
    let mut t = terminal(80, 24, 0);
    for k in 0..5000 {
        t.write(log_line(k).as_bytes());
    }
    assert_eq!(t.scrollback_rows(), 0);
}

#[test]
fn scrollback_window_starts_at_the_requested_offset_and_clamps() {
    let mut t = terminal(40, 5, 100);
    for k in 0..30 {
        t.write(format!("row {k}\r\n").as_bytes());
    }
    let total = t.scrollback_rows() as u32;
    assert_eq!(total, 26);

    let window = t.scrollback_ansi(3).unwrap();
    assert_eq!((window.effective_offset, window.total_rows), (3, total));
    let mut viewer = terminal(40, 5, 0);
    viewer.write(b"stale");
    viewer.write(&window.ansi);
    assert_eq!(
        viewer.screen_text().unwrap(),
        "row 23\nrow 24\nrow 25\nrow 26\nrow 27"
    );

    let oldest = t.scrollback_ansi(u32::MAX).unwrap();
    assert_eq!(oldest.effective_offset, total);
    let mut viewer = terminal(40, 5, 0);
    viewer.write(&oldest.ansi);
    assert_eq!(
        viewer.screen_text().unwrap(),
        "row 0\nrow 1\nrow 2\nrow 3\nrow 4"
    );
}

#[test]
fn compression_shrinks_resident_memory_and_keeps_the_content() {
    let mut t = terminal(120, 40, 2000);
    for k in 0..20_000 {
        t.write(log_line(k).as_bytes());
    }
    let before = t.memory_usage();
    let window_before = t.scrollback_ansi(1500).unwrap();
    if !before.compression_supported {
        assert_eq!(t.compress_step(), CompressStep::Unsupported);
        return;
    }
    let activity = t.compression_activity();
    let mut steps = 0;
    loop {
        match t.compress_step() {
            CompressStep::Pending => steps += 1,
            CompressStep::Complete => break,
            CompressStep::Unsupported => panic!("compression reported as supported"),
        }
        assert!(steps < 100_000, "compression never completed");
    }
    let after = t.memory_usage();
    assert!(after.compressed_bytes > 0);
    assert!(
        after.resident_bytes < before.resident_bytes / 2,
        "resident {} -> {}",
        before.resident_bytes,
        after.resident_bytes
    );
    assert_eq!(
        t.compression_activity(),
        activity,
        "compressing is not new content"
    );
    assert_eq!(t.scrollback_ansi(1500).unwrap(), window_before);

    t.write(b"more output\r\n");
    assert_ne!(t.compression_activity(), activity);
}

/// Memory the process holds right now. Not the peak: another test running
/// first would already have raised a peak and hidden growth here.
#[cfg(target_os = "macos")]
fn resident_bytes() -> u64 {
    let mut info: libc::rusage_info_v2 = unsafe { std::mem::zeroed() };
    unsafe {
        libc::proc_pid_rusage(
            libc::getpid(),
            libc::RUSAGE_INFO_V2,
            &mut info as *mut _ as *mut libc::rusage_info_t,
        );
    }
    info.ri_phys_footprint
}

#[cfg(target_os = "linux")]
fn resident_bytes() -> u64 {
    let statm = std::fs::read_to_string("/proc/self/statm").expect("read statm");
    let pages: u64 = statm.split_whitespace().nth(1).unwrap().parse().unwrap();
    pages * unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as u64
}

#[test]
fn an_unterminated_string_sequence_does_not_grow_without_bound() {
    const FLOOD: usize = 64 * 1024 * 1024;
    let chunk = vec![b'a'; 64 * 1024];
    for opener in [&b"\x1b]0;"[..], &b"\x1b_G"[..], &b"\x1bP"[..]] {
        let mut t = terminal(80, 24, 100);
        t.write(b"before\r\n");
        let baseline = resident_bytes();
        t.write(opener);
        for _ in 0..FLOOD / chunk.len() {
            t.write(&chunk);
        }
        let grown = resident_bytes().saturating_sub(baseline);
        assert!(
            grown < 16 * 1024 * 1024,
            "{:?}: {} MiB of sequence body grew the process by {} MiB",
            String::from_utf8_lossy(opener),
            FLOOD >> 20,
            grown >> 20
        );
        t.write(b"\x1b\\after\r\n");
        assert!(t.vt_ground());
        assert_eq!(t.screen_text().unwrap(), "before\nafter");
    }
}
