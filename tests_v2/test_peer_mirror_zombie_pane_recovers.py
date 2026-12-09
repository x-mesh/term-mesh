#!/usr/bin/env python3
"""A mirrored pane whose transport closed while its pump was wedged must not be
counted live, and must be replaced without anyone asking: by typing into it,
or by the mirror's own resync.

Production (0.315.0): one live-mirror pane froze and dropped every keystroke
for 11 hours with `send failed: closed`. Its transport had closed, but its
host-to-relay pump was stuck short of the receive-failure path, so no
reconnect ever started. Liveness read only "is a reconnect loop running", so
every mirror resync kept the pane as live, and a failed key send only bumped a
counter.

Reconnecting the pane in place is not a recovery: a wedged pump never reads
the new session, so input would flow while the screen stays frozen. The pane
has to be replaced, which is the only way to get a new pump.

The DEBUG hook holds the pump short of its receive-failure path and closes the
pane's owned transport: the same state, on demand. Nothing here releases the
hold.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
import sys
import time
import uuid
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


def _io(row: dict) -> dict:
    return row.get("io") or {}


def _drop(c, surface_id: str, mode: str) -> dict:
    return dict(
        c._call(
            "debug.peer.mirror_drop_pane_transport",
            {"surface_id": surface_id, "mode": mode},
        )
        or {}
    )


def _text_contains(c, surfaces, needle: str) -> bool:
    for surface in surfaces:
        try:
            if needle in c.read_terminal_text(surface):
                return True
        except termmeshError:
            continue
    return False


def _resync(c) -> dict:
    return c.peer_mirror_status().get("resync") or {}


def _wedge(c, surface_id: str) -> dict:
    """Wedge one mirrored pane and return its row once it stops reading live."""
    before = _mirror_pane(c, surface_id)
    wedged = _drop(c, surface_id, "wedge_pump")
    if not wedged.get("ok"):
        raise termmeshError(f"wedge + transport drop refused: {wedged!r}")
    if not _wait(lambda: _mirror_pane(c, surface_id).get("relay_liveness") != "live", timeout_s=10):
        raise termmeshError(
            "a pane whose transport is closed is still reported live: "
            f"{_mirror_pane(c, surface_id)!r}"
        )
    row = _mirror_pane(c, surface_id)
    if row.get("relay_liveness") != "reconnecting" or row.get("panel_id") != before.get("panel_id"):
        raise termmeshError(f"expected the zombie kept and reconnecting: {row!r}")
    if _io(row).get("session_generation") != _io(before).get("session_generation"):
        raise termmeshError(f"the session moved, so this is not the zombie state: {row!r}")
    return row


def _replaced_and_live(c, surface_id: str, old_panel: str) -> bool:
    row = _mirror_pane(c, surface_id)
    return (
        row.get("panel_id") not in (None, old_panel)
        and row.get("relay_liveness") == "live"
        and _io(row).get("saw_first_byte") is True
    )


def _assert_new_pane_works(c, surface_id: str, ws_host, ws_mirror, host_before, base: int) -> None:
    """Output reaches the replacement pane and its input reaches the host."""
    panel = _mirror_pane(c, surface_id)["panel_id"]
    received = int(_io(_mirror_pane(c, surface_id)).get("bytes_received") or 0)
    marker = f"ZOMBIE_{uuid.uuid4().hex[:8]}"
    expected = f"{marker}_42"
    c.send_surface(panel, f"echo {marker}_$((40+2))\n")
    if not _wait(lambda: _text_contains(c, _surface_ids(c, ws_host), expected), timeout_s=15):
        raise termmeshError(f"input into the replacement pane never reached the host ({expected})")
    if not _wait(
        lambda: int(_io(_mirror_pane(c, surface_id)).get("bytes_received") or 0) > received,
        timeout_s=15,
    ):
        raise termmeshError(
            f"the replacement pane received no host output: {_mirror_pane(c, surface_id)!r}"
        )
    if not _wait(lambda: _text_contains(c, [panel], expected), timeout_s=15):
        raise termmeshError(f"host output never showed in the replacement pane ({expected})")
    if _surface_ids(c, ws_host) != host_before:
        raise termmeshError(
            f"replacing the pane closed or added a host pane: {host_before} -> {_surface_ids(c, ws_host)}"
        )
    # The wedged panel must be closed, not left beside its replacement.
    if not _wait(lambda: len(_surface_ids(c, ws_mirror)) == base, timeout_s=15):
        raise termmeshError(
            f"mirror workspace holds {len(_surface_ids(c, ws_mirror))} surfaces for {base} host panes"
        )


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
        base = len(host_before)
        if base < 2:
            raise termmeshError(f"expected >=2 host surfaces after split, got {host_before}")

        kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
        if not (kicked or {}).get("started"):
            raise termmeshError(f"live mirror kick failed: {kicked!r}")

        def _all_live() -> bool:
            m = c.peer_mirror_status()
            panes = m.get("panes") or []
            return bool(m.get("subscription_alive")) and len(panes) == base and all(
                p.get("relay_liveness") == "live" for p in panes
            )

        if not _wait(_all_live, timeout_s=90):
            raise termmeshError(f"live mirror never went live: {c.peer_mirror_status()!r}")
        mirror = c.peer_mirror_status()
        ws_mirror = mirror.get("workspace_id")
        if not ws_mirror:
            raise termmeshError(f"mirror reports no workspace id: {mirror!r}")
        typed, idle = sorted(p["surface_id"] for p in mirror["panes"])[:2]
        for surface in (typed, idle):
            if not _wait(lambda: _io(_mirror_pane(c, surface)).get("saw_first_byte") is True, timeout_s=30):
                raise termmeshError(f"pane never received host bytes: {_mirror_pane(c, surface)!r}")
        counts = _resync(c)
        stranded_before = int(counts.get("stranded_respawned") or 0)
        wedged_before = int(counts.get("wedged_replaced") or 0)

        # (1) Typing into the zombie replaces it. The pump stays wedged.
        typed_panel = _wedge(c, typed)["panel_id"]
        c.send_surface(typed_panel, "echo typed-into-the-zombie\n")
        if not _wait(lambda: _replaced_and_live(c, typed, typed_panel), timeout_s=30):
            raise termmeshError(
                f"typing into the zombie did not replace it: {_mirror_pane(c, typed)!r} "
                f"resync={_resync(c)!r}"
            )
        counts = _resync(c)
        if int(counts.get("wedged_replaced") or 0) != wedged_before + 1:
            raise termmeshError(f"expected one wedged-pump replacement, got {counts!r}")
        if int(counts.get("stranded_respawned") or 0) != stranded_before:
            raise termmeshError(f"the stranded deadline also respawned the typed pane: {counts!r}")
        _assert_new_pane_works(c, typed, ws_host, ws_mirror, host_before, base)

        # (2) With no typing, a resync watches the zombie and its deadline
        # replaces it.
        idle_panel = _wedge(c, idle)["panel_id"]
        dropped = c.peer_mirror_drop_subscription()
        if not dropped.get("dropped"):
            raise termmeshError(f"subscription drop refused: {dropped!r}")

        def _resynced() -> bool:
            m = c.peer_mirror_status()
            r = m.get("resync") or {}
            return bool(m.get("subscription_alive")) and (
                r.get("kept", 0) + r.get("watching", 0) + r.get("respawned", 0)
            ) == base

        if not _wait(_resynced, timeout_s=30):
            raise termmeshError(f"mirror never resynced: {c.peer_mirror_status()!r}")
        counts = _resync(c)
        if counts.get("kept") != base - 1 or counts.get("watching") != 1:
            raise termmeshError(
                f"resync counted the zombie live: expected kept={base - 1} watching=1, got {counts!r}"
            )
        if not _wait(lambda: _replaced_and_live(c, idle, idle_panel), timeout_s=60):
            raise termmeshError(
                f"the resync deadline did not replace the zombie: {_mirror_pane(c, idle)!r} "
                f"resync={_resync(c)!r}"
            )
        counts = _resync(c)
        if int(counts.get("stranded_respawned") or 0) != stranded_before + 1:
            raise termmeshError(f"expected one stranded respawn, got {counts!r}")
        if int(counts.get("wedged_replaced") or 0) != wedged_before + 1:
            raise termmeshError(f"the untyped zombie was replaced as if typed into: {counts!r}")
        _assert_new_pane_works(c, idle, ws_host, ws_mirror, host_before, base)
        if _mirror_pane(c, typed).get("relay_liveness") != "live":
            raise termmeshError(f"the first replacement fell out of live: {_mirror_pane(c, typed)!r}")

        # (3) Both at once: a resync is watching the zombie when someone types
        # into it. Typing replaces it; the deadline must then find nothing to do.
        both_panel = _wedge(c, typed)["panel_id"]
        dropped = c.peer_mirror_drop_subscription()
        if not dropped.get("dropped"):
            raise termmeshError(f"subscription drop refused: {dropped!r}")
        if not _wait(lambda: _resynced() and _resync(c).get("watching") == 1, timeout_s=30):
            raise termmeshError(f"resync is not watching the zombie: {c.peer_mirror_status()!r}")
        c.send_surface(both_panel, "echo typed-while-watched\n")
        if not _wait(lambda: _replaced_and_live(c, typed, both_panel), timeout_s=15):
            raise termmeshError(
                f"typing did not replace the watched zombie before its deadline: "
                f"{_mirror_pane(c, typed)!r} resync={_resync(c)!r}"
            )
        replacement = _mirror_pane(c, typed)["panel_id"]
        if int(_resync(c).get("wedged_replaced") or 0) != wedged_before + 2:
            raise termmeshError(f"expected a second wedged-pump replacement, got {_resync(c)!r}")
        # The deadline was armed at the resync; give it its full grace to misfire.
        if _wait(
            lambda: int(_resync(c).get("stranded_respawned") or 0) != stranded_before + 1
            or _mirror_pane(c, typed).get("panel_id") != replacement,
            timeout_s=26,
        ):
            raise termmeshError(
                f"the deadline respawned a pane typing had already replaced: "
                f"{_mirror_pane(c, typed)!r} resync={_resync(c)!r}"
            )
        _assert_new_pane_works(c, typed, ws_host, ws_mirror, host_before, base)

    print("PASS: a wedged mirror pane is not live, and typing or a resync replaces it once with a working pane")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
