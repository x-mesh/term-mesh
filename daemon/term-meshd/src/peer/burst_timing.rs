//! Where the time of one burst of output goes, for one debug line when the
//! burst ends.
//!
//! The PTY reader, each attach relay and each connection writer keep one of
//! these. A burst starts with its first event and ends once nothing happened
//! for [`BURST_IDLE`]. The line names each stage's total and its longest
//! single step, so a slow relay can be told apart: a reader that waits on the
//! PTY, a relay that waits on its writer, or a writer that waits on the
//! socket.

use std::fmt::Write as _;
use std::time::{Duration, Instant};

/// How long output must stop before a burst counts as ended.
pub(crate) const BURST_IDLE: Duration = Duration::from_millis(200);

pub(crate) struct BurstTiming<const N: usize> {
    stages: [&'static str; N],
    spent: [Duration; N],
    longest: [Duration; N],
    waited: [Duration; N],
    longest_wait: [Duration; N],
    started: Option<Instant>,
    last: Option<Instant>,
    events: u64,
    bytes: u64,
    dropped: u64,
}

impl<const N: usize> BurstTiming<N> {
    pub(crate) fn new(stages: [&'static str; N]) -> Self {
        Self {
            stages,
            spent: [Duration::ZERO; N],
            longest: [Duration::ZERO; N],
            waited: [Duration::ZERO; N],
            longest_wait: [Duration::ZERO; N],
            started: None,
            last: None,
            events: 0,
            bytes: 0,
            dropped: 0,
        }
    }

    /// Time one step of `stage` took.
    pub(crate) fn add(&mut self, stage: usize, took: Duration) {
        self.spent[stage] += took;
        self.longest[stage] = self.longest[stage].max(took);
    }

    /// Time spent waiting for the next event. It counts once that event
    /// comes: a wait before the first event or after the last one is idle
    /// time around the burst, not part of it.
    pub(crate) fn add_wait(&mut self, stage: usize, took: Duration) {
        if self.started.is_some() {
            self.waited[stage] += took;
            self.longest_wait[stage] = self.longest_wait[stage].max(took);
        }
    }

    /// One event of the burst, carrying `bytes`, handled from `began` to
    /// `ended`. Every [`add`](Self::add) for it must fall inside that window:
    /// a burst spans from its first event's `began`, so the stage totals
    /// never exceed the span.
    pub(crate) fn event(&mut self, bytes: usize, began: Instant, ended: Instant) {
        for stage in 0..N {
            let waited = std::mem::take(&mut self.waited[stage]);
            let longest = std::mem::take(&mut self.longest_wait[stage]);
            self.spent[stage] += waited;
            self.longest[stage] = self.longest[stage].max(longest);
        }
        self.started.get_or_insert(began);
        self.last = Some(ended);
        self.events += 1;
        self.bytes += bytes as u64;
    }

    /// A step of `stage` that is not an event, such as sending a batch the
    /// events left behind. It belongs to the running burst and extends it;
    /// with no burst running it is idle time and is not counted.
    pub(crate) fn add_between(&mut self, stage: usize, began: Instant, ended: Instant) {
        if self.started.is_none() {
            return;
        }
        self.add(stage, ended - began);
        self.last = self.last.max(Some(ended));
    }

    /// Chunks the burst lost, as a lagging broadcast receiver reports them.
    pub(crate) fn dropped(&mut self, count: u64) {
        self.dropped += count;
    }

    /// When the burst ends if nothing more happens, or `None` with no burst.
    pub(crate) fn ends_at(&self) -> Option<Instant> {
        self.last.map(|last| last + BURST_IDLE)
    }

    /// The line for a burst that has ended by `now`, which starts the next
    /// one. `None` while the burst runs or when there was none.
    pub(crate) fn take_ended(&mut self, now: Instant) -> Option<String> {
        if self.ends_at()? > now {
            return None;
        }
        let line = self.summary();
        *self = Self::new(self.stages);
        Some(line)
    }

    fn summary(&self) -> String {
        let span = match (self.started, self.last) {
            (Some(started), Some(last)) => last - started,
            _ => Duration::ZERO,
        };
        let mut line = format!(
            "events={} bytes={} span_us={}",
            self.events,
            self.bytes,
            span.as_micros()
        );
        for (index, stage) in self.stages.iter().enumerate() {
            let _ = write!(
                line,
                " {stage}_us={} {stage}_max_us={}",
                self.spent[index].as_micros(),
                self.longest[index].as_micros()
            );
        }
        if self.dropped > 0 {
            let _ = write!(line, " dropped={}", self.dropped);
        }
        line
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_burst_sums_each_stage_and_ends_after_the_idle_time() {
        let mut timing = BurstTiming::new(["wait", "write"]);
        let t0 = Instant::now();
        assert_eq!(timing.take_ended(t0 + BURST_IDLE * 10), None, "no burst");

        timing.add_wait(0, Duration::from_secs(5));
        timing.add(1, Duration::from_micros(100));
        timing.event(10, t0, t0 + Duration::from_micros(100));
        timing.add_wait(0, Duration::from_micros(200));
        timing.add_wait(0, Duration::from_micros(100));
        timing.add(1, Duration::from_micros(700));
        timing.event(
            5,
            t0 + Duration::from_micros(3300),
            t0 + Duration::from_millis(4),
        );
        timing.dropped(2);
        timing.add_wait(0, Duration::from_millis(150));

        let last = t0 + Duration::from_millis(4);
        assert_eq!(timing.ends_at(), Some(last + BURST_IDLE));
        assert_eq!(
            timing.take_ended(last + BURST_IDLE / 2),
            None,
            "still running"
        );
        assert_eq!(
            timing.take_ended(last + BURST_IDLE).as_deref(),
            Some(
                "events=2 bytes=15 span_us=4000 wait_us=300 wait_max_us=200 \
                 write_us=800 write_max_us=700 dropped=2"
            )
        );
        assert_eq!(timing.ends_at(), None, "the next burst starts empty");
    }

    /// Sum of every `<stage>_us` field and `span_us`, from a summary line.
    fn stage_sum_and_span(line: &str) -> (u128, u128) {
        let mut sum = 0;
        let mut span = 0;
        for field in line.split(' ') {
            let (key, value) = field.split_once('=').expect("key=value");
            let value: u128 = value.parse().expect("number");
            if key == "span_us" {
                span = value;
            } else if key.ends_with("_us") && !key.ends_with("_max_us") {
                sum += value;
            }
        }
        (sum, span)
    }

    #[test]
    fn a_single_event_burst_spans_the_time_its_event_took() {
        let mut timing = BurstTiming::new(["read", "send"]);
        let t0 = Instant::now();
        timing.add(0, Duration::from_micros(300));
        timing.add(1, Duration::from_micros(200));
        timing.event(1, t0, t0 + Duration::from_micros(500));

        let line = timing.take_ended(t0 + BURST_IDLE * 2).expect("burst");
        assert_eq!(stage_sum_and_span(&line), (500, 500), "{line}");
    }

    #[test]
    fn stage_totals_never_exceed_the_span() {
        let mut timing = BurstTiming::new(["wait", "read", "flush"]);
        let t0 = Instant::now();
        let at = |us: u64| t0 + Duration::from_micros(us);

        // A flush before any burst is idle time.
        timing.add_between(2, at(0), at(50));
        timing.add_wait(0, Duration::from_millis(3));
        timing.add(1, Duration::from_micros(100));
        timing.event(10, at(1_000), at(1_100));
        timing.add_wait(0, Duration::from_micros(400));
        timing.add(1, Duration::from_micros(100));
        timing.event(10, at(1_500), at(1_600));
        // A flush after the last event still belongs to the burst.
        timing.add_wait(0, Duration::from_micros(300));
        timing.add_between(2, at(1_900), at(2_000));
        timing.add_wait(0, Duration::from_millis(100));

        let line = timing.take_ended(at(2_000) + BURST_IDLE).expect("burst");
        let (sum, span) = stage_sum_and_span(&line);
        assert_eq!(span, 1_000, "{line}");
        assert!(sum <= span, "stage totals {sum} exceed span {span}: {line}");
        assert_eq!(sum, 700, "{line}");
    }
}
