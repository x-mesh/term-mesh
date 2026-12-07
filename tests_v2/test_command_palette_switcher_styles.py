#!/usr/bin/env python3
"""
Regression test: the grouped cmd+p switcher styles (Settings > Switcher Style).

Validates:
- Layout map shows one row per workspace, starts on the current
  workspace, and Right moves its pane cursor onto a surface command.
- Enter on that cursor focuses exactly that surface and closes the palette.
- Tree nests surface rows under their workspace, and Down steps into them.
- Preview shows the selected pane's recent output, read live from its screen.
- Classic list reports no grouped state, so the flat rows stay authoritative.
"""

import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")


def _wait_until(predicate, timeout_s: float = 6.0, interval_s: float = 0.05, message: str = "timeout") -> None:
    start = time.time()
    while time.time() - start < timeout_s:
        if predicate():
            return
        time.sleep(interval_s)
    raise termmeshError(message)


def _palette_visible(client: termmesh, window_id: str) -> bool:
    payload = client._call("debug.command_palette.visible", {"window_id": window_id}) or {}
    return bool(payload.get("visible"))


def _results(client: termmesh, window_id: str) -> dict:
    return client.command_palette_results(window_id=window_id, limit=40)


def _switcher(client: termmesh, window_id: str) -> dict:
    return _results(client, window_id).get("switcher") or {}


def _set_palette_visible(client: termmesh, window_id: str, visible: bool) -> None:
    if _palette_visible(client, window_id) == visible:
        return
    client._call("debug.command_palette.toggle", {"window_id": window_id})
    _wait_until(
        lambda: _palette_visible(client, window_id) == visible,
        message=f"palette visibility did not become {visible}",
    )


def _open_switcher(client: termmesh, window_id: str) -> None:
    _set_palette_visible(client, window_id, False)
    client.activate_app()
    client.simulate_shortcut("cmd+p")
    _wait_until(
        lambda: str(_results(client, window_id).get("mode") or "") == "switcher",
        message="cmd+p did not open switcher mode",
    )


def _press(client: termmesh, combo: str) -> None:
    client.activate_app()
    client.simulate_shortcut(combo)


def _current_surface_id(client: termmesh, workspace_id: str) -> str:
    payload = client._call("surface.current", {"workspace_id": workspace_id}) or {}
    return str(payload.get("surface_id") or "")


def _check_layout_map(client: termmesh, window_id: str, workspace_id: str, surface_ids: list) -> None:
    _open_switcher(client, window_id)
    _wait_until(
        lambda: _switcher(client, window_id).get("style") == "layoutMap",
        message=f"switcher did not report layoutMap: {_results(client, window_id)}",
    )
    state = _switcher(client, window_id)
    kinds = {row.get("kind") for row in state.get("rows") or []}
    if kinds != {"workspace"}:
        raise termmeshError(f"layout map should list only workspace rows, got kinds={kinds} state={state}")
    expected_row = f"ws:{workspace_id}".upper()
    if str(state.get("selected_row_id") or "").upper() != expected_row:
        raise termmeshError(f"layout map should start on the current workspace {expected_row}, got {state}")
    if state.get("selected_command_id") != f"switcher.workspace.{workspace_id.lower()}":
        raise termmeshError(f"with no pane picked, Enter should target the workspace, got {state}")

    _press(client, "right")
    _wait_until(
        lambda: str(_switcher(client, window_id).get("selected_command_id") or "").startswith("switcher.surface."),
        message=f"Right did not move the pane cursor onto a surface: {_switcher(client, window_id)}",
    )
    query = str(_results(client, window_id).get("query") or "")
    if query:
        raise termmeshError(f"Right must not type into the search field, query={query!r}")

    target = str(_switcher(client, window_id).get("selected_command_id")).rsplit(".", 1)[-1]
    if target not in {sid.lower() for sid in surface_ids}:
        raise termmeshError(f"pane cursor picked {target}, not a surface of the current workspace {surface_ids}")

    _press(client, "enter")
    _wait_until(lambda: not _palette_visible(client, window_id), message="Enter did not close the palette")
    _wait_until(
        lambda: _current_surface_id(client, workspace_id).lower() == target,
        message=f"Enter did not focus the picked surface {target}",
    )


