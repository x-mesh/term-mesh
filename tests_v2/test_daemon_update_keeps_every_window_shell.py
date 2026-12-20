#!/usr/bin/env python3
"""An app update keeps the daemon-owned shells of every window, at scale.

On 2026-12-20 an update stopped a daemon that ran 27 shells. The fix replaces
such a daemon in place (`daemon.replace`). The single-workspace tests show the
shells survive; this one checks what a user with several windows gets back.

With terminal.daemonOwnedPanes.enabled on, two windows hold two workspaces
each, and each workspace one split and six tabs: 32 daemon-owned terminals.
The app relaunches with a different CFBundleShortVersionString, as an update
does, while the daemon holds surface admission closed for a few seconds. It
checks:

- the daemon kept its pid and started a new image (replaced, not stopped);
- each workspace is in the same window as before;
- each terminal answers from the same daemon shell (surface id and pid);
- no terminal shows the reattach failure;
- every shell the daemon keeps for this machine's panes is shown by a pane;
- 15 s later the daemon still has the same pid and image (no restart).
"""

from __future__ import annotations

import base64
import os
import re
import signal
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError, daemon_call

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
SPOOFED_VERSION = "0.0.0-e2e-every-window"
WINDOWS = 2
WORKSPACES_PER_WINDOW = 2
# One split and the rest as tabs: narrower panes wrap the answer line.
TERMINALS_PER_WORKSPACE = 8
# Milliseconds the daemon waits with surface admission closed before the new
# image starts (live_upgrade.rs, E2E runs only).
HANDOFF_HOLD_MS = 5000
NO_RESTART_WATCH_S = 15
FAILURE_TEXTS = (
    "Could not reattach a shell kept in the background service",
    "백그라운드 서비스에 남아 있던 셸에 다시 연결하지 못했습니다",
)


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
            if "reattach failure" in str(exc):
                raise
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def dcall(method: str, params=None, timeout: float = 10.0):
    return daemon_call(method, params or {}, timeout=timeout, daemon_socket=DAEMON_SOCKET)


def daemon_status() -> dict:
    return dcall("daemon.status", timeout=3) or {}


def hold_file() -> Path:
    state_dir = os.environ.get("TERMMESH_E2E_STATE_DIR")
    if not state_dir:
        fail("needs TERMMESH_E2E_STATE_DIR; run through scripts/run-tests-v2.sh")
    return Path(state_dir) / "handoff-hold-ms"


def info_plist() -> Path:
    app_bin = os.environ.get("TERMMESH_APP_BIN")
    if not app_bin:
        fail("needs TERMMESH_APP_BIN; run through scripts/run-tests-v2.sh")
    return Path(app_bin).parent.parent / "Info.plist"


def read_version(plist: Path) -> str:
    return subprocess.run(
        ["plutil", "-extract", "CFBundleShortVersionString", "raw", "-o", "-", str(plist)],
        capture_output=True, text=True, check=True,
    ).stdout.strip()


def write_version(plist: Path, version: str) -> None:
    subprocess.run(
        ["plutil", "-replace", "CFBundleShortVersionString", "-string", version, str(plist)],
        check=True,
    )


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def set_enabled(on: bool) -> None:
    subprocess.run(
        ["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"],
        check=True,
    )


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def window_of(c, ws: str) -> frozenset:
    """The workspaces sharing `ws`'s window. Window ids change on every
    launch, so a window is known by what it holds."""
    for row in c.list_windows():
        held = frozenset(wid.lower() for _i, wid, _t, _s in c.list_workspaces(window_id=str(row["id"])))
        if ws.lower() in held:
            return held
    fail(f"no window holds workspace {ws}")


def terminals(c, ws: str) -> list:
    found = []
    for _index, sid, _focused in c.list_surfaces(ws):
        try:
            c._call("debug.daemon_fallback_banner", {"surface_id": sid})
        except termmeshError:
            continue
        found.append(sid)
    return found


