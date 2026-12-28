//! How long the synchronous sections that read every surface take.
//!
//! The daemon's sockets and terminal output share its tokio workers with
//! these sections, so one that runs for long holds up panes that have nothing
//! to do with it. A section past its limit logs one warning; every section
//! logs a debug total per [`WINDOW`].
//!
//! Only the named sections are timed. Timing every task's poll needs tokio's
//! poll hooks or its poll time histogram, and tokio 1.49 builds both only
//! with `tokio_unstable`, which this crate does not set.

use std::collections::BTreeMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// How much time one total covers, and how often one label may warn.
const WINDOW: Duration = Duration::from_secs(10);

/// The limit for a section that holds a worker.
pub(crate) const WORKER_LIMIT: Duration = Duration::from_millis(5);
/// The limit for holding a lock that other requests wait on.
pub(crate) const LOCK_LIMIT: Duration = Duration::from_millis(1);

static SECTIONS: Mutex<BTreeMap<&'static str, Section>> = Mutex::new(BTreeMap::new());

/// Times a section from here until the guard drops. For synchronous code
/// only: time spent across an await is not time spent on the worker.
#[must_use = "the section ends when the guard drops"]
pub(crate) fn time_section(label: &'static str, warn_after: Duration) -> SectionGuard {
    SectionGuard {
        label,
        warn_after,
        began: Instant::now(),
    }
}

pub(crate) struct SectionGuard {
    label: &'static str,
    warn_after: Duration,
    began: Instant,
}

impl Drop for SectionGuard {
    fn drop(&mut self) {
        let ended = Instant::now();
        let lines = {
            let Ok(mut sections) = SECTIONS.lock() else {
                return;
            };
            sections.entry(self.label).or_default().record(
                ended - self.began,
                self.warn_after,
                ended,
            )
        };
        if let Some(line) = lines.slow {
            tracing::warn!("peer slow section: label={} {line}", self.label);
        }
        if let Some(line) = lines.total {
            tracing::debug!("peer section timing: label={} {line}", self.label);
        }
    }
}

#[derive(Default)]
struct Section {
    opened: Option<Instant>,
    count: u64,
    total: Duration,
    longest: Duration,
    over: u64,
    warned: Option<Instant>,
    suppressed: u64,
}

#[derive(Debug, Default, PartialEq)]
struct Lines {
    slow: Option<String>,
    total: Option<String>,
}

impl Section {
    fn record(&mut self, took: Duration, warn_after: Duration, now: Instant) -> Lines {
        let mut lines = Lines::default();
        let opened = *self.opened.get_or_insert(now);
        self.count += 1;
        self.total += took;
        self.longest = self.longest.max(took);
        if took >= warn_after {
            self.over += 1;
            if self.warned.is_some_and(|at| now - at < WINDOW) {
                self.suppressed += 1;
            } else {
                lines.slow = Some(format!(
                    "took_ms={:.2} warn_after_ms={} suppressed={}",
                    millis(took),
                    warn_after.as_millis(),
                    self.suppressed
                ));
                self.warned = Some(now);
                self.suppressed = 0;
            }
        }
        if now - opened >= WINDOW {
            lines.total = Some(format!(
                "window_s={} count={} total_ms={:.2} max_ms={:.2} over={}",
                (now - opened).as_secs(),
                self.count,
                millis(self.total),
                millis(self.longest),
                self.over
            ));
            self.opened = None;
            self.count = 0;
            self.total = Duration::ZERO;
            self.longest = Duration::ZERO;
            self.over = 0;
        }
        lines
    }
}

fn millis(duration: Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

#[cfg(test)]
mod tests {
    use super::*;

    const LIMIT: Duration = Duration::from_millis(5);

    #[test]
    fn a_window_logs_one_total_when_it_closes() {
        let mut section = Section::default();
        let t0 = Instant::now();
        assert_eq!(
            section.record(Duration::from_millis(1), LIMIT, t0),
            Lines::default()
        );
        let closed = section.record(Duration::from_millis(3), LIMIT, t0 + WINDOW);
        assert_eq!(
            closed,
            Lines {
                slow: None,
                total: Some("window_s=10 count=2 total_ms=4.00 max_ms=3.00 over=0".into()),
            }
        );
        assert_eq!(
            section.record(Duration::from_millis(1), LIMIT, t0 + WINDOW * 2),
            Lines::default(),
            "the next record opens a new window"
        );
    }

    #[test]
    fn a_slow_run_warns_at_once_and_then_once_a_window() {
        let mut section = Section::default();
        let t0 = Instant::now();
        let slow = Duration::from_micros(7_250);
        assert_eq!(
            section.record(slow, LIMIT, t0).slow.as_deref(),
            Some("took_ms=7.25 warn_after_ms=5 suppressed=0")
        );
        let second = section.record(slow, LIMIT, t0 + WINDOW / 2);
        assert_eq!(second, Lines::default(), "one warning a window");
        let third = section.record(LIMIT, LIMIT, t0 + WINDOW);
        assert_eq!(
            third,
            Lines {
                slow: Some("took_ms=5.00 warn_after_ms=5 suppressed=1".into()),
                total: Some("window_s=10 count=3 total_ms=19.50 max_ms=7.25 over=3".into()),
            }
        );
    }
}
