#!/usr/bin/env python3
"""Peer-relay host input: a viewer's DCS/APC reply must not become typed text.

Regression for "Claude Code always starts with `\\` in its input box". Claude
Code queries kitty graphics support at startup (`ESC _G...;AAAA ESC \\`). A
peer viewer's terminal answers it with `ESC _Gi=31;OK ESC \\`, and that answer
comes back to the host as peer Input. The host re-encode parser
(Sources/GhosttyPaneSurfaceProvider.swift `sendPeerInputBytes` ->
`peerEscapeSequenceLength`) only knew CSI/OSC/SS3, so it replayed the APC as an
Escape key, the text `_Gi=31;OK`, a second Escape key, and `\\`. Claude clears
its input on Escape, which leaves the lone `\\`.

This drives the host path through the DEBUG `debug.peer.inject_input` socket
command and asserts on disk, like test_peer_input_esc_freeze_regression.py:
`cat > <file>` writes the host's stdin to a file, so the file holds exactly
what the peer path typed. A reply that leaks shows up as `_Gi=31;OK` or a
backslash in the file.
"""
import glob
import os
import secrets
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def _wait(predicate, timeout_s: float = 10.0, interval_s: float = 0.1) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if predicate():
            return True
        time.sleep(interval_s)
    return False


def _tail(text: str, n: int = 12) -> str:
    return "\n".join(text.splitlines()[-n:])


def main() -> int:
    token = secrets.token_hex(4)
    testfile = f"/tmp/tm_peer_strseq_{os.getpid()}_{token}.txt"
    done = f"DONE_{token}"

    def file_text():
        try:
            with open(testfile, "rb") as f:
                return f.read().decode("latin-1")
        except FileNotFoundError:
            return None

    try:
        with termmesh() as c:
            sid = c.new_surface(panel_type="terminal")
            c.focus_surface(sid)

            if not _wait(lambda: c.read_terminal_text(sid).strip() != "", timeout_s=10):
                raise termmeshError(f"surface {sid} shell prompt never rendered")
            ready = f"TMREADY_{token}"
            c.inject_peer_input(sid, f"echo {ready}\r".encode())
            if not _wait(lambda: ready in c.read_terminal_text(sid), timeout_s=8):
                raise termmeshError(
                    f"peer-injected 'echo {ready}' never echoed — plain printable "
                    f"delivery broken. screen:\n{_tail(c.read_terminal_text(sid))}"
                )

            c.inject_peer_input(sid, f"cat > {testfile}\r".encode())
            if not _wait(lambda: os.path.exists(testfile), timeout_s=8):
                raise termmeshError(
                    f"`cat > {testfile}` redirect did not create the file. "
                    f"screen:\n{_tail(c.read_terminal_text(sid))}"
                )

            # The kitty graphics reply Claude Code triggers, in one frame.
            c.inject_peer_input(sid, b"\x1b_Gi=31;OK\x1b\\APC1\r")
            # An XTVERSION reply (DCS), in one frame.
            c.inject_peer_input(sid, b"\x1bP>|ghostty 1.4.1\x1b\\DCS1\r")
            # The APC reply cut inside its ST across two frames.
            c.inject_peer_input(sid, b"X\x1b_Gi=31;OK\x1b")
            c.inject_peer_input(sid, b"\\SPLIT1\r")
            c.inject_peer_input(sid, f"{done}\r".encode())
            c.inject_peer_input(sid, b"\x04")

            if not _wait(lambda: done in (file_text() or ""), timeout_s=10):
                raise termmeshError(
                    f"{testfile} never received {done!r}. file={file_text()!r} "
                    f"screen:\n{_tail(c.read_terminal_text(sid))}"
                )

            expected = f"APC1\nDCS1\nXSPLIT1\n{done}\n"
            got = file_text()
            if got != expected:
                raise termmeshError(
                    f"peer-injected DCS/APC replies leaked into the host as typed "
                    f"text: expected {expected!r}, got {got!r}"
                )

            try:
                c.close_surface(sid)
            except termmeshError:
                pass

        print("PASS: peer-injected DCS/APC replies are dropped, surrounding text is kept")
        return 0
    finally:
        try:
            os.remove(testfile)
        except FileNotFoundError:
            pass
        for stale in glob.glob("/tmp/tm_peer_strseq_*.txt"):
            try:
                if time.time() - os.path.getmtime(stale) > 300:
                    os.remove(stale)
            except OSError:
                pass


if __name__ == "__main__":
    raise SystemExit(main())
