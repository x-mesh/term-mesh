#!/usr/bin/env python3
"""Show All Panes lists every terminal pane on the mobile page by workspace,
follows new and closed panes, keeps a pane that was turned off away, and takes
the panes back when the setting goes off."""

import os
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_mobile_remote_control import (
    MOBILE_ADDR, bundled_tm_agent, http, prompt_ready, rc, read_text, targets_by_id, wait_for,
)

DOMAIN = "com.termmesh.app.debug"
KEY = "mobileRemoteControl.showAllPanes"


def set_show_all(on: bool) -> None:
    subprocess.run(["defaults", "write", DOMAIN, KEY, "-bool", "true" if on else "false"], check=True)


def check_leader(c: termmesh) -> None:
    """A leader pane is listed as one, and phone text reaches its board."""
    team = f"all-panes-{os.getpid()}"
    created = c.team_create(team, [], leader_mode="repl")
    try:
        [(_, leader, _)] = c.list_surfaces(str(created["workspace_id"]))
        listed = wait_for(lambda: targets_by_id().get(leader), 20, "the leader pane on the page")
        if not listed["auto"] or listed["kind"] != "leader" or listed["team_name"] != team:
            raise termmeshError(f"unexpected leader entry: {listed}")
        _, sent = http("POST", f"/api/targets/{leader}/text",
                       {"text": "from the phone", "request_id": "all-panes-leader"}, expect=202)
        _, board = http("GET", f"/api/targets/{leader}/requests", expect=200)
        if sent.get("stored") is not True or "all-panes-leader" not in str(board):
            raise termmeshError(f"the leader request was not stored: {sent} {board}")
    finally:
        c.team_destroy(team)


def main() -> int:
    if not MOBILE_ADDR:
        raise termmeshError("TERMMESH_E2E_MOBILE_ADDR is not set")
    cli = bundled_tm_agent()
    before = subprocess.run(["defaults", "read", DOMAIN, KEY], capture_output=True, text=True).stdout.strip()
    with termmesh() as c:
        try:
            first = c.new_surface(panel_type="terminal")
            c.focus_surface(first)
            wait_for(lambda: prompt_ready(c, first), 20, "shell prompt")
            if first in targets_by_id():
                raise termmeshError("a pane is listed while the setting is off")

            set_show_all(True)
            listed = wait_for(lambda: targets_by_id().get(first), 20, "the pane on the page")
            if not listed["auto"] or listed["keys"] != "safe" or not listed["workspace_title"]:
                raise termmeshError(f"unexpected automatic entry: {listed}")

            second = c.new_surface(panel_type="terminal")
            wait_for(lambda: targets_by_id().get(second), 20, "a new pane on the page")

            http("POST", f"/api/targets/{first}/text",
                 {"text": "echo all-panes-$((40+2))", "request_id": "all-panes-1", "submit": True}, expect=200)
            wait_for(lambda: "all-panes-42" in read_text(c, first), 10, "typed command output")

            _, one = http("GET", f"/api/targets?surface={second}", expect=200)
            if [t["surface_id"] for t in one["targets"]] != [second] or one["total"] < 2:
                raise termmeshError(f"the single-pane query is wrong: {one}")

            rc(cli, ["off"], surface_id=first)
            c.close_surface(second)
            wait_for(lambda: second not in targets_by_id(), 20, "the closed pane to go")
            # The closing above was synced, so the hidden pane had its chance to return.
            if first in targets_by_id():
                raise termmeshError("a pane turned off came back with the next sync")

            third = c.new_surface(panel_type="terminal")
            wait_for(lambda: targets_by_id().get(third), 20, "another new pane on the page")
            if first in targets_by_id():
                raise termmeshError("a pane turned off came back")
            rc(cli, ["on", "--ttl", "10m"], surface_id=first)
            wait_for(lambda: targets_by_id().get(first), 10, "the pane turned on again")

            check_leader(c)

            set_show_all(False)
            wait_for(lambda: third not in targets_by_id(), 20, "the automatic panes to go")
            if first not in targets_by_id():
                raise termmeshError("turning the setting off removed a pane chosen with /rc on")
            rc(cli, ["off"], surface_id=first)
        finally:
            if before:
                set_show_all(before == "1")
            else:
                subprocess.run(["defaults", "delete", DOMAIN, KEY], capture_output=True)
    print("PASS: Show All Panes follows the app's panes and keeps the exceptions")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
