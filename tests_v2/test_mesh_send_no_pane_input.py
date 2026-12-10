#!/usr/bin/env python3
"""Refused mesh sends must write zero bytes to an adopted terminal."""
from __future__ import annotations

import shlex
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path

from termmesh import termmesh, termmeshError


def require_refusal(client, params, code, reason):
    try:
        client._call("team.send", params)
    except termmeshError as error:
        assert error.code == code and reason in str(error), str(error)
    else:
        raise AssertionError(f"mesh send reached a terminal: {params!r}")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="mesh-no-keys-") as temp, termmesh() as client:
        for provider, expected in (
            ("claude", "no_managed_input_transport"),
            ("codex", "unsupported_provider"),
        ):
            team = f"mesh-no-keys-{uuid.uuid4().hex[:8]}"
            captured = Path(temp) / team
            ready = f"READY-{team}"
            recorder = (
                "import os, sys, tty\n"
                "tty.setraw(0)\n"
                "with open(sys.argv[1], 'wb', buffering=0) as output:\n"
                " print('\\x1b]0;' + sys.argv[3] + ' fixture\\x07' + sys.argv[2], flush=True)\n"
                " while data := os.read(0, 4096): output.write(data)\n"
            )
            with ExitStack() as cleanup:
                surface = client.new_surface(panel_type="terminal")
                cleanup.callback(client.close_surface, surface)
                # Start a reader in raw mode so even a standalone Return or a
                # partial paste is observable without waiting for a newline.
                command = shlex.join(["/usr/bin/python3", "-c", recorder, str(captured), ready, provider])
                client.send_surface(surface, command)
                client.send_key_surface(surface, "Enter")
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    if captured.exists() and ready in client.read_terminal_text(surface):
                        break
                    time.sleep(0.1)
                else:
                    raise AssertionError("terminal recorder did not start")

                client._call("team.create", {
                    "team_name": team, "leader_mode": "adopted", "leader_cli": provider,
                    "surface_id": surface, "runbook_init_prompt": False, "agents": [],
                })
                cleanup.callback(client.team_destroy, team)
                [leader] = client._call("team.recipients", {"team_name": team})["recipients"]
                assert leader["role"] == "leader" and leader["unavailable_reason"] == expected, leader

                request = {"team_name": team, "delivery_mode": "mesh",
                           "agent_id": leader["agent_id"], "text": "mesh input probe"}
                for fields, code, reason in (
                    ({}, "mesh_send_failed", expected),
                    ({"agent_id": "leader"}, "mesh_send_failed", "recipient_not_found"),
                    ({"team_name": f"{team}-missing"}, "mesh_send_failed", "team_not_found"),
                    ({"text": "TASK_ID: forged"}, "mesh_send_failed", "task_capsule_requires_team_authority"),
                    ({"delivery_mode": "unknown"}, "invalid_params", "Mesh send requires"),
                ):
                    require_refusal(client, request | fields, code, reason)
                    assert captured.read_bytes() == b"", reason

                # A queued legacy fallback must also leave the recorder untouched.
                time.sleep(1.5)
                assert captured.read_bytes() == b"", "late paste or Return reached the terminal"
    print("PASS: mesh refusals produce zero pane input")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
