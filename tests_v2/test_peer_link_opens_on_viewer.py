#!/usr/bin/env python3
"""A link opened in a remote pane opens on the viewer, through its SSH host.

Claude Code opens a clicked link by running `$BROWSER`. In a remote pane that
started a browser on the host, and `localhost` in the link meant the host. The
daemon now gives each pane an opener that sends the link to the viewer that
typed last. The app connects the port over SSH and opens the link here.

Topology: this app views a pane of an isolated `term-meshd` through SSH. The
daemon runs on this Mac by default (`ssh localhost`). With
`TERMMESH_PEER_LINK_HOST=<ssh target>` it runs on that machine, which is the
only way to reach the same-port case: on one Mac the port is always in use.

Asserted:
- the pane has `BROWSER`, and the app's own `open` hands links to it;
- nothing opens before the user agrees;
- after that the link reaches the host's server, path and query kept;
- on two machines the port number stays; on one Mac another port is offered;
- a second link uses the same ssh process;
- a link to a port nobody serves opens nothing and leaves no ssh behind;
- closing the pane ends the ssh process.

`debug.link_open` records links and questions, so no browser starts.
"""
from __future__ import annotations

import os
import shlex
import subprocess
import sys
import time
import urllib.request
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import TermMeshDaemon
from termmesh import termmesh, termmeshError

HOST_ENV = "TERMMESH_PEER_LINK_HOST"
ROOT = Path(__file__).resolve().parents[1]

# Serves one page on ::1 only, the way Vite does, and prints its port.
SERVER = r"""
import http.server, socket, sys, threading
class Page(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = (MARKER + " " + self.path).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args): pass
class Server(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6
    def server_bind(self):
        self.socket.bind(self.server_address)
        self.server_address = self.socket.getsockname()
        self.server_name, self.server_port = "localhost", self.server_address[1]
server = Server(("::1", 0), Page)
print(server.server_port, flush=True)
threading.Thread(target=lambda: (sys.stdin.read(), server.shutdown()), daemon=True).start()
server.serve_forever()
"""

# Runs an isolated daemon until this end of the SSH session closes.
REMOTE_DAEMON = r"""
import os, shutil, subprocess, sys
root = ROOT
state = os.path.join(root, "state")
os.makedirs(state, exist_ok=True)
env = dict(os.environ, HOME=root, TERMMESH_PEER_STATE_DIR=state,
    TERMMESH_PEER_SOCKET=os.path.join(root, "peer.sock"),
    TERMMESH_DAEMON_UNIX_PATH=os.path.join(root, "daemon.sock"),
    TERMMESH_SYNC_KEYCHAIN_DIR=os.path.join(root, "keychain"),
    TERM_MESH_HTTP_DISABLED="1")
env.pop("BROWSER", None)
log = open(os.path.join(root, "log"), "w")
daemon = subprocess.Popen([os.path.join(root, "term-meshd")], env=env, stdout=log, stderr=log)
print("started", flush=True)
sys.stdin.read()
daemon.terminate()
daemon.wait(10)
shutil.rmtree(root)
"""

SSH = ["ssh", "-o", "BatchMode=yes", "-o", "ControlPath=none"]


def wait(what: str, predicate, timeout_s: float = 20.0):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        found = predicate()
        if found:
            return found
        time.sleep(0.2)
    raise termmeshError(f"timed out: {what}")


def check(condition: bool, what: str) -> None:
    if not condition:
        raise termmeshError(what)
    print(f"  ok: {what}")


