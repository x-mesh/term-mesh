#!/usr/bin/env python3
"""Two mirror reconcile passes must never run at once.

Seen in production after a Mac woke from sleep: the stranded-pane deadline
started a respawn pass, and the subscription reconnect started a second one
while the first was still attaching. Both attached every pane, one threw its
copies away, and the reconnect kept no pane that had just recovered.

The respawn pass goes through the scheduled-apply chain; the reconnect pass
used to call reconcile directly. Each attach is held open so the two passes
are guaranteed to be in flight together unless they are serialized.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

ATTACH_DELAY_S = 1.5


def _wait(predicate, timeout_s: float = 30.0, interval_s: float = 0.3) -> bool:
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        if predicate():
            return True
        time.sleep(interval_s)
    return False


def _surface_ids(c, workspace) -> list:
    return sorted(s for _, s, _ in c.list_surfaces(workspace))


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
        host = _surface_ids(c, ws_host)

        kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
        if not (kicked or {}).get("started"):
            raise termmeshError(f"live mirror kick failed: {kicked!r}")

        def _all_live() -> bool:
            panes = c.peer_mirror_status().get("panes") or []
            return len(panes) == len(host) and all(
                p.get("relay_liveness") == "live" for p in panes
            )

        if not _wait(_all_live, timeout_s=90):
            raise termmeshError(f"live mirror never went live: {c.peer_mirror_status()!r}")
        mirror = c.peer_mirror_status()
        ws_mirror = mirror.get("workspace_id")
        old_panels = {p["panel_id"] for p in mirror["panes"]}

        try:
            armed = c.peer_mirror_reconcile_attach_delay(ATTACH_DELAY_S, respawn_all=True)
            if not armed.get("respawned"):
                raise termmeshError(f"respawn pass did not start: {armed!r}")
            time.sleep(0.5)
            dropped = c.peer_mirror_drop_subscription()
            if not dropped.get("dropped"):
                raise termmeshError(f"subscription drop refused: {dropped!r}")

            def _replaced_and_live() -> bool:
                panes = c.peer_mirror_status().get("panes") or []
                return _all_live() and not ({p["panel_id"] for p in panes} & old_panels)

            if not _wait(_replaced_and_live, timeout_s=90):
                raise termmeshError(f"mirror never settled: {c.peer_mirror_status()!r}")
        finally:
            c.peer_mirror_reconcile_attach_delay(0)

        status = c.peer_mirror_status()
        peak = status.get("reconcile_passes_in_flight_peak")
        if peak != 1:
            raise termmeshError(f"reconcile passes overlapped: peak={peak!r}")
        if len(_surface_ids(c, ws_mirror)) != len(host):
            raise termmeshError(
                f"mirror holds {len(_surface_ids(c, ws_mirror))} panels for {len(host)} host panes"
            )

    print("PASS: a respawn pass and a reconnect pass run one after the other")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
