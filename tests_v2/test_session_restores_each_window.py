#!/usr/bin/env python3
"""Every window's workspaces survive a relaunch, each window comes back on its
own with its selection and frame, and the window that was active stays active.

Each window used to save the session on its own, so the last window to save
won and an update lost the other windows' workspaces. Restoring them into
their own windows then let a restored window take key from the one that was
active when the session was saved: its first terminal asked for focus after
the restore had made the saved window key.

With two windows, each holding two workspaces:

1. The launch window is active. The saved session holds both windows'
   workspaces under distinct window indexes and selects the active window's
   workspace. The test swaps the two saved frames. After the relaunch, each
   window holds exactly its own workspaces, selects the same one, has the
   other's old frame, and the launch window stays the active one.
2. A relaunch with no focus change saves the launch window as active again.
3. The other window is active; after a relaunch it stays the active one.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
FRAME_TOLERANCE = 2.0
# The key steal arrived about 100 ms after the restore made the saved window
# key; watching a few seconds past the terminals attaching covers it.
ACTIVE_WINDOW_WATCH_S = 3.0


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.25):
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


def session_path() -> Path:
    state_dir = os.environ.get("TERMMESH_E2E_STATE_DIR")
    if not state_dir:
        fail("TERMMESH_E2E_STATE_DIR is not set; run through scripts/run-tests-v2.sh")
    return Path(state_dir) / "session.json"


def workspaces_of(client: termmesh, window_id: str) -> frozenset:
    return frozenset(wid.lower() for _i, wid, _t, _s in client.list_workspaces(window_id=window_id))


def windows_by_workspaces(client: termmesh) -> dict:
    """{frozenset of workspace ids: window row}. Window ids change on every
    launch and `window.list` has no stable order, so a window is known by what
    it holds."""
    out = {}
    for row in client.list_windows():
        out[workspaces_of(client, str(row["id"]))] = row
    return out


def frame_of(row: dict) -> list:
    frame = row.get("frame")
    if not isinstance(frame, list) or len(frame) != 4:
        fail(f"window.list gave no frame for window {row.get('id')}: {row!r}")
    return [float(v) for v in frame]


def same_frame(a: list, b: list) -> bool:
    return all(abs(x - y) <= FRAME_TOLERANCE for x, y in zip(a, b))


def saved_frame(entry: dict) -> list:
    frame = entry.get("frame") or {}
    try:
        return [float(frame[k]) for k in ("x", "y", "width", "height")]
    except (KeyError, TypeError, ValueError):
        fail(f"saved window has no frame: {entry!r}")


def check_saved_session(expected: dict, active: frozenset, swap_frames: bool) -> None:
    """`expected` maps each window's workspace set to its frame before the
    quit. The saved session must place each set under one window index of
    its own and select a workspace of `active`."""
    path = session_path()
    session = json.loads(path.read_text())
    windows = session.get("windows")
    if not isinstance(windows, list) or len(windows) != len(expected):
        fail(f"the session saved {windows!r} as windows, expected {len(expected)} entries")

    by_index: dict = {}
    for ws in session.get("workspaces") or []:
        index = ws.get("windowIndex")
        if index is None:
            index = 0
        by_index.setdefault(index, set()).add(str(ws.get("id", "")).lower())
    for held, _frame in expected.items():
        homes = [i for i, ids in by_index.items() if held & ids]
        if len(homes) != 1 or not held <= by_index[homes[0]]:
            fail(f"the session did not keep workspaces {sorted(held)} under one window index: {by_index!r}")
    if len(by_index) != len(expected):
        fail(f"the session used window indexes {sorted(by_index)} for {len(expected)} windows")

    for index, ids in by_index.items():
        held = next(h for h in expected if h <= ids)
        if not same_frame(saved_frame(windows[index]), expected[held]):
            fail(f"window {index} saved frame {saved_frame(windows[index])}, the window had {expected[held]}")

    selected = str(session.get("selectedWorkspaceID") or "").lower()
    if selected not in active:
        fail(f"the session selected workspace {selected!r}, not one of the active window's {sorted(active)}")

    if swap_frames:
        first, second = windows[0]["frame"], windows[1]["frame"]
        windows[0]["frame"], windows[1]["frame"] = second, first
        path.write_text(json.dumps(session))


def wait_for_terminals(client: termmesh, rows: dict) -> None:
    for held, row in rows.items():
        selected = str(row.get("selected_workspace_id") or "").lower()
        if selected not in held:
            fail(f"window holding {sorted(held)} selects {selected!r}")
        surfaces = client.list_surfaces(selected)
        if not surfaces:
            fail(f"workspace {selected} came back with no surface")
        client.wait_for_terminal_text(surfaces[0][1], timeout_s=20)


def activate_like_a_user(client: termmesh) -> None:
    """The runner starts the app as a plain process, which leaves it inactive,
    and an inactive app has no key window to lose. `open` on the running
    bundle activates it the way a Dock click does: AppKit picks the key window
    itself. `debug.app.activate` is no substitute, as it makes a window key."""
    app_bin = os.environ.get("TERMMESH_APP_BIN")
    if not app_bin:
        fail("TERMMESH_APP_BIN is not set; run through scripts/run-tests-v2.sh")
    bundle = Path(app_bin).resolve().parents[2]
    subprocess.run(["open", str(bundle)], check=True, timeout=30)
    wait_for(
        lambda: any(row.get("key") for row in client.list_windows()),
        15, "the app to become active with a key window",
    )


def check_active_window(client: termmesh, expected: frozenset) -> None:
    """The window holding `expected` is the active one, and stays so after
    every restored terminal has attached."""
    def active_window_holds():
        return workspaces_of(client, client.current_window()) == expected

    wait_for(active_window_holds, 15, f"the window holding {sorted(expected)} to be active")
    deadline = time.time() + ACTIVE_WINDOW_WATCH_S
    while time.time() < deadline:
        current = workspaces_of(client, client.current_window())
        if current != expected:
            fail(f"the active window moved to the one holding {sorted(current)}, expected {sorted(expected)}")
        for row in client.list_windows():
            if row.get("key"):
                held = workspaces_of(client, str(row["id"]))
                if held != expected:
                    fail(f"the window holding {sorted(held)} took key, expected {sorted(expected)}")
        time.sleep(0.2)


def relaunch_and_check(client: termmesh, rows: dict, active: frozenset, swap_frames: bool) -> dict:
    frames = {held: frame_of(row) for held, row in rows.items()}
    selections = {held: str(row.get("selected_workspace_id") or "").lower() for held, row in rows.items()}
    client.relaunch(while_stopped=lambda: check_saved_session(frames, active, swap_frames))

    restored = wait_for(
        lambda: (lambda found: found if set(found) == set(rows) else None)(windows_by_workspaces(client)),
        30, f"windows holding {[sorted(h) for h in rows]}",
    )
    for held, row in restored.items():
        selected = str(row.get("selected_workspace_id") or "").lower()
        if selected != selections[held]:
            fail(f"window holding {sorted(held)} selects {selected!r}, saved {selections[held]!r}")
    if swap_frames:
        (first, second) = list(rows)
        expected = {first: frames[second], second: frames[first]}
    else:
        expected = frames
    for held, row in restored.items():
        if not same_frame(frame_of(row), expected[held]):
            fail(f"window holding {sorted(held)} came back at {frame_of(row)}, expected {expected[held]}")

    wait_for_terminals(client, restored)
    activate_like_a_user(client)
    check_active_window(client, active)
    return restored


def close_window_holding(client: termmesh, held: frozenset) -> None:
    for row in client.list_windows():
        if workspaces_of(client, str(row["id"])) == held:
            client.close_window(str(row["id"]))
            wait_for(lambda: len(client.list_windows()) == 1, 15, "the second window to close")
            return


def main() -> int:
    other_held = None
    try:
        with termmesh(SOCKET_PATH) as client:
            if len(client.list_windows()) != 1:
                fail(f"expected the runner's single window, found {client.list_windows()!r}")
            launch_window = client.current_window()
            first_extra = client.new_workspace(window_id=launch_window)
            second_window = client.new_window()
            other_held = wait_for(lambda: workspaces_of(client, second_window), 15, "the new window's first workspace")
            other_selected = sorted(other_held)[0]
            client.new_workspace(window_id=second_window, select=False)
            client._call("workspace.select", {"workspace_id": other_selected, "window_id": second_window})

            rows = windows_by_workspaces(client)
            launch_held = workspaces_of(client, launch_window)
            other_held = workspaces_of(client, second_window)
            if len(rows) != 2 or first_extra.lower() not in launch_held or len(launch_held) != 2 or len(other_held) != 2:
                fail(f"arrange gave launch={sorted(launch_held)} other={sorted(other_held)} windows={rows!r}")
            print(f"windows: launch={sorted(launch_held)} other={sorted(other_held)}")

            # 1. The launch window is active.
            client.focus_window(launch_window)
            wait_for(lambda: client.current_window() == launch_window, 10, "the launch window to be active")
            rows = relaunch_and_check(client, rows, launch_held, swap_frames=True)
            print("relaunch 1: each window restored on its own; frames swapped; the launch window stayed active")

            # 2. No focus change: the launch window is saved as active again.
            rows = relaunch_and_check(client, rows, launch_held, swap_frames=False)
            print("relaunch 2: the launch window was saved and restored as active again")

            # 3. The other window is active.
            other_id = str(rows[other_held]["id"])
            client.focus_window(other_id)
            wait_for(lambda: client.current_window() == other_id, 10, "the other window to be active")
            relaunch_and_check(client, rows, other_held, swap_frames=False)
            print("relaunch 3: the other window stayed active")
    finally:
        if other_held:
            try:
                with termmesh(SOCKET_PATH) as client:
                    close_window_holding(client, other_held)
            except termmeshError:
                pass

    print("PASS: every window's workspaces, selection and frame survive a relaunch, and the active window stays active")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
