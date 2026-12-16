#!/usr/bin/env python3
"""The plugin's turn-start notice tells Claude sessions about the workspace team.

Two panes; the member pane changes into its own directory. With the review
board switch on, `tm-agent claude-team-notice` run in the leader pane names
the team, says this pane leads it, and lists member `local-1` with its
directory, which `surface.list` now reports. The same session hears nothing
on its next prompt. Run in the member pane it says the pane is `local-1` and
should reply. A SessionStart `--forget` makes the next prompt repeat the
notice. After the switch turns off, the leader's session is told once that
the team is gone.
"""

from __future__ import annotations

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


def _run_in_surface(client: termmesh, surface_id: str, command: str, output: Path, timeout: float = 15.0) -> str:
    done = output.with_suffix(output.suffix + ".done")
    shell = f"{command} > {shlex.quote(str(output))} 2>&1; printf done > {shlex.quote(str(done))}"
    client.send_surface(surface_id, shell + "\n")
    _wait_text(done, timeout=timeout)
    return _wait_text(output)


def _surfaces(client: termmesh, workspace_id: str) -> list[dict]:
    payload = client._call("surface.list", {"workspace_id": workspace_id}) or {}
    return list(payload.get("surfaces") or [])


def _switch(client: termmesh, **params) -> dict:
    return client._call("debug.workspace_team_switch", params) or {}


def _wait_directory(client: termmesh, workspace_id: str, surface_id: str, directory: Path) -> str:
    want = os.path.realpath(directory)
    deadline = time.time() + 15.0
    seen = None
    while time.time() < deadline:
        for row in _surfaces(client, workspace_id):
            if str(row.get("id")) == surface_id:
                seen = row.get("directory")
                if isinstance(seen, str) and os.path.realpath(seen) == want:
                    return seen
        time.sleep(0.1)
    raise termmeshError(f"surface.list never reported {want} for {surface_id}: last={seen!r}")


def main() -> int:
    app_bin = Path(os.environ["TERMMESH_APP_BIN"])
    cli = app_bin.parents[2] / "Contents" / "Resources" / "bin" / "tm-agent"
    if not os.access(cli, os.X_OK):
        raise termmeshError(f"bundled tm-agent is not executable: {cli}")
    tm = shlex.quote(str(cli))

    with tempfile.TemporaryDirectory(prefix="ws-team-notice-e2e-") as temp_dir, termmesh() as client:
        root = Path(temp_dir)
        member_dir = root / "member-kube"
        member_dir.mkdir()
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

        client.send_surface(member, f"cd {shlex.quote(str(member_dir))}\n")
        _wait_directory(client, workspace_id, member, member_dir)

        def notice(surface: str, session: str, name: str) -> str:
            payload = shlex.quote('{"session_id":"' + session + '"}')
            return _run_in_surface(
                client, surface, f"printf %s {payload} | {tm} claude-team-notice", root / name
            )

        leader_session = f"e2e-leader-{uuid.uuid4().hex[:8]}"
        quiet = notice(leader, leader_session, "leader.before")
        if quiet.strip():
            raise termmeshError(f"a workspace without a team produced a notice: {quiet!r}")

        on = _switch(
            client, workspace_id=workspace_id, action="on", leader_panel_id=leader,
            members=[{"panel_id": member, "name": "local-1"}],
        )
        try:
            if on.get("team_name") != expected_team or on.get("state") != "on":
                raise termmeshError(f"switch did not make the workspace team: {on!r}")

            told = notice(leader, leader_session, "leader.on")
            for needle in (
                f"term-mesh team `{expected_team}`, and this pane is its leader",
                "- local-1 [member]",
                member_dir.name,
                "tm-agent delegate <member>",
            ):
                if needle not in told:
                    raise termmeshError(f"leader notice lacks {needle!r}: {told!r}")

            again = notice(leader, leader_session, "leader.again")
            if again.strip():
                raise termmeshError(f"an unchanged team was announced twice: {again!r}")

            # SessionStart (compact, clear, resume) forgets, so the next
            # prompt announces the team again.
            forget_payload = shlex.quote('{"session_id":"' + leader_session + '"}')
            _run_in_surface(
                client, leader, f"printf %s {forget_payload} | {tm} claude-team-notice --forget",
                root / "leader.forget",
            )
            retold = notice(leader, leader_session, "leader.retold")
            if "this pane is its leader" not in retold:
                raise termmeshError(f"a session that started again was not told again: {retold!r}")

            member_told = notice(member, f"e2e-member-{uuid.uuid4().hex[:8]}", "member.on")
            for needle in ("this pane is its member `local-1`", "tm-agent reply"):
                if needle not in member_told:
                    raise termmeshError(f"member notice lacks {needle!r}: {member_told!r}")
        finally:
            off = _switch(client, workspace_id=workspace_id, action="off", force=True)
        if off.get("state") != "off":
            raise termmeshError(f"switch did not turn off: {off!r}")

        gone = notice(leader, leader_session, "leader.off")
        if "no longer a term-mesh team" not in gone:
            raise termmeshError(f"switching off was not announced: {gone!r}")
        if notice(leader, leader_session, "leader.off.again").strip():
            raise termmeshError("switching off was announced twice")

    print("PASS: the team notice names the team, the pane's role and member directories, once per change")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
