#!/usr/bin/env python3
"""What is typed into a daemon-owned pane during `daemon.replace` arrives.

The pane's shell copies its input to a file. Numbered lines go into the pane
every 20 ms from before the replacement until after the pane has reattached.
The file must then hold every line once and in order.
"""

import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_daemon_live_replace_owned_pane import (
    DEFAULTS_DOMAIN, ENABLED_KEY, SOCKET_PATH, daemon_surfaces, dcall,
    defaults_read, defaults_restore, fail, image_path, wait_for,
)


def replace(binary: str, outcome: list) -> None:
    try:
        outcome.append(dcall("daemon.replace", {"binary": binary}, timeout=120))
    except termmeshError as exc:
        outcome.append(exc)


def main() -> int:
    daemon_pid = int(dcall("daemon.status")["pid"])
    old_image = image_path(daemon_pid)
    if not old_image:
        fail(f"cannot read the image of daemon pid {daemon_pid}")
    old_setting = defaults_read()
    scratch = Path(os.path.realpath(tempfile.mkdtemp(prefix="typed-e2e-")))
    new_image = scratch / "term-meshd"
    typed = scratch / "typed"
    shutil.copy2(old_image, new_image)
    try:
        subprocess.run(["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true"], check=True)
        with termmesh(SOCKET_PATH) as c:
            c.new_workspace()
            time.sleep(0.5)
            ws = c.current_workspace()
            count0 = daemon_surfaces()
            ids0 = {sid for _i, sid, _f in c.list_surfaces(ws)}
            c.activate_app()
            c.simulate_shortcut("cmd+t")
            sid = wait_for(
                lambda: next((s for _i, s, _f in c.list_surfaces(ws) if s not in ids0), None),
                10, "the Cmd+T pane")
            wait_for(lambda: daemon_surfaces() > count0, 15, "a daemon-owned shell")
            c.send_surface(sid, "echo READY-$((40+2))\n")
            wait_for(lambda: "READY-42" in c.read_terminal_text(sid), 15, "the shell to answer")
            c.send_surface(sid, f"stty -echo; cat > {typed}\n")
            wait_for(typed.exists, 10, "the shell to start copying")
            time.sleep(0.5)

            outcome: list = []
            replacing = threading.Thread(target=replace, args=(str(new_image), outcome))
            sent = 0
            stop_at = None
            while stop_at is None or time.time() < stop_at:
                if sent == 25:
                    replacing.start()
                c.send_surface(sid, f"L{sent}\n")
                sent += 1
                if stop_at is None and sent > 25 and not replacing.is_alive():
                    stop_at = time.time() + 4
                time.sleep(0.02)
            wait_for(lambda: dcall("daemon.status").get("adopted_surfaces") is not None, 30,
                     f"the new image ({outcome!r})")
            if image_path(daemon_pid) != str(new_image):
                fail(f"the daemon was not replaced: {image_path(daemon_pid)!r} ({outcome!r})")

            want = [f"L{n}" for n in range(sent)]
            try:
                wait_for(lambda: typed.read_text().endswith(f"{want[-1]}\n"), 15, "the last line")
            except termmeshError as exc:
                print(exc)
            got = typed.read_text().split("\n")[:-1]
            if got != want:
                missing = [line for line in want if line not in set(got)]
                fail(f"{len(got)} of {sent} lines arrived; missing {len(missing)}: "
                     f"{missing[:5]}..{missing[-1:]}, repeated {len(got) - len(set(got))}")
            print(f"PASS: {sent} lines typed across the replacement, each arrived once and in order")
    finally:
        defaults_restore(old_setting)
        shutil.rmtree(scratch, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
