#!/usr/bin/env python3
"""Phase 2B live workspace mirror: a main-window workspace that tracks a
host workspace in BOTH directions — host layout pushes reshape the local
bonsplit tree (reconciler), and local structural actions forward to the
host as WorkspaceControl requests instead of mutating locally.

Loopback: the app mirrors its own FIRST workspace (A) into a new live
mirror workspace (B) via the in-app peer server.

Covers:
  1. Open: live mirror of A (2 leaves after a seed split) → mirror_status
     reports subscription_alive, leaf_count == 2, one shared lease.
  2. Host→mirror: splitting A pushes a layout → B converges to 3 leaves.
  3. Mirror→host: socket-splitting B forwards (B does NOT grow a local
     pane by itself) → A gains a pane → the echo push converges B to 4.
  4. Close forwarding: socket-closing a B pane forwards → both sides
     drop to 3; a surviving B pane still renders (PTY continuity).
  5. Move B into a new window and recover lost render targets in all panes.
  6. Teardown: closing B releases every session, the lease, and the
     mirror controller.
"""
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


def _mirror(c) -> dict:
    try:
        status = c._call("debug.peer.mirror_status", {}) or {}
    except termmeshError:
        return {}
    mirrors = (status.get("status") or {}).get("mirrors") or []
    return mirrors[0] if mirrors else {}


def _pane_status(c) -> dict:
    try:
        return c.peer_pane_status()
    except termmeshError:
        return {}


def _check_window_move(c, workspace_id, expected_panels, host_workspace):
    # Use the same workspace detach/attach as a sidebar tear-off. A selected
    # mirror stays visible throughout, so only one pane gets a focus change.
    ids = sorted(sid for _, sid, _ in c.list_surfaces(workspace_id))
    if len(ids) != expected_panels:
        raise termmeshError(f"expected {expected_panels} mirror surfaces, got {ids}")

    def states(inject=False):
        return [c._call("debug.blank_recovery.state", {
            "workspace_id": workspace_id, "surface_id": sid, "inject": inject,
        }) for sid in ids]

    # Let initial visibility checks finish so they cannot mask a missed move.
    if not _wait(lambda: all(s["checks"] and not s["pending"] and not s["current_problem"]
                             for s in states()), timeout_s=10):
        raise termmeshError(f"mirror did not settle before move: {states()}")

    def mounted():
        panels = c.layout_debug().get("selectedPanels") or []
        return {p["panelId"] for p in panels if p.get("inWindow") and not p.get("hidden")} == set(ids)

    def move_to(window):
        c.move_workspace_to_window(workspace_id, window)
        c.focus_window(window)
        c.select_workspace(workspace_id)

    # Move a background mirror while its hidden views are still mounted in
    # the source window. Check after the retiring SwiftUI tree has gone away:
    # the destination can be visible briefly before a late hide from the source.
    source = c.current_window()
    c.select_workspace(host_workspace)
    if not _wait(lambda: not mounted(), timeout_s=5):
        raise termmeshError("source did not switch away from the mirror")
    window = c.new_window()
    move_to(window)
    if not _wait(mounted, timeout_s=5):
        raise termmeshError(f"background mirror failed to mount: {c.layout_debug()}")
    time.sleep(1)
    if not mounted():
        raise termmeshError(f"retiring window hid the moved mirror: {c.layout_debug()}")

    # Exercise the selected-workspace path separately.
    move_to(source)
    if not _wait(mounted, timeout_s=5):
        raise termmeshError("mirror failed to return to the source")
    move_to(window)
    if not _wait(mounted, timeout_s=5, interval_s=0.05):
        raise termmeshError(f"mirror failed to mount: {c.layout_debug()}")
    # Drop actual GPU resources without telling the visibility controller.
    # Do not simulate a successful rebuild or focus each pane to wake it.
    faults = states(inject=True)
    if not all(s["injected"] for s in faults):
        raise termmeshError(f"renderer fault injection failed: {faults}")

    def recovered():
        return all(s["rebuilds"] == fault["rebuilds"] + 1 and not s["current_problem"]
                   for s, fault in zip(states(), faults))

    if not _wait(recovered, timeout_s=10):
        raise termmeshError(f"mirror renderers did not recover: {states()}")
    print("Recovered moved mirror", [(s["surface_ref"], s["last_reason"]) for s in states()])
    return window


