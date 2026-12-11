//! Safe wrapper over the libghostty-vt terminal engine.
//!
//! Every `unsafe` block that touches the C library lives in this crate. The
//! library is not thread-safe per terminal: [`Terminal`] is `Send` but not
//! `Sync`, so a caller that shares one across threads has to put it behind a
//! lock, and the compiler enforces that.

// Generated names follow the C header, and only part of the generated
// surface is called.
#[allow(
    non_camel_case_types,
    non_upper_case_globals,
    non_snake_case,
    dead_code
)]
mod ffi;

use std::ffi::c_void;
use std::fmt;
use std::ptr;

/// A failed libghostty-vt call.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    OutOfMemory,
    InvalidValue,
    OutOfSpace,
    NoValue,
    /// A result code this wrapper does not know.
    Other(i32),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::OutOfMemory => write!(f, "libghostty-vt: out of memory"),
            Error::InvalidValue => write!(f, "libghostty-vt: invalid value"),
            Error::OutOfSpace => write!(f, "libghostty-vt: out of space"),
            Error::NoValue => write!(f, "libghostty-vt: no value"),
            Error::Other(code) => write!(f, "libghostty-vt: result code {code}"),
        }
    }
}

impl std::error::Error for Error {}

fn check(code: ffi::GhosttyResult) -> Result<(), Error> {
    match code {
        ffi::GHOSTTY_SUCCESS => Ok(()),
        ffi::GHOSTTY_OUT_OF_MEMORY => Err(Error::OutOfMemory),
        ffi::GHOSTTY_INVALID_VALUE => Err(Error::InvalidValue),
        ffi::GHOSTTY_OUT_OF_SPACE => Err(Error::OutOfSpace),
        ffi::GHOSTTY_NO_VALUE => Err(Error::NoValue),
        other => Err(Error::Other(other)),
    }
}

/// Limits a terminal is created with.
#[derive(Clone, Copy, Debug)]
pub struct Options {
    /// Rows of scrollback that stay readable once that much output has
    /// scrolled off. Zero keeps no history.
    pub scrollback_lines: usize,
    /// Bytes of Kitty graphics image data the terminal may store. Zero stores
    /// none.
    pub kitty_image_storage_limit: u64,
}

/// Memory one terminal holds, both screens added together.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MemoryUsage {
    /// Physical memory of the terminal's pages. A compressed page counts its
    /// compressed size.
    pub resident_bytes: u64,
    /// Compressed data held, already included in `resident_bytes`.
    pub compressed_bytes: u64,
    pub compressed_pages: u64,
    pub pages: u64,
    /// Kitty graphics image data stored, not included in `resident_bytes`.
    pub image_bytes: u64,
    /// False where compressing scrollback cannot free memory; then
    /// [`Terminal::compress_step`] reports [`CompressStep::Unsupported`].
    pub compression_supported: bool,
}

/// Outcome of one bounded compression step.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CompressStep {
    /// More work is left; call again while the terminal stays idle.
    Pending,
    /// Nothing left to do until [`Terminal::compression_activity`] changes.
    Complete,
    /// This platform cannot compress scrollback.
    Unsupported,
}

/// One screenful of scrollback, rendered as VT bytes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScrollbackWindow {
    /// Clear + home, then the rows. Feed to a terminal as-is.
    pub ansi: Vec<u8>,
    /// Rows above the live screen this window starts at, after clamping the
    /// request to what exists.
    pub effective_offset: u32,
    /// Rows of scrollback that exist.
    pub total_rows: u32,
}

/// Extras a screen snapshot carries. The palette is left out on purpose: the
/// host engine has no theme, so emitting its palette would overwrite the
/// viewer's own colors with the library defaults.
const SNAPSHOT_EXTRAS: u32 = ffi::GHOSTTY_FORMATTER_EXTRA_MODES
    | ffi::GHOSTTY_FORMATTER_EXTRA_SCROLLING_REGION
    | ffi::GHOSTTY_FORMATTER_EXTRA_TABSTOPS
    | ffi::GHOSTTY_FORMATTER_EXTRA_KEYBOARD
    | ffi::GHOSTTY_FORMATTER_EXTRA_CURSOR
    | ffi::GHOSTTY_FORMATTER_EXTRA_STYLE
    | ffi::GHOSTTY_FORMATTER_EXTRA_HYPERLINK
    | ffi::GHOSTTY_FORMATTER_EXTRA_PROTECTION
    | ffi::GHOSTTY_FORMATTER_EXTRA_KITTY_KEYBOARD
    | ffi::GHOSTTY_FORMATTER_EXTRA_CHARSETS;

