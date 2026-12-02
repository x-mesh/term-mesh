#!/usr/bin/env python3
"""Unit coverage for the frame counter in bench_review_board_load.py."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import bench_review_board_load as bench

# The shape of perf-sample.sh's run-*-main.txt: the main thread's call graph
# from /usr/bin/sample, without the summary sections after it. The indent and
# its + ! : | markers give the depth, then the sample count, then the symbol.
SAMPLE = """\
    + 900 start  (in dyld) + 6000  [0x1]
    +   500 main  (in term-mesh) + 10  [0x2]
    +   ! 100 BackgroundTasksTabView.body.getter  (in term-mesh) + 1  [0x3]
    +   ! : 60 closure in BackgroundTasksTabView.body.getter  (in term-mesh) + 2  [0x4]
    +   ! : | 25 BackgroundTaskLogTail.read(path:maxBytes:allowedRoot:)  (in term-mesh) + 3  [0x5]
    +   ! : 40 other  (in term-mesh) + 4  [0x6]
    +   ! 30 BackgroundTasksTabView.body.getter  (in term-mesh) + 1  [0x3]
    +   400 ReviewBoardPanelView.body.getter  (in term-mesh) + 5  [0x7]
    +     7 BackgroundTaskLogTail.read(path:maxBytes:allowedRoot:)  (in term-mesh) + 3  [0x5]
"""


class FrameSamplesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.totals = bench._frame_samples(SAMPLE)

    def test_nested_occurrence_of_the_same_frame_is_counted_once(self) -> None:
        # 100 holds the nested 60; the later sibling at the outer depth adds 30.
        self.assertEqual(self.totals["BackgroundTasksTabView"], 130)

    def test_frame_under_two_different_parents_adds_both(self) -> None:
        self.assertEqual(self.totals["BackgroundTaskLogTail"], 25 + 7)

    def test_frames_are_counted_independently(self) -> None:
        self.assertEqual(self.totals["ReviewBoardPanelView"], 400)

    def test_absent_frames_report_zero(self) -> None:
        self.assertEqual(self.totals["backgroundBoard"], 0)
        self.assertEqual(set(self.totals), set(bench.FRAMES))


if __name__ == "__main__":
    unittest.main()
