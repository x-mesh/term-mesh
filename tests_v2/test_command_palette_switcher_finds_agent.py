#!/usr/bin/env python3
"""Cmd+P finds a team agent's pane by the agent's CLI.

The query is the agent's provider (`codex`). The pane is renamed first, so
its title does not hold the word: only the recipient row the palette joins to
the pane makes it a search word, and with that join removed the query finds no
row. Enter on the row focuses the pane.
"""

from __future__ import annotations

import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


TOKEN = uuid.uuid4().hex[:8]
TEAM_NAME = f"test-palette-agent-{TOKEN}"
AGENT_NAME = f"finder{TOKEN}"
PROVIDER = "codex"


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


def _agent_panel(c) -> str | None:
    status = c._call("team.status", {"team_name": TEAM_NAME}) or {}
    for agent in status.get("agents") or []:
        if agent.get("name") == AGENT_NAME:
            return agent.get("panel_id")
    return None


def _leader_panel(c) -> str | None:
    listing = c._call("team.list", {}) or {}
    teams = listing.get("teams") if isinstance(listing, dict) else listing
    for team in teams or []:
        if team.get("team_name") == TEAM_NAME or team.get("name") == TEAM_NAME:
            return team.get("leader_panel_id")
    return None


def _palette_snapshot(c, window_id: str) -> dict:
    """What Enter acts on: the switcher's selected row, not the top result."""
    state = c.command_palette_results(window_id, limit=24)
    switcher = state.get("switcher") or {}
    return {
        "visible": state.get("visible"),
        "first_responder_in_palette": state.get("first_responder_in_palette"),
        "selected_row_id": switcher.get("selected_row_id"),
        "selected_command_id": switcher.get("selected_command_id"),
        "rows": [row.get("id") for row in switcher.get("rows") or []],
    }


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
                "cli": PROVIDER,
                "model": "sonnet",
                "agent_type": "worker",
                "color": "green",
            }],
        })
        try:
            panel_id = str(_wait(lambda: _agent_panel(c), timeout_s=20, message="the agent got no pane"))
            plain = f"plain-{uuid.uuid4().hex[:6]}"
            c._call("surface.action", {"surface_id": panel_id, "action": "rename", "title": plain})
            time.sleep(0.3)

            if _visible(c, window_id):
                c._call("debug.command_palette.toggle", {"window_id": window_id})
                _wait(lambda: not _visible(c, window_id), message="palette did not close")
            c.simulate_shortcut("cmd+p")
            _wait(lambda: str(c.command_palette_results(window_id).get("mode") or "") == "switcher",
                  message="cmd+p did not open the switcher")
            # Typing races the new agent pane for focus; the query is what this checks.
            c._call("debug.command_palette.set_query", {"window_id": window_id, "query": PROVIDER})
            _wait(lambda: PROVIDER in str(c.command_palette_results(window_id).get("query") or "").lower(),
                  message="the query did not take the provider")

            rows = c.command_palette_results(window_id, limit=24).get("results") or []
            top = rows[0] if rows else {}
            top_id = str(top.get("command_id") or "")
            if not top_id.lower().endswith(panel_id.lower()):
                raise termmeshError(f"the agent's pane {panel_id} is not the top row: {rows!r}")
            if PROVIDER in str(top.get("title") or "").lower():
                raise termmeshError(f"the pane title names the provider, so the test proves nothing: {top!r}")

            # Enter runs the selected row. Only the agent's own row can focus
            # its pane, so a selection on any other row fails here, before Enter.
            before_enter = _palette_snapshot(c, window_id)
            selected = str(before_enter["selected_command_id"] or "")
            if not selected.lower().endswith(panel_id.lower()):
                raise termmeshError(
                    f"the switcher selected another row than the agent's pane {panel_id} "
                    f"before Enter: {before_enter!r}"
                )

            c.simulate_shortcut("enter")
            try:
                _wait(lambda: not _visible(c, window_id), message="Enter did not close the palette")
            except termmeshError:
                raise termmeshError(
                    f"Enter did not close the palette: before Enter {before_enter!r}, "
                    f"now {_palette_snapshot(c, window_id)!r}"
                )
            seen = []

            def focused_agent_pane():
                current = c._call("surface.current", {}) or {}
                row = (str(current.get("workspace_id") or ""), str(current.get("surface_id") or ""))
                if not seen or seen[-1] != row:
                    seen.append(row)
                return row[1].lower() == panel_id.lower()

            # Not _wait: a failing surface.current must surface as itself, not
            # as a focus miss.
            deadline = time.time() + 10.0
            while not focused_agent_pane():
                if time.time() >= deadline:
                    status = c._call("team.status", {"team_name": TEAM_NAME}) or {}
                    raise termmeshError(
                        f"Enter did not focus the agent's pane {panel_id}: focus went "
                        f"{seen!r}; leader pane {_leader_panel(c)}; palette before Enter "
                        f"{before_enter!r}, now visible={_visible(c, window_id)}; "
                        f"team agents {status.get('agents')!r}"
                    )
                time.sleep(0.1)
        finally:
            try:
                c._call("team.destroy", {"team_name": TEAM_NAME})
            except Exception:
                pass

    print(f"PASS: Cmd+P finds agent {AGENT_NAME} by its CLI and focuses its pane")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
