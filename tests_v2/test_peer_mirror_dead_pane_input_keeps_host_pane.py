#!/usr/bin/env python3
"""Input into a mirrored pane whose relay ended must not close the host pane.

Regression: a relay pane's helper exits when its relay ends. Ghostty then
closes the surface on the next key or text input ("press any key to close"),
and in a live mirror that close was forwarded to the host as ClosePane, ending
the live host pane the dead view was showing. Seen in production as a host
"ssh" pane vanishing right after a reconnect left its mirror pane dead.

A manual-IO pane (the default; TERMMESH_PEER_RELAY_MANUAL_IO=0 restores the
helper) has no helper and no "press any key to close" state. The same input
must still leave the host pane and the dead view in place.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


def _wait(predicate, timeout_s: float = 30.0, interval_s: float = 0.3) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if predicate():
            return True
        time.sleep(interval_s)
    return False


def _surface_ids(c, workspace) -> list:
    return sorted(s for _, s, _ in c.list_surfaces(workspace))


def _mirror_pane(c, surface_id: str) -> dict:
    panes = c.peer_mirror_status().get("panes") or []
    return next((p for p in panes if p.get("surface_id") == surface_id), {})


def main() -> int:
    with termmesh() as c:
        surfaces = c.list_surfaces()
        seed = next((s for _, s, focused in surfaces if focused), None)
        seed = seed or (surfaces[0][1] if surfaces else None)
        if not seed:
            raise termmeshError("fresh workspace has no seed surface")
        c.focus_surface(seed)
        if not _wait(lambda: c.read_terminal_text(seed).strip() != "", timeout_s=15):
            raise termmeshError("seed surface never rendered")
        ws_host = next(w[1] for w in c.list_workspaces() if w[3])
        c.new_split("right")
        time.sleep(1.0)
        host_before = _surface_ids(c, ws_host)
        if len(host_before) < 2:
            raise termmeshError(f"expected >=2 host surfaces after split, got {host_before}")

        kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
        if not (kicked or {}).get("started"):
            raise termmeshError(f"live mirror kick failed: {kicked!r}")

        def _all_live() -> bool:
            panes = c.peer_mirror_status().get("panes") or []
            return len(panes) == len(host_before) and all(
                p.get("relay_liveness") == "live" for p in panes
            )

        if not _wait(_all_live, timeout_s=90):
            raise termmeshError(f"live mirror never went live: {c.peer_mirror_status()!r}")
        mirror = c.peer_mirror_status()
        ws_mirror = mirror.get("workspace_id")
        victim = sorted(p["surface_id"] for p in mirror["panes"])[0]
        victim_panel = _mirror_pane(c, victim)["panel_id"]
        # A relay stopped before its first byte leaves the helper waiting, so
        # no child exit and nothing for the input below to close.
        if not _wait(
            lambda: (_mirror_pane(c, victim).get("io") or {}).get("saw_first_byte") is True,
            timeout_s=30,
        ):
            raise termmeshError(f"victim pane never received host bytes: {_mirror_pane(c, victim)!r}")

        ended = c.peer_mirror_end_pane_relay(victim)
        if not ended.get("ok"):
            raise termmeshError(f"end pane relay refused: {ended!r}")
        if not _wait(lambda: _mirror_pane(c, victim).get("relay_liveness") == "ended", timeout_s=30):
            raise termmeshError(f"relay never reported ended: {_mirror_pane(c, victim)!r}")
        # The bug needs Ghostty's "press any key to close" state, which only
        # exists once the relay helper process has exited.
        uses_helper = os.environ.get("TERMMESH_PEER_RELAY_MANUAL_IO") == "0"
        if uses_helper and not _wait(
            lambda: _mirror_pane(c, victim).get("child_process_exited") is True, timeout_s=15
        ):
            raise termmeshError(
                f"relay helper never exited, so input cannot exercise the close path: "
                f"{_mirror_pane(c, victim)!r}"
            )

        c.send_surface(victim_panel, "a")
        c.send_key_surface(victim_panel, "enter")

        if _wait(lambda: _surface_ids(c, ws_host) != host_before, timeout_s=6):
            raise termmeshError(
                f"input into a dead mirror pane closed a live host pane: "
                f"{host_before} -> {_surface_ids(c, ws_host)}"
            )
        if victim_panel not in _surface_ids(c, ws_mirror):
            raise termmeshError(
                f"the dead mirror pane was closed by input instead of keeping its banner: "
                f"{_surface_ids(c, ws_mirror)}"
            )

    print("PASS: input into a dead mirror pane keeps the host pane and the local slot")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
