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
- the pane's `BROWSER` is the opener;
- nothing opens before the user agrees;
- after that the link reaches the host's server, path and query kept;
- on two machines the port number stays; on one Mac another port is offered;
- a link that arrives during the connection opens too;
- a later link uses the same ssh process;
- an approved port opens without a question right after a click or key press,
  and asks again without one; a web link does the same;
- closing one of two panes on the host keeps the ssh process;
- an ssh process that died is replaced for the next link, without asking for
  the port again;
- a link to a port nobody serves opens nothing and leaves no ssh behind;
- closing the last pane ends the ssh process.

With `TERMMESH_PEER_LINK_CLAUDE=<folder>`, the test also starts Claude Code in
the pane, lets it print a link and clicks that link with the mouse. The folder
must be one that Claude Code already trusts on the daemon's machine, and
`~/.local/bin/claude` must be installed and signed in there. It costs one short
model reply.

`debug.link_open` records links and questions, so no browser starts.
"""
from __future__ import annotations

import os
import re
import shlex
import signal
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
CLAUDE_ENV = "TERMMESH_PEER_LINK_CLAUDE"
TAB_BAR_HEIGHT = 30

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


def click_in_claude(c: termmesh, pane: str, folder: str, url: str, links) -> None:
    c.send_surface(pane, "clear; echo SIZE=$(stty size)=\r")
    size = wait("the grid size", lambda: re.search(r"SIZE=(\d+) (\d+)=", c.read_terminal_text(pane)))
    rows, columns = int(size[1]), int(size[2])
    c.send_surface(pane, (
        f"clear; cd {shlex.quote(folder)} && HOME=$(eval echo ~$(id -un)) ~/.local/bin/claude"
        " --settings '{\"disableAllHooks\":true}' --strict-mcp-config\r"
    ).replace("~/.local", "$(eval echo ~$(id -un))/.local"))

    def screen() -> str:
        return c.read_terminal_text(pane)

    def ready() -> bool:
        text = screen()
        if "trust this" in text.lower():
            raise termmeshError(f"Claude Code does not trust {folder}; name a folder it trusts")
        return "shortcuts" in text or "❯" in text

    try:
        wait("Claude Code to start", ready, 40)
        time.sleep(2)
        c.send_surface(pane, "!")
        time.sleep(0.5)
        c.send_surface(pane, f"printf 'see %s here' {url}")
        time.sleep(0.5)
        c.send_surface(pane, "\r")
        wait("Claude Code to print the link", lambda: f"see {url} here" in screen())
        time.sleep(1)
        opened = len(links()["opened"])
        lines = screen().split("\n")
        row = next(i for i, line in enumerate(lines) if f"see {url} here" in line)
        column = lines[row].index("http") + 6
        panels = c.layout_debug().get("selectedPanels") or []
        panel = next(p for p in panels if p.get("panelId") == pane)
        frame = panel.get("viewFrame") or panel["paneFrame"]
        # The grid sits at the bottom of the pane, below the tab bar.
        cell_height = (float(frame["height"]) - TAB_BAR_HEIGHT) / rows
        bottom = float(panel["paneFrame"]["y"]) + float(panel["paneFrame"]["height"])
        x = float(frame["x"]) + (column + 0.5) * float(frame["width"]) / columns
        print(f"  note: row {row}/{rows}, column {column}/{columns}, {panel}")
        for offset in (0, -1, 1):
            at = bottom - (rows - row - offset - 0.5) * cell_height
            c._call("debug.window.click", {"x": x, "y": at})
            # Longer than a double click, which selects text instead.
            time.sleep(2)
            if len(links()["opened"]) > opened:
                last = links()["opened"][-1]
                check(last.endswith("/clicked"), f"a click in Claude Code opens the link here ({last})")
                with urllib.request.urlopen(last, timeout=10) as page:
                    check(b"HOST-" in page.read(), "the clicked page comes from the host's server")
                return
        raise termmeshError("no click reached the link; screen:\n" + screen())
    except termmeshError:
        print(screen())
        raise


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

            links(record=True, accept=False, gesture=False)
            c.peer_open_remote_pane(ssh_target=host or "localhost", remote_sock_path=peer_socket)
            result = wait("remote pane", lambda: c.peer_pane_status().get("last_open_result"), 60)
            check(bool(result.get("ok")), f"the remote pane opens ({result})")
            pane = result["panel_id"]
            wait("remote prompt", lambda: c.read_terminal_text(pane).strip())

            def shell(command: str, pane: str = pane) -> str:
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
            # The second link arrives while ssh still connects for the first.
            shell(f'"$BROWSER" "{url}"; "$BROWSER" "http://localhost:{port}/second"')
            opened, second = wait("both links", lambda: len(links()["opened"]) == 2 and links()["opened"], 40)
            check(second.endswith("/second"), f"a link that came during the connection opens too ({second})")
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
            wait("the second link", lambda: len(links()["opened"]) == 3)
            check([f["pid"] for f in links()["forwards"]] == [forward["pid"]], "the second link uses the same ssh")

            shell('"$BROWSER" "https://example.com/x"')
            wait("the web link", lambda: links()["opened"][-1] == "https://example.com/x")

            before = len(links()["questions"])
            shell('"$BROWSER" "http://localhost:1/"')
            wait("the failure message", lambda: len(links()["questions"]) >= before + 2, 40)
            check(len(links()["opened"]) == 4 and len(links()["forwards"]) == 1, "a port nobody serves opens nothing")

            links(accept=False)
            for link in (f"http://localhost:{port}/unasked", "https://example.com/unasked"):
                links(gesture=False)
                state = links()
                shell(f'"$BROWSER" "{link}"')
                wait("a question without a gesture", lambda: len(links()["questions"]) == len(state["questions"]) + 1)
                time.sleep(1)
                check(links()["opened"] == state["opened"], f"{link} waits for an answer without a click")
                links(gesture=True)
                state = links()
                shell(f'"$BROWSER" "{link}"')
                wait("the link after a gesture", lambda: len(links()["opened"]) == len(state["opened"]) + 1)
                check(links()["questions"] == state["questions"], f"{link} opens unasked after a click")
            links(accept=True, gesture=None)

            folder = os.environ.get(CLAUDE_ENV, "").strip()
            if folder:
                click_in_claude(c, pane, folder, f"http://localhost:{port}/clicked", links)

            # Both panes share the host connection the forward belongs to.
            c.peer_open_remote_pane(ssh_target=host or "localhost", remote_sock_path=peer_socket)

            def second_pane():
                latest = c.peer_pane_status().get("last_open_result") or {}
                return latest if latest.get("panel_id") != pane else None

            other = wait("a second pane", second_pane, 60)
            check(bool(other.get("ok")), f"a second pane of the host opens ({other})")
            wait("the second pane's prompt", lambda: c.read_terminal_text(other["panel_id"]).strip())
            opened_before = len(links()["opened"])
            shell(f'"$BROWSER" "http://localhost:{port}/second-pane"', other["panel_id"])
            wait("a link from the second pane", lambda: len(links()["opened"]) == opened_before + 1)
            check([f["pid"] for f in links()["forwards"]] == [forward["pid"]], "the second pane uses the same ssh")
            c.close_surface(other["panel_id"])
            wait("the second pane closes", lambda: other["panel_id"] not in [s for _i, s, _f in c.list_surfaces()])
            time.sleep(2)
            check(
                [f["pid"] for f in links()["forwards"]] == [forward["pid"]] and alive(forward["pid"]),
                "closing one of two panes keeps the ssh process",
            )

            os.kill(forward["pid"], signal.SIGKILL)
            wait("the forward to be gone", lambda: links()["forwards"] == [])
            links(gesture=True)
            state = links()
            # Typed here, so that this pane's viewer is the latest one again.
            shell(f'"$BROWSER" "http://localhost:{port}/reconnected"')
            wait("a link after ssh died", lambda: len(links()["opened"]) == len(state["opened"]) + 1, 40)
            # One Mac serves the port itself, so only the other port is offered.
            check(
                len(links()["questions"]) - len(state["questions"]) == (0 if host else 1),
                "a new ssh process does not ask for the port again",
            )
            forward = links()["forwards"][0]
            with urllib.request.urlopen(links()["opened"][-1], timeout=10) as page:
                check(page.read().decode() == f"{marker} /reconnected", "the new ssh process reaches the host's server")
            links(gesture=None)

            c.close_surface(pane)
            wait("the ssh process ends with the pane", lambda: not alive(forward["pid"]))
            check(links()["forwards"] == [], "no forward is left")
            links(record=False, accept=False, gesture=None)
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