def screen_text(c, ws: str, sid: str) -> str:
    res = c._call_surface("surface.read_text", {"workspace_id": ws, "surface_id": sid}) or {}
    return str(res.get("text") or "") or base64.b64decode(res.get("base64") or "").decode("utf-8", "replace")


def shells(c, ws: str, count: int, timeout_s: float) -> list:
    """(daemon surface id, shell pid) of every terminal in `ws`, once each
    answers. A terminal showing the reattach failure ends the wait at once."""
    c.select_workspace(ws)
    asked = set()
    state = {}
    # New for every call: the screen a relaunch restores still shows the
    # answers from before, and they must not count as answers now.
    token = uuid.uuid4().hex[:8]
    answer = re.compile(rf"\bSID=([0-9a-f]{{32}}) PID=(\d+) T={token} ANSWER=42\b")

    def answered():
        sids = terminals(c, ws)
        state["terminals"] = len(sids)
        if len(sids) != count:
            return None
        found = []
        for sid in sids:
            text = screen_text(c, ws, sid)
            if any(failure in text for failure in FAILURE_TEXTS):
                fail(f"reattach failure in terminal {sid} of {ws}: {text[-400:]!r}")
            if sid not in asked:
                c._call_surface(
                    "surface.send_text",
                    {"workspace_id": ws, "surface_id": sid,
                     "text": f"echo SID=$TERMMESH_SURFACE_ID PID=$$ T={token} ANSWER=$((40+2))\n"},
                )
                asked.add(sid)
            match = answer.search(text)
            if not match:
                state["waiting"] = (sid, text[-300:])
                return None
            found.append((match.group(1), int(match.group(2))))
        # In pane order, so two panes trading shells is a change.
        return found

    try:
        return wait_for(answered, timeout_s, f"every terminal of {ws} to answer from a daemon shell", step_s=0.5)
    except termmeshError as exc:
        fail(f"{exc}; state={state!r}")


def all_shells(c, workspaces: list) -> dict:
    return {ws: shells(c, ws, TERMINALS_PER_WORKSPACE, 120) for ws in workspaces}


def other_user_shells(shown: dict) -> list:
    """Shells the daemon keeps for this machine's panes besides the ones our
    workspaces show: a shell the update orphaned lands here."""
    ours = {sid for rows in shown.values() for sid, _pid in rows}
    listed = (dcall("user_shells.list") or {}).get("shells") or []
    return sorted(str(row.get("surface_id", "")).lower() for row in listed
                  if str(row.get("surface_id", "")).lower() not in ours)


def close_ours(c, workspaces: list) -> None:
    """Close the windows that hold only our workspaces, then the rest of our
    workspaces. Window ids change on relaunch, so windows are found by what
    they hold."""
    ours = {ws.lower() for ws in workspaces}
    rows = c.list_windows()
    for row in rows:
        held = {wid.lower() for _i, wid, _t, _s in c.list_workspaces(window_id=str(row["id"]))}
        if held and held <= ours and len(rows) > 1:
            c.close_window(str(row["id"]))
            ours -= held
    for ws in workspaces:
        if ws.lower() in ours:
            try:
                c.close_workspace(ws)
            except termmeshError:
                pass


def populate(c, ws: str) -> None:
    first = c.list_surfaces(ws)[0][1]
    c.wait_for_terminal_text(first, timeout_s=15)
    c._call("surface.split", {"surface_id": first, "direction": "right", "focus": False})
    for _ in range(TERMINALS_PER_WORKSPACE - 2):
        c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": False})


def end_on_signal(signum, _frame) -> None:
    # The runner's timeout sends SIGTERM, which skips `finally` by default and
    # would leave the spoofed version in the shared app bundle.
    raise SystemExit(128 + signum)