const SCROLLBACK_EXTRAS: u32 =
    ffi::GHOSTTY_FORMATTER_EXTRA_STYLE | ffi::GHOSTTY_FORMATTER_EXTRA_HYPERLINK;

/// Home, then erase to the end of the screen. The same preamble vt100's
/// formatted output leads with, so a snapshot starts the same way whichever
/// engine produced it.
const CLEAR_AND_HOME: &[u8] = b"\x1b[H\x1b[J";
const ENTER_ALT_SCREEN: &[u8] = b"\x1b[?1049h";
const LEAVE_ALT_SCREEN: &[u8] = b"\x1b[?1049l";
/// Origin mode off (DECOM), then the scroll region back to the full screen
/// (DECSTBM). While either is in force `CLEAR_AND_HOME` homes to the region's
/// first row and erases from there down, and the cells that follow land on
/// the wrong rows. The snapshot writes the source's own region and modes
/// after the cells, so this costs a viewer nothing it should keep.
const RESET_ORIGIN_AND_REGION: &[u8] = b"\x1b[?6l\x1b[r";

/// DECCKM, as the library encodes a DEC private mode: the number in the low
/// 15 bits, the ANSI flag (clear here) in the top one.
const MODE_CURSOR_KEYS: ffi::GhosttyMode = 1;

/// Upper bound on the cells one history page holds. The library drops
/// history a whole page at a time, so a line limit of N leaves between
/// N - (one page of rows) and N rows readable. Measured at 40 to 250 columns:
/// a page was 46,760 to 47,500 cells. `tests/terminal.rs` fails if a page ever
/// outgrows this.
const HISTORY_PAGE_CELLS_MAX: usize = 48_000;

/// The line limit to configure so that at least `lines` rows survive pruning
/// at this width.
fn line_limit(lines: usize, cols: u16) -> usize {
    if lines == 0 {
        return 0;
    }
    lines.saturating_add(HISTORY_PAGE_CELLS_MAX / usize::from(cols.max(1)) + 1)
}

/// A terminal: the screen, its scrollback and the VT parser feeding them.
pub struct Terminal {
    raw: ffi::GhosttyTerminal,
    scrollback_lines: usize,
}

// SAFETY: a terminal owns all of its state and holds no thread-local or
// borrowed data, so moving it to another thread is sound. It is deliberately
// not `Sync`: the library requires callers to serialize every access.
unsafe impl Send for Terminal {}

impl Terminal {
    /// Create a terminal of `cols` x `rows` cells.
    ///
    /// The library's byte limit on scrollback (10,000 bytes by default, which
    /// rounds to a single page) is lifted, so `opts.scrollback_lines` is the
    /// only limit on history. Up to one page of rows beyond it can be held.
    pub fn new(cols: u16, rows: u16, opts: Options) -> Result<Self, Error> {
        let mut raw: ffi::GhosttyTerminal = ptr::null_mut();
        // SAFETY: `raw` is a valid out-pointer and a null allocator selects
        // the library default.
        check(unsafe { ffi::ghostty_terminal_new(ptr::null(), &mut raw, cols, rows) })?;
        let terminal = Terminal {
            raw,
            scrollback_lines: opts.scrollback_lines,
        };
        // Zero bytes is the documented way to keep no history at all.
        let byte_limit = if opts.scrollback_lines == 0 {
            0
        } else {
            usize::MAX
        };
        terminal.set(ffi::GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &byte_limit)?;
        terminal.apply_line_limit(cols)?;
        terminal.set(
            ffi::GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT,
            &opts.kitty_image_storage_limit,
        )?;
        Ok(terminal)
    }

