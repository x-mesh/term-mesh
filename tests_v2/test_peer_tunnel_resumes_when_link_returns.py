#!/usr/bin/env python3
"""A remote pane comes back within seconds of its link coming back.

When an SSH tunnel dies, `PeerSSHTunnel` retries after 1, 2, 4, 8 and 16
seconds and then every 30 seconds. A link that returns while the tunnel sleeps
used to wait out the rest of that sleep, up to 30 seconds, before the next ssh
even started. Nothing on this Mac changes when the outage is past the router,
so the network-path trigger never fires for it either.

The test runs the link through a TCP relay on 127.0.0.1 that forwards to this
Mac's own sshd. The app opens a fixture daemon's shell as a remote pane through
that relay. Cutting the relay closes its listener and resets the live
connection, so ssh exits and each retry is refused at once. The relay comes
back 34 seconds later, after the retry at about 31 seconds, when the tunnel is
in its first 30-second sleep. The pane must report healthy again within
RECOVERY_BOUND_S of that moment.
"""

import getpass
import socket
import struct
import sys
import threading
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from peer_client import PeerClient, TermMeshDaemon
from termmesh import termmesh, termmeshError

# Fixed so a run adds one `[127.0.0.1]:22722` entry to known_hosts, not one
# entry per run.
RELAY_PORT = 22722
SSHD_PORT = 22
OUTAGE_S = 34.0
RECOVERY_BOUND_S = 10.0


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(read, what: str, timeout_s: float, step_s: float = 0.1):
    deadline = time.monotonic() + timeout_s
    last = None
    while time.monotonic() < deadline:
        last = read()
        if last:
            return last
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


class LinkRelay:
    """127.0.0.1:RELAY_PORT -> 127.0.0.1:SSHD_PORT that can be cut and restored."""

    def __init__(self, port: int, target_port: int):
        self.port = port
        self.target_port = target_port
        self.lock = threading.Lock()
        self.listener = None
        self.sockets = []
        self.accepted = 0
        self.accept_times = []

    def start(self) -> None:
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", self.port))
        listener.listen(16)
        with self.lock:
            self.listener = listener
        threading.Thread(target=self._accept, args=(listener,), daemon=True).start()

    def _accept(self, listener) -> None:
        while True:
            try:
                client, _ = listener.accept()
            except OSError:
                return
            try:
                upstream = socket.create_connection(("127.0.0.1", self.target_port), timeout=5)
                upstream.settimeout(None)
            except OSError:
                client.close()
                continue
            with self.lock:
                self.accepted += 1
                self.accept_times.append(time.monotonic())
                self.sockets += [client, upstream]
            for src, dst in ((client, upstream), (upstream, client)):
                threading.Thread(target=self._pump, args=(src, dst), daemon=True).start()

    @staticmethod
    def _pump(src, dst) -> None:
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    break
                dst.sendall(data)
        except OSError:
            pass
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass

    def cut(self) -> None:
        """Refuse new connections and reset the live ones, like a link that
        goes away under ssh."""
        with self.lock:
            listener, self.listener = self.listener, None
            live, self.sockets = self.sockets, []
        if listener is not None:
            listener.close()
        for s in live:
            try:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                s.close()
            except OSError:
                pass

    def stop(self) -> None:
        self.cut()


def main() -> int:
    with ExitStack() as cleanup:
        daemon = cleanup.enter_context(TermMeshDaemon())
        client = PeerClient(str(daemon.peer_socket_path), display_name="tunnel-link-fixture")
        cleanup.callback(client.close)
        client.connect(timeout_s=5)
        client.handshake(timeout_s=10)
        surface = client.ensure_surface(
            key=f"tunnel-link-{uuid.uuid4().hex[:8]}", cwd="/tmp",
            executable="/bin/sh", args=["-c", "exec sleep 900"], timeout_s=15,
        )
        surface_id = bytes(surface.surface_id)
        cleanup.callback(client.terminate_surface, surface_id, timeout_s=10)

        relay = LinkRelay(RELAY_PORT, SSHD_PORT)
        relay.start()
        cleanup.callback(relay.stop)

        app = cleanup.enter_context(termmesh())
        opened = app.peer_open_remote_pane(
            ssh_target=f"{getpass.getuser()}@127.0.0.1",
            remote_sock_path=str(daemon.peer_socket_path),
            ssh_port=RELAY_PORT,
        )
        if not opened.get("started"):
            fail(f"open did not start: {opened!r}")
        result = wait_for(lambda: app.peer_pane_status().get("last_open_result"), "pane open", 60)
        if not result.get("ok"):
            fail(f"remote pane failed to open: {result!r}")
        cleanup.callback(app.close_surface, result["panel_id"])

        def pane_row():
            rows = [r for r in app.peer_pane_status().get("pane_sessions") or []
                    if "127.0.0.1" in str(r.get("host_key")) and not r.get("torn_down")]
            return rows[0] if rows else None

        def healthy():
            row = pane_row()
            return row if row and row.get("healthy") else None

        wait_for(healthy, "pane healthy before the outage", 30)
        if relay.accepted < 1:
            fail("the tunnel did not go through the relay")

        cut_at = time.monotonic()
        relay.cut()
        wait_for(lambda: not healthy(), "pane to notice the outage", 20)
        noticed_s = time.monotonic() - cut_at

        time.sleep(max(0.0, OUTAGE_S - (time.monotonic() - cut_at)))
        restored_at = time.monotonic()
        relay.start()
        accepted_before = relay.accepted
        row = wait_for(healthy, "pane healthy after the link returned", 90, step_s=0.05)
        recovery_s = time.monotonic() - restored_at
        # The relay timestamps each connection, so this separates the tunnel's
        # wait from the pane's reattach after it. The first connection can be
        # the tunnel's reachability probe rather than ssh itself.
        since = [t - restored_at for t in relay.accept_times if t >= restored_at]
        first_connect = f"{since[0]:.1f}s" if since else "none"
        print(f"outage noticed after {noticed_s:.1f}s; "
              f"link restored after {OUTAGE_S:.0f}s; "
              f"first connection through the relay {first_connect} later; "
              f"pane healthy {recovery_s:.1f}s later "
              f"(connections since restore: {relay.accepted - accepted_before})")
        if recovery_s > RECOVERY_BOUND_S:
            fail(f"pane took {recovery_s:.1f}s to come back after the link returned "
                 f"(bound {RECOVERY_BOUND_S:.0f}s): {row!r}")
    print("PASS: remote pane came back within the bound after the link returned")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
