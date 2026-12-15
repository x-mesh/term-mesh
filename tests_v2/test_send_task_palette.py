#!/usr/bin/env python3
"""The command palette's Send Task sheet delegates one task to workspace members.

A workspace team of two member panes (the review board switch, through its
debug command). With the switch on the palette offers Send Task, and running
it opens the sheet; the sheet, driven over the debug socket, sends one task
to both members. Each member
pane receives it, each gets a card, and the two cards share one `wave_id`,
which is what groups them into one dispatch card on the review board. A
second task claiming a file inside the first task's owned folder is warned
about before it is sent, and Cancel closes that sheet without sending. A
task cancelled while its first request is still out asks before closing,
counting that request as still sending and then, once its answer lands, as
sent, and the member not yet sent to never gets it. A
further task goes to both members after one member's pane has closed: the sheet
stays open naming the failed member, and Cancel then asks before closing
because the other member already has the task. Nothing moves focus.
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
            if _focus(client, workspace_id) != focus_before:
                raise termmeshError("the overlap warning moved focus")

            # Cancel while the first request is out (held 3 s by the debug delay).
            held = f"e2e-{uuid.uuid4().hex[:8]}"
            _send(
                client, workspace_id, window_id,
                task=f"Held task {held}", recipients=["local-1", "local-2"], send_delay_ms=3000,
            )
            _sheet(client, workspace_id, "submit")
            time.sleep(0.5)
            _sheet(client, workspace_id, "cancel")
            still = _wait(
                lambda: _sheet(client, workspace_id, "state").get("close_confirmation"), "the in-flight confirmation"
            )
            if still != {"sent": 0, "in_flight": 1}:
                raise termmeshError(f"Cancel did not warn about the request still out: {still!r}")
            if not _sheet(client, workspace_id, "state").get("presented"):
                raise termmeshError("Cancel closed the sheet while a request was out")
            landed = _wait(
                lambda: (lambda c: c if c and c.get("in_flight") == 0 else None)(
                    _sheet(client, workspace_id, "state").get("close_confirmation")
                ),
                "the confirmation to follow the landed answer", timeout=20.0,
            )
            if landed != {"sent": 1, "in_flight": 0}:
                raise termmeshError(f"the confirmation did not count the landed request as sent: {landed!r}")
            _wait(lambda: held in _read(inboxes["local-1"]), "the held task in local-1's pane", timeout=20.0)
            if held in _read(inboxes["local-2"]):
                raise termmeshError("the member not yet sent to got the task after Cancel")
            _sheet(client, workspace_id, "close")
            _wait(lambda: not _sheet(client, workspace_id, "state").get("presented"), "the sheet to close after Close")

            # One recipient fails: its pane closes after the sheet was filled,
            # which takes the member out of the team before Send is pressed.
            partial = f"e2e-{uuid.uuid4().hex[:8]}"
            _send(
                client, workspace_id, window_id,
                task=f"Partial task {partial}", recipients=["local-1", "local-2"],
            )
            client.send_key_surface(second, "ctrl-c")
            client.close_surface(second)

            def members():
                state = client._call("debug.workspace_team_switch", {"workspace_id": workspace_id, "action": "state"}) or {}
                names = [row.get("name") for row in state.get("members") or []]
                return names if "local-2" not in names else None

            _wait(members, "local-2 to leave the team after its pane closed", timeout=20.0)
            # Closing the pane may itself move focus; the sheet must not move it further.
            focus_before = _focus(client, workspace_id)
            _sheet(client, workspace_id, "submit")
            outcomes = _wait(
                lambda: _sheet(client, workspace_id, "state").get("outcomes"), "the partial send outcomes", timeout=40.0
            )
            by_name = {row.get("name"): row for row in outcomes}
            if not (by_name.get("local-1") or {}).get("task_id") or not (by_name.get("local-2") or {}).get("error"):
                raise termmeshError(f"expected local-1 sent and local-2 failed: {outcomes!r}")
            state = _sheet(client, workspace_id, "state")
            if not state.get("presented"):
                raise termmeshError(f"the sheet closed although a recipient failed: {state!r}")
            shown = state.get("failures_shown") or []
            if not any(line.startswith("local-2:") for line in shown):
                raise termmeshError(f"the sheet does not show which member failed: {shown!r}")
            _wait(lambda: partial in _read(inboxes["local-1"]), "the partial task in local-1's pane", timeout=20.0)

            # local-1 has the task, so Cancel asks before closing.
            _sheet(client, workspace_id, "cancel")
            confirmation = _wait(
                lambda: _sheet(client, workspace_id, "state").get("close_confirmation"), "the close confirmation"
            )
            if confirmation != {"sent": 1, "in_flight": 0}:
                raise termmeshError(f"Cancel did not ask about the one member already sent to: {confirmation!r}")
            if not _sheet(client, workspace_id, "state").get("presented"):
                raise termmeshError("Cancel closed the sheet without asking")
            _sheet(client, workspace_id, "close")
            _wait(lambda: not _sheet(client, workspace_id, "state").get("presented"), "the sheet to close after Close")
            client.send_key_surface(first, "ctrl-c")
            if _focus(client, workspace_id) != focus_before:
                raise termmeshError("the partial send moved focus")
        finally:
            client._call("debug.workspace_team_switch", {"workspace_id": workspace_id, "action": "off", "force": True})

    print("PASS: Send Task delegates one dispatch to workspace members, warns on owned-file overlap, "
          "keeps the sheet open on a failed member, asks before closing after a partial send, keeps focus")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