    fn set<T>(&self, option: ffi::GhosttyTerminalOption, value: &T) -> Result<(), Error> {
        // SAFETY: `value` points at a live `T`; each call site passes the
        // type the header documents for `option`.
        check(unsafe {
            ffi::ghostty_terminal_set(self.raw, option, value as *const T as *const c_void)
        })
    }

    fn get<T>(&self, data: ffi::GhosttyTerminalData, out: &mut T) -> Result<(), Error> {
        // SAFETY: `out` points at a live `T`; each call site passes the type
        // the header documents for `data`.
        check(unsafe { ffi::ghostty_terminal_get(self.raw, data, out as *mut T as *mut c_void) })
    }

    /// Current kitty keyboard flags for the active screen.
    pub fn kitty_keyboard_flags(&self) -> Result<u8, Error> {
        let mut flags = 0u8;
        self.get(ffi::GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &mut flags)?;
        Ok(flags)
    }

    /// Active cursor color, or the foreground when no cursor color is set.
    pub fn cursor_color(&self) -> Result<Option<[u8; 3]>, Error> {
        // GhosttyColorRgb is three consecutive u8 channels.
        let mut rgb = [0; 3];
        match self.get(ffi::GHOSTTY_TERMINAL_DATA_COLOR_CURSOR, &mut rgb) {
            Ok(()) => return Ok(Some(rgb)),
            Err(Error::NoValue) => {}
            Err(error) => return Err(error),
        }
        match self.get(ffi::GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND, &mut rgb) {
            Ok(()) => Ok(Some(rgb)),
            Err(Error::NoValue) => Ok(None),
            Err(error) => Err(error),
        }
    }

    /// A color in the active palette, including changes made by the PTY.
    pub fn palette_color(&self, index: u8) -> Result<[u8; 3], Error> {
        let mut colors = [[0; 3]; 256];
        self.get(ffi::GHOSTTY_TERMINAL_DATA_COLOR_PALETTE, &mut colors)?;
        Ok(colors[usize::from(index)])
    }

    /// Feed program output to the parser.
    pub fn write(&mut self, bytes: &[u8]) {
        // SAFETY: the pointer and length describe `bytes`, which outlives the
        // call; the library copies what it keeps.
        unsafe { ffi::ghostty_terminal_vt_write(self.raw, bytes.as_ptr(), bytes.len()) }
    }

    pub fn resize(&mut self, cols: u16, rows: u16) -> Result<(), Error> {
        // SAFETY: plain value arguments. Zero pixel sizes mean "unknown".
        check(unsafe { ffi::ghostty_terminal_resize(self.raw, cols, rows, 0, 0) })?;
        // A page holds more rows at a narrower width, so the limit that
        // guarantees `scrollback_lines` depends on the column count.
        self.apply_line_limit(cols)
    }

    fn apply_line_limit(&self, cols: u16) -> Result<(), Error> {
        let limit = line_limit(self.scrollback_lines, cols);
        self.set(ffi::GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &limit)
    }

    pub fn cols(&self) -> u16 {
        let mut out: u16 = 0;
        self.get(ffi::GHOSTTY_TERMINAL_DATA_COLS, &mut out)
            .map_or(0, |()| out)
    }

    pub fn rows(&self) -> u16 {
        let mut out: u16 = 0;
        self.get(ffi::GHOSTTY_TERMINAL_DATA_ROWS, &mut out)
            .map_or(0, |()| out)
    }

    /// Cursor position as zero-based (column, row) on the active screen.
    pub fn cursor_position(&self) -> (u16, u16) {
        let (mut x, mut y) = (0u16, 0u16);
        let _ = self.get(ffi::GHOSTTY_TERMINAL_DATA_CURSOR_X, &mut x);
        let _ = self.get(ffi::GHOSTTY_TERMINAL_DATA_CURSOR_Y, &mut y);
        (x, y)
    }

