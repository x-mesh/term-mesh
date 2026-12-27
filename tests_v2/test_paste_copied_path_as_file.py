#!/usr/bin/env python3
"""A path copied in a pane pastes as the file on that pane's own machine.

The viewer and the host both hold a file at the same path, with different
content, because that is what used to go wrong: pasting into the relay pane
the path was copied from uploaded the viewer's file.

The path is copied with OSC 52, the way Claude Code and Codex copy.

1. Host path, Paste as File in a local shell: the host's file lands in the
   shell's current directory.
2. Host path, Cmd+V in a local shell: the path is pasted as text.
3. Host path, Cmd+V in the relay pane it came from: text, nothing uploaded.
4. Host path, Cmd+V in a local pane running `claude`: the host's file lands
   in the paste cache and its path is pasted.
5. Local path, Paste as File in the relay pane: the viewer's file lands in
   that shell's current directory.
6. A `~/` path that is wrapped over two lines is found on the host. Pasted
   with the Cmd+Option+V key event; the other steps call the action.

SKIP without the staged remote fixture. The linux group of
scripts/e2e-relay-suite.sh runs it.
"""
from __future__ import annotations

import base64
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import test_remote_pane_end_vs_detach_linux as relay
from termmesh import termmesh, termmeshError

# Answers like `cat`. Built instead of copied from /bin/cat: macOS hides the
# environment of a platform binary, which the daemon reads to tell the pane.
AGENT_SOURCE = """
#include <unistd.h>
int main(void) { char b[4096]; ssize_t n; while ((n = read(0, b, sizeof b)) > 0) write(1, b, n); return 0; }
"""


def _squash(text: str) -> str:
    """Screen text without the line breaks a narrow pane adds."""
    return re.sub(r"\s+", "", text)


def _wait_text(c, pane: str, needle: str, timeout_s: float = 20.0) -> bool:
    return bool(relay._wait(lambda: _squash(needle) in _squash(c.read_terminal_text(pane)), timeout_s))


def _clear(c, pane: str) -> None:
    c.send_surface(pane, "\x15clear\n")
    time.sleep(0.7)


def _copy_in_pane(c, pane: str, text: str) -> None:
    """Have a program in `pane` put `text` on the clipboard with OSC 52."""
    encoded = base64.b64encode(text.encode()).decode()
    before = subprocess.run(["pbpaste"], capture_output=True, text=True).stdout
    if before == text:
        subprocess.run(["pbcopy"], input="-", text=True, check=True)
    # Ctrl-U: an earlier paste may still sit on the prompt.
    c.send_surface(pane, f"\x15printf '\\033]52;c;%s\\007' {encoded}\n")
    if not relay._wait(
        lambda: subprocess.run(
            ["pbpaste"], capture_output=True, text=True, env={**os.environ, "LC_ALL": "en_US.UTF-8"}
        ).stdout == text,
        timeout_s=10,
    ):
        raise termmeshError(f"OSC 52 from {pane} did not reach the clipboard")


def _paste(c, pane: str, as_file: bool = False) -> None:
    result = c._call("debug.terminal.paste", {"surface_id": pane, "as_file": as_file})
    if not result.get("pasted"):
        raise termmeshError(f"paste into {pane} was refused: {result!r}")


def _check(condition, message: str) -> None:
    if not condition:
        raise termmeshError(message)


