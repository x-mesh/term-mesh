#!/usr/bin/env python3
"""A remote shell taken into a local workspace comes back after the app restarts.

The pane is a shell on another Mac, reached over SSH: the staged GUI fixture on
`TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET` hosts it. The test reads the remote
shell's PID through the pane, then restarts the local app twice.

1. Reattach: after the restart the remote pane's tab runs the same remote
   shell (the same PID answers), and it is the only tab in that pane: no local
   shell took its place.
2. Shell gone: the remote shell is ended while the app is stopped. After the
   restart that pane says the shell is no longer running, and still holds that
   one tab.

The restored pane uses manual IO (the relay helper when
TERMMESH_PEER_RELAY_MANUAL_IO=0). A manual-IO pane answers its notice itself:
`r` tries again in the same pane, which says the shell is gone again, and
Return closes the pane.

A restart keeps the panes but brings back one local shell per pane, so local
tabs beyond the first are not compared.

Run it with the staged remote fixture and its GUI host:

  TERMMESH_E2E_REATTACH_PHASE=full TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1 \\
  TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1 TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1 \\
  TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT=1 \\
  TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=<host> TERMMESH_E2E_CANDIDATE_SHA=<HEAD> \\
  ./scripts/run-tests-v2.sh tests_v2/test_remote_adopted_pane_restart_reattach.py
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError


PROFILE_ENV = "TERMMESH_E2E_REMOTE_LEADER_HOST_PROFILE_JSON"
GONE_TEXT = "This shell is no longer running on the host."
MANUAL_IO = os.environ.get("TERMMESH_PEER_RELAY_MANUAL_IO") != "0"
EXPECTED_DELIVERY = "manualSurface" if MANUAL_IO else "relaySocket"


def _wait(predicate, timeout_s: float, interval_s: float = 0.25):
    deadline = time.time() + timeout_s
    while time.time() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(interval_s)
    return None


def _remote(target: str, command: str) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["ssh", "-o", "BatchMode=yes", target, command],
        capture_output=True, text=True, timeout=30,
    )


def _remote_alive(target: str, pid: int) -> bool:
    return _remote(target, f"kill -0 {pid}").returncode == 0


def _surfaces(c) -> list[str]:
    return [sid for _, sid, _ in c.list_surfaces()]


def _layout(c) -> list[list[tuple[str, str]]]:
    """Each pane's tabs as (surface id, title), in pane order."""
    return [
        [(sid, title) for _, sid, title, _ in c.list_pane_surfaces(pane_id)]
        for _, pane_id, _, _ in c.list_panes()
    ]


def _text(c, sid: str) -> str:
    try:
        return c.read_terminal_text(sid)
    except termmeshError:
        return ""


def _shell_id(c, sid: str, label: str) -> tuple[str, int] | None:
    """Ask the shell behind `sid` for its host and PID; None if it does not answer.

    A PID alone could match a local shell that happens to get the same number.
    """
    c.send_surface(sid, f"echo {label}:$(uname -n):$$\n")
    pattern = re.compile(rf"{label}:([^\s:]+):(\d+)")
    match = _wait(lambda: pattern.search(_text(c, sid)), timeout_s=10)
    return (match.group(1), int(match.group(2))) if match else None


