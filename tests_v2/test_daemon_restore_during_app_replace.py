#!/usr/bin/env python3
"""Daemon-owned panes restore while the app replaces the daemon in place.

An app that updates starts by asking the daemon it finds to become the bundled
binary (`daemon.replace`) and, at the same moment, restores its daemon-owned
panes. Before the fix, every restore that reached the old daemon after it had
closed surface admission came back as INTERNAL "surface ensure failed", and the
pane showed "Could not reattach a shell kept in the background service" while
the replaced daemon still ran the shell (0.316.0-preview.8 -> preview.9).

The test opens daemon-owned terminals, records each shell's daemon surface id
and pid, then relaunches the app with a different CFBundleShortVersionString so
the app sees an older daemon and replaces it on launch, as an update does. The
daemon is asked to hold surface admission closed for a few seconds during the
replacement, so the restore always meets it, as it did with 36 surfaces. It
checks:

- the daemon kept its pid and started a new image (the replacement happened);
- no terminal attached to the outgoing daemon, only to lose it again;
- a terminal whose shell is not back yet says so, and none does afterwards;
- no terminal shows the reattach failure;
- every terminal answers from the same shell (surface id and pid) as before.
"""

import base64
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError, daemon_call

SOCKET_PATH = os.environ.get("TERMMESH_SOCKET", "/tmp/term-mesh-debug.sock")
DAEMON_SOCKET = os.environ.get("TERMMESH_DAEMON_UNIX_PATH", "")
DEFAULTS_DOMAIN = "com.termmesh.app.debug"
ENABLED_KEY = "terminal.daemonOwnedPanes.enabled"
TERMINAL_COUNT = 6
SPOOFED_VERSION = "0.0.0-e2e-replace"
# Milliseconds the daemon waits with surface admission closed before the new
# image starts (live_upgrade.rs, E2E runs only). Without it the restore can
# finish before the window opens, and the test passes on the defect too.
HANDOFF_HOLD_MS = 5000
# Milliseconds the daemon spends on the trial of the new binary before that,
# with admission still open, as it does for a binary just installed. A restore
# that does not wait attaches to the outgoing daemon here.
TRIAL_HOLD_MS = 1500
ANSWER = re.compile(r"\bSID=([0-9a-f]{32}) PID=(\d+) ANSWER=42\b")
FAILURE_TEXTS = (
    "Could not reattach a shell kept in the background service",
    "백그라운드 서비스에 남아 있던 셸에 다시 연결하지 못했습니다",
)


def fail(msg: str) -> None:
    raise termmeshError(msg)


def wait_for(pred, timeout_s: float, what: str, step_s: float = 0.3):
    deadline = time.time() + timeout_s
    last = None
    while time.time() < deadline:
        try:
            last = pred()
            if last:
                return last
        except termmeshError as exc:
            if "reattach failure" in str(exc):
                raise
            last = exc
        time.sleep(step_s)
    fail(f"timed out after {timeout_s}s waiting for {what} (last={last!r})")


def dcall(method: str, params=None, timeout: float = 10.0):
    return daemon_call(method, params or {}, timeout=timeout, daemon_socket=DAEMON_SOCKET)


def daemon_status() -> dict:
    return dcall("daemon.status") or {}


def hold_file(name: str = "handoff-hold-ms") -> Path:
    state_dir = os.environ.get("TERMMESH_E2E_STATE_DIR")
    if not state_dir:
        fail("needs TERMMESH_E2E_STATE_DIR; run through scripts/run-tests-v2.sh")
    return Path(state_dir) / name


def daemon_log() -> Path:
    path = os.environ.get("TERMMESH_DAEMON_LOG")
    if not path:
        fail("needs TERMMESH_DAEMON_LOG; run through scripts/run-tests-v2.sh")
    return Path(path)


def attaches_to_outgoing_daemon(offset: int) -> int:
    """Surfaces attached after `offset` in the log and before the new image."""
    with daemon_log().open(errors="replace") as log:
        log.seek(offset)
        text = log.read()
    outgoing, replaced, _ = text.partition("replacing this daemon with")
    if not replaced:
        fail("the daemon log does not show the replacement")
    return outgoing.count("peer attached surface")


def info_plist() -> Path:
    app_bin = os.environ.get("TERMMESH_APP_BIN")
    if not app_bin:
        fail("needs TERMMESH_APP_BIN; run through scripts/run-tests-v2.sh")
    return Path(app_bin).parent.parent / "Info.plist"


def read_version(plist: Path) -> str:
    return subprocess.run(
        ["plutil", "-extract", "CFBundleShortVersionString", "raw", "-o", "-", str(plist)],
        capture_output=True, text=True, check=True,
    ).stdout.strip()


def write_version(plist: Path, version: str) -> None:
    subprocess.run(
        ["plutil", "-replace", "CFBundleShortVersionString", "-string", version, str(plist)],
        check=True,
    )


