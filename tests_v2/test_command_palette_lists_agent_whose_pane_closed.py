#!/usr/bin/env python3
"""Cmd+P still lists a team agent after its pane closes, as an agent without a pane.

The team keeps the closed pane's id until it notices, and a row filed under
that id belongs to no workspace, so the agent used to appear nowhere. Now the
palette files it under "Agents without a pane".
"""

from __future__ import annotations

import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


TOKEN = uuid.uuid4().hex[:8]
TEAM_NAME = f"test-palette-closed-{TOKEN}"
AGENT_NAME = f"closed{TOKEN}"
AGENT_PREFIX = "switcher.agent."


def _wait(predicate, timeout_s: float = 10.0, interval_s: float = 0.1, message: str = "timeout"):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval_s)
    raise termmeshError(message)


def _visible(c, window_id: str) -> bool:
    return bool((c._call("debug.command_palette.visible", {"window_id": window_id}) or {}).get("visible"))


def _status(c) -> dict:
    return c._call("team.status", {"team_name": TEAM_NAME}) or {}


def _agent_panel(c) -> str | None:
    for agent in _status(c).get("agents") or []:
        if agent.get("name") == AGENT_NAME:
            return agent.get("panel_id")
    return None


def _agent_row(c, window_id: str):
    rows = c.command_palette_results(window_id, limit=24).get("results") or []
    return next((row for row in rows
                 if str(row.get("command_id") or "").startswith(AGENT_PREFIX)
                 and row.get("title") == AGENT_NAME), None)


def main() -> int:
    with termmesh() as c:
        c.activate_app()
        window_id = c.current_window()
        c._call("team.create", {
            "team_name": TEAM_NAME,
            "leader_mode": "repl",
            "skip_runbook_init_prompt": True,
            "agents": [{
                "name": AGENT_NAME,
                "cli": "codex",
                "model": "sonnet",
                "agent_type": "worker",
                "color": "green",
            }],
        })
        try:
            panel_id = str(_wait(lambda: _agent_panel(c), timeout_s=20, message="the agent got no pane"))
            c._call("surface.close", {"surface_id": panel_id})
            time.sleep(1.0)
            if not any(a.get("name") == AGENT_NAME for a in _status(c).get("agents") or []):
                print("SKIP: closing the pane removed the agent from its team, so nothing is left to list")
                return 0

            if _visible(c, window_id):
                c._call("debug.command_palette.toggle", {"window_id": window_id})
                _wait(lambda: not _visible(c, window_id), message="palette did not close")
            c.simulate_shortcut("cmd+p")
            _wait(lambda: str(c.command_palette_results(window_id).get("mode") or "") == "switcher",
                  message="cmd+p did not open the switcher")
            c._call("debug.command_palette.set_query", {"window_id": window_id, "query": AGENT_NAME})
            row = None
            deadline = time.time() + 10
            while row is None and time.time() < deadline:
                row = _agent_row(c, window_id)
                time.sleep(0.2)
            if row is None:
                rows = c.command_palette_results(window_id, limit=24).get("results") or []
                raise termmeshError(
                    f"no agent row for {AGENT_NAME} after its pane closed: rows={rows!r} status={_status(c)!r}"
                )
            if str(row.get("command_id") or "").lower().endswith(panel_id.lower()):
                raise termmeshError(f"the row still points at the closed pane: {row!r}")
        finally:
            try:
                if _visible(c, window_id):
                    c._call("debug.command_palette.toggle", {"window_id": window_id})
            except Exception:
                pass
            try:
                c._call("team.destroy", {"team_name": TEAM_NAME})
            except Exception:
                pass

    print(f"PASS: Cmd+P lists {AGENT_NAME} without a pane after its pane closed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
