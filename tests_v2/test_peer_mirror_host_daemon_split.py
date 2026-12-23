#!/usr/bin/env python3
"""A live mirror shows the daemon panes its host opens while it is attached.

On 2026-12-23 a workspace mirrored from another Mac kept showing four panes
after four splits on the host. With terminal.daemonOwnedPanes.enabled on, a
new pane waits for its daemon shell for about 0.12 s. The host's layout push,
sent 0.12 s after the split, listed the waiting pane as one the host app
serves. The viewer asked the app for it, the app refused it because the pane
showed its daemon shell by then, and the viewer left the pane out until it
reconnected ("Host no longer has 1 mirrored surface(s)").

Asserted, with a live mirror already open on a workspace of one app pane:
- after each of several splits, and after a new tab, the mirror maps the new
  pane with a live relay attached to the daemon, not to the host app;
- the mirror counts no refused surface.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
import base64
import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
SPLITS = ["right", "down", "right", "down"]


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.2):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
            if last:
                return last
        except termmeshError as exc:
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def set_enabled(on: bool) -> None:
    subprocess.run(
        ["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"], check=True
    )


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def hex_id(panel_id: str) -> str:
    return panel_id.replace("-", "").lower()


def main() -> int:
    old_setting = defaults_read()
    try:
        set_enabled(False)
        with termmesh(SOCKET_PATH) as c:
            created: list[str] = []
            try:
                host_ws = c.new_workspace()
                created.append(host_ws)
                time.sleep(1.0)
                app_pane = c.list_surfaces(host_ws)[0][1]
                c.focus_surface(app_pane)
                c.wait_for_terminal_text(app_pane, timeout_s=15)

                kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
                if not (kicked or {}).get("started"):
                    fail(f"live mirror kick failed: {kicked!r}")

                def rows() -> dict:
                    return {
                        base64.b64decode(p["surface_id"]).hex(): p
                        for p in c.peer_mirror_status().get("panes") or []
                    }

                wait_for(lambda: set(rows()) == {hex_id(app_pane)}, 60, "the mirror to map the app pane")
                # The pane is shown on the host, where a user splits it.
                c._call("workspace.select", {"workspace_id": host_ws})
                time.sleep(1.0)
                set_enabled(True)
                # The app reads the setting through cfprefsd.
                time.sleep(1.0)

                def surfaces() -> set:
                    return {s for _, s, _ in c.list_surfaces(host_ws)}

                def open_and_check(method: str, params: dict, what: str) -> str:
                    before = surfaces()
                    c._call(method, params)
                    new = next(iter(wait_for(lambda: surfaces() - before, 15, f"{what} to appear on the host")))
                    if not wait_for(
                        lambda: (c._call("debug.daemon_fallback_banner", {"surface_id": new}) or {}).get("daemon_owned"),
                        15, f"{what} to be daemon-owned",
                    ):
                        fail("unreachable")

                    def shown():
                        row = rows().get(hex_id(new))
                        return row if row and row.get("relay_liveness") == "live" else None

                    try:
                        row = wait_for(shown, 20, f"the mirror to show {what}")
                    except termmeshError as exc:
                        s = c.peer_mirror_status()
                        fail(f"{exc}; refused={s.get('host_refused_surface_count')} shape={s.get('shape')}")
                    if base64.b64decode(row["attached_surface_id"]).hex() == hex_id(new):
                        fail(f"{what} is attached to the host app, not to the daemon: {row!r}")
                    print(f"OK: the mirror shows {what}")
                    return new

                source = app_pane
                for number, direction in enumerate(SPLITS, 1):
                    source = open_and_check(
                        "surface.split",
                        {"workspace_id": host_ws, "surface_id": source, "direction": direction},
                        f"split {number} ({direction})",
                    )
                open_and_check(
                    "surface.create",
                    {"workspace_id": host_ws, "surface_id": source, "type": "terminal", "focus": True},
                    "a new tab",
                )
                refused = c.peer_mirror_status().get("host_refused_surface_count")
                if refused:
                    fail(f"the mirror still leaves out {refused} surface(s)")
                print("PASS: the mirror shows each daemon pane the host opened")
            finally:
                # The mirror first, so it does not react to the host closing.
                try:
                    mirror = c.peer_mirror_status().get("workspace_id")
                except termmeshError:
                    mirror = None
                if mirror:
                    created.insert(0, mirror)
                for ws in created:
                    try:
                        c._call("workspace.close", {"workspace_id": ws})
                    except termmeshError as exc:
                        print(f"WARN: closing workspace {ws} failed: {exc}")
    finally:
        defaults_restore(old_setting)
    return 0


if __name__ == "__main__":
    sys.exit(main())