def run(c, target: str, pane: str, local: str, work: Path, token: str) -> None:
    name = f"tm paste-{token}-변경.txt"
    shared = f"/tmp/tm-paste-{token}"
    path = f"{shared}/{name}"
    here, there = work / "here", f"{shared}/there"
    here.mkdir()
    Path(shared).mkdir()
    Path(path).write_text("viewer copy")
    made = relay._remote(
        target,
        f"mkdir -p {shlex.quote(there)} && printf 'host copy' > {shlex.quote(path)}"
        f" && printf 'home copy' > \"$HOME/tm-paste-{token}-home.txt\"",
    )
    _check(made.returncode == 0, f"could not make the host files: {made.stderr}")
    c.send_surface(local, f"cd {shlex.quote(str(here))}\n")
    c.send_surface(pane, f"cd {shlex.quote(there)}\n")
    time.sleep(1.0)

    _copy_in_pane(c, pane, path)
    _clear(c, local)
    _paste(c, local, as_file=True)
    placed = here / name
    _check(relay._wait(placed.exists, 30), f"Paste as File put nothing in {here}: {c.read_terminal_text(local)!r}")
    _check(placed.read_text() == "host copy", f"the pasted file is not the host's: {placed.read_text()!r}")
    _check(_wait_text(c, local, f"here/{name}".replace(" ", "\\ ")), "the new path was not pasted")
    print("PASS 1: Paste as File brings the host's file into the shell's directory")

    _clear(c, local)
    _paste(c, local)
    _check(_wait_text(c, local, path), "Cmd+V in a shell did not paste the text")
    time.sleep(2.0)
    _check(sorted(p.name for p in here.iterdir()) == [name], f"Cmd+V in a shell copied a file: {list(here.iterdir())}")
    print("PASS 2: Cmd+V in a shell pastes the path as text")

    _clear(c, pane)
    _paste(c, pane)
    _check(_wait_text(c, pane, path), "Cmd+V in the source pane did not paste the text")
    time.sleep(2.0)
    _check("term-mesh/paste" not in _squash(c.read_terminal_text(pane)), "the viewer's file was uploaded")
    print("PASS 3: the pane the path came from gets the path itself")

    agent = work / "claude"
    (work / "agent.c").write_text(AGENT_SOURCE)
    subprocess.run(["cc", "-o", str(agent), str(work / "agent.c")], check=True)
    _clear(c, local)
    c.send_surface(local, f"{shlex.quote(str(agent))}\n")
    cached = None
    deadline = time.time() + 60
    # The daemon notices the agent on its next look at the pane.
    while cached is None and time.time() < deadline:
        time.sleep(3.0)
        _paste(c, local)
        cached = relay._wait(
            lambda: next(iter(sorted((Path.home() / ".cache/term-mesh/paste").glob(f"*-{name}"))), None), 6
        )
    _check(cached, f"Cmd+V beside an agent copied nothing: {c.read_terminal_text(local)!r}")
    try:
        _check(relay._wait(lambda: cached.read_text() == "host copy", 5), f"not the host's file: {cached.read_text()!r}")
        _check(_wait_text(c, local, cached.name.replace(" ", "\\ ")), "the agent did not get the cached path")
    finally:
        cached.unlink(missing_ok=True)
    c.send_key_surface(local, "ctrl-c")
    time.sleep(1.0)
    print("PASS 4: Cmd+V beside an agent brings the host's file through the paste cache")

    _copy_in_pane(c, local, path)
    _clear(c, pane)
    _paste(c, pane, as_file=True)
    remote_file = f"{there}/{name}"
    landed = relay._wait(lambda: relay._remote(target, f"cat {shlex.quote(remote_file)}").stdout or None, 30, 1.0)
    _check(landed == "viewer copy", f"the relay pane got {landed!r}: {c.read_terminal_text(pane)!r}")
    print("PASS 5: Paste as File in a relay pane brings the viewer's file")

    _copy_in_pane(c, pane, f"~/tm-paste-\n  {token}-home.txt")
    _clear(c, local)
    c.focus_surface(local)
    time.sleep(0.5)
    c.simulate_shortcut("cmd+opt+v")
    home_file = here / f"tm-paste-{token}-home.txt"
    _check(relay._wait(home_file.exists, 30), f"the ~/ path brought nothing: {c.read_terminal_text(local)!r}")
    _check(home_file.read_text() == "home copy", f"wrong file: {home_file.read_text()!r}")
    print("PASS 6: Cmd+Option+V finds a wrapped ~/ path in the host's home")


def main() -> int:
    raw = os.environ.get(relay.PROFILE_ENV, "").strip()
    profile = json.loads(raw)[0] if raw else {}
    target, remote_sock = profile.get("sshTarget", ""), profile.get("remoteSocket", "")
    if not target or not remote_sock:
        print("SKIP: needs the staged remote fixture (TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1)")
        return 0
    token = uuid.uuid4().hex[:6]
    work = Path(tempfile.mkdtemp(prefix="tm-paste-work-"))
    before = relay._host_roster(target, remote_sock)
    opening = False

    def mark_open_pending() -> None:
        nonlocal opening
        opening = True

    try:
        with termmesh() as c:
            local = c.new_split("right")
            pane, _, _ = relay._open_fresh(c, target, f"PCP{token}", mark_open_pending)
            opening = False
            run(c, target, pane, local, work, token)
            c.close_surface(local)
    finally:
        relay._remote(target, f"rm -rf /tmp/tm-paste-{token} \"$HOME/tm-paste-{token}-home.txt\"")
        shutil.rmtree(f"/tmp/tm-paste-{token}", ignore_errors=True)
        shutil.rmtree(work, ignore_errors=True)
        try:
            left = relay._end_new_surfaces(
                target, remote_sock, before,
                observe_s=relay.FAILED_OPEN_OBSERVATION_S if opening else 0.0,
            )
            if left:
                print(f"WARN: host surfaces made by this test are still listed: {sorted(left)}")
        except Exception as exc:
            print(f"WARN: could not end the host surfaces made by this test: {exc!r}")
    print("PASS: a copied path pastes as the file on its own machine")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
