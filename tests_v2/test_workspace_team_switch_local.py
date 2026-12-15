#!/usr/bin/env python3
"""The review board switch makes a workspace team out of running panes (1a).

Two panes: the switch turns on and adopts one as member `local-1`; the
leader sends it a note and delegates it a task; the member pane answers with a plain
`tm-agent reply` (no identity environment, resolved by its panel id); the
leader's `wait` sees the answer and the review board card records it. Off
without force is refused while a task is unfinished. The switch never moves
focus, and turning it off keeps both panes.
"""

from __future__ import annotations

import json
import os
import shlex
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def _wait_text(path: Path, timeout: float = 15.0) -> str:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if path.exists():
                return path.read_text(errors="replace")
        except OSError:
            pass
        time.sleep(0.05)
    raise termmeshError(f"timed out waiting for {path}")


def _wait_contains(path: Path, needle: str, timeout: float = 15.0) -> str:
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
    raise termmeshError(f"timed out waiting for {needle!r} in {path}: {text!r}")


def _run_in_surface(client: termmesh, surface_id: str, command: str, output: Path, timeout: float = 15.0) -> str:
    done = output.with_suffix(output.suffix + ".done")
    shell = f"{command} > {shlex.quote(str(output))} 2>&1; printf done > {shlex.quote(str(done))}"
    client.send_surface(surface_id, shell + "\n")
    _wait_text(done, timeout=timeout)
    return _wait_text(output)


def _surfaces(client: termmesh, workspace_id: str) -> list[dict]:
    payload = client._call("surface.list", {"workspace_id": workspace_id}) or {}
    return list(payload.get("surfaces") or [])


def _focus(client: termmesh, workspace_id: str) -> tuple[str, list[str]]:
    current = client._call("workspace.current") or {}
    focused = [str(row.get("id")) for row in _surfaces(client, workspace_id) if row.get("focused")]
    return str(current.get("workspace_id") or ""), focused


def _switch(client: termmesh, **params) -> dict:
    return client._call("debug.workspace_team_switch", params) or {}


