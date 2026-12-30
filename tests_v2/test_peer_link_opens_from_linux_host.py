#!/usr/bin/env python3
"""A link opened in a relay pane of a Linux host opens on the viewer.

`test_peer_link_opens_on_viewer.py` covers the app side on Macs. On Linux the
daemon installs the opener as `xdg-open` instead of `open`, and `xdg-open`
itself runs `$BROWSER`, so the opener must not call itself.

Asserted in a fresh shell of the staged fixture daemon:
- `BROWSER` is the `xdg-open` opener;
- a `localhost` link opens on the viewer and reaches the host's server;
- a web link opens as it is;
- a file is left to the host: nothing opens on the viewer, and the opener ends.

SKIP without the staged remote fixture. The linux group of
scripts/e2e-relay-suite.sh runs it.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import urllib.request
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import test_remote_pane_end_vs_detach_linux as relay
from termmesh import termmesh
from test_peer_link_opens_on_viewer import SERVER, check, python_on, wait

# Debian names only 127.0.0.1 `localhost`; a server on ::1 is not reachable there.
IPV4_SERVER = SERVER.replace("AF_INET6", "AF_INET").replace("::1", "127.0.0.1")


def run(c, pane: str, port: int, marker: str) -> None:
    def links(**params) -> dict:
        return dict(c._call("debug.link_open", params) or {})

    def shell(command: str) -> tuple[str, str]:
        """The screen without its line breaks, and the exit code."""
        done = uuid.uuid4().hex[:8]
        c.send_surface(pane, f"clear; {command}; echo 'D'{done}=$?=\n")
        found = wait(
            f"`{command}` ends",
            lambda: re.search(rf"D{done}=(\d+)=", c.read_terminal_text(pane).replace("\n", "")),
        )
        return c.read_terminal_text(pane).replace("\n", ""), found[1]

    links(record=True, accept=True, gesture=False)
    try:
        text, _ = shell('echo "B=$BROWSER="')
        check("/link-bin/xdg-open=" in text.split("B=")[-1], "the pane's BROWSER is the xdg-open opener")

        opened = len(links()["opened"])
        shell(f'"$BROWSER" "http://localhost:{port}/from?linux=1"')
        wait("the localhost link", lambda: len(links()["opened"]) == opened + 1, 40)
        url = links()["opened"][-1]
        with urllib.request.urlopen(url, timeout=10) as page:
            check(page.read().decode() == f"{marker} /from?linux=1", f"the host's server answers here ({url})")

        shell('"$BROWSER" "https://example.com/linux"')
        wait("the web link", lambda: links()["opened"][-1] == "https://example.com/linux")

        before = links()
        _, code = shell('"$BROWSER" /nonexistent-term-mesh-file')
        after = links()
        check(code != "0", f"the host's own xdg-open answers for a file (exit {code})")
        check(
            (after["opened"], after["questions"]) == (before["opened"], before["questions"]),
            "a file does not reach the viewer",
        )
    finally:
        links(record=False, accept=False, gesture=None)


def main() -> int:
    raw = os.environ.get(relay.PROFILE_ENV, "").strip()
    profile = json.loads(raw)[0] if raw else {}
    target, remote_sock = profile.get("sshTarget", ""), profile.get("remoteSocket", "")
    if not target or not remote_sock:
        print("SKIP: needs the staged remote fixture (TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1)")
        return 0
    if relay._remote(target, "uname -s").stdout.strip() != "Linux":
        print("SKIP: the staged fixture host does not run Linux")
        return 0
    token = uuid.uuid4().hex[:6]
    marker = f"HOST-{token}"
    before = relay._host_roster(target, remote_sock)
    opening = False
    server = None

    def mark_open_pending() -> None:
        nonlocal opening
        opening = True

    try:
        server = python_on(target, IPV4_SERVER.replace("MARKER", repr(marker), 1))
        port = int(server.stdout.readline())
        with termmesh() as c:
            pane, _, _ = relay._open_fresh(c, target, f"LNK{token}", mark_open_pending)
            opening = False
            run(c, pane, port, marker)
    finally:
        if server is not None:
            server.stdin.close()
            try:
                server.wait(15)
            except subprocess.TimeoutExpired:
                server.kill()
        try:
            left = relay._end_new_surfaces(
                target, remote_sock, before,
                observe_s=relay.FAILED_OPEN_OBSERVATION_S if opening else 0.0,
            )
            if left:
                print(f"WARN: host surfaces made by this test are still listed: {sorted(left)}")
        except Exception as exc:
            print(f"WARN: could not end the host surfaces made by this test: {exc!r}")
    print("PASS: links in a relay pane of a Linux host open on the viewer")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