def _check_tree(client: termmesh, window_id: str) -> None:
    client.set_command_palette_switcher_style(style="tree")
    _open_switcher(client, window_id)
    _wait_until(
        lambda: _switcher(client, window_id).get("style") == "tree",
        message=f"switcher did not report tree: {_results(client, window_id)}",
    )
    rows = _switcher(client, window_id).get("rows") or []
    if not rows or rows[0].get("kind") != "workspace" or rows[1].get("kind") != "pane":
        raise termmeshError(f"tree should nest pane rows under the first workspace, got {rows[:4]}")
    _press(client, "down")
    _wait_until(
        lambda: _switcher(client, window_id).get("selected_row_id") == rows[1].get("id"),
        message=f"Down did not step into the first pane row: {_switcher(client, window_id)}",
    )
    _set_palette_visible(client, window_id, False)


def _check_preview(client: termmesh, window_id: str, surface_ids: list) -> None:
    marker_surface = surface_ids[1]
    client.send_surface(marker_surface, "echo SWITCHER_PREVIEW_$((6*7))\n")
    client.set_command_palette_switcher_style(style="preview")
    _open_switcher(client, window_id)
    _wait_until(
        lambda: _switcher(client, window_id).get("style") == "preview",
        message=f"switcher did not report preview: {_results(client, window_id)}",
    )
    first = _switcher(client, window_id)
    if str(first.get("preview_panel_id") or "").lower() not in {sid.lower() for sid in surface_ids}:
        raise termmeshError(f"workspace row should preview one of its own panes, got {first}")

    target_row = f"pane:{marker_surface}".upper()
    for _ in range(len(surface_ids) + 2):
        if str(_switcher(client, window_id).get("selected_row_id") or "").upper() == target_row:
            break
        _press(client, "down")
        time.sleep(0.15)
    state = _switcher(client, window_id)
    if str(state.get("selected_row_id") or "").upper() != target_row:
        raise termmeshError(f"could not select the marker pane {target_row}: {state}")
    if str(state.get("preview_panel_id") or "").lower() != marker_surface.lower():
        raise termmeshError(f"preview should follow the selected pane {marker_surface}: {state}")

    _wait_until(
        lambda: any("SWITCHER_PREVIEW_42" in line for line in (_switcher(client, window_id).get("preview_lines") or [])),
        timeout_s=8.0,
        interval_s=0.2,
        message=f"preview never showed the pane's output: {_switcher(client, window_id)}",
    )
    _set_palette_visible(client, window_id, False)


def _check_classic(client: termmesh, window_id: str) -> None:
    client.set_command_palette_switcher_style(style="classic")
    _open_switcher(client, window_id)
    _wait_until(
        lambda: _results(client, window_id).get("switcher") is None,
        message=f"classic list should report no grouped state: {_results(client, window_id)}",
    )
    _set_palette_visible(client, window_id, False)


def main() -> int:
    with termmesh(SOCKET_PATH) as client:
        original = client.command_palette_switcher_style()
        client.activate_app()
        time.sleep(0.2)

        window_id = client.current_window()
        workspace_id = client.new_workspace(window_id=window_id)
        client.select_workspace(workspace_id)
        time.sleep(0.2)
        client.new_split("right")
        client.new_split("down")
        time.sleep(0.3)

        payload = client._call("surface.list", {"workspace_id": workspace_id}) or {}
        surface_ids = [str(row.get("id") or "") for row in payload.get("surfaces") or []]
        if len(surface_ids) < 3:
            raise termmeshError(f"expected three surfaces after two splits: {payload}")

        try:
            client.set_command_palette_switcher_style(style="layoutMap", grouping="workspace")
            _check_layout_map(client, window_id, workspace_id, surface_ids)
            _check_tree(client, window_id)
            _check_preview(client, window_id, surface_ids)
            _check_classic(client, window_id)
        finally:
            _set_palette_visible(client, window_id, False)
            client.set_command_palette_switcher_style(
                style=str(original.get("style") or "preview"),
                grouping=str(original.get("grouping") or "workspace"),
            )
            client.close_workspace(workspace_id)

    print("PASS: grouped switcher styles navigate panes and keep classic rows intact")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
