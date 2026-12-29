#!/usr/bin/env python3
"""A restored pane moved before its shell arrived still gets that shell.

After a relaunch each daemon-owned pane waits for the daemon to answer. The
attach looked for the pane only in the workspace it was restored in, so a pane
moved to another workspace meanwhile counted as closed: its session was
dropped and the pane kept waiting with no shell.

The daemon is held with surface admission closed while the app replaces it (as
in test_daemon_restore_during_app_replace.py), and all but one of the restored
panes are moved to another workspace during that hold. Every pane must then
answer from the same shell (surface id and pid) as before the relaunch.
"""

import signal
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import test_daemon_restore_during_app_replace as base
from termmesh import termmesh, termmeshError

HANDOFF_HOLD_MS = 10000


def shells_in(c, ws: str, count: int) -> list:
    base.TERMINAL_COUNT = count
    c.select_workspace(ws)
    return base.shells(c, ws, 60)


def main() -> int:
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, base.end_on_signal)
    total = base.TERMINAL_COUNT
    old_setting = base.defaults_read()
    plist = base.info_plist()
    real_version = base.read_version(plist)
    opened = []
    try:
        base.set_enabled(False)
        with termmesh(base.SOCKET_PATH) as c:
            home = c.new_workspace()
            opened.append(home)
            target = c.new_workspace()
            opened.append(target)
            first = c.list_surfaces(home)[0][1]
            c.select_workspace(home)
            c.wait_for_terminal_text(first, timeout_s=15)
            c._call("surface.split", {"surface_id": first, "direction": "right", "focus": False})
            for _ in range(total - 2):
                c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": False})
            base.set_enabled(True)
            c.relaunch()
            before = shells_in(c, home, total)
            target_before = shells_in(c, target, 1)
            image_started = base.daemon_status().get("image_started_at_ms")

            def spoof_version() -> None:
                base.write_version(plist, base.SPOOFED_VERSION)
                base.hold_file().write_text(f"{HANDOFF_HOLD_MS}\n")

            c.relaunch(while_stopped=spoof_version)
            restored = base.terminals(c, home)
            if len(restored) != total:
                base.fail(f"{len(restored)} of {total} panes restored")
            for sid in restored[:-1]:
                c._call("surface.move", {"surface_id": sid, "workspace_id": target, "focus": False})
            if base.daemon_status().get("image_started_at_ms") != image_started:
                base.fail("the daemon was replaced before the panes moved; the hold did not cover the moves")

            base.wait_for(
                lambda: base.daemon_status().get("image_started_at_ms") not in (None, image_started),
                60, "the app to replace the daemon in place on launch",
            )
            after = sorted(shells_in(c, target, total) + shells_in(c, home, 1))
            expected = sorted(before + target_before)
            if after != expected:
                base.fail(f"moved panes did not keep their shells: {expected} -> {after}")
    finally:
        base.hold_file().unlink(missing_ok=True)
        base.write_version(plist, real_version)
        for ws in opened:
            try:
                with termmesh(base.SOCKET_PATH) as c:
                    c.close_workspace(ws)
            except termmeshError:
                pass
        base.defaults_restore(old_setting)

    print(f"PASS: {total - 1} panes moved while they waited for the daemon kept their shells")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
