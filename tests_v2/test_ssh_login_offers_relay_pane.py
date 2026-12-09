#!/usr/bin/env python3
"""An ssh login to a registered host offers a relay pane while it runs.

The pane's shell integration reports each ssh it starts and finishes. A login
to a saved host profile shows the offer across the top of the pane; it goes
away when ssh exits or when the user dismisses it. A remote command or a host
nobody registered shows nothing.

No real host is involved: `ProxyCommand sleep N` keeps ssh waiting for the
server for N seconds, then fails, which is all the offer needs.
"""
import os
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

HOST = "relay-e2e.invalid"
OTHER_HOST = "unregistered-e2e.invalid"
MOUNT_TIMEOUT_S = 15.0
SHOW_TIMEOUT_S = 5.0
POLL_INTERVAL_S = 0.2


def _wait(predicate, timeout_s: float) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if predicate():
            return True
        time.sleep(POLL_INTERVAL_S)
    return False


def _shell_ready(c, sid: str) -> bool:
    try:
        return bool(c.read_terminal_text(sid).strip())
    except termmeshError:
        return False


def _showing(c, sid: str) -> bool:
    return bool(c._call("debug.ssh_relay_suggestion", {"surface_id": sid})["showing"])


def _ssh(c, sid: str, seconds: int, *args: str) -> None:
    command = " ".join(["ssh", "-o", f"ProxyCommand='sleep {seconds}'", *args])
    c.send_surface(sid, command + "\n")


_marks = iter(range(1, 1000))


def _until_shell_returns(c, sid: str, watch=None, timeout_s: float = 40.0) -> bool:
    """Wait for the shell to run a command again, i.e. for ssh to have ended.

    The marker's output (`42MARKn`) never appears in the typed command line,
    so seeing it means the shell, not ssh, read the line. `watch` is polled
    the whole time; the result is whether it was ever true.
    """
    n = next(_marks)
    c.send_surface(sid, f"echo $((40+2))MARK{n}\n")
    seen = False
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if watch is not None and watch():
            seen = True
        if f"42MARK{n}" in c.read_terminal_text(sid):
            return seen
        time.sleep(POLL_INTERVAL_S)
    raise termmeshError(f"the shell in {sid} did not return within {timeout_s}s")


def main() -> int:
    with termmesh() as c:
        c._call("debug.peer.profile.set", {"ssh_target": HOST, "display_name": "relay-e2e"})
        try:
            pane = c.new_split("right")
            if not _wait(lambda: _shell_ready(c, pane), MOUNT_TIMEOUT_S):
                raise termmeshError(f"shell in {pane} never drew a prompt")
            # The ssh wrapper is installed from the first prompt.
            time.sleep(1.0)

            # A login to the registered host: shown at once, gone when ssh exits.
            _ssh(c, pane, 3, HOST)
            if not _wait(lambda: _showing(c, pane), SHOW_TIMEOUT_S):
                raise termmeshError("an ssh login to a registered host showed no relay pane offer")
            _until_shell_returns(c, pane)
            if not _wait(lambda: not _showing(c, pane), SHOW_TIMEOUT_S):
                raise termmeshError("the relay pane offer stayed after ssh exited")

            # Dismiss hides it while ssh still runs.
            _ssh(c, pane, 8, HOST)
            if not _wait(lambda: _showing(c, pane), SHOW_TIMEOUT_S):
                raise termmeshError("the second login showed no offer")
            pressed = c._call("debug.ssh_relay_suggestion", {"surface_id": pane, "action": "dismiss"})
            if not pressed["pressed"] or _showing(c, pane):
                raise termmeshError(f"dismiss did not hide the offer: {pressed}")
            if _until_shell_returns(c, pane, watch=lambda: _showing(c, pane)):
                raise termmeshError("a dismissed offer came back during the same ssh")

            # An ssh-config alias for the same account finds the profile
            # saved under the real name.
            with tempfile.NamedTemporaryFile("w", suffix=".conf", delete=False) as config:
                config.write(f"Host e2e-alias\n  HostName {HOST}\n")
            try:
                _ssh(c, pane, 3, "-F", config.name, "e2e-alias")
                if not _wait(lambda: _showing(c, pane), SHOW_TIMEOUT_S):
                    raise termmeshError("an ssh-config alias of a registered host showed no offer")
                _until_shell_returns(c, pane)
            finally:
                os.unlink(config.name)

            # A remote command and an unregistered host show nothing.
            _ssh(c, pane, 2, HOST, "true")
            if _until_shell_returns(c, pane, watch=lambda: _showing(c, pane)):
                raise termmeshError("an ssh with a remote command showed the offer")
            _ssh(c, pane, 2, OTHER_HOST)
            if _until_shell_returns(c, pane, watch=lambda: _showing(c, pane)):
                raise termmeshError("an ssh to an unregistered host showed the offer")
        finally:
            c._call("debug.peer.profile.set", {"ssh_target": HOST, "delete": True})

    print("PASS: an ssh login to a registered host offers a relay pane until it ends or is dismissed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
