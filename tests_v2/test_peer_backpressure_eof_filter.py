"""Offline checks for how the backpressure gate counts unexpectedEof; opens no socket."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmeshError
from test_peer_output_backpressure_recovery import _count_unexpected_eof, _own_peer_id

OWN = "1a2b3c4d"


def session_end(reason: str, peer_id: str, name: str = "mac-sub") -> str:
    # The shape PeerServerDiagnostics.record writes: epoch seconds, then the message,
    # and clientLabel() ends the line with peer_id.
    return f'1796890074.268 session-end reason={reason} attachments=1 peer="{name}" peer_id={peer_id}'


class FakeClient:
    def __init__(self, status):
        self.status = status

    def peer_pane_status(self):
        return self.status


class OwnPeerIdTests(unittest.TestCase):
    def test_keeps_the_first_four_bytes_in_lowercase(self) -> None:
        client = FakeClient({"local_peer_id_hex": "1A2B3C4D5E6F708192A3B4C5D6E7F801"})
        self.assertEqual(_own_peer_id(client), OWN)

    def test_rejects_a_missing_or_short_id(self) -> None:
        for status in ({}, {"local_peer_id_hex": None}, {"local_peer_id_hex": "1a2b3c"}):
            with self.subTest(status=status), self.assertRaisesRegex(termmeshError, "no usable peer id"):
                _own_peer_id(FakeClient(status))


class CountUnexpectedEofTests(unittest.TestCase):
    def test_counts_the_own_session(self) -> None:
        self.assertEqual(_count_unexpected_eof(session_end("error=unexpectedEof", OWN), OWN), 1)

    def test_skips_another_client_and_an_anonymous_one(self) -> None:
        data = "\n".join([
            session_end("error=unexpectedEof", "deadbeef"),
            session_end("error=unexpectedEof", "-"),
        ])
        self.assertEqual(_count_unexpected_eof(data, OWN), 0)

    def test_counts_a_line_without_a_session_label(self) -> None:
        self.assertEqual(_count_unexpected_eof("1796890074.268 relay read failed: unexpectedEof", OWN), 1)

    def test_ignores_a_clean_goodbye(self) -> None:
        self.assertEqual(_count_unexpected_eof(session_end("goodbye", OWN), OWN), 0)

    def test_mixed_log_counts_only_own_and_unlabeled_lines(self) -> None:
        data = "\n".join([
            session_end("error=unexpectedEof", OWN),
            session_end("error=unexpectedEof", "deadbeef", name="other app"),
            session_end("error=unexpectedEof", "-", name=""),
            "relay read failed: unexpectedEof",
            session_end("goodbye", OWN),
        ])
        self.assertEqual(_count_unexpected_eof(data, OWN), 2)


if __name__ == "__main__":
    unittest.main()