def main() -> int:
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, end_on_signal)
    old_setting = defaults_read()
    plist = info_plist()
    real_version = read_version(plist)
    hold = hold_file()
    workspaces: list = []
    try:
        # Terminals a socket opens run in the app; with the setting on, a
        # relaunch moves them to the daemon.
        set_enabled(False)
        with termmesh(SOCKET_PATH) as c:
            window_ids = [c.current_window()]
            for _ in range(WINDOWS - 1):
                window_id = c.new_window()
                window_ids.append(window_id)
            for window_id in window_ids:
                for _ in range(WORKSPACES_PER_WINDOW):
                    ws = c.new_workspace(window_id=window_id, select=False)
                    workspaces.append(ws)
            for ws in workspaces:
                c.select_workspace(ws)
                populate(c, ws)
            total = len(workspaces) * TERMINALS_PER_WORKSPACE
            print(f"opened {total} terminals in {len(workspaces)} workspaces across {len(window_ids)} windows")

            set_enabled(True)
            c.relaunch()
            before = all_shells(c, workspaces)
            sids = [sid for rows in before.values() for sid, _pid in rows]
            if len(set(sids)) != total:
                fail(f"terminals share daemon shells before the update: {before}")
            windows_before = {ws: window_of(c, ws) for ws in workspaces}
            if len({held & {w.lower() for w in workspaces} for held in windows_before.values()}) != WINDOWS:
                fail(f"expected {WINDOWS} windows holding the workspaces, got {windows_before}")
            others_before = other_user_shells(before)

            status = daemon_status()
            daemon_pid = status.get("pid")
            image_started = status.get("image_started_at_ms")
            keys = sorted({str(row.get("ensured_key") or "")[:11] for row in dcall("peer.surfaces.activity")["surfaces"]
                           if row["surface_id"] in set(sids)})
            print(f"before: live_project_surfaces={status.get('live_project_surfaces')} ensured key prefixes={keys}")
            print(f"before: daemon pid={daemon_pid} image_started_at_ms={image_started} "
                  f"live_surfaces={status.get('live_surfaces')} other user shells={len(others_before)}")

            def spoof_version() -> None:
                write_version(plist, SPOOFED_VERSION)
                hold.write_text(f"{HANDOFF_HOLD_MS}\n")

            started = time.time()
            c.relaunch(while_stopped=spoof_version)

            def replaced():
                now = daemon_status()
                if now.get("pid") != daemon_pid:
                    fail(f"the daemon was restarted instead of replaced in place: {daemon_pid} -> {now}")
                return now if now.get("image_started_at_ms") not in (None, image_started) else None

            after_status = wait_for(replaced, 90, "the app to replace the daemon in place on launch")
            print(f"replaced after {time.time() - started:.1f}s: adopted={after_status.get('adopted_surfaces')}")

            after = all_shells(c, workspaces)
            print(f"every terminal answered {time.time() - started:.1f}s after the relaunch")
            for ws in workspaces:
                if after[ws] != before[ws]:
                    fail(f"workspace {ws} did not reattach to the same shells: {before[ws]} -> {after[ws]}")
            ours = {ws.lower() for ws in workspaces}
            windows_after = {ws: window_of(c, ws) for ws in workspaces}
            for ws in workspaces:
                if windows_after[ws] & ours != windows_before[ws] & ours:
                    fail(f"workspace {ws} moved windows: {sorted(windows_before[ws])} -> {sorted(windows_after[ws])}")
            others_after = other_user_shells(after)
            if set(others_after) - set(others_before):
                fail(f"shells without a pane appeared after the update: {others_after}")

            time.sleep(NO_RESTART_WATCH_S)
            later = daemon_status()
            if later.get("pid") != daemon_pid or later.get("image_started_at_ms") != after_status.get("image_started_at_ms"):
                fail(f"the daemon restarted after the replacement: {after_status} -> {later}")

            close_ours(c, workspaces)
            workspaces = []
    finally:
        hold.unlink(missing_ok=True)
        write_version(plist, real_version)
        if workspaces:
            try:
                with termmesh(SOCKET_PATH) as c:
                    close_ours(c, workspaces)
            except termmeshError:
                pass
        defaults_restore(old_setting)

    print(f"PASS: {WINDOWS} windows keep their {WINDOWS * WORKSPACES_PER_WINDOW * TERMINALS_PER_WORKSPACE} "
          "daemon-owned shells across an update that replaces the daemon in place")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
