#!/usr/bin/env python3
"""An existing folder that cannot give agents worktrees stops with its reason.

Creating a Project from a folder with files but no repository, or from a
repository with no commit yet, used to stop with only "Could not create the
project team.". The sheet now lets agents share such a folder; this drives the
creation flow directly, past the sheet, so the run itself must name the reason
and leave the folder as it was. A shared folder and a real repository still
start.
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


def wait(getter, operation_id: str, seconds: float) -> dict:
    deadline = time.monotonic() + seconds
    last: dict = {}
    while time.monotonic() < deadline:
        last = getter(operation_id)
        if last.get("state") not in ("running", None):
            return last
        time.sleep(0.2)
    raise termmeshError(f"operation {operation_id} did not settle: {last!r}")


def main() -> int:
    root = f"/tmp/existing-worktrees-{uuid.uuid4().hex[:6]}"

    def folder(label: str) -> str:
        path = os.path.join(root, label)
        os.makedirs(path)
        Path(path, "notes.md").write_text("mine\n")
        return path

    plain_shared = folder("plain-shared")
    plain_isolated = folder("plain-isolated")
    unborn = folder("unborn")
    git("init", "-q", unborn)
    repository = folder("repository")
    git("init", "-q", repository)
    git("-C", repository, "-c", "user.name=t", "-c", "user.email=t@t",
        "commit", "-q", "--allow-empty", "-m", "init")
    # A folder inside a repository with a commit: worktrees cut from the
    # outer repository would put the agents at its root, not in this folder.
    outer = os.path.join(root, "outer")
    os.makedirs(outer)
    git("init", "-q", outer)
    git("-C", outer, "-c", "user.name=t", "-c", "user.email=t@t",
        "commit", "-q", "--allow-empty", "-m", "init")
    nested = os.path.join(outer, "nested")
    os.makedirs(nested)
    Path(nested, "notes.md").write_text("mine\n")

    # (folder, isolate, expected state, text the error must contain)
    cases = [
        (plain_shared, False, "created", None),
        (plain_isolated, True, "failed", "is not a Git repository"),
        (unborn, True, "failed", "could not be made"),
        (repository, True, "created", None),
        (nested, True, "failed", "inside the repository"),
    ]
    failures: list[str] = []
    try:
        with termmesh() as c:
            for directory, isolate, expected, reason in cases:
                label = os.path.basename(directory)
                name = f"exw-{label}-{uuid.uuid4().hex[:4]}"
                attempt = c.debug_project_creation_attempt(
                    name=name, directory=directory, roles=["executor"],
                    leader_cli="repl", leader_model="", isolate=isolate,
                )
                status = wait(c.debug_project_creation_status,
                              str(attempt["operation_id"]), 90)
                state, error = status.get("state"), status.get("error") or ""
                if state != expected:
                    failures.append(f"{label}: expected {expected}, got {state} ({error})")
                if reason and reason not in error:
                    failures.append(f"{label}: error does not name the reason: {error!r}")
                if not Path(directory, "notes.md").exists():
                    failures.append(f"{label}: notes.md is gone")
                if state == "created":
                    deleted = c.debug_project_delete(name)
                    wait(c.debug_project_delete_status, str(deleted["operation_id"]), 30)
                    # Agent worktrees go away after the delete settles; the
                    # source repository has to outlive that, or they stay.
                    paths = [item["path"] for item in status.get("checkouts") or []
                             if item.get("path") and item["path"] != directory]
                    deadline = time.monotonic() + 30
                    while time.monotonic() < deadline and any(os.path.exists(x) for x in paths):
                        time.sleep(0.5)
                    for leftover in [x for x in paths if os.path.exists(x)]:
                        print(f"WARN: {label}: agent worktree left after delete: {leftover}")
    finally:
        shutil.rmtree(root, ignore_errors=True)

    if failures:
        raise termmeshError("; ".join(failures))
    print("PASS: existing folders that cannot have worktrees stop with their reason")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
