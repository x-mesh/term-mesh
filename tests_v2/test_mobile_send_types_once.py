#!/usr/bin/env python3
"""A phone that sends the same request again does not type it twice.

The page repeats a send, with the same request id, when it heard no answer. The
daemon's own record of the first send is gone once the daemon is replaced, and
the app's is not. The pane's shell copies its input to a file, which must hold
each text once.
"""

import os
import shutil
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_daemon_live_replace_owned_pane import dcall, image_path
from test_mobile_remote_control import APP_SOCK, bundled_tm_agent, http, rc, wait_for


def replace(pid: int, target: str) -> None:
    try:
        dcall("daemon.replace", {"binary": target}, timeout=60)
    except termmeshError as exc:
        # A replacement that works ends this connection without an answer.
        if "Expecting value" not in str(exc):
            raise
    wait_for(lambda: image_path(pid) == target, 20, "the new image")


def main() -> int:
    cli = bundled_tm_agent()
    pid = int(dcall("daemon.status")["pid"])
    scratch = Path(os.path.realpath(tempfile.mkdtemp(prefix="once-e2e-")))
    original = image_path(pid)
    image = scratch / "term-meshd"
    shutil.copy2(original, image)
    typed = scratch / "typed"
    try:
        with termmesh(APP_SOCK) as c:
            ws = c.new_workspace()
            c.select_workspace(ws)
            sid = wait_for(lambda: next((s for _i, s, _f in c.list_surfaces(ws)), None), 10, "a pane")
            c.send_surface(sid, f"stty -echo; cat > {typed}\n")
            wait_for(typed.exists, 20, "the shell to copy its input")
            rc(cli, ["on"], surface_id=sid)

            def send(text: str, request: str, expect=None, submit=True):
                return http("POST", f"/api/targets/{sid}/text", {
                    "text": text, "request_id": request, "mode": "terminal", "submit": submit}, expect)

            first, part, second = (str(uuid.uuid4()) for _ in range(3))
            send("first", first, 200)
            wait_for(lambda: typed.read_text() == "first\n", 10, "the first text")
            send("part ", part, 200, submit=False)

            # Answered, as far as the daemon knows; the phone heard nothing.
            replace(pid, str(image))
            wait_for(lambda: reachable(), 20, "the mobile listener")
            rc(cli, ["on"], surface_id=sid)
            for again in (send("first", first, 200), send("part ", part, 200, submit=False)):
                if not again[1].get("deduplicated"):
                    raise termmeshError(f"the repeated send is not reported as a repeat: {again!r}")

            # Many at once, as from a phone on a bad network.
            answers: list = []
            threads = [threading.Thread(target=lambda: answers.append(send("second", second))) for _ in range(8)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join()
            sent = [answer for status, answer in answers if status == 200]
            refused = [answer for status, answer in answers if status != 200]
            if len(answers) != 8 or [a.get("deduplicated") for a in sent].count(False) != 1 or any(
                    a["error"]["code"] != "request_in_flight" for a in refused):
                raise termmeshError(f"unexpected answers to the repeated sends: {answers!r}")
            send("second", second, 200)
            send("last", str(uuid.uuid4()), 200)
            wait_for(lambda: typed.read_text().endswith("last\n"), 10, "the last text")
            time.sleep(0.5)
            got = typed.read_text()
            if got != "first\npart second\nlast\n":
                raise termmeshError(f"typed {got!r}; answers {answers!r}")
        print("PASS: each request was typed once, across a daemon replacement too")
    finally:
        # Later tests copy the image that the daemon runs.
        if image_path(pid) != original:
            replace(pid, original)
        shutil.rmtree(scratch, ignore_errors=True)
    return 0


def reachable() -> bool:
    try:
        return http("GET", "/api/health")[0] == 200
    except OSError:
        return False


if __name__ == "__main__":
    raise SystemExit(main())