def defaults_read():
    r = subprocess.run(["defaults", "read", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def set_enabled(on: bool) -> None:
    subprocess.run(
        ["defaults", "write", DEFAULTS_DOMAIN, ENABLED_KEY, "-bool", "true" if on else "false"],
        check=True,
    )


def defaults_restore(old) -> None:
    if old is None:
        subprocess.run(["defaults", "delete", DEFAULTS_DOMAIN, ENABLED_KEY], capture_output=True)
    else:
        set_enabled(old == "1")


def terminals(c, ws: str) -> list:
    found = []
    for _index, sid, _focused in c.list_surfaces(ws):
        try:
            c._call("debug.daemon_fallback_banner", {"surface_id": sid})
        except termmeshError:
            continue
        found.append(sid)
    return found


def waiting_terminals(c, ws: str) -> int:
    return sum(
        bool(c._call("debug.daemon_fallback_banner", {"surface_id": sid}).get("waiting"))
        for sid in terminals(c, ws)
    )


def screen_text(c, ws: str, sid: str) -> str:
    res = c._call_surface("surface.read_text", {"workspace_id": ws, "surface_id": sid}) or {}
    return str(res.get("text") or "") or base64.b64decode(res.get("base64") or "").decode("utf-8", "replace")


def shells(c, ws: str, timeout_s: float) -> list:
    """(daemon surface id, shell pid) of every terminal, once each answers.

    A terminal showing the reattach failure ends the wait at once: it never
    turns into a shell again.
    """
    asked = set()
    state = {}

    def answered():
        sids = terminals(c, ws)
        state["terminals"] = len(sids)
        if len(sids) != TERMINAL_COUNT:
            return None
        found = []
        for sid in sids:
            text = screen_text(c, ws, sid)
            if any(failure in text for failure in FAILURE_TEXTS):
                fail(f"reattach failure in terminal {sid}: {text[-400:]!r}")
            if sid not in asked:
                c._call_surface(
                    "surface.send_text",
                    {"workspace_id": ws, "surface_id": sid,
                     "text": "echo SID=$TERMMESH_SURFACE_ID PID=$$ ANSWER=$((40+2))\n"},
                )
                asked.add(sid)
            match = ANSWER.search(text)
            if not match:
                state["waiting"] = (sid, text[-300:])
                return None
            found.append((match.group(1), int(match.group(2))))
        return sorted(found)

    try:
        return wait_for(answered, timeout_s, "every terminal to answer from a daemon shell", step_s=0.5)
    except termmeshError as exc:
        fail(f"{exc}; state={state!r}")


def end_on_signal(signum, _frame) -> None:
    # The runner's timeout sends SIGTERM, which skips `finally` by default and
    # would leave the spoofed version in the shared app bundle.
    raise SystemExit(128 + signum)


def main() -> int:
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, end_on_signal)
    old_setting = defaults_read()
    plist = info_plist()
    real_version = read_version(plist)
    ws = None
    try:
        # Terminals a socket opens run in the app; with the setting on, a
        # relaunch moves them to the daemon (see
        # test_daemon_owned_restore_converts_app_shells.py).
        set_enabled(False)
        with termmesh(SOCKET_PATH) as c:
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            # One split and the rest as tabs: narrower panes wrap the answer line.
            c._call("surface.split", {"surface_id": first, "direction": "right", "focus": False})
            for _ in range(TERMINAL_COUNT - 2):
                c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": False})
            set_enabled(True)
            c.relaunch()
            c.select_workspace(ws)
            before = shells(c, ws, 90)
            if len({sid for sid, _ in before}) != TERMINAL_COUNT:
                fail(f"terminals share daemon shells before the relaunch: {before}")

            status = daemon_status()
            daemon_pid = status.get("pid")
            image_started = status.get("image_started_at_ms")
            print(f"before: daemon pid={daemon_pid} image_started_at_ms={image_started} shells={before}")

            def spoof_version() -> None:
                write_version(plist, SPOOFED_VERSION)
                hold_file().write_text(f"{HANDOFF_HOLD_MS}\n")
                hold_file("handoff-trial-hold-ms").write_text(f"{TRIAL_HOLD_MS}\n")

            log_offset = daemon_log().stat().st_size
            c.relaunch(while_stopped=spoof_version)
            c.select_workspace(ws)
            waiting = waiting_terminals(c, ws)
            print(f"during the replacement: {waiting} terminal(s) show that they wait for their shell")
            if waiting == 0:
                fail("no terminal said that it waits for its shell")

            def replaced():
                now = daemon_status()
                if now.get("pid") != daemon_pid:
                    fail(f"the daemon was restarted instead of replaced in place: {daemon_pid} -> {now}")
                return now if now.get("image_started_at_ms") not in (None, image_started) else None

            after_status = wait_for(replaced, 60, "the app to replace the daemon in place on launch")
            print(f"replaced: {after_status.get('image_started_at_ms')} adopted={after_status.get('adopted_surfaces')}")

            twice = attaches_to_outgoing_daemon(log_offset)
            if twice:
                fail(f"{twice} terminal(s) attached to the outgoing daemon and had to attach again")

            after = shells(c, ws, 90)
            if after != before:
                fail(f"terminals did not reattach to the same shells: {before} -> {after}")
            if waiting_terminals(c, ws):
                fail("a terminal still says it waits after its shell answered")

            c.close_workspace(ws)
            ws = None
    finally:
        hold_file().unlink(missing_ok=True)
        hold_file("handoff-trial-hold-ms").unlink(missing_ok=True)
        write_version(plist, real_version)
        if ws is not None:
            try:
                with termmesh(SOCKET_PATH) as c:
                    c.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(old_setting)

    print(f"PASS: {TERMINAL_COUNT} daemon-owned terminals reattach to their shells while the app replaces the daemon on launch")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
