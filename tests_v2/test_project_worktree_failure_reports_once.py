#!/usr/bin/env python3
"""A Project whose agent worktree cannot be made reports it once, as its error.

The creation flow already reports the reason (the sheet's progress, the
socket's status). createTeam also put up an "Isolated Worktree Creation
Failed" alert, which for a Project said the same thing again over the window.
This makes the worktree fail by putting a file where its folder must go, then
checks the reason is in the error and no alert is attached to the window.
"""
from __future__ import annotations

import os
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def git(*args: str) -> None:
    subprocess.run(["git", *args], check=True, capture_output=True)


def main() -> int:
    label = f"wtblock-{uuid.uuid4().hex[:6]}"
    repository = os.path.join("/tmp", label)
    os.makedirs(repository)
    git("init", "-q", repository)
    git("-C", repository, "-c", "user.name=t", "-c", "user.email=t@t",
        "commit", "-q", "--allow-empty", "-m", "init")
    # Worktrees go to ~/.term-mesh/worktrees/<repository name>/; a file there
    # makes every one of them fail.
    blocker = Path.home() / ".term-mesh" / "worktrees" / label
    blocker.parent.mkdir(parents=True, exist_ok=True)
    blocker.write_text("not a folder\n")
    try:
        with termmesh() as c:
            window = c.current_window()
            attempt = c.debug_project_creation_attempt(
                name=f"wtb-{uuid.uuid4().hex[:4]}", directory=repository,
                roles=["executor"], leader_cli="repl", leader_model="", isolate=True,
            )
            deadline = time.monotonic() + 90
            status: dict = {}
            while time.monotonic() < deadline:
                status = c.debug_project_creation_status(str(attempt["operation_id"]))
                if status.get("state") not in ("running", None):
                    break
                time.sleep(0.2)
            error = status.get("error") or ""
            if status.get("state") != "failed" or "could not be made" not in error:
                raise termmeshError(f"expected a failed worktree with its reason, got {status!r}")
            time.sleep(1.5)  # the alert is put up asynchronously
            sheet = c.sheet_state(window)
            if sheet.get("attached_sheet"):
                c.dismiss_sheet(window)
                raise termmeshError(f"an alert repeated the failure over the window: {sheet!r}")
    finally:
        blocker.unlink(missing_ok=True)
        subprocess.run(["rm", "-rf", repository], check=False)

    print("PASS: a failed agent worktree is reported once, in the Project's error")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
