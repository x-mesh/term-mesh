#!/usr/bin/env python3
"""
Regression test: `term-mesh claude-hook session-start` must not fail the
SessionStart hook when the app cannot place the session.

With a pane's window closed the app answers every workspace lookup with
"unavailable: TabManager not available". Claude Code showed that as
"SessionStart:startup hook failed" on a session that was otherwise fine.

Runs without the app: a stand-in socket answers the way the app does in that
state, so this is safe on a development host.

Usage: TERMMESH_CLI_BIN=/path/to/term-mesh python3 tests_v2/test_claude_hook_session_start_unavailable.py
"""

from __future__ import annotations

import json
import os
import socket
import subprocess
import sys
import tempfile
import threading

WORKSPACE_ID = "24A82606-8FC3-4D39-86D4-E4B0AB59ABD8"
SURFACE_ID = "E801FE5E-2520-4044-A091-D00BE2386B5F"


def serve(server: socket.socket, seen: list[str]) -> None:
    """Answer each request line the way an app with no TabManager does."""
    while True:
        try:
            conn, _ = server.accept()
        except OSError:
            return
        with conn:
            buffer = b""
            while True:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                buffer += chunk
                while b"\n" in buffer:
                    line, buffer = buffer.split(b"\n", 1)
                    text = line.decode("utf-8", "replace")
                    seen.append(text)
                    try:
                        request = json.loads(text)
                    except ValueError:
                        reply = "ERROR: TabManager not available"
                    else:
                        reply = json.dumps({
                            "id": request.get("id"),
                            "ok": False,
                            "error": {"code": "unavailable", "message": "TabManager not available"},
                        })
                    conn.sendall(reply.encode() + b"\n")


def run_hook(cli: str, sock_path: str, event: str, home: str) -> subprocess.CompletedProcess:
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": home,
        "TERMMESH_WORKSPACE_ID": WORKSPACE_ID,
        "TERMMESH_SURFACE_ID": SURFACE_ID,
    }
    return subprocess.run(
        [cli, "--socket", sock_path, "claude-hook", event],
        input='{"session_id":"s-unavailable","cwd":"/tmp"}',
        capture_output=True,
        text=True,
        env=env,
        timeout=20,
    )


def main() -> int:
    cli = os.environ.get("TERMMESH_CLI_BIN") or os.environ.get("TERMMESH_CLI")
    if not cli or not os.access(cli, os.X_OK):
        print("SKIP: set TERMMESH_CLI_BIN to a built term-mesh CLI")
        return 0

    with tempfile.TemporaryDirectory(prefix="tm-hook-") as tmp:
        sock_path = os.path.join(tmp, "app.sock")
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(sock_path)
        server.listen(8)
        seen: list[str] = []
        threading.Thread(target=serve, args=(server, seen), daemon=True).start()
        try:
            failures = []
            for event in ("session-start", "active"):
                seen.clear()
                result = run_hook(cli, sock_path, event, tmp)
                if not seen:
                    failures.append(f"{event}: the CLI never asked the socket, so nothing was tested")
                if result.returncode != 0:
                    failures.append(
                        f"{event}: exit {result.returncode}, "
                        f"stdout={result.stdout.strip()!r} stderr={result.stderr.strip()!r}"
                    )
                if "TabManager not available" in result.stdout + result.stderr:
                    failures.append(f"{event}: the app's error reached the hook output")
        finally:
            server.close()

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}")
        return 1
    print("PASS: session-start stays quiet when the app has no TabManager")
    return 0


if __name__ == "__main__":
    sys.exit(main())
