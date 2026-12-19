#!/usr/bin/env python3
"""Every window's workspaces survive a relaunch, each window comes back on its
own with its selection and frame, and the window that was active stays active.

Each window used to save the session on its own, so the last window to save
won and an update lost the other windows' workspaces. Restoring them into
their own windows then let a restored window take key from the one that was
active when the session was saved: its first terminal asked for focus after
the restore had made the saved window key.

With three windows, each holding two workspaces:

1. The launch window is active. The saved session holds each window's
   workspaces under a window index of its own and selects the active
   window's workspace. The test writes a different frame for each window
   into the session. After the relaunch, each window holds exactly its own
   workspaces, selects the same one, has the frame written for it, and the
   launch window stays the active one.
2. A relaunch with no focus change saves the launch window as active again.
3. The last window is active; after a relaunch it stays the active one.
4. The middle window is active; after a relaunch it stays the active one.
5. The launch window and the last window were saved on a display that is
   gone: the test writes frames past every screen for them. After the
   relaunch both are on a screen, not where AppKit pulls the written frame
   (against the nearest screen edge), and the middle window is at the frame
   written for it.
6. The middle window is closed. The running app saves the session at once
   without the closed window's workspaces and with every workspace of the
   other two, each window's under its own index; after a relaunch those two
   come back under window indexes 0 and 1, and the closed window's
   workspaces stay gone.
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
# New windows can all open at the same frame, as they do on the test Macs,
# so the test writes a frame of its own for each window, inside the screen
# area so AppKit does not move it, in steps of this far in from the screen's
# top left corner. Where a window starts carries over between runs, so each
# window takes the first step that is not where it already is.
PLACED_FRAME_STEP = 40.0
# Far past every screen, as a window's saved frame is once its display is
# unplugged.
OFF_SCREEN_SHIFT = 100_000.0
# The key steal arrived about 100 ms after the restore made the saved window
# key; watching a few seconds past the terminals attaching covers it.
ACTIVE_WINDOW_WATCH_S = 3.0
# Closing a window saves the session at once; the next periodic save is up
# to 30 s away, so a save inside this window can only be the close's own.
CLOSE_SAVE_TIMEOUT_S = 3.0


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


def screen_of(row: dict) -> list:
    frame = row.get("screen_frame")
    if not isinstance(frame, list) or len(frame) != 4:
        fail(f"window.list gave no screen area for window {row.get('id')}: {row!r}")
    return [float(v) for v in frame]


def same_frame(a: list, b: list) -> bool:
    return all(abs(x - y) <= FRAME_TOLERANCE for x, y in zip(a, b))


def saved_frame(entry: dict) -> list:
    frame = entry.get("frame") or {}
    try:
        return [float(frame[k]) for k in ("x", "y", "width", "height")]
    except (KeyError, TypeError, ValueError):
        fail(f"saved window has no frame: {entry!r}")


def free_frame(screen: list, current: list, taken: list) -> list:
    """A frame inside `screen` for a window now at `current`: neither where
    it already is, which would prove nothing, nor one written for another
    window."""
    left, bottom, screen_width, screen_height = screen
    width, height = min(current[2], screen_width), min(current[3], screen_height)
    for step in range(1, 40):
        shift = PLACED_FRAME_STEP * step
        frame = [
            left + min(shift, screen_width - width),
            bottom + max(screen_height - height - shift, 0.0),
            width, height,
        ]
        if not same_frame(frame, current) and not any(same_frame(frame, other) for other in taken):
            return frame
    fail(f"no free frame on screen {screen} for a window at {current}")


def edge_clamped(frame: list, screen: list) -> list:
    """Where AppKit puts a window shown with `frame` past every screen:
    against the nearest edge of `screen`, as measured on the test Macs. The
    app is meant to drop such a saved frame and keep the window's default."""
    left, bottom, screen_width, screen_height = screen
    x, y, width, height = frame
    return [
        min(max(x, left), left + screen_width - width),
        min(max(y, bottom), bottom + screen_height - height),
        width, height,
    ]


