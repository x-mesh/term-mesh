#!/usr/bin/env python3
"""A mirrored pane whose relay helper stops draining output keeps its
host-to-relay pump parked in the relay write budget, where a closed transport
cannot reach it. The diagnostics must say so. With no input, a mirror resync
must replace the pane and end the old relay's stall log; once the helper
drains again, the pane must recover in place.

Production (0.315.0): a mirrored pane dropped every keystroke for 11 hours
with `send failed: closed`, and its pump never reached the receive-failure
path. The pump's only wait that a transport close does not wake is
`RelayFrameByteBudget.acquire`, behind a blocking write to the helper. That
wait logged only when it ended, so a stall that never ended left no trace.

Unlike the zombie test, nothing here holds the pump through a DEBUG hook:
the helper is stopped with SIGSTOP, so the pump parks on the production path.
SIGSTOP also stops the helper's keystroke thread, so this does not cover the
input half of the incident.

Relay panes use the helper only when the app runs with
TERMMESH_PEER_RELAY_MANUAL_IO=0 (the runner's --env passes it to the app);
otherwise this test skips: a manual-IO pane has no helper to stop.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
import base64
import calendar
import glob
import os
import re
import signal
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

HELPER_NAME = "term-mesh-peer-relay"
FLOOD_BYTES = 8 * 1024 * 1024
STALL_LOG = "Relay output still stalled"


def _wait(predicate, timeout_s: float = 30.0, interval_s: float = 0.3) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if predicate():
            return True
        time.sleep(interval_s)
    return False


def _surface_ids(c, workspace) -> list:
    return sorted(s for _, s, _ in c.list_surfaces(workspace))


def _mirror_pane(c, surface_id: str) -> dict:
    panes = c.peer_mirror_status().get("panes") or []
    return next((p for p in panes if p.get("surface_id") == surface_id), {})


def _io(row: dict) -> dict:
    return row.get("io") or {}


def _stage(c, surface_id: str) -> str:
    return str(_io(_mirror_pane(c, surface_id)).get("pump_stage") or "")


def _stage_ms(stage: str) -> int:
    m = re.search(r" for (\d+)ms$", stage)
    return int(m.group(1)) if m else -1


def _host_surface(mirror_surface_id: str) -> str:
    """Mirror rows carry the host surface id as base64 of its UUID bytes."""
    return str(uuid.UUID(bytes=base64.b64decode(mirror_surface_id))).upper()


def _app_pid(socket_path: str) -> int:
    out = subprocess.run(
        ["lsof", "-t", socket_path], capture_output=True, text=True, check=False
    ).stdout.split()
    pids = {int(p) for p in out if p.isdigit()} - {os.getpid()}
    if len(pids) != 1:
        raise termmeshError(f"expected one process on {socket_path}, got {sorted(pids)}")
    return pids.pop()


def _helper_pids(app_pid: int) -> list:
    """Relay helpers that descend from this app, so another app's panes are left alone."""
    rows = subprocess.run(
        ["ps", "-axo", "pid=,ppid=,comm="], capture_output=True, text=True, check=True
    ).stdout.splitlines()
    parent, name = {}, {}
    for row in rows:
        parts = row.split(None, 2)
        if len(parts) == 3 and parts[0].isdigit() and parts[1].isdigit():
            parent[int(parts[0])] = int(parts[1])
            name[int(parts[0])] = parts[2]
    helpers = []
    for pid, comm in name.items():
        if not comm.endswith(HELPER_NAME):
            continue
        cursor, hops = parent.get(pid), 0
        while cursor and cursor > 1 and hops < 8:
            if cursor == app_pid:
                helpers.append(pid)
                break
            cursor, hops = parent.get(cursor), hops + 1
    return sorted(helpers)


def _line_time(line: str) -> float:
    try:
        return calendar.timegm(time.strptime(line[:20], "%Y-%m-%dT%H:%M:%SZ"))
    except ValueError:
        return 0.0


def _stall_log_lines(since: float) -> list:
    """Stall lines stamped at or after `since` (whole seconds, as the log writes them)."""
    lines = []
    for path in glob.glob("/tmp/term-mesh-remote-work*.log"):
        if os.path.getmtime(path) < since:
            continue
        with open(path, errors="replace") as f:
            lines.extend(
                line.rstrip()
                for line in f
                if STALL_LOG in line and _line_time(line) >= int(since)
            )
    return lines


