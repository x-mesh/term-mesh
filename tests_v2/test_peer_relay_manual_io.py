#!/usr/bin/env python3
"""A relay pane carries the same input to the host with or without the relay
helper.

Run once as is (manual IO is the default: the pane's Ghostty surface runs in
manual IO mode and the app filters its input) and once with
TERMMESH_PEER_RELAY_MANUAL_IO=0 in the runner's environment (the helper
filters it). Both runs must deliver the same bytes:

  1. The pane uses the delivery the environment asks for (`pty_delivery`).
  2. Typed text reaches the host unchanged.
  3. After the host program turns the kitty keyboard protocol on, Escape
     arrives in its kitty encoding `CSI 27u`, as the host's own pane would
     send it. (`surface.send_key` sends Ctrl-C with no codepoint, which the
     kitty encoder does not encode; RelayInputFilterTests covers CSI 99;5u.)
  4. A cursor position query in the host's output is answered once, by the
     host's own pane: the relay pane's answer is dropped before the host.
  5. A split made from the relay pane runs its own shell: it does not
     inherit the pane's IO mode.
  6. Closing the pane releases its session and host lease.

Loopback like test_peer_remote_pane.py: the DEBUG open attaches one of this
app's own panes through its in-app peer server.
"""
import base64
import os
import re
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

READER = r'''
import os, sys, tty
tty.setraw(0)
def say(s):
    os.write(1, (s + "\r\n").encode())
say("HXREADY")
while True:
    data = os.read(0, 1024)
    if not data:
        break
    say("HX:" + data.hex())
    if data == b"K":
        os.write(1, b"\x1b[>1u")
        say("HXKITTY")
    elif data == b"P":
        os.write(1, b"\x1b[6n")
        say("HXQUERY")
    elif data == b"Q":
        os.write(1, b"\x1b[<u")
        break
'''


def _wait(predicate, timeout_s: float = 15.0, interval_s: float = 0.2) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if predicate():
            return True
        time.sleep(interval_s)
    return False


def _text(c, surface_id: str) -> str:
    # A surface can still be mounting; the socket says so with a retryable
    # error, which here only means "no text yet".
    try:
        return c.read_terminal_text(surface_id)
    except termmeshError:
        return ""


def _hex_lines(text: str) -> list:
    return re.findall(r"HX:([0-9a-f]+)", text)