def main() -> int:
    with termmesh() as c:
        # ── seed workspace A with a split (2 leaves). The runner already
        # creates one terminal surface in a fresh workspace. Reuse it instead
        # of adding a second tab to the same pane: ClosePane closes one active
        # tab first, so a hidden sibling tab would replace the visible leaf
        # and correctly keep the pane count unchanged.
        surfaces = c.list_surfaces()
        sid = next((surface_id for _, surface_id, focused in surfaces if focused), None)
        sid = sid or (surfaces[0][1] if surfaces else None)
        if not sid:
            raise termmeshError("fresh workspace has no seed surface")
        c.focus_surface(sid)
        if not _wait(lambda: c.read_terminal_text(sid).strip() != "", timeout_s=10):
            raise termmeshError("seed surface never rendered")
        workspaces = c.list_workspaces()
        ws_a = next(w[1] for w in workspaces if w[3])  # selected workspace id
        c.new_split("right")
        time.sleep(1.0)
        # Session restore may have left extra panes from earlier runs —
        # assert deltas against this baseline, not absolute counts.
        base_a = len(c.list_panes())
        if base_a < 2:
            raise termmeshError(f"expected >=2 panes in A after seed split, got {base_a}")

        # ── 1. open the live mirror
        kicked = c._call("debug.peer.open_workspace_mirror", {"live": True})
        if not (kicked or {}).get("started"):
            raise termmeshError(f"live mirror kick failed: {kicked!r}")
        if not _wait(lambda: _mirror(c).get("leaf_count") == base_a
                     and _mirror(c).get("subscription_alive"), timeout_s=90):
            raise termmeshError(
                f"live mirror never converged to {base_a} leaves: {_mirror(c)!r}"
            )
        mirror = _mirror(c)
        ws_b = mirror.get("workspace_id")
        if not ws_b:
            raise termmeshError(f"mirror reports no workspace id: {mirror!r}")
        status = _pane_status(c)
        if status.get("lease_count") != 1:
            raise termmeshError(f"expected 1 shared lease, got {status!r}")

        # ── 2. host → mirror: split A, B follows
        c.select_workspace(ws_a)
        time.sleep(0.5)
        c.new_split("down")
        if not _wait(lambda: _mirror(c).get("leaf_count") == base_a + 1, timeout_s=30):
            raise termmeshError(f"mirror did not follow host split: {_mirror(c)!r}")

        # ── 3. mirror → host: split B, forwards to A, echo converges B
        c.select_workspace(ws_b)
        time.sleep(0.5)
        # The socket split MUST fail locally: in mirror mode the request
        # forwards to the host and creates nothing here. A success would
        # mean the gate leaked and B mutated its own layout.
        try:
            c.new_split("right")
            raise termmeshError("mirror-side split created a LOCAL pane (gate leaked)")
        except termmeshError as e:
            if "Failed to create split" not in str(e):
                raise
        # Forwarded split: A must gain a pane…
        def _a_panes() -> int:
            c.select_workspace(ws_a)
            return len(c.list_panes())
        if not _wait(lambda: _a_panes() == base_a + 2, timeout_s=30):
            raise termmeshError(f"host A never gained the forwarded pane: {_a_panes()}")
        # …and the echo push converges B.
        if not _wait(lambda: _mirror(c).get("leaf_count") == base_a + 2, timeout_s=30):
            raise termmeshError(f"mirror did not converge after forwarded split: {_mirror(c)!r}")

        # ── 4. close forwarding: close B's focused pane
        c.select_workspace(ws_b)
        time.sleep(0.5)
        # Close forwards too. (The socket handler reports ok regardless of
        # closePanel's return, so the gate is proven by convergence on
        # BOTH sides below — the host must lose the pane, which can only
        # happen via the forwarded request.)
        c._call("surface.close", {})
        if not _wait(lambda: _mirror(c).get("leaf_count") == base_a + 1, timeout_s=30):
            raise termmeshError(f"mirror did not converge after forwarded close: {_mirror(c)!r}")
        if not _wait(lambda: _a_panes() == base_a + 1, timeout_s=15):
            raise termmeshError(f"host A did not lose the closed pane: {_a_panes()}")
        # PTY continuity: a surviving mirror pane still renders bytes.
        c.select_workspace(ws_b)
        time.sleep(0.5)
        if not _wait(lambda: c.read_terminal_text(None).strip() != "", timeout_s=20):
            raise termmeshError("surviving mirror pane rendered nothing after reconcile")

        window = _check_window_move(c, ws_b, base_a + 1, ws_a)

        # ── 6. teardown: closing B releases sessions + lease + mirror
        c.close_workspace(ws_b)

        def _cleaned() -> bool:
            if _mirror(c):
                return False
            s = _pane_status(c)
            return not (s.get("pane_sessions") or []) and s.get("lease_count", 1) == 0

        if not _wait(_cleaned, timeout_s=20):
            raise termmeshError(
                f"mirror close did not clean up: mirror={_mirror(c)!r} panes={_pane_status(c)!r}"
            )

        c.close_window(window)
        print("OK test_peer_workspace_mirror_live")
        return 0


if __name__ == "__main__":
    sys.exit(main())