def check_saved_session(
    expected: dict, active: frozenset, place_frames: bool, off_screen: tuple, order: list, placed: list,
    screen: list,
) -> None:
    """`expected` maps each window's workspace set to its frame before the
    quit. The saved session must place each set under one window index of
    its own, with no index left empty, and select a workspace of `active`.
    `order` receives the workspace sets in window index order, and `placed`
    the frames written for them; a window index in `off_screen` gets a frame
    past every screen."""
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

    if sorted(by_index) != list(range(len(expected))):
        fail(f"the session used window indexes {sorted(by_index)}, expected 0..{len(expected) - 1}")
    for index, ids in sorted(by_index.items()):
        held = next(h for h in expected if h <= ids)
        if ids != set(held):
            fail(f"window {index} saved workspaces {sorted(ids)}, the window held {sorted(held)}")
        order.append(held)
        if not same_frame(saved_frame(windows[index]), expected[held]):
            fail(f"window {index} saved frame {saved_frame(windows[index])}, the window had {expected[held]}")

    selected = str(session.get("selectedWorkspaceID") or "").lower()
    if selected not in active:
        fail(f"the session selected workspace {selected!r}, not one of the active window's {sorted(active)}")

    if place_frames:
        for index, entry in enumerate(windows):
            frame = free_frame(screen, saved_frame(entry), placed)
            if index in off_screen:
                frame[0] += OFF_SCREEN_SHIFT
            entry["frame"] = dict(zip(("x", "y", "width", "height"), frame))
            placed.append(frame)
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


def relaunch_and_check(
    client: termmesh, rows: dict, active: frozenset, place_frames: bool = False, off_screen: tuple = (),
) -> dict:
    frames = {held: frame_of(row) for held, row in rows.items()}
    selections = {held: str(row.get("selected_workspace_id") or "").lower() for held, row in rows.items()}
    order: list = []
    placed: list = []
    screen = screen_of(next(iter(rows.values()))) if place_frames else []
    client.relaunch(
        while_stopped=lambda: check_saved_session(frames, active, place_frames, off_screen, order, placed, screen)
    )

    restored = wait_for(
        lambda: (lambda found: found if set(found) == set(rows) else None)(windows_by_workspaces(client)),
        30, f"windows holding {[sorted(h) for h in rows]}",
    )
    for held, row in restored.items():
        selected = str(row.get("selected_workspace_id") or "").lower()
        if selected != selections[held]:
            fail(f"window holding {sorted(held)} selects {selected!r}, saved {selections[held]!r}")
    if place_frames:
        expected = dict(zip(order, placed))
    else:
        expected = frames
    gone = {order[index] for index in off_screen}
    for index, held in enumerate(order):
        if place_frames and held not in gone and same_frame(placed[index], frames[held]):
            fail(f"the frame written for window {index} is where it already was, so it proves nothing: {placed[index]}")
    for held, row in restored.items():
        if held in gone:
            clamped = edge_clamped(expected[held], screen)
            if not row.get("on_screen") or same_frame(frame_of(row), clamped):
                fail(f"window holding {sorted(held)} saved off every screen came back at {frame_of(row)}, "
                     f"on_screen={row.get('on_screen')!r}; AppKit's edge clamp of the saved frame is {clamped}")
        elif not same_frame(frame_of(row), expected[held]):
            fail(f"window holding {sorted(held)} came back at {frame_of(row)}, expected {expected[held]}")

    wait_for_terminals(client, restored)
    activate_like_a_user(client)
    check_active_window(client, active)
    return restored


def rewrite_window_indexes(indexes: dict) -> None:
    """Give each workspace set in `indexes` that window index in the saved
    session, keeping the saved windows array as it is."""
    path = session_path()
    session = json.loads(path.read_text())
    found = set()
    for ws in session.get("workspaces") or []:
        wid = str(ws.get("id", "")).lower()
        for held, index in indexes.items():
            if wid in held:
                ws["windowIndex"] = index
                found.add(held)
    if found != set(indexes):
        fail(f"the saved session lacks workspaces {[sorted(h) for h in set(indexes) - found]}")
    path.write_text(json.dumps(session))


def close_window_holding(client: termmesh, held: frozenset) -> None:
    for row in client.list_windows():
        if workspaces_of(client, str(row["id"])) == held:
            count = len(client.list_windows())
            client.close_window(str(row["id"]))
            wait_for(lambda: len(client.list_windows()) == count - 1, 15, f"the window holding {sorted(held)} to close")
            return


def wait_for_session_without(held: frozenset, kept: list) -> None:
    """While the app still runs, the session file drops the closed window's
    workspaces, keeps one window entry per window left, and still holds
    every workspace of those windows, each window's under an index of its
    own, numbered 0..n-1 with no gap where the closed window was."""
    def saved():
        try:
            session = json.loads(session_path().read_text())
        except (OSError, ValueError):
            return None
        by_index: dict = {}
        for ws in session.get("workspaces") or []:
            by_index.setdefault(ws.get("windowIndex"), set()).add(str(ws.get("id", "")).lower())
        ids = frozenset().union(*by_index.values()) if by_index else frozenset()
        windows = session.get("windows")
        if held & ids or not isinstance(windows, list) or len(windows) != len(kept):
            return None
        if set(by_index) != set(range(len(kept))):
            return None
        if sorted(map(sorted, by_index.values())) != sorted(map(sorted, kept)):
            return None
        return session

    wait_for(
        saved, CLOSE_SAVE_TIMEOUT_S,
        f"the session file to drop the closed window's workspaces {sorted(held)} "
        f"and keep the {len(kept)} windows left as windowIndex 0..{len(kept) - 1}, "
        f"each with all its workspaces: {[sorted(k) for k in kept]}",
        step_s=0.1,
    )