def main() -> int:
    expected_delivery = (
        "relaySocket" if os.environ.get("TERMMESH_PEER_RELAY_MANUAL_IO") == "0" else "manualSurface"
    )
    with termmesh() as c:
        sid = c.new_surface(panel_type="terminal")
        c.focus_surface(sid)
        if not _wait(lambda: _text(c, sid).strip() != "", timeout_s=10):
            raise termmeshError(f"surface {sid} shell prompt never rendered")

        status = c.peer_pane_status()
        if status.get("pane_sessions"):
            raise termmeshError(f"expected no pane sessions at baseline, got {status!r}")

        def _open_result():
            try:
                result = c.peer_pane_status().get("last_open_result")
            except termmeshError:
                return None
            return result if isinstance(result, dict) else None

        # The in-app peer server can still be starting right after launch and
        # report no_host_socket; retry that one error within the budget.
        open_deadline = time.time() + 60
        result = None
        while True:
            kicked = c.peer_open_remote_pane()
            if not kicked.get("started"):
                raise termmeshError(f"open_remote_pane did not start: {kicked!r}")
            if not _wait(lambda: _open_result() is not None,
                         timeout_s=max(0.0, open_deadline - time.time())):
                raise termmeshError(f"open_remote_pane never reported a result (last={result!r})")
            result = _open_result()
            if result.get("ok") or result.get("error") != "no_host_socket" or time.time() > open_deadline:
                break
            time.sleep(1)
        if not result.get("ok"):
            raise termmeshError(f"open_remote_pane failed: {result!r}")
        panel_id = result["panel_id"]

        # --- 1. delivery
        sessions = c.peer_pane_status().get("pane_sessions") or []
        if len(sessions) != 1:
            raise termmeshError(f"expected exactly 1 pane session, got {sessions!r}")
        delivery = sessions[0].get("pty_delivery")
        if delivery != expected_delivery:
            raise termmeshError(
                f"pane uses {delivery!r}, expected {expected_delivery!r} "
                f"(TERMMESH_PEER_RELAY_MANUAL_IO={os.environ.get('TERMMESH_PEER_RELAY_MANUAL_IO')!r})"
            )
        if not _wait(lambda: _text(c, panel_id).strip() != "", timeout_s=20):
            raise termmeshError("remote pane never rendered any bytes")

        # The host side is the attached local pane: run a raw reader there that
        # prints every read as hex.
        source_id = str(uuid.UUID(bytes=base64.b64decode(sessions[0]["surface_id"])))
        with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False) as f:
            f.write(READER)
            reader_path = f.name
        try:
            c.send_surface(source_id, f"python3 -u {reader_path}\r")
            if not _wait(lambda: "HXREADY" in _text(c, panel_id), timeout_s=15):
                raise termmeshError(
                    f"hex reader did not start: {_text(c, panel_id)[-400:]!r}"
                )

            def _host_reads():
                return _hex_lines(_text(c, source_id))

            def _expect_read(hex_value: str, what: str):
                if not _wait(lambda: hex_value in _host_reads(), timeout_s=10):
                    raise termmeshError(
                        f"{what}: host never read {hex_value!r}; reads={_host_reads()!r}"
                    )

            # --- 2. typed text
            c.send_surface(panel_id, "abc")
            _expect_read(b"abc".hex(), "typed text")

            # --- 3. kitty keyboard encodings become the bytes a shell expects
            c.send_surface(panel_id, "K")
            if not _wait(lambda: "HXKITTY" in _text(c, panel_id), timeout_s=10):
                raise termmeshError("kitty keyboard mode was not mirrored to the relay pane")
            time.sleep(0.3)
            c.send_key_surface(panel_id, "escape")
            _expect_read(b"\x1b[27u".hex(), "Escape under the kitty protocol")

            # --- 4. a query is answered once, by the host's own pane
            c.send_surface(panel_id, "P")
            if not _wait(lambda: "HXQUERY" in _text(c, source_id), timeout_s=10):
                raise termmeshError("query trigger never ran")

            def _cpr_reads():
                return [h for h in _host_reads() if re.fullmatch(r"1b5b[0-9a-f]*3b[0-9a-f]*52", h)]

            if not _wait(lambda: len(_cpr_reads()) >= 1, timeout_s=10):
                raise termmeshError(f"host pane never answered the query; reads={_host_reads()!r}")
            time.sleep(1.0)
            if len(_cpr_reads()) != 1:
                raise termmeshError(
                    f"expected one cursor position report (the host pane's), got "
                    f"{_cpr_reads()!r}: the relay pane's answer reached the host"
                )
            c.send_surface(panel_id, "Q")
        finally:
            try:
                os.unlink(reader_path)
            except OSError:
                pass

        # --- 5. a split from the relay pane starts its own shell
        c.focus_surface(panel_id)
        split_id = c.new_split("down")
        if not _wait(lambda: _text(c, split_id).strip() != "", timeout_s=20):
            raise termmeshError("a split made from the relay pane never showed a shell")
        marker = f"split-{uuid.uuid4().hex[:8]}"
        c.send_surface(split_id, f"echo {marker}-ok\r")
        if not _wait(lambda: f"{marker}-ok" in _text(c, split_id).replace(f"echo {marker}-ok", ""),
                     timeout_s=10):
            raise termmeshError(f"the split's shell did not run a command: {_text(c, split_id)[-300:]!r}")
        if f"{marker}-ok" in _text(c, source_id):
            raise termmeshError("the split's input reached the relay pane's host shell")
        c.close_surface(split_id)

        # --- 6. close releases the session and the lease
        c.close_surface(panel_id)

        def _cleaned_up():
            try:
                s = c.peer_pane_status()
            except termmeshError:
                return False
            return not (s.get("pane_sessions") or []) and s.get("lease_count", 1) == 0

        if not _wait(_cleaned_up, timeout_s=15):
            raise termmeshError(f"pane close did not release session/lease: {c.peer_pane_status()!r}")

        print(f"PASS: {expected_delivery} relay pane filters and translates input like the helper")
        return 0


if __name__ == "__main__":
    sys.exit(main())