def main() -> int:
    app_bin = Path(os.environ["TERMMESH_APP_BIN"])
    cli = app_bin.parents[2] / "Contents" / "Resources" / "bin" / "tm-agent"
    if not os.access(cli, os.X_OK):
        raise termmeshError(f"bundled tm-agent is not executable: {cli}")
    tm = shlex.quote(str(cli))

    with tempfile.TemporaryDirectory(prefix="ws-team-switch-e2e-") as temp_dir, termmesh() as client:
        root = Path(temp_dir)
        current = client._call("workspace.current") or {}
        workspace_id = str(current.get("workspace_id") or "")
        if not workspace_id:
            raise termmeshError(f"workspace.current returned no id: {current!r}")
        before = [str(row.get("id")) for row in _surfaces(client, workspace_id)]
        if not before:
            raise termmeshError("initial workspace has no terminal surface")
        leader = before[0]
        member = client.new_split("right")
        if not member or member == leader:
            raise termmeshError(f"no distinct member pane: leader={leader} member={member}")
        expected_team = "ws-" + workspace_id.replace("-", "").lower()[:8]
        focus_before = _focus(client, workspace_id)

        on = _switch(
            client, workspace_id=workspace_id, action="on", leader_panel_id=leader,
            members=[{"panel_id": member, "name": "local-1"}],
        )
        try:
            if on.get("team_name") != expected_team or on.get("state") != "on" or on.get("saved") is not True:
                raise termmeshError(f"switch did not make the workspace team: {on!r}")
            members = {row.get("name"): row.get("panel_id") for row in on.get("members") or []}
            if members != {"local-1": member}:
                raise termmeshError(f"switch adopted the wrong members: {on!r}")
            if _focus(client, workspace_id) != focus_before:
                raise termmeshError("turning the switch on moved focus")

            # The member resolves its team from its own workspace id.
            status = _run_in_surface(client, member, f"{tm} status", root / "member.status")
            if expected_team not in status:
                raise termmeshError(f"member pane did not resolve team {expected_team}: {status!r}")

            inbox = root / "member.inbox"
            # Canonical mode caps a line at 1024 bytes; a delegated task is
            # longer, so the capture reads without line editing.
            client.send_surface(member, f"stty -icanon -echo; cat > {shlex.quote(str(inbox))}\n")
            _wait_text(inbox)
            # `send` delivers to the adopted pane; it records no task, so the
            # card, reply and wait below go through `delegate`.
            note = f"e2e-note-{uuid.uuid4().hex[:8]}"
            _run_in_surface(
                client, leader, f"{tm} send local-1 {shlex.quote('switch note ' + note)}",
                root / "leader.send",
            )
            _wait_contains(inbox, note)
            token = f"e2e-{uuid.uuid4().hex[:8]}"
            delegated = _run_in_surface(
                client, leader, f"{tm} delegate local-1 {shlex.quote('switch instruction ' + token)}",
                root / "leader.delegate",
            )
            try:
                _wait_contains(inbox, token)
            except termmeshError as error:
                tasks = (client._call("team.task.list", {"team_name": expected_team}) or {}).get("tasks") or []
                raise termmeshError(
                    f"delegated text never reached the member: delegate={delegated!r} "
                    f"tasks={json.dumps(tasks)[:1200]}"
                ) from error
            client.send_key_surface(member, "ctrl-c")

            tasks = (client._call("team.task.list", {"team_name": expected_team}) or {}).get("tasks") or []
            cards = [task for task in tasks if task.get("assignee") == "local-1"]
            if not cards:
                raise termmeshError(f"delegate left no review board card: {delegated!r} tasks={json.dumps(tasks)[:800]}")

            reply = _run_in_surface(
                client, member,
                f"{tm} reply $'STATUS: DONE\\nSUMMARY: switch reply {token}'",
                root / "member.reply",
            )
            if "error" in reply.lower() and "ok" not in reply.lower():
                raise termmeshError(f"member reply failed: {reply!r}")

            waited = _run_in_surface(
                client, leader, f"{tm} wait --timeout 30 --mode any --tasks {shlex.quote(str(cards[-1].get('id')))}", root / "leader.wait", timeout=45.0
            )
            if "local-1" not in waited:
                raise termmeshError(f"leader wait did not see local-1: {waited!r}")

            tasks = (client._call("team.task.list", {"team_name": expected_team}) or {}).get("tasks") or []
            card = next((task for task in tasks if task.get("id") == cards[-1].get("id")), None)
            if not card or card.get("status") not in ("review_ready", "completed"):
                raise termmeshError(f"card did not record the reply: {json.dumps(card)[:800]}")
            if token not in json.dumps(card):
                raise termmeshError(f"card does not carry the reply text: {json.dumps(card)[:800]}")

            # The reply's own output keeps the pane "working" until the pane
            # has been quiet for the activity window.
            deadline = time.time() + 20.0
            while True:
                state = _switch(client, workspace_id=workspace_id, action="state")
                badges = {row.get("name"): row.get("badge") for row in state.get("members") or []}
                if badges.get("local-1") in ("done", "waiting"):
                    break
                if badges.get("local-1") != "working" or time.time() > deadline:
                    raise termmeshError(f"unexpected member badge after the reply: {state!r}")
                time.sleep(0.5)
            if _focus(client, workspace_id) != focus_before:
                raise termmeshError("send, reply or wait moved focus")

            # Off without force keeps the team while a task is unfinished. An
            # unassigned task stays queued, whatever the card above became.
            client._call("team.task.create", {"team_name": expected_team, "title": f"e2e-open-{token}"})
            try:
                refused = _switch(client, workspace_id=workspace_id, action="off")
            except termmeshError as error:
                if error.code != "unfinished_tasks" or not (error.data or {}).get("unfinished"):
                    raise
            else:
                raise termmeshError(f"switch turned off over an unfinished task: {refused!r}")
            kept = _switch(client, workspace_id=workspace_id, action="state")
            if kept.get("state") != "on" or kept.get("saved") is not True or not kept.get("unfinished"):
                raise termmeshError(f"a refused off changed the switch: {kept!r}")
        finally:
            off = _switch(client, workspace_id=workspace_id, action="off", force=True)

        if off.get("state") != "off" or off.get("saved") is not False:
            raise termmeshError(f"switch did not turn off: {off!r}")
        after = {str(row.get("id")) for row in _surfaces(client, workspace_id)}
        if not {leader, member} <= after:
            raise termmeshError(f"turning the switch off closed a pane: before={[leader, member]} after={after}")
        if _focus(client, workspace_id) != focus_before:
            raise termmeshError("turning the switch off moved focus")

    print("PASS: workspace team switch adopts panes, routes send/reply/wait through ws team, keeps focus and panes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
