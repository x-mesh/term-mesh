#!/usr/bin/env python3
"""The command palette's Send Task sheet delegates one task to workspace members.

A workspace team of two member panes (the review board switch, through its
debug command). With the switch on the palette offers Send Task, and running
it opens the sheet; the sheet, driven over the debug socket, sends one task
to both members. Each member
pane receives it, each gets a card, and the two cards share one `wave_id`,
which is what groups them into one dispatch card on the review board. A
second task claiming a file inside the first task's owned folder is warned
about before it is sent, and Cancel closes that sheet without sending. Nothing
moves focus.
"""

from __future__ import annotations

import json
import shlex
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def _wait(predicate, what: str, timeout: float = 15.0, interval: float = 0.1):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        last = predicate()
        if last:
            return last
        time.sleep(interval)
    raise termmeshError(f"timed out waiting for {what}: last={last!r}")


def _read(path: Path) -> str:
    try:
        return path.read_text(errors="replace")
    except OSError:
        return ""


def _surfaces(client: termmesh, workspace_id: str) -> list[dict]:
    payload = client._call("surface.list", {"workspace_id": workspace_id}) or {}
    return list(payload.get("surfaces") or [])


def _focus(client: termmesh, workspace_id: str) -> tuple[str, list[str]]:
    current = client._call("workspace.current") or {}
    focused = [str(row.get("id")) for row in _surfaces(client, workspace_id) if row.get("focused")]
    return str(current.get("workspace_id") or ""), focused


def _sheet(client: termmesh, workspace_id: str, action: str, **params) -> dict:
    return client._call("debug.send_task_sheet", {"workspace_id": workspace_id, "action": action, **params}) or {}


_LAST_PALETTE: dict = {}


def _palette_offers_send_task(client: termmesh, window_id: str) -> bool:
    client._call("debug.command_palette.toggle", {"window_id": window_id})
    try:
        client._call("debug.command_palette.set_query", {"window_id": window_id, "query": ">send task"})

        def ids():
            payload = client._call("debug.command_palette.results", {"window_id": window_id, "limit": 10}) or {}
            _LAST_PALETTE.clear()
            _LAST_PALETTE.update(payload)
            found = [row.get("command_id") for row in payload.get("results") or []]
            return found if "palette.sendTask" in found else None

        try:
            found = _wait(ids, "palette results", timeout=5.0)
        except termmeshError:
            found = []
        return "palette.sendTask" in found
    finally:
        client._call("debug.command_palette.toggle", {"window_id": window_id})


def _open_from_palette(client: termmesh, window_id: str) -> None:
    """Runs the palette's Send Task command the way a person does: query, Return."""
    client._call("debug.command_palette.toggle", {"window_id": window_id})
    client._call("debug.command_palette.set_query", {"window_id": window_id, "query": ">send task"})

    def selected():
        payload = client._call("debug.command_palette.results", {"window_id": window_id, "limit": 10}) or {}
        rows = payload.get("results") or []
        return rows and rows[0].get("command_id") == "palette.sendTask"

    _wait(selected, "Send Task at the top of the palette", timeout=5.0)
    client.simulate_shortcut("enter")