def python_on(host: str | None, code: str) -> subprocess.Popen:
    argv = [*SSH, host, "python3 -c " + shlex.quote(code)] if host else [sys.executable, "-c", code]
    return subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def main() -> int:
    host = os.environ.get(HOST_ENV, "").strip() or None
    daemon = TermMeshDaemon()
    children: list[subprocess.Popen] = []
    try:
        if host:
            root = f"/tmp/tm-link-{uuid.uuid4().hex[:8]}"
            subprocess.run([*SSH, host, f"mkdir -m 700 {root}"], check=True, timeout=30)
            subprocess.run(["scp", "-q", str(daemon.binary_path), f"{host}:{root}/term-meshd"], check=True, timeout=120)
            runner = python_on(host, REMOTE_DAEMON.replace("ROOT", repr(root), 1))
            children.append(runner)
            check(runner.stdout.readline().strip() == "started", "the daemon starts on the other machine")
            peer_socket = f"{root}/peer.sock"
            wait("remote peer socket", lambda: subprocess.run([*SSH, host, f"test -S {peer_socket}"]).returncode == 0)
        else:
            daemon.extra_env["BROWSER"] = ""
            daemon.start()
            peer_socket = str(daemon.peer_socket_path)
        marker = f"HOST-{uuid.uuid4().hex[:8]}"
        server = python_on(host, SERVER.replace("MARKER", repr(marker), 1))
        children.append(server)
        port = int(server.stdout.readline())

        with termmesh() as c:
            def links(**params) -> dict:
                return dict(c._call("debug.link_open", params) or {})

            links(record=True, accept=False)
            c.peer_open_remote_pane(ssh_target=host or "localhost", remote_sock_path=peer_socket)
            result = wait("remote pane", lambda: c.peer_pane_status().get("last_open_result"), 60)
            check(bool(result.get("ok")), f"the remote pane opens ({result})")
            pane = result["panel_id"]
            wait("remote prompt", lambda: c.read_terminal_text(pane).strip())

            def shell(command: str) -> str:
                done = uuid.uuid4().hex[:8]
                c.send_surface(pane, f"{command}; echo 'D'{done}=$?\r")
                wait(f"`{command}` ends", lambda: f"D{done}=" in c.read_terminal_text(pane))
                return c.read_terminal_text(pane).replace("\n", "")

            text = shell('echo "B=$BROWSER="')
            check("/link-bin/open=" in text.split("B=")[-1], "the pane's BROWSER is the opener")

            url = f"http://localhost:{port}/login?next=%2Fa"
            shell(f'"$BROWSER" "{url}"')
            asked = wait("a question", lambda: links()["questions"])
            check(str(port) in asked[0], f"the question names the port ({asked[0]})")
            time.sleep(1)
            check(links()["opened"] == [] and links()["forwards"] == [], "nothing opens before the user agrees")

            links(accept=True)
            shell(f'"$BROWSER" "{url}"')
            opened = wait("the link", lambda: links()["opened"], 40)[-1]
            forward = links()["forwards"][0]
            if host:
                check(opened == url, f"the port number stays ({opened})")
            else:
                check(any("already in use" in q or "사용 중" in q for q in links()["questions"]), "another port is offered")
                check(f":{port}/" not in opened and opened.endswith("/login?next=%2Fa"), f"another port opens ({opened})")
            with urllib.request.urlopen(opened, timeout=10) as page:
                body = page.read().decode()
            check(body == f"{marker} /login?next=%2Fa", "the page comes from the host's server")

            shell(f'"$BROWSER" "http://127.0.0.1:{port}/again"')
            wait("the second link", lambda: len(links()["opened"]) == 2)
            check([f["pid"] for f in links()["forwards"]] == [forward["pid"]], "the second link uses the same ssh")

            shell('"$BROWSER" "https://example.com/x"')
            wait("the web link", lambda: links()["opened"][-1] == "https://example.com/x")

            opens = 3
            if not host:
                # The app's own `open`, which its panes find first on PATH.
                wrapper = shlex.quote(str(ROOT / "Resources/bin/open"))
                shell(f"CMUX_SOCKET_PATH=x {wrapper} https://example.com/open")
                wait("a link given to open", lambda: links()["opened"][-1] == "https://example.com/open")
                opens = 4

            before = len(links()["questions"])
            shell('"$BROWSER" "http://localhost:1/"')
            wait("the failure message", lambda: len(links()["questions"]) >= before + 2, 40)
            check(len(links()["opened"]) == opens and len(links()["forwards"]) == 1, "a port nobody serves opens nothing")

            c.close_surface(pane)
            wait("the ssh process ends with the pane", lambda: not alive(forward["pid"]))
            check(links()["forwards"] == [], "no forward is left")
            links(record=False, accept=False)
        print("PASS: links in a remote pane open on the viewer")
        return 0
    finally:
        for child in reversed(children):
            child.stdin.close()
            try:
                child.wait(15)
            except subprocess.TimeoutExpired:
                child.kill()
        daemon.stop()


if __name__ == "__main__":
    raise SystemExit(main())
