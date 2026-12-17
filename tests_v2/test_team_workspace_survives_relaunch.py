#!/usr/bin/env python3
"""A team workspace of daemon-owned panes survives a relaunch, and comes back
from the palette when the session lost it.

The session left every team workspace out, so an update that relaunched the
app lost each one while the daemon kept running all of its shells
(0.316.0-preview.10 -> preview.12: three team workspaces, eleven agents).

With terminal.daemonOwnedPanes.enabled on, a workspace with two daemon-owned
panes is switched to a team. Then:

1. A plain relaunch brings the workspace back under its own id, with the same
   two shells, and the saved switch re-forms its team.
2. A relaunch whose session no longer holds the workspace (what the old app
   wrote) leaves the shells running with no pane. The palette lists them as
   detached; choosing them restores the workspace under its own id, with the
   same shells, and the team re-forms again.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError, daemon_call

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
ANSWER = re.compile(r"\bSID=([0-9a-f]{32}) PID=(\d+) ANSWER=42\b")
DETACHED_GROUP_PREFIX = "switcher.detachedws."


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


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def defaults_write(on: bool) -> None:
    subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True)


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        defaults_write(old == "1")


def switch(client: termmesh, **params) -> dict:
    return client._call("debug.workspace_team_switch", params) or {}


def daemon_pane(client: termmesh, ws: str, anchor: str) -> str:
    before = {s for _i, s, _f in client.list_surfaces(ws)}
    client._call("surface.create", {"surface_id": anchor, "type": "terminal", "focus": True})
    sid = wait_for(lambda: [s for _i, s, _f in client.list_surfaces(ws) if s not in before], 15, "the new pane")[0]
    wait_for(
        lambda: (client._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}).get("pty_delivery"),
        30, f"pane {sid} to attach to its daemon shell",
    )
    state = client._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}
    if not state.get("daemon_owned"):
        fail(f"pane {sid} is not daemon-owned: {state!r}")
    return sid


def workspace_ids(client: termmesh) -> set:
    return {wid.lower() for _i, wid, _t, _s in client.list_workspaces()}


def team_formed(client: termmesh, team: str) -> bool:
    return team in json.dumps(client._call("team.list") or [])


def screen_text(client: termmesh, ws: str, sid: str) -> str:
    res = client._call_surface("surface.read_text", {"workspace_id": ws, "surface_id": sid}) or {}
    return str(res.get("text") or "")


def user_shell_keys() -> set:
    """Every user shell the daemon runs, shown or not."""
    res = daemon_call("user_shells.list", {}, timeout=10.0, daemon_socket=DAEMON_SOCKET) or {}
    return {str(shell.get("key")) for shell in res.get("shells") or []}


def app_shells_elsewhere(client: termmesh, ws: str) -> int:
    """Terminals outside `ws` that run in the app, not the daemon. With the
    setting on, a relaunch moves each one to a new daemon shell."""
    count = 0
    for _i, other, _t, _s in client.list_workspaces():
        if other.lower() == ws:
            continue
        for _j, sid, _f in client.list_surfaces(other):
            try:
                banner = client._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}
            except termmeshError:
                continue
            if not banner.get("daemon_owned"):
                count += 1
    return count


def daemon_shells(client: termmesh, ws: str, count: int, timeout_s: float = 60) -> set:
    """(daemon surface id, shell pid) of each daemon-owned terminal in `ws`,
    once each answers. `ws` must hold exactly `count` terminals: a restore that
    also opened another pane or shell is a failure, not a pass."""
    asked = set()
    state = {}

    def answered():
        sids = []
        for _i, sid, _f in client.list_surfaces(ws):
            banner = client._call("debug.daemon_fallback_banner", {"surface_id": sid}) or {}
            if banner.get("daemon_owned") and banner.get("pty_delivery"):
                sids.append(sid)
        state["terminals"] = len(sids)
        if len(sids) < count:
            return None
        surfaces = client.list_surfaces(ws)
        if len(surfaces) != count or len(sids) != count:
            fail(f"workspace {ws} holds {len(surfaces)} panes ({len(sids)} daemon-owned), expected {count}")
        found = set()
        for sid in sids:
            if sid not in asked:
                client._call_surface(
                    "surface.send_text",
                    {"workspace_id": ws, "surface_id": sid,
                     "text": "echo SID=$TERMMESH_SURFACE_ID PID=$$ ANSWER=$((40+2))\n"},
                )
                asked.add(sid)
            match = ANSWER.search(screen_text(client, ws, sid))
            if not match:
                state["waiting"] = sid
                return None
            found.add((match.group(1), int(match.group(2))))
        if len(found) != count:
            fail(f"terminals in {ws} share shells: {sorted(found)}")
        return found

    try:
        return wait_for(answered, timeout_s, "every daemon-owned terminal to answer", step_s=0.5)
    except termmeshError as exc:
        fail(f"{exc}; state={state!r}")


def drop_workspace_from_session(ws: str) -> None:
    path = Path(os.environ["TERMMESH_E2E_STATE_DIR"]) / "session.json"
    session = json.loads(path.read_text())
    kept = [w for w in session.get("workspaces") or [] if str(w.get("id", "")).lower() != ws]
    if len(kept) == len(session.get("workspaces") or []):
        fail(f"the saved session did not hold workspace {ws}")
    session["workspaces"] = kept
    session.pop("selectedWorkspaceID", None)
    session["selectedIndex"] = 0
    path.write_text(json.dumps(session))


def palette_results(client: termmesh, window_id: str) -> dict:
    return client.command_palette_results(window_id=window_id, limit=64)


def restore_from_palette(client: termmesh, token: str) -> str:
    window_id = client.current_window()
    client.activate_app()
    client.simulate_shortcut("cmd+p")
    wait_for(lambda: str(palette_results(client, window_id).get("mode") or "") == "switcher", 10, "the switcher")
    wait_for(lambda: palette_results(client, window_id).get("first_responder_in_palette"), 10, "the switcher to take input")
    client.simulate_type(token)

    def detached_row():
        rows = palette_results(client, window_id).get("results") or []
        ids = [str((row or {}).get("command_id") or "") for row in rows]
        return ids if ids and ids[0].startswith(("switcher.detached", DETACHED_GROUP_PREFIX)) else None

    rows = wait_for(detached_row, 20, "a detached shell to top the switcher")
    client.simulate_shortcut("enter")
    return rows[0]


def main() -> int:
    old_setting = defaults_read()
    ws = None
    try:
        defaults_write(True)
        with tempfile.TemporaryDirectory(prefix="team-relaunch-e2e-") as temp_dir, termmesh(SOCKET_PATH) as client:
            token = "teamrelaunch" + uuid.uuid4().hex[:8]
            work = Path(temp_dir) / token
            work.mkdir()
            ws = client.new_workspace().lower()
            first = client.list_surfaces(ws)[0][1]
            client.wait_for_terminal_text(first, timeout_s=15)
            leader = daemon_pane(client, ws, first)
            member = daemon_pane(client, ws, leader)
            # The workspace's first pane is an app shell that a relaunch turns
            # into a daemon shell outside the team; closed, it leaves nothing
            # running when the test ends.
            client.close_surface(first)
            wait_for(lambda: first not in {s for _i, s, _f in client.list_surfaces(ws)}, 10, "the first pane to close")
            for sid in (leader, member):
                client.send_surface(sid, f"cd {work}\n")
            team = "ws-" + ws.replace("-", "")[:8]
            on = switch(
                client, workspace_id=ws, action="on", leader_panel_id=leader,
                members=[{"panel_id": member, "name": "local-1"}],
            )
            if on.get("team_name") != team or on.get("state") != "on":
                fail(f"switch did not make the workspace a team: {on!r}")
            before = daemon_shells(client, ws, 2)
            keys_before = user_shell_keys()
            print(f"before: workspace={ws} team={team} shells={sorted(before)} daemon user shells={len(keys_before)}")

            converted = app_shells_elsewhere(client, ws)

            def new_daemon_shells(when: str, expected: int) -> set:
                keys = user_shell_keys()
                added = keys - keys_before
                if len(added) != expected:
                    fail(f"{when} started {len(added)} daemon shells, expected {expected}: {sorted(added)}")
                return keys

            # 1. A plain relaunch keeps the team workspace.
            client.relaunch()
            wait_for(lambda: ws in workspace_ids(client), 30, "the team workspace to come back under its id")
            wait_for(lambda: team_formed(client, team), 30, f"team {team} to re-form")
            kept = daemon_shells(client, ws, 2)
            # Only the app shells of other workspaces move to the daemon.
            wait_for(lambda: app_shells_elsewhere(client, ws) == 0, 30, "other workspaces' app shells to move to the daemon")
            keys_before = new_daemon_shells("the relaunch", converted)
            print(f"relaunch moved {converted} app shell(s) of other workspaces to the daemon")
            if kept != before:
                fail(f"the relaunch did not bring back the same shells: {sorted(before)} -> {sorted(kept)}")
            print(f"relaunch kept workspace {ws}, team {team} and shells {sorted(before)}")

            # 2. A session without it leaves the shells detached; the palette
            # restores them.
            client.relaunch(while_stopped=lambda: drop_workspace_from_session(ws))
            if ws in workspace_ids(client):
                fail("the workspace came back although the session no longer held it")
            chosen = restore_from_palette(client, token)
            print(f"palette restored via {chosen}")
            wait_for(lambda: ws in workspace_ids(client), 20, "the palette to restore the workspace under its id")
            restored = daemon_shells(client, ws, 2)
            new_daemon_shells("the palette restore", 0)
            if restored != before:
                fail(f"the palette did not restore the same shells: {sorted(before)} -> {sorted(restored)}")
            wait_for(lambda: team_formed(client, team), 30, f"team {team} to re-form after the palette restore")
            print(f"palette restored workspace {ws}, team {team} and shells {sorted(restored)}")

            switch(client, workspace_id=ws, action="off", force=True)
            client.close_workspace(ws)
            ws = None
    finally:
        if ws is not None:
            try:
                with termmesh(SOCKET_PATH) as client:
                    try:
                        switch(client, workspace_id=ws, action="off", force=True)
                    except termmeshError:
                        pass
                    client.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(old_setting)

    print("PASS: a team workspace of daemon-owned panes survives a relaunch and comes back from the palette's detached shells")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