def main() -> int:
    raw = os.environ.get(PROFILE_ENV, "").strip()
    profile = json.loads(raw)[0] if raw else {}
    target = profile.get("sshTarget", "")
    remote_sock = profile.get("remoteSocket", "")
    if not target or not remote_sock.endswith("gui-peer.sock"):
        print(
            "SKIP: needs the staged remote GUI fixture "
            "(TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1, TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1)"
        )
        return 0

    # The test tells the remote shell from a local one by host name. A fixture
    # on this Mac (localhost) runs both on one host, so it cannot decide.
    fixture_host = _remote(target, "uname -n").stdout.strip()
    if fixture_host and fixture_host == os.uname().nodename:
        print(
            f"SKIP: the fixture host {target} is this Mac ({fixture_host}), so a remote "
            "shell cannot be told from a local one by host name"
        )
        return 0

    token = uuid.uuid4().hex[:8]
    with termmesh() as c:
        local = c.new_surface(panel_type="terminal")
        c.focus_surface(local)
        if not _wait(lambda: _text(c, local).strip(), timeout_s=15):
            raise termmeshError("the local shell prompt never rendered")
        before = set(_surfaces(c))

        c._call("debug.peer.open_remote_pane", {
            "ssh_target": target, "remote_sock_path": remote_sock,
        })
        result = _wait(
            lambda: c.peer_pane_status().get("last_open_result") or None, timeout_s=90
        )
        if not isinstance(result, dict) or not result.get("ok"):
            raise termmeshError(f"opening the remote pane failed: {result!r}")
        added = [sid for sid in _surfaces(c) if sid not in before]
        if len(added) != 1:
            raise termmeshError(f"expected one new pane, got {added!r}")
        remote = added[0]
        if not _wait(lambda: _text(c, remote).strip(), timeout_s=30):
            raise termmeshError("the remote pane never showed its shell")

        remote_host = _remote(target, "uname -n").stdout.strip()
        remote_id = _shell_id(c, remote, f"BEFORE{token}")
        local_id = _shell_id(c, local, f"LOCAL{token}")
        if remote_id is None or local_id is None:
            raise termmeshError(f"a shell did not answer: remote={remote_id} local={local_id}")
        if not remote_host or remote_id[0] != remote_host or local_id[0] == remote_host:
            raise termmeshError(
                f"the shells do not run where expected: remote={remote_id} "
                f"local={local_id} {target}={remote_host!r}"
            )
        remote_pid = remote_id[1]
        if not _remote_alive(target, remote_pid):
            raise termmeshError(f"PID {remote_pid} is not a process on {target}")
        layout_before = _layout(c)
        remote_pane = next(i for i, tabs in enumerate(layout_before) if any(s == remote for s, _ in tabs))
        if len(layout_before[remote_pane]) != 1:
            raise termmeshError(f"the remote pane should hold one tab: {layout_before!r}")
        print(f"remote shell {remote_id} on {target}; local shell {local_id}")
        print(f"layout before restart: {layout_before!r} (remote={remote}, local={local})")

        # --- 1. the same remote shell comes back
        c.relaunch()

        def _reattached():
            status = c.peer_pane_status()
            sessions = [s for s in status.get("pane_sessions") or [] if s.get("healthy")]
            return sessions or None

        sessions = _wait(_reattached, timeout_s=90, interval_s=0.5)
        if not sessions:
            raise termmeshError(
                f"no live remote pane after the restart: {c.peer_pane_status()!r}"
            )
        after = _surfaces(c)
        layout_after = _layout(c)
        answered = {}
        for sid in after:
            shell = _shell_id(c, sid, f"AFTER{token}")
            if shell is not None:
                answered[sid] = shell
        print(f"layout after restart: {layout_after!r}; shells answering: {answered!r}")
        if len(layout_after) != len(layout_before):
            raise termmeshError(
                f"the restart changed the panes: before={layout_before!r} after={layout_after!r}"
            )
        restored_tabs = [s for s, _ in layout_after[remote_pane]]
        if len(restored_tabs) != 1 or answered.get(restored_tabs[0]) != remote_id:
            raise termmeshError(
                f"the remote pane does not hold remote shell {remote_id} alone: "
                f"after={layout_after!r} answered={answered!r}"
            )
        if remote_id not in answered.values():
            raise termmeshError(
                f"no pane runs remote shell {remote_id} after the restart: {answered!r}"
            )
        if not _remote_alive(target, remote_pid):
            raise termmeshError(f"remote shell {remote_pid} died across the restart")
        deliveries = {s.get("pty_delivery") for s in sessions}
        if deliveries != {EXPECTED_DELIVERY}:
            raise termmeshError(f"the reattached pane uses {deliveries!r}, expected {EXPECTED_DELIVERY}")
        print(f"PASS reattach: pane {next(s for s, p in answered.items() if p == remote_id)} "
              f"runs remote shell {remote_id}")

        # --- 2. the remote shell ended while the app was stopped
        def _end_remote_shell():
            _remote(target, f"kill -HUP {remote_pid}")
            if _wait(lambda: not _remote_alive(target, remote_pid), timeout_s=10) is None:
                raise termmeshError(f"remote shell {remote_pid} did not exit")

        c.relaunch(while_stopped=_end_remote_shell)
        gone = _wait(
            lambda: next((sid for sid in _surfaces(c) if GONE_TEXT in _text(c, sid)), None),
            timeout_s=90, interval_s=0.5,
        )
        if gone is None:
            texts = {sid: _text(c, sid)[-300:] for sid in _surfaces(c)}
            raise termmeshError(f"no pane said the shell is gone: {texts!r}")
        layout_gone = _layout(c)
        if len(layout_gone) != len(layout_before) or [s for s, _ in layout_gone[remote_pane]] != [gone]:
            raise termmeshError(
                f"the gone shell's pane is not alone in its place: {layout_gone!r} (gone={gone})"
            )
        live = [s for s in c.peer_pane_status().get("pane_sessions") or [] if s.get("healthy")]
        if live:
            raise termmeshError(f"a remote pane is still live after its shell ended: {live!r}")
        print(f"PASS shell gone: pane {gone} reports it and holds no local shell")

        if MANUAL_IO:
            # --- 3. the notice answers r and Return in the manual-IO pane
            c.send_surface(gone, "r")
            if _wait(lambda: _text(c, gone).count(GONE_TEXT) >= 2 or None, timeout_s=30, interval_s=0.5) is None:
                raise termmeshError(f"r did not try again in the pane: {_text(c, gone)[-400:]!r}")
            if "retrying..." not in _text(c, gone):
                raise termmeshError(f"the retry was not shown: {_text(c, gone)[-400:]!r}")
            c.send_surface(gone, "\r")
            if _wait(lambda: gone not in _surfaces(c) or None, timeout_s=10) is None:
                raise termmeshError(f"Return did not close the pane: {_surfaces(c)!r}")
            print(f"PASS notice: r retried in pane {gone} and Return closed it")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
