#!/usr/bin/env python3
"""Drive the native relay Ports button and verify default-browser egress."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shlex
import shutil
import socket
import stat
import subprocess
import sys
import time
import uuid
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


TIMEOUT_S = 45.0


def _runner() -> tuple[str, str, Path]:
    if socket.gethostname().lower() not in {"mac-sub", "mac-sub-t", "jinwooui-macbookpro.local"}:
        raise termmeshError("native relay browser fixture may run only on mac-sub")
    app_bin = os.environ.get("TERMMESH_APP_BIN", "")
    state_root_value = os.environ.get("TERMMESH_E2E_STATE_DIR", "")
    state_root = Path(state_root_value)
    app_socket = os.environ.get("TERMMESH_SOCKET_PATH", "")
    peer_socket = os.environ.get("TERMMESH_PEER_SERVER_PATH", "")
    pid_file = os.environ.get("TERMMESH_E2E_APP_PID_FILE", "")
    if not app_bin or not Path(app_bin).is_file() or not state_root_value or not state_root.is_dir():
        raise termmeshError("requires the runner's isolated Debug app and state directory")
    if not app_socket or not peer_socket or app_socket == peer_socket:
        raise termmeshError("requires distinct GUI control and GUI peer sockets")
    for label, path in (("GUI control", app_socket), ("GUI peer", peer_socket)):
        info = os.stat(path)
        if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
            raise termmeshError(f"runner {label} is not an owned Unix socket: {path}")
    try:
        pid = int(Path(pid_file).read_text().strip())
        if pid < 2:
            raise ValueError("invalid PID")
        command = subprocess.check_output(
            ["/bin/ps", "-p", str(pid), "-o", "comm="], text=True, timeout=3
        ).strip()
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        raise termmeshError(f"runner Debug app is unavailable: {exc}") from exc
    if os.path.realpath(command) != os.path.realpath(app_bin):
        raise termmeshError("runner app PID does not match the staged Debug binary")
    return app_socket, peer_socket, state_root.resolve()


def _call(app: termmesh, action: str, **params):
    return app._call("debug.peer.ports_native", {"action": action, **params})


def _wait(predicate, description: str, timeout_s: float = TIMEOUT_S):
    deadline = time.monotonic() + timeout_s
    latest = None
    while time.monotonic() < deadline:
        latest = predicate()
        if latest:
            return latest
        time.sleep(0.2)
    raise termmeshError(f"timed out waiting for {description}; latest={latest!r}")


def _fixture_source(marker: str, request_log: Path) -> str:
    return (
        "import http.server,json,time\n"
        f"LOG={str(request_log)!r}\n"
        f"MARKER={marker!r}\n"
        "class Handler(http.server.BaseHTTPRequestHandler):\n"
        " def do_GET(self):\n"
        "  row={'path':self.path,'host':self.headers.get('Host',''),'user_agent':self.headers.get('User-Agent',''),'marker':MARKER if self.path=='/' else ''}\n"
        "  with open(LOG,'a',encoding='utf-8') as f: f.write(json.dumps(row)+'\\n'); f.flush()\n"
        "  body=MARKER.encode('ascii') if self.path=='/' else b'not-found'\n"
        "  self.send_response(200 if self.path=='/' else 404)\n"
        "  self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)\n"
        " def log_message(self,*args): pass\n"
        "server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)\n"
        f"print('NATIVE_PORT_READY={marker}:'+str(server.server_port),flush=True)\n"
        "try: server.serve_forever()\n"
        "except KeyboardInterrupt: pass\n"
        "finally: server.server_close()\n"
    )


def main() -> int:
    if os.environ.get("TERMMESH_E2E_NATIVE_PORTS_BROWSER") != "1":
        print("SKIP: native default-browser verification was not requested")
        return 0
    app_socket, peer_socket, state_root = _runner()
    nonce = uuid.uuid4().hex
    marker = f"TM_NATIVE_PORT_{nonce}"
    fixture_root = state_root / f"native-ports-{nonce}"
    fixture_root.mkdir(mode=0o700)
    if fixture_root.resolve().parent != state_root:
        raise termmeshError("native Ports fixture escaped the runner state namespace")
    fixture_path = fixture_root / "http_fixture.py"
    request_log = fixture_root / "browser_requests.jsonl"
    fixture_path.write_text(_fixture_source(marker, request_log), encoding="utf-8")

    app = termmesh(app_socket)
    workspace_id = None
    surface_id = None
    relay_open = False
    try:
        app.connect()
        workspace_id = app.new_workspace(select=True)
        surface_id = app.new_surface(panel_type="terminal")
        app.focus_surface(surface_id)
        if app.current_workspace() != workspace_id:
            raise termmeshError("fixture workspace was not selected")
        started = _call(
            app,
            "open",
            host_sock_path=peer_socket,
            ssh_target="localhost",
            workspace_id=workspace_id,
        )
        if not isinstance(started, dict) or not started.get("started"):
            raise termmeshError(f"native relay open did not start: {started!r}")
        relay_open = True

        def relay_state():
            result = _call(app, "status", surface_id=surface_id)
            return result if isinstance(result, dict) and result.get("state") == "open" and result.get("pane") else None

        _wait(relay_state, "the exact workspace relay pane")
        if not _call(app, "focus", surface_id=surface_id).get("focused"):
            raise termmeshError("could not focus the exact relay pane")

        def focused_relay_state():
            result = relay_state()
            if result and result["pane"].get("first_responder_in_pane"):
                return result
            return None

        state = _wait(focused_relay_state, "the exact focused workspace relay pane")
        pane = state["pane"]
        before_responder = pane["first_responder"]
        if before_responder == "nil" or pane["inventory_count"] != 0:
            raise termmeshError(f"relay pane did not start focused with an empty port list: {pane!r}")
        app.send_surface(surface_id, f"python3 -u {shlex.quote(str(fixture_path))}\r")
        port_marker = _wait(
            lambda: re.search(rf"NATIVE_PORT_READY={re.escape(marker)}:(\d+)", app.read_terminal_text(surface_id)),
            "nonce-bound HTTP listener",
        )
        endpoint_port = int(port_marker.group(1))

        def one_inventory():
            result = relay_state()
            if not result:
                return None
            current = result["pane"]
            return result if current.get("inventory_count") == 1 and current.get("endpoint_port") else None

        inventory = _wait(one_inventory, "one observed pane port")
        pane = inventory["pane"]
        if pane["first_responder"] != before_responder:
            raise termmeshError("Ports inventory notification changed the relay first responder")
        if pane["endpoint_port"] != endpoint_port:
            raise termmeshError(f"invalid endpoint port: {pane!r}")

        clicked = _call(app, "click", surface_id=surface_id)
        if not isinstance(clicked, dict) or not clicked.get("clicked"):
            raise termmeshError(f"native Ports button did not perform its click action: {clicked!r}")
        after_click = _call(app, "status", surface_id=surface_id)["pane"]
        if after_click["first_responder"] != before_responder:
            raise termmeshError("single-port button click changed the relay first responder")

        ready = _wait(
            lambda: (lambda p: p if p and p.get("forward_status") == "ready" else None)(
                (_call(app, "status", surface_id=surface_id) or {}).get("pane")
            ),
            "the real SSH port forward and host readiness handshake",
        )
        if ready["first_responder"] != before_responder:
            raise termmeshError("port-forward inventory refresh changed the relay first responder")

        opened = _call(app, "open_http", surface_id=surface_id)
        if not isinstance(opened, dict) or not opened.get("action_dispatched") or not opened.get("opened"):
            raise termmeshError(f"native HTTP menu action did not open the default browser: {opened!r}")
        opened_url = urlsplit(opened.get("url", ""))
        if (opened_url.scheme, opened_url.hostname, opened_url.port, opened_url.path, opened_url.query, opened_url.fragment) not in {
            ("http", "127.0.0.1", ready["local_port"], "", "", ""),
            ("http", "127.0.0.1", ready["local_port"], "/", "", ""),
        }:
            raise termmeshError(f"native menu opened the wrong endpoint: {opened!r}")
        expected_url = opened["url"]

        def browser_request():
            if not request_log.exists():
                return None
            rows = [json.loads(line) for line in request_log.read_text(encoding="utf-8").splitlines() if line]
            return next((row for row in rows if row.get("path") == "/" and row.get("marker") == marker), None)

        request = _wait(browser_request, "the default browser's real HTTP GET")
        if request.get("host") != f"127.0.0.1:{ready['local_port']}":
            raise termmeshError(f"browser reached a different HTTP endpoint: {request!r}")
        user_agent = request.get("user_agent", "")
        if not user_agent or "python" in user_agent.lower() or "curl" in user_agent.lower():
            raise termmeshError(f"HTTP request was not made by a browser: {request!r}")

        app.send_key_surface(surface_id, "ctrl-c")
        _wait(lambda: (relay_state() or {}).get("pane", {}).get("inventory_count") == 0,
              "the fixture listener to close after Ctrl+C")
        survival = f"TM_NATIVE_PTY_SURVIVED_{nonce}"
        app.send_surface(surface_id, f"printf '%s%s\\n' {shlex.quote(survival[:14])} {shlex.quote(survival[14:])}\r")
        _wait(
            lambda: survival in app.read_terminal_text(surface_id),
            "terminal input after browser launch",
        )
        print(f"PASS: native single-port click opened {expected_url} in the default browser")
        print("PASS: inventory updates and button click preserved the relay first responder")
        print(f"PASS: browser HTTP GET user-agent={user_agent}")
        print("PASS: terminal input survived browser launch")
        return 0
    finally:
        if relay_open:
            try:
                _call(app, "close")
            except Exception:
                pass
        if surface_id:
            try:
                app.send_surface(surface_id, "\x03")
            except Exception:
                pass
        if workspace_id:
            try:
                app.close_workspace(workspace_id)
            except Exception:
                pass
        app.close()
        shutil.rmtree(fixture_root, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
