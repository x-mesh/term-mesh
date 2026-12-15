#!/usr/bin/env python3
"""The mirrored-tabs flow, with every host pane held by the host's daemon.

Runs `test_peer_mirror_host_tabs.py` with terminal.daemonOwnedPanes.enabled
on, so each mirror leaf but the workspace's seed pane attaches on the
session-owner daemon instead of the host app. The flow opens, selects, and
closes tabs from the mirror; those controls still address the host app's
surface ids, while the relays run on the daemon's. At the end every pane but
the seed must be attached on the daemon.

Loopback: the app mirrors its own workspace through the in-app peer server.
"""
import base64
import os
import sys
import time
import uuid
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
    # A new workspace's first pane is an app shell: workspace creation does
    # not consult the setting, only splits and new tabs do. Record it so the
    # one app-attached mirror row can be matched to it by id.
    seeds: list[str] = []
    original_new_workspace = termmesh.new_workspace

    def recording_new_workspace(self, *args, **kwargs):
        ws = original_new_workspace(self, *args, **kwargs)
        time.sleep(1.0)
        seeds.extend(str(s) for _, s, _ in self.list_surfaces(ws))
        return ws

    old_setting = defaults_read()
    set_enabled(True)
    termmesh.new_workspace = recording_new_workspace
    try:
        test_peer_mirror_host_tabs.main()
        seed_wire = {base64.b64encode(uuid.UUID(s).bytes).decode() for s in seeds}
        with termmesh() as c:
            rows = c.peer_mirror_status().get("panes") or []
            if not rows:
                raise termmeshError("the mirror reports no panes after the tabs flow")
            on_daemon = [r for r in rows if daemon_peer in str(r.get("attached_host_key", ""))]
            stray = [r for r in rows if r not in on_daemon]
            print(f"seed pane(s) {sorted(seed_wire)}; app-attached rows "
                  f"{[r['surface_id'] for r in stray]}; daemon-attached rows {[r['surface_id'] for r in on_daemon]}")
            wrong = [r for r in stray if r["surface_id"] not in seed_wire]
            if wrong or len(on_daemon) < 3:
                raise termmeshError(f"mirror panes other than the seed not attached on {daemon_peer}: {wrong!r}")
        print(f"PASS: the mirrored-tabs flow ran on {len(on_daemon)} daemon-attached panes; "
              f"the {len(stray)} app-attached pane(s) are the workspace's seed")
    finally:
        termmesh.new_workspace = original_new_workspace
        defaults_restore(old_setting)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
