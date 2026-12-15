#!/usr/bin/env python3
"""A remote pane whose host restarted while the app was off says so on restore.

The pane is a shell on another Mac, reached over SSH: the staged GUI fixture on
`TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET` hosts it. Its peer server picks a new
host instance id each run. The test opens the remote pane, stops the local
app, restarts the remote GUI host, and starts the app again. The saved pane
must then report that the host is not the run it was saved from (#1198),
stay alone in its place, and hold no live remote session.

SKIP when the host does not send a host instance id: such a host cannot be
told apart from its earlier run, so the app reports "shell gone" instead.

Run it with the staged remote fixture and its GUI host:

  TERMMESH_E2E_REQUIRE_REMOTE_PROJECT=1 \\
  TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1 TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1 \\
  TERMMESH_E2E_REQUIRE_SESSION_OWNER_REDIRECT=1 \\
  TERMMESH_E2E_REMOTE_FIXTURE_SSH_TARGET=<host> TERMMESH_E2E_CANDIDATE_SHA=<HEAD> \\
  ./scripts/run-tests-v2.sh tests_v2/test_remote_adopted_pane_host_restarted.py
"""
from __future__ import annotations

import json
import os
import shlex
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_remote_adopted_pane_restart_reattach import (
    PROFILE_ENV, _layout, _remote, _surfaces, _text, _wait,
)


RESTARTED_TEXT = "not the run this pane was saved from"
GUI_BINARY = "gui.app/Contents/MacOS/term-mesh DEV"


def _restart_gui_host(target: str, root: str) -> None:
    """Stop the staged GUI host and start it again with the same environment.

    The environment mirrors `stage_remote_gui_fixture` in scripts/run-tests-v2.sh;
    keep the two in step. Only this run's own app, named by its pid file under
    the run's private root, is stopped.
    """
    _stop_gui_host(target, root)
    _start_gui_host(target, root)


def _stop_gui_host(target: str, root: str) -> None:
    q = shlex.quote
    stop = (
        f"pid=$(cat {q(root + '/gui.pid')}) && kill \"$pid\" && "
        f"for _ in $(seq 1 80); do kill -0 \"$pid\" 2>/dev/null || break; sleep 0.25; done; "
        f"! kill -0 \"$pid\" 2>/dev/null && "
        f"rm -f {q(root + '/gui-peer.sock')} {q(root + '/gui-control.sock')}"
    )
    result = _remote(target, stop)
    if result.returncode != 0:
        raise termmeshError(f"stopping the GUI host failed: {result.stderr.strip()!r}")


def _start_gui_host(target: str, root: str) -> None:
    q = shlex.quote
    delay = os.environ.get("TERMMESH_E2E_PEER_RELAY_READ_DELAY_MS", "0")
    env = {
        "PROJECT_DIR": f"{root}/src",
        "TERMMESH_PEER_STATE_DIR": f"{root}/state/peer-state",
        "TERMMESH_SYNC_KEYCHAIN_DIR": f"{root}/state/keychain",
        "DAEMON_BINARY_PATH": "/tmp/term-mesh-release-relay-target/release/term-meshd",
        "TERMMESH_DAEMON_UNIX_PATH": f"{root}/term-meshd.sock",
        "TERMMESH_PEER_SERVER_PATH": f"{root}/gui-peer.sock",
        "TERMMESH_SOCKET_PATH": f"{root}/gui-control.sock",
        "TERMMESH_ALLOW_SOCKET_OVERRIDE": "1",
        "TERMMESH_UI_TEST_MODE": "1",
        "TERMMESH_SOCKET_MODE": "allowAll",
        "TERMMESH_E2E_STATE_DIR": f"{root}/gui-state",
        "TERMMESH_E2E_PEER_RELAY_READ_DELAY_MS": delay,
    }
    assignments = " ".join(f"{k}={q(v)}" for k, v in env.items())
    start = (
        f"env {assignments} nohup {q(root + '/' + GUI_BINARY)} -AppleLanguages {q('(en)')} "
        f">>{q(root + '/gui.log')} 2>&1 </dev/null & echo $! >{q(root + '/gui.pid')}"
    )
    result = _remote(target, start)
    if result.returncode != 0:
        raise termmeshError(f"starting the GUI host failed: {result.stderr.strip()!r}")
    ready = f"test -S {q(root + '/gui-peer.sock')} && test -S {q(root + '/gui-control.sock')}"
    if not _wait(lambda: _remote(target, ready).returncode == 0, timeout_s=60, interval_s=0.5):
        tail = _remote(target, f"tail -50 {q(root + '/gui.log')}").stdout
        raise termmeshError(f"the restarted GUI host never opened its sockets:\n{tail}")