def add_window(client: termmesh) -> frozenset:
    window_id = client.new_window()
    first = wait_for(lambda: workspaces_of(client, window_id), 15, "the new window's first workspace")
    client.new_workspace(window_id=window_id, select=False)
    client._call("workspace.select", {"workspace_id": sorted(first)[0], "window_id": window_id})
    return workspaces_of(client, window_id)


def focus_window_holding(client: termmesh, rows: dict, held: frozenset) -> None:
    window_id = str(rows[held]["id"])
    client.focus_window(window_id)
    wait_for(lambda: client.current_window() == window_id, 10, f"the window holding {sorted(held)} to be active")


def main() -> int:
    extra_windows: list = []
    try:
        with termmesh(SOCKET_PATH) as client:
            if len(client.list_windows()) != 1:
                fail(f"expected the runner's single window, found {client.list_windows()!r}")
            launch_window = client.current_window()
            first_extra = client.new_workspace(window_id=launch_window)
            extra_windows.append(add_window(client))
            extra_windows.append(add_window(client))
            middle, last = extra_windows

            rows = windows_by_workspaces(client)
            launch = workspaces_of(client, launch_window)
            windows = [launch, middle, last]
            if (len(rows) != 3 or first_extra.lower() not in launch
                    or any(len(held) != 2 for held in windows)):
                fail(f"arrange gave {[sorted(h) for h in windows]} windows={rows!r}")
            print(f"windows: {[sorted(h) for h in windows]}")

            # 1. The launch window is active.
            focus_window_holding(client, rows, launch)
            rows = relaunch_and_check(client, rows, launch, place_frames=True)
            print("relaunch 1: each window restored on its own at the frame written for it; the launch window stayed active")

            # 2. No focus change: the launch window is saved as active again.
            rows = relaunch_and_check(client, rows, launch)
            print("relaunch 2: the launch window was saved and restored as active again")

            # 3. The last window is active.
            focus_window_holding(client, rows, last)
            rows = relaunch_and_check(client, rows, last)
            print("relaunch 3: the last window stayed active")

            # 4. The middle window is active.
            focus_window_holding(client, rows, middle)
            rows = relaunch_and_check(client, rows, middle)
            print("relaunch 4: the middle window stayed active")

            # 5. The launch window and the last window were on a display
            # that is gone.
            rows = relaunch_and_check(client, rows, middle, place_frames=True, off_screen=(0, 2))
            print("relaunch 5: windows saved off every screen came back on one; the middle window kept its frame")

            # 6. The middle window is closed.
            close_window_holding(client, middle)
            extra_windows.remove(middle)
            rows = windows_by_workspaces(client)
            if set(rows) != {launch, last}:
                fail(f"closing the middle window left {[sorted(h) for h in rows]}")
            wait_for_session_without(middle, kept=[launch, last])
            print("close: the running app saved the session without the closed window's workspaces")
            focus_window_holding(client, rows, last)
            rows = relaunch_and_check(client, rows, last)
            gone = middle & frozenset().union(*windows_by_workspaces(client))
            if gone:
                fail(f"the closed window's workspaces came back: {sorted(gone)}")
            print("relaunch 6: the two windows left came back under indexes 0 and 1, without the closed one's workspaces")

            # 7. The saved window indexes are integers outside the saved
            # windows array.
            client.relaunch(while_stopped=lambda: rewrite_window_indexes({launch: -1, last: 99}))
            restored = wait_for(
                lambda: (lambda found: found if set(found) == {launch, last} else None)(windows_by_workspaces(client)),
                30, f"windows holding {sorted(launch)} and {sorted(last)} after indexes -1 and 99",
            )
            wait_for_terminals(client, restored)
            activate_like_a_user(client)
            check_active_window(client, last)
            print("relaunch 7: windows saved under indexes -1 and 99 came back on their own; the active window stayed active")

            # 8. The next save numbers them 0 and 1 again.
            rows = relaunch_and_check(client, restored, last)
            print("relaunch 8: the next save numbered the windows 0 and 1 again")
    finally:
        if extra_windows:
            try:
                with termmesh(SOCKET_PATH) as client:
                    for held in extra_windows:
                        close_window_holding(client, held)
            except termmeshError:
                pass

    print("PASS: every window's workspaces, selection and frame survive a relaunch, and the active window stays active")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
