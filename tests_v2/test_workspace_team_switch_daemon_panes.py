#!/usr/bin/env python3
"""The workspace team switch adopts panes whose shell this Mac's daemon owns.

A daemon-owned pane is shown through the same relay a remote pane uses, so it
has a peer session. The switch used to read that session as "another Mac":
the confirmation sheet offered no leader ("Choose a leader pane."), and the
adopt refused such a member because its daemon is not an SSH host.

With terminal.daemonOwnedPanes.enabled on, two daemon-owned panes:
- the sheet's draft offers a leader (only the member check is left to fail);
- the switch adopts one as leader and the other as member `local-1`;
- the member resolves the team, the leader delegates, the member replies with
  a plain `tm-agent reply`, and the leader's `wait` sees it.
"""

from __future__ import annotations

import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"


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


def _wait_text(path: Path, timeout: float = 20.0) -> str:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if path.exists():
                return path.read_text(errors="replace")
        except OSError:
            pass
        time.sleep(0.05)
    fail(f"timed out waiting for {path}")


def _wait_contains(path: Path, needle: str, timeout: float = 20.0) -> str:
    deadline = time.time() + timeout
    text = ""
    while time.time() < deadline:
        try:
            text = path.read_text(errors="replace")
        except OSError:
            text = ""
        if needle in text:
            return text
        time.sleep(0.05)
    fail(f"timed out waiting for {needle!r} in {path}: {text!r}")


def _run_in_surface(client: termmesh, surface_id: str, command: str, output: Path, timeout: float = 20.0) -> str:
    done = output.with_suffix(output.suffix + ".done")
    shell = f"{command} > {shlex.quote(str(output))} 2>&1; printf done > {shlex.quote(str(done))}"
    client.send_surface(surface_id, shell + "\n")
    _wait_text(done, timeout=timeout)
    return _wait_text(output)


def _switch(client: termmesh, **params) -> dict:
    return client._call("debug.workspace_team_switch", params) or {}


def _daemon_pane(client: termmesh, ws: str, anchor: str) -> str:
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


def main() -> int:
    app_bin = Path(os.environ["TERMMESH_APP_BIN"])
    cli = app_bin.parents[2] / "Contents" / "Resources" / "bin" / "tm-agent"
    if not os.access(cli, os.X_OK):
        fail(f"bundled tm-agent is not executable: {cli}")
    tm = shlex.quote(str(cli))

    old_setting = defaults_read()
    ws = None
    try:
        defaults_write(True)
        with tempfile.TemporaryDirectory(prefix="ws-team-daemon-e2e-") as temp_dir, termmesh(SOCKET_PATH) as client:
            root = Path(temp_dir)
            ws = client.new_workspace()
            first = client.list_surfaces(ws)[0][1]
            client.wait_for_terminal_text(first, timeout_s=15)
            leader = _daemon_pane(client, ws, first)
            member = _daemon_pane(client, ws, leader)
            expected_team = "ws-" + ws.replace("-", "").lower()[:8]

            # The sheet's draft, with the daemon pane focused: a leader is
            # offered, so only the member check is left (plain shells run no
            # agent CLI, so the draft has no member rows).
            try:
                drafted = _switch(client, workspace_id=ws, action="on", leader_panel_id=leader)
            except termmeshError as error:
                if "leader" in str(error).lower():
                    fail(f"the draft offers no leader for daemon-owned panes: {error}")
                print(f"draft refused for another reason, as expected: {error}")
            else:
                _switch(client, workspace_id=ws, action="off", force=True)
                print(f"draft adopted without explicit members: {drafted!r}")

            on = _switch(
                client, workspace_id=ws, action="on", leader_panel_id=leader,
                members=[{"panel_id": member, "name": "local-1"}],
            )
            try:
                if on.get("team_name") != expected_team or on.get("state") != "on":
                    fail(f"switch did not make the workspace team: {on!r}")
                members = {row.get("name"): row.get("panel_id") for row in on.get("members") or []}
                if members != {"local-1": member}:
                    fail(f"switch adopted the wrong members: {on!r}")

                status = _run_in_surface(client, member, f"{tm} status", root / "member.status")
                if expected_team not in status:
                    fail(f"member pane did not resolve team {expected_team}: {status!r}")

                # The team notice names a daemon pane's directory too: the
                # daemon shell reports it like an app shell does.
                member_dir = root / "member-dir"
                member_dir.mkdir()
                client.send_surface(member, f"cd {shlex.quote(str(member_dir))}\n")

                def member_directory():
                    rows = (client._call("surface.list", {"workspace_id": ws}) or {}).get("surfaces") or []
                    for row in rows:
                        seen = row.get("directory")
                        if str(row.get("id")) == member and isinstance(seen, str) \
                                and os.path.realpath(seen) == os.path.realpath(member_dir):
                            return seen
                    return None

                wait_for(member_directory, 15, "surface.list to report the daemon pane's directory")
                payload = shlex.quote('{"session_id":"e2e-daemon-' + uuid.uuid4().hex[:8] + '"}')
                told = _run_in_surface(
                    client, leader, f"printf %s {payload} | {tm} claude-team-notice", root / "leader.notice",
                )
                if "this pane is its leader" not in told or member_dir.name not in told:
                    fail(f"the daemon leader's team notice lacks its role or the member directory: {told!r}")

                inbox = root / "member.inbox"
                client.send_surface(member, f"stty -icanon -echo; cat > {shlex.quote(str(inbox))}\n")
                _wait_text(inbox)
                token = f"e2e-{uuid.uuid4().hex[:8]}"
                delegated = _run_in_surface(
                    client, leader, f"{tm} delegate local-1 {shlex.quote('daemon switch instruction ' + token)}",
                    root / "leader.delegate",
                )
                _wait_contains(inbox, token)
                client.send_key_surface(member, "ctrl-c")

                tasks = (client._call("team.task.list", {"team_name": expected_team}) or {}).get("tasks") or []
                cards = [task for task in tasks if task.get("assignee") == "local-1"]
                if not cards:
                    fail(f"delegate left no card: {delegated!r} tasks={json.dumps(tasks)[:800]}")

                reply = _run_in_surface(
                    client, member,
                    f"{tm} reply $'STATUS: DONE\\nSUMMARY: daemon switch reply {token}'",
                    root / "member.reply",
                )
                if "error" in reply.lower() and "ok" not in reply.lower():
                    fail(f"member reply failed: {reply!r}")

                waited = _run_in_surface(
                    client, leader,
                    f"{tm} wait --timeout 30 --mode any --tasks {shlex.quote(str(cards[-1].get('id')))}",
                    root / "leader.wait", timeout=45.0,
                )
                if "local-1" not in waited:
                    fail(f"leader wait did not see local-1: reply={reply!r} wait={waited!r}")
            finally:
                _switch(client, workspace_id=ws, action="off", force=True)

            client.close_workspace(ws)
            ws = None
    finally:
        if ws is not None:
            try:
                with termmesh(SOCKET_PATH) as client:
                    client.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(old_setting)

    print("PASS: the workspace team switch leads and adopts daemon-owned panes; delegate/reply/wait route through the ws team")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
