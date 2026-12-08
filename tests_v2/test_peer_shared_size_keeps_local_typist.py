#!/usr/bin/env python3
"""A host pane somebody types in keeps its own size while an unattended peer
viewer stays attached.

Regression: the host forgot who had used the pane last whenever the pane left
the screen and came back, and whenever the viewer's connection dropped and
returned. Both fell back to the smaller of the two sizes, so the pane in use
shrank to an idle viewer's width.

Flow: the DEBUG loopback open starts the app's in-app peer server. A raw
PeerClient plays the viewer: it attaches the host surface at a size narrower
and taller than the host pane and never claims authority. The host grid is
read back through the peer server's surface list after each step:

1. typing in the host pane before the viewer attaches keeps the host size;
2. visiting another workspace hands the grid to the viewer, and coming back
   returns it to the host pane;
3. the viewer's connection dropping and returning leaves the host size alone;
4. once the viewer types it takes the grid, keeps it across its own
   reconnect, and a different viewer attaching afterwards does not inherit it.
"""
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from peer_client import PeerClient, pb


def _wait(predicate, timeout_s: float = 15.0, interval_s: float = 0.2) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if predicate():
            return True
        time.sleep(interval_s)
    return False


def _start_peer_server(c) -> str:
    """Bring up the in-app peer server through the loopback open and return
    its socket path, with the loopback pane closed again."""
    def _open_result():
        try:
            result = c.peer_pane_status().get("last_open_result")
        except termmeshError:
            return None
        return result if isinstance(result, dict) else None

    deadline = time.time() + 60
    result = None
    while True:
        kicked = c.peer_open_remote_pane()
        if not kicked.get("started"):
            raise termmeshError(f"open_remote_pane did not start: {kicked!r}")
        if not _wait(lambda: _open_result() is not None,
                     timeout_s=max(0.0, deadline - time.time())):
            raise termmeshError(f"open_remote_pane never reported a result (last={result!r})")
        result = _open_result()
        if result.get("ok"):
            break
        if result.get("error") != "no_host_socket" or time.time() >= deadline:
            raise termmeshError(f"open_remote_pane failed: {result!r}")
    c.close_surface(result["panel_id"])

    def _no_sessions():
        try:
            return not (c.peer_pane_status().get("pane_sessions") or [])
        except termmeshError:
            return False

    if not _wait(_no_sessions, timeout_s=15):
        raise termmeshError("loopback pane session did not close")
    return result["host_key"]


class Viewer:
    """One viewer window: a peer connection attached to the host surface."""

    def __init__(self, host_key: str, name: str, surface_id: bytes, cols: int, rows: int):
        self.host_key, self.name, self.surface_id = host_key, name, surface_id
        self.cols, self.rows = cols, rows
        # The host tells viewers apart by peer ID; names are not unique.
        self.peer_id = uuid.uuid4().bytes
        self.peer = None

    def connect(self) -> None:
        self.peer = PeerClient(self.host_key, display_name=self.name)
        self.peer.connect()
        self.peer.handshake(peer_id=self.peer_id)
        self.peer.attach_surface(self.surface_id)
        # Passive, like a viewer whose pane nobody focused: no authority claim.
        self.peer._send(resize=pb.Resize(
            surface_id=self.surface_id, cols=self.cols, rows=self.rows,
        ))

    def type_key(self) -> None:
        self.peer._send(input=pb.Input(surface_id=self.surface_id, keys=b" "))

    def drop(self) -> None:
        """Close the connection without detaching, as a lost link does."""
        if self.peer is not None:
            self.peer.close()
            self.peer = None


def main() -> int:
    with termmesh() as c:
        host_key = _start_peer_server(c)
        home_ws = c.current_workspace()
        host_sid = c.new_surface(panel_type="terminal")
        surface_id = uuid.UUID(host_sid).bytes
        other_ws = None
        viewers = []

        def grid():
            probe = PeerClient(host_key, display_name="size-probe")
            probe.connect()
            try:
                probe.handshake()
                for info in probe.list_surfaces():
                    if info.surface_id == surface_id:
                        return (info.cols, info.rows)
            finally:
                probe.close()
            raise termmeshError(f"host surface {host_sid} not listed by the peer server")

        def expect(step: str, want) -> None:
            seen = []

            def _matches():
                seen.append(grid())
                return seen[-1] == want

            if not _wait(_matches, timeout_s=8, interval_s=0.3):
                raise termmeshError(f"{step}: host grid is {seen[-1]}, expected {want}")
            # The grid must hold, not pass through the expected size.
            time.sleep(1.0)
            held = grid()
            if held != want:
                raise termmeshError(f"{step}: host grid moved on to {held}, expected {want}")
            print(f"ok   {step}: {want}")

        def type_in_host_pane() -> None:
            """A real key press through the responder chain; socket text does
            not count as somebody sitting in front of the pane."""
            c.activate_app()
            c.focus_surface(host_sid)
            token = "zq"
            for ch in token:
                c.simulate_shortcut(ch)
            if not _wait(lambda: token in c.read_terminal_text(host_sid), timeout_s=5):
                raise termmeshError(
                    "key presses did not reach the host pane; the steps below would not test typing"
                )
            c.send_surface(host_sid, "\x15")

        try:
            c.focus_surface(host_sid)
            if not _wait(lambda: c.read_terminal_text(host_sid).strip() != "", timeout_s=10):
                raise termmeshError(f"surface {host_sid} shell prompt never rendered")
            local = grid()
            narrow = (max(10, local[0] - 20), local[1] + 6)
            smaller = (narrow[0], local[1])
            if narrow[0] >= local[0]:
                print(f"SKIP: host pane is too narrow to tell the sizes apart ({local})")
                return 0

            # --- 1. typed here first, then an idle viewer attaches
            type_in_host_pane()
            studio = Viewer(host_key, "studio", surface_id, *narrow)
            viewers.append(studio)
            studio.connect()
            expect("idle viewer attaches after local typing", local)

            # --- 2. another workspace and back
            other_ws = c.new_workspace(select=True)
            expect("host pane off screen", narrow)
            c.select_workspace(home_ws)
            expect("host pane back on screen", local)

            # --- 3. the idle viewer's connection drops and returns
            studio.drop()
            expect("viewer gone", local)
            studio.connect()
            expect("idle viewer reconnected", local)

            # --- 4. the viewer is used, reconnects, then another one attaches
            studio.type_key()
            expect("viewer typed", narrow)
            studio.drop()
            studio.connect()
            expect("viewer in use reconnected", narrow)
            studio.drop()
            laptop = Viewer(host_key, "laptop", surface_id, *narrow)
            viewers.append(laptop)
            laptop.connect()
            expect("a different, unused viewer attached", smaller)

            type_in_host_pane()
            expect("typing here takes the grid back", local)
        finally:
            for viewer in viewers:
                viewer.drop()
            if other_ws is not None:
                try:
                    c.close_workspace(other_ws)
                except termmeshError:
                    pass
            try:
                c.close_surface(host_sid)
            except termmeshError:
                pass

    print("PASS: host pane keeps its size against an idle peer viewer")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
