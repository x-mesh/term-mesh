#!/usr/bin/env python3
"""The mirrored-tabs flow, with every host pane held by the host's daemon.

Runs `test_peer_mirror_host_tabs.py` with terminal.daemonOwnedPanes.enabled
on, so each mirror leaf but the workspace's seed pane attaches on the
session-owner daemon instead of the host app. The flow opens, selects, and closes tabs from the mirror; those
controls still address the host app's surface ids, while the relays run on
the daemon's. At the end every pane but the seed must be attached on the daemon.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_peer_mirror_daemon_panes import defaults_read, defaults_restore, set_enabled
import test_peer_mirror_host_tabs


def main() -> int:
    daemon_unix = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
    if not daemon_unix.endswith(".sock"):
        print("SKIP: TERMMESH_DAEMON_UNIX_PATH is not set")
        return 0
    daemon_peer = daemon_unix[: -len(".sock")] + "-peer.sock"
    old_setting = defaults_read()
    set_enabled(True)
    try:
        test_peer_mirror_host_tabs.main()
        with termmesh() as c:
            rows = c.peer_mirror_status().get("panes") or []
            if not rows:
                raise termmeshError("the mirror reports no panes after the tabs flow")
            stray = [r for r in rows if daemon_peer not in str(r.get("attached_host_key", ""))]
            # workspace.create's seed pane is an app shell: the setting covers
            # splits and new tabs, not a new workspace's first pane.
            if len(stray) > 1 or len(rows) - len(stray) < 3:
                raise termmeshError(f"mirror panes not attached on {daemon_peer}: {stray!r} of {len(rows)}")
        print(f"PASS: the mirrored-tabs flow ran on {len(rows) - len(stray)} daemon-attached panes "
              f"and {len(stray)} app pane(s)")
    finally:
        defaults_restore(old_setting)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
