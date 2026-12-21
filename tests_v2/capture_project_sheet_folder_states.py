#!/usr/bin/env python3
"""Capture the New Project sheet for existing folders a worktree can and cannot come from.

Not an assertion test: it opens the sheet prefilled through the DEBUG
`termMesh.debug.newProjectPrefill` default and saves a screenshot per folder
state, so the verdict, the shared-folder reason and the step marks can be read.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def git(*args: str) -> None:
    subprocess.run(["git", *args], check=True, capture_output=True)


def commit(path: str) -> None:
    git("-C", path, "-c", "user.name=t", "-c", "user.email=t@t",
        "commit", "-q", "--allow-empty", "-m", "init")


def defaults(bundle: str, *args: str) -> None:
    subprocess.run(["defaults", *args[:1], bundle, *args[1:]], check=False, capture_output=True)


def main() -> int:
    bundle = os.environ.get("TERMMESH_BUNDLE_ID", "").strip() or "com.termmesh.app.debug"
    root = f"/tmp/sheet-states-{uuid.uuid4().hex[:6]}"
    os.makedirs(root)
    unborn = os.path.join(root, "unborn")
    os.makedirs(unborn)
    git("init", "-q", unborn)
    outer = os.path.join(root, "outer")
    os.makedirs(outer)
    git("init", "-q", outer)
    commit(outer)
    nested = os.path.join(outer, "nested")
    os.makedirs(nested)
    plain = os.path.join(root, "plain")
    os.makedirs(plain)
    Path(plain, "notes.md").write_text("mine\n")
    repository = os.path.join(root, "repository")
    os.makedirs(repository)
    git("init", "-q", repository)
    commit(repository)

    shots: list[str] = []
    cases = [("unborn", unborn, 0), ("nested", nested, 0), ("nested-review", nested, 2),
             ("plain", plain, 0), ("repository", repository, 0)]
    try:
        with termmesh() as c:
            window = c.current_window()
            for label, directory, step in cases:
                defaults(bundle, "write", "termMesh.debug.newProjectStep", "-int", str(step))
                defaults(bundle, "write", "termMesh.debug.newProjectPrefill", "-dict",
                         "source", "existingFolder", "directory", directory,
                         "isolate", "-bool", "true", "advanced", "-bool", "true")
                time.sleep(0.5)
                c.request_sheet(window, "project")
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline and not c.sheet_state(window).get("attached_sheet"):
                    time.sleep(0.2)
                if not c.sheet_state(window).get("attached_sheet"):
                    raise termmeshError(f"{label}: the Project sheet did not attach")
                time.sleep(3)  # the folder lookup runs after the sheet appears
                shot = c._call("debug.window.screenshot", {
                    "label": f"sheet-{label}", "window_identifier": "attached-sheet",
                }) or {}
                path = shot.get("path")
                if not path or not os.path.isfile(path):
                    raise termmeshError(f"{label}: no screenshot file in {shot!r}")
                shots.append(f"{label}: {path}")
                c.dismiss_sheet(window)
                time.sleep(1)
    finally:
        defaults(bundle, "delete", "termMesh.debug.newProjectPrefill")
        defaults(bundle, "delete", "termMesh.debug.newProjectStep")
        shutil.rmtree(root, ignore_errors=True)

    for line in shots:
        print(f"SHOT {line}")
    if len(shots) != len(cases):
        raise termmeshError("not every state was captured")
    print("PASS: captured the New Project sheet for each folder state")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
