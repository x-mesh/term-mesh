#!/usr/bin/env python3
"""
E2E: file.copy lands a file in a pane's current directory.

Covers a Mac file sent into a pane, a file copied from one pane into another
(relative to the source pane's directory), the no-overwrite rename, and the
error codes for a missing file, a folder, and an unknown pane.

Remote panes need a configured peer and are not covered here.

Usage:
    python3 tests_v2/test_file_copy.py
"""

import os
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from termmesh import termmesh, termmeshError


def _copy_when_ready(client: termmesh, params: dict, timeout: float = 10.0) -> dict:
    """A pane reports its directory a moment after the shell's first prompt."""
    deadline = time.time() + timeout
    while True:
        try:
            return client._call("file.copy", params, timeout_s=60.0)
        except termmeshError as e:
            if getattr(e, "code", None) != "unavailable" or time.time() > deadline:
                raise
            time.sleep(0.3)


def _expect_error(client: termmesh, params: dict, code: str) -> None:
    try:
        client._call("file.copy", params)
    except termmeshError as e:
        if getattr(e, "code", None) != code:
            raise AssertionError(f"expected {code}, got {e}")
        return
    raise AssertionError(f"expected {code}, call succeeded")


def main() -> int:
    socket_path = os.environ.get("TERMMESH_SOCKET") or os.environ.get("TERMMESH_SOCKET_PATH") or None
    client = termmesh(socket_path)
    client.connect()

    root = Path(tempfile.mkdtemp(prefix="tm-file-copy-"))
    dir_a, dir_b = root / "a", root / "b"
    dir_a.mkdir()
    dir_b.mkdir()
    (dir_a / "hello.txt").write_text("hello")

    try:
        ws_id = client.new_workspace()
        client.select_workspace(ws_id)
        time.sleep(1.0)
        first = client.list_surfaces()[0][1]
        second = client.new_split("right")
        time.sleep(1.0)
        client.send_surface(first, f"cd {dir_a}\n")
        client.send_surface(second, f"cd {dir_b}\n")
        time.sleep(1.0)

        sent = _copy_when_ready(client, {"path": str(dir_a / "hello.txt"), "to_surface": second})
        assert Path(sent["path"]).name == "hello.txt", sent
        assert (dir_b / "hello.txt").read_text() == "hello"
        assert sent["bytes"] == 5 and sent["host"] == "local", sent

        again = _copy_when_ready(client, {"path": str(dir_a / "hello.txt"), "to_surface": second})
        assert Path(again["path"]).name == "hello-1.txt", again

        back = _copy_when_ready(
            client, {"from_surface": second, "path": "hello-1.txt", "to_surface": first}
        )
        assert Path(back["path"]).name == "hello-1.txt", back
        assert (dir_a / "hello.txt").read_text() == "hello"

        _expect_error(client, {"path": str(dir_a / "missing.txt"), "to_surface": second}, "not_found")
        _expect_error(client, {"path": str(dir_a), "to_surface": second}, "invalid_params")
        _expect_error(client, {"path": str(dir_a / "hello.txt"), "to_surface": "surface:9999"}, "not_found")
        _expect_error(client, {"path": "hello.txt", "to_surface": second}, "invalid_params")

        leftovers = [p.name for p in dir_b.iterdir() if p.name.startswith(".tm-incoming")]
        assert not leftovers, leftovers
    except Exception as e:
        print(f"FAIL: {e}")
        return 1
    finally:
        client.close()

    print("PASS: file.copy")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