    pub fn alternate_screen(&self) -> bool {
        let mut screen: ffi::GhosttyTerminalScreen = ffi::GHOSTTY_TERMINAL_SCREEN_PRIMARY;
        self.get(ffi::GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &mut screen)
            .is_ok_and(|()| screen == ffi::GHOSTTY_TERMINAL_SCREEN_ALTERNATE)
    }

    /// Whether the program asked for application cursor keys (DECCKM).
    pub fn application_cursor(&self) -> bool {
        let mut config = ffi::GhosttyTerminalModeConfig {
            mode: MODE_CURSOR_KEYS,
            value: false,
        };
        self.get(ffi::GHOSTTY_TERMINAL_DATA_MODE, &mut config)
            .is_ok_and(|()| config.value)
    }

    /// Whether the parser sits between escape sequences. Out-of-band bytes
    /// can be spliced into the stream only while this is true.
    pub fn vt_ground(&self) -> bool {
        let mut ground = false;
        self.get(ffi::GHOSTTY_TERMINAL_DATA_VT_GROUND, &mut ground)
            .is_ok_and(|()| ground)
    }

    /// Rows of scrollback currently held.
    pub fn scrollback_rows(&self) -> usize {
        let mut rows: usize = 0;
        self.get(ffi::GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &mut rows)
            .map_or(0, |()| rows)
    }

    pub fn memory_usage(&self) -> MemoryUsage {
        // SAFETY: the struct is plain integers and a bool, for which all-zero
        // is a valid value.
        let mut raw: ffi::GhosttyTerminalMemoryUsage = unsafe { std::mem::zeroed() };
        raw.size = std::mem::size_of::<ffi::GhosttyTerminalMemoryUsage>();
        if self
            .get(ffi::GHOSTTY_TERMINAL_DATA_MEMORY_USAGE, &mut raw)
            .is_err()
        {
            return MemoryUsage::default();
        }
        MemoryUsage {
            resident_bytes: raw.primary_resident_bytes + raw.alternate_resident_bytes,
            compressed_bytes: raw.primary_compressed_bytes + raw.alternate_compressed_bytes,
            compressed_pages: raw.primary_compressed_pages + raw.alternate_compressed_pages,
            pages: raw.primary_pages + raw.alternate_pages,
            image_bytes: raw.primary_image_bytes + raw.alternate_image_bytes,
            compression_supported: raw.compression_supported,
        }
    }

    /// A token that changes when the terminal has new content worth
    /// compressing. Compare it with the value seen at the last
    /// [`CompressStep::Complete`].
    pub fn compression_activity(&self) -> u64 {
        let mut activity: u64 = 0;
        // SAFETY: `activity` is a valid out-pointer.
        let code = unsafe { ffi::ghostty_terminal_compression_activity(self.raw, &mut activity) };
        check(code).map_or(0, |()| activity)
    }

    /// Do one bounded piece of scrollback compression. Meant for an idle
    /// callback, never the output path.
    pub fn compress_step(&mut self) -> CompressStep {
        let mut result: ffi::GhosttyTerminalCompressionResult =
            ffi::GHOSTTY_TERMINAL_COMPRESSION_RESULT_UNSUPPORTED;
        // SAFETY: `result` is a valid out-pointer.
        let code = unsafe {
            ffi::ghostty_terminal_compress(
                self.raw,
                ffi::GHOSTTY_TERMINAL_COMPRESSION_MODE_INCREMENTAL,
                &mut result,
            )
        };
        match (check(code), result) {
            (Ok(()), ffi::GHOSTTY_TERMINAL_COMPRESSION_RESULT_PENDING) => CompressStep::Pending,
            (Ok(()), ffi::GHOSTTY_TERMINAL_COMPRESSION_RESULT_COMPLETE) => CompressStep::Complete,
            _ => CompressStep::Unsupported,
        }
    }

