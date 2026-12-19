#!/usr/bin/env python3
"""A mirror leaves out a daemon pane its host lists but no longer has.

After the 2026-12-18 daemon exit, a host from before #1421 kept listing three
daemon panes whose shells had ended with the old daemon. Its own loopback
mirror attached each of them again on every layout push and on each recovery
retry, and the daemon refused every attach ("surface not found"): 1,367
refusals in 12 hours. Opening that workspace as a mirror from another Mac
failed outright with "Attach Failed", because the first leaf was one of them.

The host here lists such a pane on purpose: `debug.peer.phantom_daemon_pane`
puts a daemon leaf no daemon has first in the workspace's layout.

Asserted, on a workspace whose served layout is P | A, where P is that leaf
and A an app pane:
- opening the live mirror succeeds, seeded with A instead of failing on P;
- the mirror settles layout_recovery "ready" with no missing pane, maps A only,
  and counts one refused surface;
- across five splits of A and their closes, each of which the mirror applies,
  the daemon refuses P's surface at most once in all: the mirror does not ask
  for it again.

Loopback: the app mirrors its own workspace through the in-app peer server,
and the mirror attaches P on the runner's daemon, the session owner.
"""
from __future__ import annotations

import base64
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.3):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
            if last:
                return last
        except termmeshError as exc:
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def daemon_log() -> Path:
    """The runner's daemon log, named after its socket (run-tests-v2.sh)."""
    name = Path(DAEMON_SOCKET).name
    if name.startswith("term-meshd-e2e-") and name.endswith(".sock"):
        path = Path("/tmp") / (name[: -len(".sock")] + ".log")
        if path.exists():
            return path
    fail(f"cannot find the daemon log for {DAEMON_SOCKET!r}")
    raise AssertionError("unreachable")


def refusals_of(log: Path, offset: int, owner_hex: str) -> int:
    """Attach refusals of the surface since `offset`. The daemon logs the
    first four bytes of the surface id."""
    with log.open("rb") as handle:
        handle.seek(offset)
        text = handle.read().decode("utf-8", "replace")
    needle = f"surface={owner_hex[:8]}"
    return sum(1 for line in text.splitlines()
               if "attach refused: surface not found" in line and needle in line)


def main() -> int:
    if not DAEMON_SOCKET or not os.path.exists(DAEMON_SOCKET):
        fail(f"E2E daemon socket missing: {DAEMON_SOCKET!r}")
    log = daemon_log()
    with termmesh(SOCKET_PATH) as c:
        created: list[str] = []
        try:
            host_ws = c.new_workspace()
            created.append(host_ws)
            time.sleep(1.0)
            surfaces = c.list_surfaces(host_ws)
            if not surfaces:
                fail("fresh workspace has no seed surface")
            pane_a = surfaces[0][1]
            c.focus_surface(pane_a)
            c.wait_for_terminal_text(pane_a, timeout_s=15)

            offset = log.stat().st_size
            phantom = c._call("debug.peer.phantom_daemon_pane", {"workspace_id": host_ws}) or {}
            phantom_id = base64.b64decode(phantom["surface_id"]).hex()
            owner_hex = phantom["session_owner_surface_id"]
            time.sleep(0.5)

            kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
            if not (kicked or {}).get("started"):
                fail(f"live mirror kick failed: {kicked!r}")

            def mapped() -> set[str]:
                return {
                    base64.b64decode(p["surface_id"]).hex()
                    for p in c.peer_mirror_status().get("panes") or []
                }

            def settled():
                s = c.peer_mirror_status()
                recovery = s.get("layout_recovery") or {}
                if recovery.get("state") != "ready" or recovery.get("missing_pane_count"):
                    return None
                return s if mapped() == {pane_a.replace("-", "").lower()} else None

            s = wait_for(settled, 45, "the mirror to settle ready on A alone")
            if s.get("host_refused_surface_count") != 1:
                fail(f"the mirror should count one refused surface: {s!r}")
            if phantom_id in mapped():
                fail("the mirror mapped the surface its host no longer has")

            # Each split and close re-announces the layout, P still first.
            for _ in range(5):
                before = {sid for _, sid, _ in c.list_surfaces(host_ws)}
                c._call("surface.split", {
                    "workspace_id": host_ws, "surface_id": pane_a, "direction": "down",
                })
                extra = wait_for(
                    lambda: next((sid for _, sid, _ in c.list_surfaces(host_ws) if sid not in before), None),
                    15, "a split to appear",
                )
                a_and_extra = {pane_a.replace("-", "").lower(), extra.replace("-", "").lower()}
                wait_for(lambda: mapped() == a_and_extra, 30,
                         "the mirror to apply the push that adds the split")
                c.close_surface(extra)
                wait_for(lambda: extra not in {sid for _, sid, _ in c.list_surfaces(host_ws)},
                         15, "the split to close")
                wait_for(lambda: mapped() == {pane_a.replace("-", "").lower()}, 30,
                         "the mirror to apply the push that removes the split")
            wait_for(settled, 45, "the mirror to settle ready on A alone again")
            # Wait out the recovery retries (0.5 s, 1 s, 2 s) a re-attach would arm.
            time.sleep(5.0)

            refused = refusals_of(log, offset, owner_hex)
            if refused > 1:
                fail(f"the daemon refused the phantom surface {refused} times; the mirror kept asking for it")
            print(f"PASS: the mirror left out the surface its host no longer has (refused {refused} time(s))")
        finally:
            try:
                c._call("debug.peer.phantom_daemon_pane", {})
            except termmeshError as exc:
                print(f"WARN: clearing the phantom pane failed: {exc}")
            try:
                mirror = c.peer_mirror_status().get("workspace_id")
            except termmeshError:
                mirror = None
            if mirror:
                created.insert(0, mirror)
            for ws in created:
                try:
                    c._call("workspace.close", {"workspace_id": ws})
                except termmeshError as exc:
                    print(f"WARN: closing workspace {ws} failed: {exc}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
