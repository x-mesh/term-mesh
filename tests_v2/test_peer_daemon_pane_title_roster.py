#!/usr/bin/env python3
"""A daemon host names a pane by the window title its program set.

The sidebar lists a peer host's panes from the host's workspace roster. An app
host fills that roster from Ghostty's live titles, but the Rust daemon used to
report the name it spawned a surface under (`shell 2`) forever, so a pane whose
tab read "packet-mesh UI/UX …" still read "shell 2" in the sidebar.

Against the staged daemon fixture, this opens the host's workspace as a mirror
(which expands its pane rows in the sidebar), makes the host shell set a window
title with OSC 2, and checks:
  1. the daemon's own workspace roster carries the title (wire witness);
  2. an empty title puts the spawn name back;
and saves a sidebar screenshot after each step for a human to read.

SKIP without the staged remote fixture. Run it with:

  TERMMESH_E2E_REATTACH_PHASE=full TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1 \\
  TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1 \\
  TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=localhost TERMMESH_E2E_CANDIDATE_SHA=<HEAD> \\
  ./scripts/run-tests-v2.sh tests_v2/test_peer_daemon_pane_title_roster.py

The wire check connects to the fixture's peer socket directly, so the fixture
must be this Mac (`localhost`).
"""
from __future__ import annotations

import json
import os
import shutil
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClient, pb
from termmesh import termmesh, termmeshError

PROFILE_ENV = "TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON"
SHOT_DIR_ENV = "TERMMESH_E2E_SHOT_DIR"


def _wait(predicate, timeout_s: float, interval_s: float = 0.25):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        try:
            value = predicate()
        except termmeshError:
            value = None
        if value:
            return value
        time.sleep(interval_s)
    return None


def _pane_titles(layout) -> list[str]:
    kind = layout.WhichOneof("node")
    if kind == "pane":
        return [layout.pane.title] + [tab.title for tab in layout.pane.tabs]
    if kind == "split":
        return _pane_titles(layout.split.first) + _pane_titles(layout.split.second)
    return []


def _roster_titles(peer: PeerClient) -> list[str]:
    seq = peer._send(list_workspaces=pb.ListWorkspaces())
    env = peer._read_until(
        lambda e: e.correlation_id == seq and e.WhichOneof("payload") == "workspace_list", 10
    )
    titles: list[str] = []
    for ws in env.workspace_list.workspaces:
        if ws.HasField("layout"):
            titles.extend(_pane_titles(ws.layout))
    return titles


def _host_row(c, host_id: str) -> dict:
    for row in c.peer_host_list():
        if row.get("id") == host_id:
            return row
    return {}


def _shot(c, shot_dir: Path, name: str) -> str:
    taken = c.screenshot(name)
    path = taken.get("path") or taken.get("file") or ""
    if path and Path(path).exists():
        dest = shot_dir / f"{name}.png"
        shutil.copyfile(path, dest)
        return str(dest)
    return f"<no screenshot file: {taken!r}>"


def main() -> int:
    raw = os.environ.get(PROFILE_ENV, "").strip()
    profile = json.loads(raw)[0] if raw else {}
    target = profile.get("sshTarget", "")
    remote_sock = profile.get("remoteSocket", "")
    # The app keys a saved profile by its ssh target, not by the profile id.
    host_id = f"ssh:{target}"
    if not target or not remote_sock:
        print("SKIP: needs the staged remote fixture (TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1)")
        return 0
    if target != "localhost" or not Path(remote_sock).exists():
        print(f"SKIP: the wire check needs a fixture on this Mac (target={target!r})")
        return 0
    token = uuid.uuid4().hex[:6].upper()
    title = f"OSCTITLE{token}"
    shot_dir = Path(os.environ.get(SHOT_DIR_ENV) or f"/tmp/osc-title-e2e-{token}")
    shot_dir.mkdir(parents=True, exist_ok=True)

    peer = PeerClient(remote_sock, display_name="osc-title-e2e")
    peer.connect()
    peer.handshake()
    spawn_titles = _roster_titles(peer)
    print(f"daemon roster before: {spawn_titles!r}")
    if title in spawn_titles:
        raise termmeshError("the token is already in the roster before the test set it")

    with termmesh() as c:
        c.peer_host_connect(host_id)
        row = _wait(
            lambda: (r := _host_row(c, host_id)).get("state") == "connected"
            and r.get("workspace_count", 0) >= 1
            and r,
            90,
        )
        if not row:
            raise termmeshError(f"the fixture host never connected: {_host_row(c, host_id)!r}")

        kicked = c._call("peer.workspace.open_mirror", {"host": host_id, "live": True})
        if not kicked.get("started"):
            raise termmeshError(f"open_mirror did not start: {kicked!r}")
        mirror_ws = _wait(lambda: c.peer_mirror_status().get("workspace_id"), 60)
        if not mirror_ws:
            raise termmeshError(f"the mirror never opened: {c.peer_mirror_status()!r}")
        # Selecting the mirror draws its panes and expands its sidebar pane rows.
        c.select_workspace(mirror_ws)
        pane = _wait(
            lambda: next((p["panel_id"] for p in c.peer_mirror_status().get("panes") or []
                          if p.get("relay_liveness") == "live"), None),
            60,
        )
        if not pane:
            raise termmeshError(f"the mirror opened no live pane: {c.peer_mirror_status()!r}")
        if not _wait(lambda: c.read_terminal_text(pane).strip(), 30):
            raise termmeshError("the mirrored host shell never drew a prompt")
        print(f"mirror pane {pane}; before: {_shot(c, shot_dir, 'before')}")

        # printf joins the two halves, so the typed command line never holds the
        # title. The sleeps keep the shell's own prompt from retitling the pane.
        c.send_surface(
            pane,
            f"printf '\\033]2;OSCTITLE%s\\007' {token}; sleep 10; printf '\\033]2;\\007'; sleep 300\n",
        )
        if not _wait(lambda: title in _roster_titles(peer), 8):
            raise termmeshError(f"the daemon roster never carried {title!r}: {_roster_titles(peer)!r}")
        print(f"PASS 1: the daemon roster names the pane {title!r}")
        time.sleep(2.5)
        print(f"titled: {_shot(c, shot_dir, 'titled')}")

        cleared = _wait(lambda: title not in (t := _roster_titles(peer)) and t, 20)
        if not cleared:
            raise termmeshError(f"an empty title did not restore the spawn name: {_roster_titles(peer)!r}")
        print(f"PASS 2: an empty title restores the roster to {cleared!r}")
        time.sleep(2.5)
        print(f"cleared: {_shot(c, shot_dir, 'cleared')}")
        c.send_surface(pane, "\x03")
    peer.close()
    print(f"screenshots: {shot_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