    /// The visible screen as VT bytes that reproduce it on any terminal:
    /// the switch to the screen that is active (alternate or primary), a
    /// reset of origin mode and the scroll region, then clear + home, the
    /// cells with their styles, the input modes, and the cursor position
    /// last. Scrollback is not included.
    pub fn snapshot_ansi(&self) -> Result<Vec<u8>, Error> {
        let rows = self.rows();
        let mut out = Vec::new();
        // Name the screen either way. A viewer is not always fresh: the host
        // may send a snapshot in place of output it dropped, and if the
        // dropped bytes held the program's exit from the alternate screen,
        // the viewer is still on it.
        out.extend_from_slice(if self.alternate_screen() {
            ENTER_ALT_SCREEN
        } else {
            LEAVE_ALT_SCREEN
        });
        // The same reasoning covers the viewer's origin mode and scroll
        // region: the bytes that undid them may be the ones that were lost.
        out.extend_from_slice(RESET_ORIGIN_AND_REGION);
        out.extend_from_slice(CLEAR_AND_HOME);
        let region = self.rows_selection(ffi::GHOSTTY_POINT_TAG_ACTIVE, 0, rows)?;
        self.format_into(
            &mut out,
            ffi::GHOSTTY_FORMATTER_FORMAT_VT,
            false,
            true,
            SNAPSHOT_EXTRAS,
            &region,
        )?;
        Ok(out)
    }

    /// The visible screen as plain text: one line per line the program wrote
    /// (a line the terminal wrapped onto several rows is joined again), with
    /// trailing spaces and trailing blank lines removed.
    pub fn screen_text(&self) -> Result<String, Error> {
        let rows = self.rows();
        let mut out = Vec::new();
        let region = self.rows_selection(ffi::GHOSTTY_POINT_TAG_ACTIVE, 0, rows)?;
        self.format_into(
            &mut out,
            ffi::GHOSTTY_FORMATTER_FORMAT_PLAIN,
            true,
            true,
            0,
            &region,
        )?;
        Ok(String::from_utf8_lossy(&out).into_owned())
    }

    /// One screenful of history that starts `offset_rows` above the live
    /// screen. An offset past the oldest row is clamped to it.
    pub fn scrollback_ansi(&self, offset_rows: u32) -> Result<ScrollbackWindow, Error> {
        let total = self.scrollback_rows();
        let effective = (offset_rows as usize).min(total);
        let mut ansi = CLEAR_AND_HOME.to_vec();
        // In SCREEN coordinates row 0 is the oldest history row and the live
        // screen starts at `total`.
        let first = (total - effective) as u32;
        let region = self.rows_selection(ffi::GHOSTTY_POINT_TAG_SCREEN, first, self.rows())?;
        self.format_into(
            &mut ansi,
            ffi::GHOSTTY_FORMATTER_FORMAT_VT,
            false,
            true,
            SCROLLBACK_EXTRAS,
            &region,
        )?;
        Ok(ScrollbackWindow {
            ansi,
            effective_offset: effective as u32,
            total_rows: total as u32,
        })
    }

    /// Keep the bytes of an escape sequence or codepoint that the last
    /// [`Terminal::write`] left unfinished, up to `max_bytes`, so that
    /// [`Terminal::encode_state`] works at any byte position. Zero turns
    /// tracking off. Turn it on before the first write: a sequence already
    /// open when tracking starts cannot be recovered.
    pub fn track_continuation(&self, max_bytes: usize) -> Result<(), Error> {
        self.set(ffi::GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES, &max_bytes)
    }

    /// The whole terminal as bytes [`Terminal::decode_state`] rebuilds it
    /// from: both screens, scrollback with its wrap state, the pen, modes,
    /// scroll region, saved cursor, and any unfinished sequence.
    ///
    /// `Err(InvalidValue)` when the parser sits inside a sequence whose bytes
    /// were not tracked (see [`Terminal::track_continuation`]): tracking was
    /// off, or the sequence outgrew its limit.
    ///
    /// The byte format is the library's own and carries no compatibility
    /// promise between library versions. A reader built from another version
    /// must be given the chance to refuse it.
    pub fn encode_state(&self) -> Result<Vec<u8>, Error> {
        let mut buf: *mut u8 = ptr::null_mut();
        let mut len: usize = 0;
        // SAFETY: both out-pointers are valid; a null allocator selects the
        // library default, the same one `ghostty_free` is given below. `&self`
        // keeps the terminal unmodified for the call, as the library requires.
        check(unsafe {
            ffi::ghostty_snapshot_encode_alloc(self.raw, ptr::null(), &mut buf, &mut len)
        })?;
        let mut out = Vec::new();
        if !buf.is_null() {
            // SAFETY: on success the library returns `len` initialized bytes
            // at `buf`, owned by the caller until `ghostty_free`.
            out.extend_from_slice(unsafe { std::slice::from_raw_parts(buf, len) });
        }
        // SAFETY: `buf`/`len` came from `encode_alloc` with the default
        // allocator.
        unsafe { ffi::ghostty_free(ptr::null(), buf, len) };
        Ok(out)
    }