def _stall_and_close(c, target: str, target_host: str, app_pid: int, stopped: list, since: float) -> dict:
    """Stop the helpers, flood the pane, close its transport; return the row before."""
    before = _mirror_pane(c, target)
    helpers = _helper_pids(app_pid)
    if not helpers:
        raise termmeshError(f"no relay helper under app {app_pid}")
    for pid in helpers:
        os.kill(pid, signal.SIGSTOP)
        stopped.append(pid)

    # The pump parks delivering output, and the stall is logged before it ends.
    c.send_surface(target_host, f"yes x | head -c {FLOOD_BYTES}\n")
    if not _wait(
        lambda: _stage(c, target).startswith("delivering-output")
        and _stage_ms(_stage(c, target)) >= 3000,
        timeout_s=30,
    ):
        raise termmeshError(
            f"pump never parked delivering output: stage={_stage(c, target)!r} "
            f"io={_io(_mirror_pane(c, target))!r}"
        )
    label = f"surface={target[:12]}"
    if not _wait(lambda: any(label in line for line in _stall_log_lines(since)), timeout_s=15):
        raise termmeshError(f"no ongoing-stall log line naming {label}: {_stall_log_lines(since)[-3:]}")
    print(f"stall log: {[l for l in _stall_log_lines(since) if label in l][-1]}")

    # Closing the transport does not reach the parked pump.
    dropped = dict(
        c._call("debug.peer.mirror_drop_pane_transport", {"surface_id": target, "mode": "drop"}) or {}
    )
    if not dropped.get("ok"):
        raise termmeshError(f"transport drop refused: {dropped!r}")
    time.sleep(4.0)
    parked = _mirror_pane(c, target)
    stage = _stage(c, target)
    print(f"after close: liveness={parked.get('relay_liveness')} stage={stage}")
    if parked.get("relay_liveness") != "reconnecting":
        raise termmeshError(f"closed transport not reported reconnecting: {parked!r}")
    if not stage.startswith("delivering-output"):
        raise termmeshError(f"pump left the write wait while the helper was stopped: {stage!r}")
    if _io(parked).get("reconnect_attempts") != _io(before).get("reconnect_attempts"):
        raise termmeshError(f"a reconnect started although the pump was parked: {parked!r}")
    return before


def _resume(stopped: list) -> None:
    for pid in list(stopped):
        try:
            os.kill(pid, signal.SIGCONT)
        except ProcessLookupError:
            pass
        stopped.remove(pid)


def main() -> int:
    if os.environ.get("TERMMESH_PEER_RELAY_MANUAL_IO") != "0":
        print("SKIP: covers the relay helper; run with TERMMESH_PEER_RELAY_MANUAL_IO=0")
        return 2
    stopped: list = []
    started_at = time.time()
    try:
        with termmesh() as c:
            surfaces = c.list_surfaces()
            seed = next((s for _, s, focused in surfaces if focused), None)
            seed = seed or (surfaces[0][1] if surfaces else None)
            if not seed:
                raise termmeshError("fresh workspace has no seed surface")
            c.focus_surface(seed)
            if not _wait(lambda: c.read_terminal_text(seed).strip() != "", timeout_s=15):
                raise termmeshError("seed surface never rendered")
            ws_host = next(w[1] for w in c.list_workspaces() if w[3])
            host_surfaces = _surface_ids(c, ws_host)

            kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
            if not (kicked or {}).get("started"):
                raise termmeshError(f"live mirror kick failed: {kicked!r}")

            def _all_live() -> bool:
                m = c.peer_mirror_status()
                panes = m.get("panes") or []
                return bool(m.get("subscription_alive")) and len(panes) == len(host_surfaces) and all(
                    p.get("relay_liveness") == "live" for p in panes
                )

            if not _wait(_all_live, timeout_s=90):
                raise termmeshError(f"live mirror never went live: {c.peer_mirror_status()!r}")
            target = sorted(p["surface_id"] for p in c.peer_mirror_status()["panes"])[0]
            target_host = _host_surface(target)
            if target_host not in host_surfaces:
                raise termmeshError(f"mirrored surface {target_host} is not a host surface {host_surfaces}")
            if not _wait(lambda: _io(_mirror_pane(c, target)).get("saw_first_byte") is True, timeout_s=30):
                raise termmeshError(f"pane never received host bytes: {_mirror_pane(c, target)!r}")
            app_pid = _app_pid(c.socket_path)
            label = f"surface={target[:12]}"

            # (1) No input, helper still stopped: a mirror resync watches the
            # pane and its deadline replaces it. Replacing it must also end the
            # old relay's stall log.
            before = _stall_and_close(c, target, target_host, app_pid, stopped, started_at)
            if not c.peer_mirror_drop_subscription().get("dropped"):
                raise termmeshError("subscription drop refused")

            def _replaced() -> bool:
                row = _mirror_pane(c, target)
                return row.get("panel_id") not in (None, before.get("panel_id")) and row.get(
                    "relay_liveness"
                ) == "live"

            if not _wait(_replaced, timeout_s=90):
                raise termmeshError(
                    f"a stalled pane was not replaced by the resync deadline: {_mirror_pane(c, target)!r} "
                    f"resync={c.peer_mirror_status().get('resync')!r}"
                )
            lines_at_replace = sum(label in l for l in _stall_log_lines(started_at))
            time.sleep(25.0)
            lines_after = sum(label in l for l in _stall_log_lines(started_at))
            if lines_after != lines_at_replace:
                raise termmeshError(
                    f"the replaced pane's relay kept logging its stall: {lines_at_replace} -> {lines_after}"
                )
            print(f"replaced: stage={_stage(c, target)} stall_lines={lines_after}")
            _resume(stopped)

            # (2) Once a stopped helper drains again, the pump reaches the
            # closed session and the pane comes back.
            before = _stall_and_close(c, target, target_host, app_pid, stopped, time.time())
            _resume(stopped)

            def _recovered() -> bool:
                row = _mirror_pane(c, target)
                return row.get("relay_liveness") == "live" and (
                    row.get("panel_id") != before.get("panel_id")
                    or _io(row).get("session_generation") != _io(before).get("session_generation")
                )

            if not _wait(_recovered, timeout_s=60):
                raise termmeshError(
                    f"pane did not recover after the helper drained: {_mirror_pane(c, target)!r}"
                )
            print(f"recovered: stage={_stage(c, target)}")
    finally:
        _resume(stopped)

    print(
        "PASS: a stalled helper parks the pump past a closed transport and the stall is logged; "
        "a resync replaces the pane and ends the log, and a drained helper recovers it"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
