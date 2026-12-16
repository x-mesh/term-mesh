#!/usr/bin/env python3
"""
E2E test for the bundled Claude Code plugin that replaced Resources/bin/claude.

Validates, without a real claude:
1) a new pane's CLAUDE_CODE_PLUGIN_DIRS ends with this bundle's claude-plugin,
   which carries the term-mesh-cli skill
2) the plugin's run.sh, called with a pane environment, maps the session on
   session-start, notifies on notification, and consumes the mapping on stop
3) run.sh changes nothing for headless runs (CLAUDE_CODE_ENTRYPOINT=sdk-cli),
   team panes (TERMMESH_TEAM_AGENT=1), and TERMMESH_CLAUDE_HOOKS_DISABLED=1
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from termmesh import termmesh, termmeshError


def fail(message: str) -> int:
    print(f"FAIL: {message}")
    return 1


def read_pane_env(client: termmesh, surface_id: str, out_path: Path, timeout: float = 10.0) -> list[str]:
    """Has the pane's own shell write the variables this test needs."""
    client.send_surface(
        surface_id,
        f"{{ echo \"$TERMMESH_APP_BIN\"; echo \"$CLAUDE_CODE_PLUGIN_DIRS\"; }} > '{out_path}.tmp'"
        f" && mv '{out_path}.tmp' '{out_path}'\\n",
    )
    deadline = time.time() + timeout
    while time.time() < deadline:
        if out_path.exists():
            return out_path.read_text(encoding="utf-8").splitlines()
        time.sleep(0.1)
    raise RuntimeError("the pane shell did not report its environment")


def run_plugin_hook(run_sh: Path, event: str, payload: dict, env: dict[str, str]) -> None:
    proc = subprocess.run(
        [str(run_sh), event],
        input=json.dumps(payload),
        text=True,
        capture_output=True,
        env=env,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"run.sh {event} failed:\nexit={proc.returncode}\n"
            f"stdout={proc.stdout}\nstderr={proc.stderr}"
        )


def load_sessions(state_path: Path) -> dict:
    if not state_path.exists():
        return {}
    with state_path.open("r", encoding="utf-8") as f:
        return json.load(f).get("sessions") or {}


def wait_for_notification_count(client: termmesh, minimum: int, timeout: float = 4.0) -> list[dict]:
    deadline = time.time() + timeout
    items: list[dict] = []
    while time.time() < deadline:
        items = client.list_notifications()
        if len(items) >= minimum:
            return items
        time.sleep(0.05)
    return items


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="termmesh_claude_plugin_"))
    state_path = tmp / "claude_hook_state.json"
    project_dir = tmp / "project"
    project_dir.mkdir()

    try:
        with termmesh() as client:
            client.set_app_focus(False)
            client.clear_notifications()

            workspace_id = client.new_workspace()
            client.select_workspace(workspace_id)
            surfaces = client.list_surfaces(workspace_id)
            if not surfaces:
                return fail("Expected at least one surface in new workspace")
            surface_id = next((s for s in surfaces if s[2]), surfaces[0])[1]

            lines = read_pane_env(client, surface_id, tmp / "pane-env.txt")
            if len(lines) < 2 or not lines[0]:
                return fail(f"Expected TERMMESH_APP_BIN and CLAUDE_CODE_PLUGIN_DIRS, got {lines!r}")
            app_bin, plugin_dirs = lines[0], lines[1]
            plugin_root = Path(app_bin).parent / "claude-plugin"
            if plugin_dirs.split(":")[-1] != str(plugin_root):
                return fail(f"CLAUDE_CODE_PLUGIN_DIRS={plugin_dirs!r} does not end with {plugin_root}")
            run_sh = plugin_root / "hooks" / "run.sh"
            if not os.access(run_sh, os.X_OK):
                return fail(f"{run_sh} is missing or not executable")
            cli_skill = plugin_root / "skills" / "term-mesh-cli" / "SKILL.md"
            if not cli_skill.is_file():
                return fail(f"{cli_skill} is missing; the plugin carries the term-mesh-cli skill")

            base_env = {
                "PATH": f"{app_bin}:/usr/bin:/bin",
                "HOME": os.environ.get("HOME", ""),
                "TERMMESH_SOCKET_PATH": client.socket_path,
                "TERMMESH_WORKSPACE_ID": workspace_id,
                "TERMMESH_SURFACE_ID": surface_id,
                "TERMMESH_CLAUDE_HOOK_STATE_PATH": str(state_path),
            }

            # Runs term-mesh must not hear about: nothing is mapped or notified.
            for skip in (
                {"CLAUDE_CODE_ENTRYPOINT": "sdk-cli"},
                {"TERMMESH_TEAM_AGENT": "1"},
                {"TERMMESH_CLAUDE_HOOKS_DISABLED": "1"},
            ):
                skipped_session = f"skip-{uuid.uuid4().hex}"
                env = {**base_env, **skip}
                run_plugin_hook(run_sh, "session-start",
                                {"session_id": skipped_session, "cwd": str(project_dir)}, env)
                run_plugin_hook(run_sh, "notification",
                                {"session_id": skipped_session, "message": "x", "type": "permission"}, env)
                if skipped_session in load_sessions(state_path):
                    return fail(f"session-start mapped a session with {skip}")
                time.sleep(0.3)
                if client.list_notifications():
                    return fail(f"notification was delivered with {skip}")

            session_id = f"sess-{uuid.uuid4().hex}"
            env = {**base_env, "CLAUDE_CODE_ENTRYPOINT": "cli"}
            run_plugin_hook(run_sh, "session-start",
                            {"session_id": session_id, "cwd": str(project_dir)}, env)
            row = load_sessions(state_path).get(session_id)
            if not row:
                return fail("Expected a mapped session after session-start")
            if row.get("workspaceId") != workspace_id or row.get("surfaceId") != surface_id:
                return fail(f"Mapped session points elsewhere: {row!r}")

            run_plugin_hook(run_sh, "notification",
                            {"session_id": session_id, "message": "Please approve", "type": "permission"}, env)
            items = wait_for_notification_count(client, minimum=1)
            if not any(i.get("subtitle") == "Permission" and i.get("surface_id") == surface_id for i in items):
                return fail(f"Expected a Permission notification on the pane, got {items!r}")

            run_plugin_hook(run_sh, "stop", {"session_id": session_id}, env)
            items = wait_for_notification_count(client, minimum=2)
            if not any(i.get("subtitle") == "Completed" and i.get("surface_id") == surface_id for i in items):
                return fail(f"Expected a Completed notification on the pane, got {items!r}")
            if session_id in load_sessions(state_path):
                return fail("Expected stop to consume the session mapping")

            print("PASS: bundled Claude Code plugin hooks reach term-mesh only from interactive pane sessions")
            return 0

    except (termmeshError, RuntimeError) as exc:
        return fail(str(exc))
    finally:
        for path in sorted(tmp.rglob("*"), reverse=True):
            try:
                path.rmdir() if path.is_dir() else path.unlink()
            except OSError:
                pass
        try:
            tmp.rmdir()
        except OSError:
            pass


if __name__ == "__main__":
    raise SystemExit(main())
