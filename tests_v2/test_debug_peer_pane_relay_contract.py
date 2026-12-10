#!/usr/bin/env python3
"""
Regression test: `debug.peer.pane_relay` answers its failures in the shape
its callers branch on.

`test_relay_reconnect_fidelity.py` drives the method only on panes that have
a relay. A caller that asks about a pane without one, or about a surface that
does not exist, must get `{ok: false, error: "no_relay"}` as a result, not a
JSON-RPC error and not a success with no generation. Bad arguments are
JSON-RPC `invalid_params` errors.

`no_owned_transport` (a `drop` on a relay that has no transport of its own)
is not covered here: reaching it needs a relay in a state the socket cannot
set up on demand.
"""

import os
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
METHOD = "debug.peer.pane_relay"


def _expect_no_relay(client: termmesh, params: dict, label: str) -> None:
    payload = client._call(METHOD, params)
    if payload != {"ok": False, "error": "no_relay"}:
        raise termmeshError(f"{label}: expected {{ok: false, error: no_relay}}, got {payload!r}")


def _expect_invalid_params(client: termmesh, params: dict, label: str) -> None:
    try:
        payload = client._call(METHOD, params)
    except termmeshError as error:
        if error.code != "invalid_params":
            raise termmeshError(f"{label}: expected invalid_params, got {error.code!r}: {error}") from None
        return
    raise termmeshError(f"{label}: expected invalid_params, got a result {payload!r}")


def main() -> int:
    with termmesh(SOCKET_PATH) as client:
        workspace_id = client.new_workspace()
        try:
            surfaces = client._call("surface.list", {"workspace_id": workspace_id}) or {}
            rows = surfaces.get("surfaces") or []
            local_id = next((str(row.get("id") or "") for row in rows if row.get("id")), "")
            if not local_id:
                raise termmeshError(f"new workspace has no surface: {surfaces!r}")

            # A local shell has no relay, whatever the action.
            _expect_no_relay(client, {"surface_id": local_id}, "local pane, default action")
            _expect_no_relay(client, {"surface_id": local_id, "action": "status"}, "local pane, status")
            _expect_no_relay(client, {"surface_id": local_id, "action": "drop"}, "local pane, drop")

            # A surface nobody has is answered the same way, not as an error.
            unknown = str(uuid.uuid4()).upper()
            _expect_no_relay(client, {"surface_id": unknown}, "unknown surface, status")
            _expect_no_relay(client, {"surface_id": unknown, "action": "drop"}, "unknown surface, drop")

            _expect_invalid_params(client, {}, "missing surface_id")
            _expect_invalid_params(client, {"surface_id": "not-a-uuid"}, "malformed surface_id")
            _expect_invalid_params(
                client, {"surface_id": local_id, "action": "restart"}, "unknown action"
            )
        finally:
            client.close_workspace(workspace_id)

    print("PASS: debug.peer.pane_relay answers no_relay and invalid_params in the documented shape")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
