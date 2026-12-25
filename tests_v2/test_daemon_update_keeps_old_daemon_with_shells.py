#!/usr/bin/env python3
"""An app update does not stop a daemon that is too old to replace itself while
it runs shells.

0.315.0 and older have no `daemon.replace`, and count only Project shells in
`live_project_surfaces`. With shells another Mac made (a workspace, a split)
they answer 0, and the updated app stopped them as empty. This runs a real old
daemon, makes such shells in it, relaunches the app as a newer version, and
checks that the daemon and its shells are still there.

Needs an old daemon binary on the test Mac, for example the `term-meshd` of the
v0.315.0 DMG:

  scripts/e2e-remote.sh run <host> --env TERMMESH_E2E_OLD_DAEMON=<path> -- \
    tests_v2/test_daemon_update_keeps_old_daemon_with_shells.py
"""

import os
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import test_daemon_update_refused_keeps_running_daemon as base
from termmesh import termmesh, termmeshError

OLD_DAEMON = os.environ.get("TERMMESH_E2E_OLD_DAEMON", "")
NEWER_VERSION = "999.0.0"


def daemon_pid() -> int:
    out = subprocess.run(["lsof", "-t", base.DAEMON_SOCKET], capture_output=True, text=True).stdout.split()
    if len(out) != 1:
        base.fail(f"expected one daemon on {base.DAEMON_SOCKET}, found {out}")
    return int(out[0])


def stop_daemon() -> None:
    pid = daemon_pid()
    os.kill(pid, signal.SIGTERM)
    deadline = time.time() + 15
    while time.time() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return
        time.sleep(0.2)
    base.fail(f"the daemon {pid} did not stop")


def main() -> int:
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, base.end_on_signal)
    if not OLD_DAEMON:
        print("SKIP: TERMMESH_E2E_OLD_DAEMON does not name an old daemon binary")
        return 0
    if not base.DAEMON_SOCKET or not os.path.exists(base.DAEMON_SOCKET):
        base.fail(f"E2E daemon socket missing: {base.DAEMON_SOCKET!r}")
    old_setting = base.defaults_read()
    old_binary_env = os.environ.get(base.BINARY_ENV)
    plist = base.info_plist()
    real_version = base.read_version(plist)
    changed = False
    try:
        subprocess.run(["defaults", "write", base.DEFAULTS_DOMAIN, base.ENABLED_KEY, "-bool", "false"], check=True)
        with termmesh(base.SOCKET_PATH) as c:
            changed = True
            os.environ[base.BINARY_ENV] = OLD_DAEMON
            c.relaunch(while_stopped=stop_daemon)
            base.wait_for(lambda: base.dcall("daemon.status").get("version"), 30, "the old daemon")
            _, surfaces = base.make_split_shells()
            before = base.dcall("daemon.status")
            pid = daemon_pid()
            print(f"before: daemon {before.get('version')} pid={pid} "
                  f"live_project_surfaces={before.get('live_project_surfaces')} shells={len(surfaces)}")
            if before.get("image_started_at_ms") is not None:
                base.fail(f"{OLD_DAEMON} can replace itself in place; name an older one")
            if before.get("live_project_surfaces") != 0:
                base.fail("the old daemon counted these shells; the test needs ones it leaves out")

            if old_binary_env is None:
                os.environ.pop(base.BINARY_ENV, None)
            else:
                os.environ[base.BINARY_ENV] = old_binary_env
            c.relaunch(while_stopped=lambda: base.write_version(plist, NEWER_VERSION))
            deadline = time.time() + base.KEEP_WATCH_S
            while time.time() < deadline:
                now = daemon_pid()
                if now != pid:
                    base.fail(f"the update stopped the daemon that ran {len(surfaces)} shells: {pid} -> {now}")
                time.sleep(1)
            for surface in surfaces:
                if not base.shell_answers(surface):
                    base.fail(f"shell {surface.hex()} does not answer after the update")
            print(f"after: daemon pid={pid} kept, {len(surfaces)} shells answer")
    finally:
        base.write_version(plist, real_version)
        if old_binary_env is None:
            os.environ.pop(base.BINARY_ENV, None)
        else:
            os.environ[base.BINARY_ENV] = old_binary_env
        base.defaults_restore(old_setting)
        if changed:
            # The next test must get the bundled daemon back.
            try:
                with termmesh(base.SOCKET_PATH) as c:
                    c.relaunch(while_stopped=stop_daemon)
            except termmeshError as exc:
                print(f"cleanup: relaunch with the bundled daemon failed: {exc}")

    print("PASS: an update keeps a daemon that is too old to replace itself while it runs shells")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