    /// Rebuild a terminal from [`Terminal::encode_state`] bytes.
    ///
    /// The bytes carry neither limit in `opts`, so both are applied here as
    /// [`Terminal::new`] applies them. `continuation_max_bytes` is the
    /// tracking limit the rebuilt terminal continues with; zero leaves
    /// tracking off and refuses a state cut inside a sequence. Truncated,
    /// damaged, or unknown-version input is an error.
    pub fn decode_state(
        bytes: &[u8],
        opts: Options,
        continuation_max_bytes: usize,
    ) -> Result<Self, Error> {
        let mut decoder: ffi::GhosttySnapshotDecoder = ptr::null_mut();
        // SAFETY: `decoder` is a valid out-pointer; `bytes` outlives the
        // decoder, which is freed before this function returns.
        check(unsafe {
            ffi::ghostty_snapshot_decoder_new_buf(
                ptr::null(),
                &mut decoder,
                bytes.as_ptr(),
                bytes.len(),
            )
        })?;
        let guard = DecoderGuard(decoder);
        let retain = continuation_max_bytes > 0;
        guard.set(
            ffi::GHOSTTY_SNAPSHOT_DECODER_OPT_MAX_CONTINUATION_BYTES,
            &continuation_max_bytes,
        )?;
        guard.set(
            ffi::GHOSTTY_SNAPSHOT_DECODER_OPT_RETAIN_CONTINUATION,
            &retain,
        )?;
        guard.set(
            ffi::GHOSTTY_SNAPSHOT_DECODER_OPT_KITTY_IMAGE_STORAGE_LIMIT,
            &opts.kitty_image_storage_limit,
        )?;
        let mut raw: ffi::GhosttyTerminal = ptr::null_mut();
        // SAFETY: `raw` is a valid out-pointer; the library sets it to null
        // on every error, and on success the caller owns the terminal.
        check(unsafe { ffi::ghostty_snapshot_decoder_decode(guard.0, &mut raw) })?;
        let terminal = Terminal {
            raw,
            scrollback_lines: opts.scrollback_lines,
        };
        let byte_limit = if opts.scrollback_lines == 0 {
            0
        } else {
            usize::MAX
        };
        terminal.set(ffi::GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &byte_limit)?;
        terminal.apply_line_limit(terminal.cols())?;
        Ok(terminal)
    }

    /// A selection covering `count` full rows starting at `first_row` in the
    /// coordinate space `tag` names.
    fn rows_selection(
        &self,
        tag: ffi::GhosttyPointTag,
        first_row: u32,
        count: u16,
    ) -> Result<ffi::GhosttySelection, Error> {
        let last_col = self.cols().saturating_sub(1);
        let last_row = first_row + u32::from(count.saturating_sub(1));
        Ok(ffi::GhosttySelection {
            start: self.grid_ref(tag, 0, first_row)?,
            end: self.grid_ref(tag, last_col, last_row)?,
            rectangle: false,
        })
    }

    fn grid_ref(
        &self,
        tag: ffi::GhosttyPointTag,
        x: u16,
        y: u32,
    ) -> Result<ffi::GhosttyGridRef, Error> {
        let point = ffi::GhosttyPoint {
            tag,
            value: ffi::GhosttyPointValue {
                coordinate: ffi::GhosttyPointCoordinate { x, y },
            },
        };
        // SAFETY: a grid ref is a pointer and two integers; all-zero is valid
        // and the library overwrites it on success.
        let mut out: ffi::GhosttyGridRef = unsafe { std::mem::zeroed() };
        // SAFETY: `point` is passed by value and `out` is a valid out-pointer.
        check(unsafe { ffi::ghostty_terminal_grid_ref(self.raw, point, &mut out) })?;
        Ok(out)
    }

