#!/usr/bin/env python3
"""An agent's workspace name outranks the pane's terminal title, not the user's name.

`workspace.rename` with `source: "agent"` stores a name apart from the one the
user typed. While it is set, an OSC 2 title from the pane changes the pane's
own title but not the workspace name. Clearing it hands the name back to the
terminal title, and a name the user set always wins.
"""

import os
import subprocess
import sys
import time
from pathlib import Path
from typing import Callable, Dict, Optional

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_rename_window_workspace_parity import _find_cli_binary


SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")


def _must(cond: bool, msg: str) -> None:
    if not cond:
        raise termmeshError(msg)


def _workspace_row(c: termmesh, ws_id: str) -> Dict:
    payload = c._call("workspace.list") or {}
    for row in payload.get("workspaces") or []:
        if str(row.get("id") or "") == ws_id:
            return row
    raise termmeshError(f"workspace.list missing workspace {ws_id}: {payload}")


def _surface_id(c: termmesh, ws_id: str) -> str:
    rows = (c._call("surface.list", {"workspace_id": ws_id}) or {}).get("surfaces") or []
    _must(len(rows) == 1, f"expected one surface in a new workspace, got {rows}")
    return str(rows[0]["id"])


def _pane_title(c: termmesh, ws_id: str, sid: str) -> str:
    rows = (c._call("surface.list", {"workspace_id": ws_id}) or {}).get("surfaces") or []
    for row in rows:
        if str(row.get("id")) == sid:
            return str(row.get("title") or "")
    raise termmeshError(f"surface.list missing surface {sid}: {rows}")


def _wait(pred: Callable[[], bool], what: str, timeout_s: float = 4.0) -> None:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if pred():
            return
        time.sleep(0.1)
    raise termmeshError(f"timed out waiting for {what}")


def _emit_title(c: termmesh, sid: str, title: str) -> None:
    # Raw text so the backslashes reach printf, which turns them into the
    # escape. The sleep keeps the shell from replacing the title at its next
    # prompt before the assertions read it.
    c._call("surface.send_text", {
        "surface_id": sid,
        "text": f"printf '\\033]2;%s\\007' {title}; sleep 5\n",
    })


def _new_workspace(c: termmesh) -> str:
    created = c._call("workspace.create") or {}
    ws_id = str(created.get("workspace_id") or "")
    _must(bool(ws_id), f"workspace.create returned no workspace_id: {created}")
    c._call("workspace.select", {"workspace_id": ws_id})
    return ws_id


def _expect_error(c: termmesh, params: Dict, what: str) -> None:
    try:
        c._call("workspace.rename", params)
    except termmeshError:
        return
    raise termmeshError(f"workspace.rename accepted {what}: {params}")


def main() -> int:
    stamp = int(time.time() * 1000)
    created: list = []

    with termmesh(SOCKET_PATH) as c:
        try:
            ws_id = _new_workspace(c)
            created.append(ws_id)
            sid = _surface_id(c, ws_id)

            # 1. Unnamed: the terminal title names the workspace.
            free_title = f"osc-free-{stamp}"
            _emit_title(c, sid, free_title)
            _wait(lambda: _workspace_row(c, ws_id).get("title") == free_title,
                  "an unnamed workspace to follow the pane's OSC title")

            # 2. An agent name holds against a new terminal title.
            agent_name = f"agent-{stamp}"
            res = c.rename_workspace(agent_name, workspace=ws_id, source="agent")
            _must(res.get("title") == agent_name, f"rename response title: {res}")
            _must(res.get("agent_title") == agent_name, f"rename response agent_title: {res}")
            _must(res.get("custom_title") is None, f"agent rename must not set custom_title: {res}")

            held_title = f"osc-held-{stamp}"
            time.sleep(5.5)  # let the first sleep finish so the shell takes input
            _emit_title(c, sid, held_title)
            _wait(lambda: _pane_title(c, ws_id, sid) == held_title,
                  "the pane's own title to take the new OSC title")
            row = _workspace_row(c, ws_id)
            _must(row.get("title") == agent_name,
                  f"an OSC title replaced the agent's name: {row}")
            _must(row.get("agent_title") == agent_name, f"workspace.list agent_title: {row}")

            # 3. The user's name outranks the agent's, whichever came first.
            user_name = f"user name {stamp}"
            res = c.rename_workspace(user_name, workspace=ws_id)
            _must(res.get("title") == user_name, f"user rename response: {res}")
            res = c.rename_workspace(f"agent-again-{stamp}", workspace=ws_id, source="agent")
            _must(res.get("title") == user_name,
                  f"an agent rename overrode the user's name: {res}")
            _must(res.get("agent_title") == f"agent-again-{stamp}", f"agent_title kept apart: {res}")
            _must(_workspace_row(c, ws_id).get("custom_title") == user_name, "custom_title in workspace.list")

            # 4. Clearing the agent name hands the workspace back to the terminal title.
            ws2 = _new_workspace(c)
            created.append(ws2)
            sid2 = _surface_id(c, ws2)
            c.rename_workspace(f"agent-two-{stamp}", workspace=ws2, source="agent")
            res = c.clear_agent_workspace_name(workspace=ws2)
            _must(res.get("agent_title") is None, f"clear left an agent_title: {res}")
            back_title = f"osc-back-{stamp}"
            _emit_title(c, sid2, back_title)
            _wait(lambda: _workspace_row(c, ws2).get("title") == back_title,
                  "a cleared workspace to follow the OSC title again")

            # 5. The CLI sets and clears the agent's name the same way.
            cli = _find_cli_binary()
            cli_name = f"cli-agent-{stamp}"
            env = dict(os.environ)
            env.pop("TERMMESH_WORKSPACE_ID", None)

            def run_cli(*args: str) -> subprocess.CompletedProcess:
                return subprocess.run([cli, "--socket", SOCKET_PATH, *args],
                                      capture_output=True, text=True, check=False, env=env)

            proc = run_cli("rename-workspace", "--workspace", ws2, "--by-agent", cli_name)
            _must(proc.returncode == 0, f"rename-workspace --by-agent failed: {proc.stdout}{proc.stderr}")
            row = _workspace_row(c, ws2)
            _must(row.get("agent_title") == cli_name and row.get("custom_title") is None,
                  f"--by-agent must set only the agent's name: {row}")
            proc = run_cli("rename-workspace", "--workspace", ws2, "--by-agent", "--clear")
            _must(proc.returncode == 0, f"--by-agent --clear failed: {proc.stdout}{proc.stderr}")
            _must(_workspace_row(c, ws2).get("agent_title") is None, "--clear left the agent's name")
            proc = run_cli("rename-workspace", "--workspace", ws2, "--clear")
            _must(proc.returncode != 0, "--clear without --by-agent must fail")

            # 6. Malformed requests are refused.
            _expect_error(c, {"workspace_id": ws2, "clear": True}, "clear without source agent")
            _expect_error(c, {"workspace_id": ws2, "source": "agent", "clear": True, "title": "x"}, "clear with a title")
            _expect_error(c, {"workspace_id": ws2, "source": "robot", "title": "x"}, "an unknown source")
        finally:
            for ws in created:
                try:
                    c.close_workspace(ws)
                except termmeshError:
                    pass

    print("PASS: test_workspace_agent_name")
    return 0


if __name__ == "__main__":
    sys.exit(main())
