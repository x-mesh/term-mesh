#!/usr/bin/env python3
"""Select one exact shell from the Cmd+P remote-shell scope."""
import base64
import json
import os
import uuid
from contextlib import ExitStack

from termmesh import termmesh
from test_remote_pane_end_vs_detach_linux import PROFILE_ENV, _host_peer, _sessions, _wait
from test_remote_leader_owner_wake import fixture_topology_or_skip, gate_g1_rust_fixture


def main() -> int:
    topology = fixture_topology_or_skip("Cmd+P remote shell scope")
    if topology is None:
        return 0
    _, remote_dir = topology
    profile = json.loads(os.environ[PROFILE_ENV])[0]
    token = uuid.uuid4().hex[:8]
    with termmesh() as app, ExitStack() as cleanup:
        peer = cleanup.enter_context(_host_peer(profile["sshTarget"], profile["remoteSocket"]))
        surfaces = []
        names = [f"shell-{kind}-{token}" for kind in ("wanted", "other")]
        for name in names:
            before = {bytes(row.surface_id) for row in peer.list_surfaces()}
            workspace = peer.create_workspace(name)
            cleanup.callback(peer.delete_workspace, workspace)
            [surface] = {bytes(row.surface_id) for row in peer.list_surfaces()} - before
            surfaces.append(surface)

        gate_g1_rust_fixture(app, topology[0], remote_dir)
        app.activate_app()
        window = app.current_window()
        local_title = f"local-{token}"
        local = app.new_workspace(window_id=window)
        cleanup.callback(app.close_workspace, local)
        app.rename_workspace(local_title, workspace=local)
        other_local = app.new_workspace(window_id=window)
        cleanup.callback(app.close_workspace, other_local)
        assert app.current_workspace() == other_local

        def query(value):
            app._call("debug.command_palette.set_query", {"window_id": window, "query": value})

        def visible_rows(mode):
            snapshot = app.command_palette_results(window, limit=30)
            return snapshot.get("results") if snapshot.get("mode") == mode else None

        app._call("debug.command_palette.toggle", {"window_id": window})
        query(local_title)
        rows = _wait(lambda: visible_rows("switcher"), 5)
        assert rows and all(not row["command_id"].startswith("remote-shell.") for row in rows), rows
        app.simulate_shortcut("enter")
        assert _wait(lambda: app.current_workspace() == local, 5), "the usual Cmd+P scope lost local switching"

        app._call("debug.command_palette.toggle", {"window_id": window})
        query("@")

        def select_remote_shells():
            snapshot = app.command_palette_results(window, limit=30)
            if snapshot.get("mode") != "peers" or snapshot.get("query") != "":
                return False
            for index, row in enumerate(snapshot.get("results") or []):
                if row["command_id"] != "peer.remote-shells":
                    continue
                selected = snapshot["selected_index"]
                if selected == index:
                    return True
                app.simulate_shortcut("down" if selected < index else "up")
                return False
            return False

        assert _wait(select_remote_shells, 5), "empty @ scope did not offer a selectable Remote Shells row"
        app.simulate_shortcut("enter")

        def entered_remote_shells():
            snapshot = app.command_palette_results(window, limit=30)
            # The debug query omits the scope prefix: this pair represents @@.
            return snapshot.get("mode") == "remoteShells" and snapshot.get("query") == ""

        assert _wait(entered_remote_shells, 5), "selecting Remote Shells did not enter the empty @@ scope"
        query("@@" + token)
        rows = _wait(lambda: rows if len(rows := visible_rows("remoteShells") or []) == 2 else None, 10)
        assert rows and all(row["command_id"].startswith("remote-shell.") for row in rows), rows
        query("@@" + names[0])
        wanted = base64.b64encode(surfaces[0]).decode()
        def wanted_first():
            rows = visible_rows("remoteShells") or []
            return rows and rows[0]["command_id"].endswith(":" + wanted)
        assert _wait(wanted_first, 5), "the requested shell was not the top match"
        baseline = {row["surface_id"] for row in _sessions(app)}
        app.simulate_shortcut("enter")
        added = _wait(
            lambda: {row["surface_id"] for row in _sessions(app)} - baseline or None, 10,
        )
        assert added == {wanted}, (added, wanted)
        assert app.current_workspace() == local

    print("PASS: Cmd+P opened only the requested remote shell and still switches local workspaces")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