    fn format_into(
        &self,
        out: &mut Vec<u8>,
        format: ffi::GhosttyFormatterFormat,
        trim: bool,
        unwrap: bool,
        extras: u32,
        region: &ffi::GhosttySelection,
    ) -> Result<(), Error> {
        let mut formatter: ffi::GhosttyFormatter = ptr::null_mut();
        // SAFETY: `formatter` is a valid out-pointer; the formatter borrows
        // the terminal only for the calls below, during which `&self` keeps
        // it alive and unmodified.
        check(unsafe {
            ffi::ghostty_formatter_terminal_new(ptr::null(), &mut formatter, self.raw)
        })?;
        let guard = FormatterGuard(formatter);
        guard.set(ffi::GHOSTTY_FORMATTER_OPT_EMIT, &format)?;
        guard.set(ffi::GHOSTTY_FORMATTER_OPT_TRIM, &trim)?;
        guard.set(ffi::GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap)?;
        guard.set(ffi::GHOSTTY_FORMATTER_OPT_EXTRAS, &extras)?;
        guard.set(ffi::GHOSTTY_FORMATTER_OPT_SELECTION, region)?;

        let mut buf: *mut u8 = ptr::null_mut();
        let mut len: usize = 0;
        // SAFETY: both out-pointers are valid; a null allocator selects the
        // library default, the same one `ghostty_free` is given below.
        check(unsafe {
            ffi::ghostty_formatter_format_alloc(guard.0, ptr::null(), &mut buf, &mut len)
        })?;
        if !buf.is_null() {
            // SAFETY: on success the library returns `len` initialized bytes
            // at `buf`, owned by the caller until `ghostty_free`.
            out.extend_from_slice(unsafe { std::slice::from_raw_parts(buf, len) });
        }
        // SAFETY: `buf`/`len` came from `format_alloc` with the default
        // allocator; the header allows freeing the empty (null, 0) result.
        unsafe { ffi::ghostty_free(ptr::null(), buf, len) };
        Ok(())
    }
}

impl Drop for Terminal {
    fn drop(&mut self) {
        // SAFETY: `raw` came from `ghostty_terminal_new` and is freed once.
        unsafe { ffi::ghostty_terminal_free(self.raw) }
    }
}

struct DecoderGuard(ffi::GhosttySnapshotDecoder);

impl DecoderGuard {
    fn set<T>(&self, option: ffi::GhosttySnapshotDecoderOption, value: &T) -> Result<(), Error> {
        // SAFETY: `value` points at a live `T`; each call site passes the
        // type the header documents for `option`.
        check(unsafe {
            ffi::ghostty_snapshot_decoder_set(self.0, option, value as *const T as *const c_void)
        })
    }
}

impl Drop for DecoderGuard {
    fn drop(&mut self) {
        // SAFETY: the handle came from `ghostty_snapshot_decoder_new_buf` and
        // is freed once. Freeing it does not free a decoded terminal.
        unsafe { ffi::ghostty_snapshot_decoder_free(self.0) }
    }
}

struct FormatterGuard(ffi::GhosttyFormatter);

impl FormatterGuard {
    fn set<T>(&self, option: ffi::GhosttyFormatterOption, value: &T) -> Result<(), Error> {
        // SAFETY: `value` points at a live `T`; each call site passes the
        // type the header documents for `option`.
        check(unsafe {
            ffi::ghostty_formatter_set(self.0, option, value as *const T as *const c_void)
        })
    }
}

impl Drop for FormatterGuard {
    fn drop(&mut self) {
        // SAFETY: the handle came from `ghostty_formatter_terminal_new` and
        // is freed once.
        unsafe { ffi::ghostty_formatter_free(self.0) }
    }
}
