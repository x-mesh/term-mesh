#!/usr/bin/env python3
"""bash and zsh integration: a daemon shell's reports are skipped and count as sent.

A shell the daemon runs carries the daemon's 32-hex surface id in
TERMMESH_PANEL_ID, and the app's report commands take only its own pane UUID.
`_termmesh_send_checked` therefore returns success without writing to the
socket for that id, and still writes for an app pane. A stub `ncat` first on
PATH records what reaches the socket. Runs offline: no app, no socket.
"""

import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SHELLS = {
    "bash": (ROOT / "Resources" / "shell-integration" / "term-mesh-bash-integration.bash",
             ["bash", "--noprofile", "--norc", "-c"]),
    "zsh": (ROOT / "Resources" / "shell-integration" / "term-mesh-zsh-integration.zsh",
            ["zsh", "-f", "-c"]),
}

DAEMON_ID = "0123456789abcdef0123456789abcdef"
APP_ID = "8D3F0C1E-5B2A-4C7D-9E10-123456789ABC"


def send(shell: str, panel_id: str, stub_dir: Path, log: Path) -> tuple[int, str]:
    integration, argv = SHELLS[shell]
    log.write_text("")
    env = {
        "PATH": f"{stub_dir}:/usr/bin:/bin",
        "HOME": str(stub_dir),
        "TERMMESH_PANEL_ID": panel_id,
        "TERMMESH_SOCKET_PATH": str(stub_dir / "app.sock"),
    }
    script = f'source "{integration}"; _termmesh_send_checked "report_pwd /tmp"; echo "rc=$?"'
    out = subprocess.run(
        argv + [script],
        env=env, capture_output=True, text=True, timeout=20,
    )
    rc_lines = [l for l in out.stdout.splitlines() if l.startswith("rc=")]
    if not rc_lines:
        raise AssertionError(f"no rc from {shell}: stdout={out.stdout!r} stderr={out.stderr!r}")
    return int(rc_lines[-1][3:]), log.read_text()


def main() -> int:
    failures = []
    with tempfile.TemporaryDirectory() as tmp:
        stub_dir = Path(tmp)
        log = stub_dir / "sent.log"
        ncat = stub_dir / "ncat"
        ncat.write_text(f'#!/bin/sh\ncat >> "{log}"\n')
        ncat.chmod(0o755)

        for shell in SHELLS:
            rc, sent = send(shell, DAEMON_ID, stub_dir, log)
            if rc != 0:
                failures.append(f"{shell} daemon panel id: rc={rc}, want 0")
            if sent:
                failures.append(f"{shell} daemon panel id: wrote {sent!r} to the socket, want nothing")

            rc, sent = send(shell, APP_ID, stub_dir, log)
            if rc != 0:
                failures.append(f"{shell} app panel id: rc={rc}, want 0")
            if "report_pwd /tmp" not in sent:
                failures.append(f"{shell} app panel id: socket got {sent!r}, want the report")

            # Only the exact 32-hex form is the daemon's; anything else still sends.
            for near in (DAEMON_ID[:-1], DAEMON_ID.upper()):
                rc, sent = send(shell, near, stub_dir, log)
                if rc != 0:
                    failures.append(f"{shell} {near!r}: rc={rc}, want 0")
                if "report_pwd /tmp" not in sent:
                    failures.append(f"{shell} {near!r}: socket got {sent!r}, want the report")

    for f in failures:
        print(f"FAIL: {f}")
    if failures:
        return 1
    print("PASS: bash and zsh integration skip reports only for a daemon panel id")
    return 0


if __name__ == "__main__":
    sys.exit(main())