def _send(client: termmesh, workspace_id: str, window_id: str, from_palette: bool = False, **fields) -> list[dict]:
    state = client.sheet_state(window_id)
    if state.get("attached_sheet") and state.get("active_sheet") is None:
        raise termmeshError(f"another sheet is already attached to the window: {state!r}")
    if from_palette:
        _open_from_palette(client, window_id)
    else:
        _sheet(client, workspace_id, "present")
    _wait(lambda: _sheet(client, workspace_id, "state").get("presented"), "the Send Task sheet")
    _sheet(client, workspace_id, "fill", **fields)
    time.sleep(0.5)
    return fields


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="send-task-e2e-") as temp_dir, termmesh() as client:
        root = Path(temp_dir)
        window_id = client.current_window()
        current = client._call("workspace.current") or {}
        workspace_id = str(current.get("workspace_id") or "")
        if not workspace_id:
            raise termmeshError(f"workspace.current returned no id: {current!r}")
        before = [str(row.get("id")) for row in _surfaces(client, workspace_id)]
        if not before:
            raise termmeshError("initial workspace has no terminal surface")
        leader = before[0]
        first = client.new_split("right")
        second = client.new_split("down")
        if len({leader, first, second}) != 3:
            raise termmeshError(f"no three distinct panes: {leader} {first} {second}")
        team = "ws-" + workspace_id.replace("-", "").lower()[:8]

        if _palette_offers_send_task(client, window_id):
            raise termmeshError("the palette offers Send Task while the switch is off")

        on = client._call("debug.workspace_team_switch", {
            "workspace_id": workspace_id, "action": "on", "leader_panel_id": leader,
            "members": [{"panel_id": first, "name": "local-1"}, {"panel_id": second, "name": "local-2"}],
        }) or {}
        try:
            if on.get("team_name") != team or on.get("state") != "on":
                raise termmeshError(f"switch did not make the workspace team: {on!r}")

            inboxes = {}
            for name, pane in (("local-1", first), ("local-2", second)):
                inbox = root / f"{name}.inbox"
                # Canonical mode caps a line at 1024 bytes; a task capsule is longer.
                client.send_surface(pane, f"stty -icanon -echo; cat > {shlex.quote(str(inbox))}\n")
                _wait(inbox.exists, f"{name}'s capture file")
                inboxes[name] = inbox
            focus_before = _focus(client, workspace_id)

            if not _palette_offers_send_task(client, window_id):
                palette = {k: _LAST_PALETTE.get(k) for k in ("visible", "mode", "query", "results")}
                raise termmeshError(f"the palette does not offer Send Task while the switch is on: {palette!r}")

            token = f"e2e-{uuid.uuid4().hex[:8]}"
            _send(
                client, workspace_id, window_id, from_palette=True,
                task=f"Palette task {token}", owned_files="Sources/E2E/",
                recipients=["local-1", "local-2"],
            )
            _sheet(client, workspace_id, "submit")
            outcomes = _wait(
                lambda: _sheet(client, workspace_id, "state").get("outcomes"), "the send outcomes", timeout=40.0
            )
            if len(outcomes) != 2 or any(row.get("error") or not row.get("task_id") for row in outcomes):
                raise termmeshError(f"send did not deliver to both members: {outcomes!r}")
            for name, inbox in inboxes.items():
                try:
                    _wait(lambda: token in _read(inbox), f"the task in {name}'s pane", timeout=20.0)
                except termmeshError as error:
                    raise termmeshError(f"{name} never received the task: {_read(inbox)[-600:]!r}") from error

            tasks = (client._call("team.task.list", {"team_name": team}) or {}).get("tasks") or []
            cards = {row.get("task_id"): None for row in outcomes}
            for task in tasks:
                if task.get("id") in cards:
                    cards[task.get("id")] = task
            if any(card is None for card in cards.values()):
                raise termmeshError(f"a sent task has no card: {json.dumps(tasks)[:1200]}")
            assignees = sorted(card.get("assignee") for card in cards.values())
            waves = {card.get("wave_id") for card in cards.values()}
            if assignees != ["local-1", "local-2"] or len(waves) != 1 or None in waves:
                raise termmeshError(f"cards are not one dispatch: {json.dumps(list(cards.values()))[:1200]}")
            if _focus(client, workspace_id) != focus_before:
                raise termmeshError("sending from the sheet moved focus")

            _send(
                client, workspace_id, window_id,
                task="Overlapping task", owned_files="Sources/E2E/Thing.swift", recipients=["local-1"],
            )
            conflicts = _sheet(client, workspace_id, "state").get("conflicts") or []
            if not set(cards) & {row.get("task_id") for row in conflicts}:
                raise termmeshError(f"overlapping owned files were not warned about: {conflicts!r}")
            # Nothing was sent from this sheet, so Cancel closes it without asking.
            _sheet(client, workspace_id, "cancel")
            _wait(lambda: not _sheet(client, workspace_id, "state").get("presented"), "the sheet to close")
            if _sheet(client, workspace_id, "state").get("close_confirmation") is not None:
                raise termmeshError("Cancel asked to confirm although nothing was sent")
            for pane in (first, second):
                client.send_key_surface(pane, "ctrl-c")
            if _focus(client, workspace_id) != focus_before:
                raise termmeshError("the overlap warning moved focus")
        finally:
            client._call("debug.workspace_team_switch", {"workspace_id": workspace_id, "action": "off", "force": True})

    print("PASS: Send Task delegates one dispatch to workspace members, warns on owned-file overlap, keeps focus")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