def main() -> int:
    raw = os.environ.get(PROFILE_ENV, "").strip()
    profile = json.loads(raw)[0] if raw else {}
    target = profile.get("sshTarget", "")
    remote_sock = profile.get("remoteSocket", "")
    if not target or not remote_sock.endswith("/gui-peer.sock"):
        print(
            "SKIP: needs the staged remote GUI fixture "
            "(TERMMESH_E2E_STAGE_REMOTE_FIXTURE=1, TERMMESH_E2E_GUI_SESSION_OWNER_FIXTURE=1)"
        )
        return 0
    root = remote_sock[: -len("/gui-peer.sock")]

    with termmesh() as c:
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

        # The shell's first output can reach the pane before the relay
        # helper reports that it started, and only then is the pane live.
        # Wait for that instead of reading once, and keep every sample
        # unfiltered so a pane that never goes live shows why.
        samples: list = []

        def _one_live():
            all_sessions = c.peer_pane_status().get("pane_sessions") or []
            samples.append(all_sessions)
            live = [s for s in all_sessions if s.get("healthy")]
            return live if len(live) == 1 else None

        sessions = _wait(_one_live, timeout_s=30, interval_s=0.25)
        if sessions is None:
            first, last = (samples[0], samples[-1]) if samples else ([], [])
            raise termmeshError(
                f"expected one live remote session within 30s ({len(samples)} samples); "
                f"first={first!r} last={last!r}"
            )
        print(f"live after {len(samples)} samples; first sample: {samples[0]!r}")
        instance = sessions[0].get("host_instance_id", "")
        if not instance:
            print("SKIP: the host sends no host instance id, so a restart reads as 'shell gone'")
            return 0

        layout_before = _layout(c)
        remote_pane = next(
            i for i, tabs in enumerate(layout_before) if any(s == remote for s, _ in tabs)
        )
        print(f"remote pane {remote} on {target}, host instance {instance}")
        print(f"layout before restart: {layout_before!r}")

        c.relaunch(while_stopped=lambda: _restart_gui_host(target, root))

        restarted = _wait(
            lambda: next(
                (sid for sid in _surfaces(c) if RESTARTED_TEXT in _text(c, sid)), None
            ),
            timeout_s=90, interval_s=0.5,
        )
        if restarted is None:
            texts = {sid: _text(c, sid)[-300:] for sid in _surfaces(c)}
            raise termmeshError(f"no pane said the host restarted: {texts!r}")
        layout_after = _layout(c)
        if (
            len(layout_after) != len(layout_before)
            or [s for s, _ in layout_after[remote_pane]] != [restarted]
        ):
            raise termmeshError(
                f"the restarted host's pane is not alone in its place: "
                f"before={layout_before!r} after={layout_after!r} (pane={restarted})"
            )
        live = [s for s in c.peer_pane_status().get("pane_sessions") or [] if s.get("healthy")]
        if live:
            raise termmeshError(f"a remote pane attached to the restarted host: {live!r}")
        print(f"PASS host restarted: pane {restarted} reports it and holds no local shell")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
