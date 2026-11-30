#!/usr/bin/env python3
"""Socket E2E coverage for the standalone Diagnostics window.

Run this only on mac-sub against an explicitly selected tagged app socket.
The test does not create or remove workspaces, panes, surfaces, projects,
daemons, or remote work. It does not perform IME composition or text input.

Use --socket PATH to select the tagged app socket explicitly. Use --dry-run
for local contract checks only. It never opens a socket.
"""

from __future__ import annotations

import os
import re
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Callable, Dict, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from termmesh import termmesh, termmeshError


class SkipTest(Exception):
    pass


# Every socket request in this file passes through rpc(). Keeping the allowlist
# narrow makes an accidental operational command fail immediately.
ALLOWED_SOCKET_METHODS = {
    "system.ping",
    "debug.diagnostics.show",
    "debug.diagnostics.status",
    "debug.diagnostics.set-section",
    "debug.diagnostics.set-frame",
    "debug.diagnostics.snapshot",
    "debug.diagnostics.provider",
    "debug.activity.show",
}

FORBIDDEN_OPERATION_PREFIXES = (
    "daemon.",
    "repair",
    "restart",
    "terminate",
    "force_prune",
    "workspace.",
    "surface.",
    "pane.",
    "project.",
    "peer.",
    "remote.",
)


def _tag_slug(tag: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", tag.lower())
    return re.sub(r"-+", "-", slug).strip("-") or "agent"


def _bundle_slug(tag: str) -> str:
    bundle = re.sub(r"[^a-z0-9]+", ".", tag.lower())
    return re.sub(r"\.+", ".", bundle).strip(".") or "agent"


def preflight(socket_override: Optional[str] = None) -> tuple[str, str]:
    if sys.platform != "darwin":
        raise SkipTest("this E2E runs only on the macOS runner")

    socket_path = (
        socket_override
        or os.environ.get("TERMMESH_SOCKET_PATH")
        or os.environ.get("TERMMESH_SOCKET")
        or ""
    ).strip()
    if not socket_path:
        raise SkipTest("TERMMESH_SOCKET_PATH or TERMMESH_SOCKET is required")

    tag = os.environ.get("TERMMESH_TAG", "").strip()
    socket_name = Path(socket_path).name
    tagged_name = f"term-mesh-debug-{_tag_slug(tag)}.sock" if tag else ""
    isolated_runner = socket_name.startswith("term-mesh-e2e-app-")
    if not isolated_runner and socket_name != tagged_name:
        raise SkipTest("an isolated runner or explicitly tagged app socket is required")
    if not Path(socket_path).exists():
        raise SkipTest(f"isolated app socket not found: {socket_path}")

    bundle_id = os.environ.get("TERMMESH_BUNDLE_ID", "").strip()
    if not bundle_id:
        bundle_id = (
            f"com.termmesh.app.debug.{_bundle_slug(tag)}"
            if tag else "com.termmesh.app.debug"
        )
    return socket_path, bundle_id


def _capture_full_screen() -> Path:
    handle, raw_path = tempfile.mkstemp(prefix="term-mesh-diagnostics-", suffix=".png")
    os.close(handle)
    path = Path(raw_path)
    try:
        result = subprocess.run(
            ["screencapture", "-x", "-o", str(path)],
            capture_output=True,
            text=True,
            timeout=15,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise SkipTest(f"full-screen screenshot is unavailable: {error}") from error
    if result.returncode != 0 or not path.is_file() or path.stat().st_size == 0:
        detail = (result.stderr or result.stdout or "unknown screencapture error").strip()
        raise SkipTest(f"full-screen screenshot is unavailable: {detail}")
    return path


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def _provider(status: Dict[str, Any]) -> Dict[str, Any]:
    value = status.get("provider")
    _require(isinstance(value, dict), f"missing provider status: {status}")
    return value


SAMPLED_PROVIDERS = (
    # (id, whether the runner always has something to sample)
    ("relay-connection", False),
    ("surface-render", True),
    ("process-resource", True),
)


def _sampled(status: Dict[str, Any], provider_id: str) -> Dict[str, Any]:
    providers = status.get("providers")
    _require(isinstance(providers, list), f"missing providers list: {status}")
    for value in providers:
        if isinstance(value, dict) and value.get("id") == provider_id:
            return value
    raise AssertionError(f"provider {provider_id} is not listed: {providers}")


def _wait_for(
    fetch: Callable[[], Dict[str, Any]],
    predicate: Callable[[Dict[str, Any]], bool],
    label: str,
    timeout_s: float = 5.0,
) -> Dict[str, Any]:
    deadline = time.monotonic() + timeout_s
    last: Dict[str, Any] = {}
    while time.monotonic() < deadline:
        last = fetch()
        if predicate(last):
            return last
        time.sleep(0.05)
    raise AssertionError(f"{label} did not converge: {last}")


def run(socket_path: str, bundle_id: str) -> None:
    calls: list[str] = []

    with termmesh(socket_path) as client:
        def rpc(method: str, params: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
            calls.append(method)
            if method not in ALLOWED_SOCKET_METHODS:
                raise AssertionError(f"forbidden socket method: {method}")
            return dict(client._call(method, params or {}) or {})

        ping = rpc("system.ping")
        _require(ping.get("pong") is True, f"socket ping failed: {ping}")

        shown = rpc(
            "debug.diagnostics.show",
            {"section": "overview", "snapshot": True},
        )
        _require(shown.get("visible") is True, f"Diagnostics did not open: {shown}")
        _require(shown.get("section") == "overview", f"wrong initial section: {shown}")
        snapshot_path = shown.get("snapshot_path")
        _require(isinstance(snapshot_path, str), f"Diagnostics snapshot path missing: {shown}")
        snapshot_file = Path(snapshot_path)
        _require(snapshot_file.is_file(), f"Diagnostics snapshot was not written: {snapshot_path}")
        _require(snapshot_file.stat().st_size > 0, f"Diagnostics snapshot is empty: {snapshot_path}")
        full_screen_path = _capture_full_screen()
        print(f"EVIDENCE: full-screen screenshot {full_screen_path}")

        status = rpc("debug.diagnostics.status")
        _require(status.get("visible") is True, f"Diagnostics status is not visible: {status}")
        _require(status.get("section") == "overview", f"Diagnostics status mismatch: {status}")

        for section in ("live", "topology", "investigate", "overview"):
            changed = rpc("debug.diagnostics.set-section", {"section": section})
            _require(changed.get("visible") is True, f"section hid Diagnostics: {changed}")
            _require(changed.get("section") == section, f"section did not change to {section}: {changed}")

        # Refresh enough times for the Live chart to contain a real line, and
        # require Topology to contain relationships rather than a flat list.
        for _ in range(3):
            rpc("debug.diagnostics.snapshot")
        chart_status = rpc("debug.diagnostics.status")
        _require(int(chart_status.get("live_sample_count", 0)) >= 2, f"Live chart has no series: {chart_status}")
        _require(int(chart_status.get("topology_edge_count", 0)) > 0, f"Topology has no edges: {chart_status}")

        for width, height in ((1120, 720), (800, 600)):
            framed = rpc(
                "debug.diagnostics.set-frame",
                {"width": width, "height": height},
            )
            frame = framed.get("frame") or {}
            _require(
                round(float(frame.get("width", 0))) == width
                and round(float(frame.get("height", 0))) == height,
                f"Diagnostics frame mismatch for {width}x{height}: {framed}",
            )

        # Keep the provider controls at the default frame after exercising the
        # minimum-size boundary above.
        rpc("debug.diagnostics.set-frame", {"width": 1120, "height": 720})
        refreshed = rpc("debug.diagnostics.snapshot")
        _require(refreshed.get("visible") is True, f"Diagnostics snapshot hid window: {refreshed}")
        _require(refreshed.get("section") == "overview", f"snapshot changed section: {refreshed}")

        legacy_sections = {"logs": "live", "connections": "topology", "remote_work": "history"}
        for tab, section in legacy_sections.items():
            activity = rpc("debug.activity.show", {"tab": tab})
            _require(activity.get("visible") is True, f"Diagnostics did not open for {tab}: {activity}")
            _require(activity.get("redirected") is True, f"legacy {tab} was not redirected: {activity}")
            _require(activity.get("window") == "diagnostics", f"legacy {tab} target mismatch: {activity}")
            _require(activity.get("tab") == tab, f"legacy tab was not echoed for {tab}: {activity}")
            _require(activity.get("section") == section, f"legacy {tab} opened {activity.get('section')}: {activity}")

        history = rpc("debug.diagnostics.show", {"section": "history"})
        _require(history.get("section") == "history", f"History did not open: {history}")

        redirected = rpc("debug.activity.show", {"tab": "diagnostics"})
        _require(redirected.get("redirected") is True, f"legacy diagnostics was not redirected: {redirected}")
        _require(redirected.get("window") == "diagnostics", f"legacy redirect target mismatch: {redirected}")
        _require(redirected.get("section") == "overview", f"legacy redirect section mismatch: {redirected}")

        investigate = rpc("debug.diagnostics.show", {"section": "investigate"})
        _require(investigate.get("section") == "investigate", f"Investigate did not open: {investigate}")
        initial_provider = _provider(rpc("debug.diagnostics.status"))
        if initial_provider.get("external_recording") is True:
            raise SkipTest("external Input & Focus recording is already active")
        if (
            initial_provider.get("state") != "stopped"
            or int(initial_provider.get("event_count", 0)) != 0
            or int(initial_provider.get("bytes_written", 0)) != 0
        ):
            raise SkipTest("tagged app has an existing Input & Focus trace; refusing to delete it")

        started_by_test = False
        stopped_by_test = False
        try:
            rpc("debug.diagnostics.provider", {"action": "start"})
            started_by_test = True
            started = _wait_for(
                lambda: _provider(rpc("debug.diagnostics.status")),
                lambda value: value.get("state") == "recording",
                "Input & Focus Start",
            )
            if started.get("external_recording") is True:
                rpc("debug.diagnostics.provider", {"action": "stop"})
                stopped_by_test = True
                raise SkipTest("external Input & Focus recording is already active")
            event_count_before_focus = int(started.get("event_count", 0))

            # DEBUG-only probe writes one fixed shape event. It does not create
            # a key event, text input, or IME composition.
            rpc("debug.diagnostics.provider", {"action": "probe"})
            recorded = _wait_for(
                lambda: _provider(rpc("debug.diagnostics.status")),
                lambda value: int(value.get("event_count", 0)) > event_count_before_focus,
                "shape-only focus event",
            )
            recorded_count = int(recorded.get("event_count", 0))
            _require(recorded_count > event_count_before_focus, f"no shape event was recorded: {recorded}")

            rpc("debug.diagnostics.provider", {"action": "stop"})
            stopped = _wait_for(
                lambda: _provider(rpc("debug.diagnostics.status")),
                lambda value: value.get("state") == "stopped",
                "Input & Focus Stop",
            )
            stopped_by_test = True
            stopped_count = int(stopped.get("event_count", 0))
            time.sleep(0.35)
            after_stop = _provider(rpc("debug.diagnostics.status"))
            _require(
                int(after_stop.get("event_count", 0)) == stopped_count,
                f"trace changed after Stop: before={stopped_count} after={after_stop}",
            )

            rpc("debug.diagnostics.provider", {"action": "delete"})
            deleted = _wait_for(
                lambda: _provider(rpc("debug.diagnostics.status")),
                lambda value: (
                    value.get("state") == "stopped"
                    and int(value.get("event_count", -1)) == 0
                    and int(value.get("bytes_written", -1)) == 0
                ),
                "Input & Focus Delete",
            )
            _require(deleted.get("external_recording") is False, f"Delete left external recording: {deleted}")
        finally:
            if started_by_test and not stopped_by_test:
                try:
                    rpc("debug.diagnostics.provider", {"action": "stop"})
                except Exception:
                    pass

        unknown_provider_rejected = False
        try:
            rpc("debug.diagnostics.provider", {"id": "no-such-provider", "action": "start"})
        except termmeshError:
            unknown_provider_rejected = True
        _require(unknown_provider_rejected, "unknown provider id was accepted")

        for provider_id, always_samples in SAMPLED_PROVIDERS:
            def current(pid: str = provider_id) -> Dict[str, Any]:
                return _sampled(rpc("debug.diagnostics.status"), pid)

            initial = current()
            _require(initial.get("implemented") is True, f"{provider_id} is not implemented: {initial}")
            if (
                initial.get("state") != "stopped"
                or int(initial.get("event_count", 0)) != 0
                or int(initial.get("bytes_written", 0)) != 0
            ):
                raise SkipTest(f"tagged app has an existing {provider_id} log; refusing to delete it")

            sampled_started = False
            sampled_stopped = False
            try:
                rpc("debug.diagnostics.provider", {"id": provider_id, "action": "start"})
                sampled_started = True
                _wait_for(current, lambda value: value.get("state") == "recording", f"{provider_id} Start")
                if provider_id == "process-resource":
                    evidence = _capture_full_screen()
                    print(f"EVIDENCE: full-screen screenshot while {provider_id} records {evidence}")

                # tick samples once and waits for the write, independent of the 1 s timer.
                ticked = _sampled(rpc("debug.diagnostics.provider", {"id": provider_id, "action": "tick"}), provider_id)
                if always_samples:
                    _require(int(ticked.get("event_count", 0)) > 0, f"{provider_id} recorded no sample: {ticked}")

                rpc("debug.diagnostics.provider", {"id": provider_id, "action": "stop"})
                stopped = _wait_for(current, lambda value: value.get("state") == "stopped", f"{provider_id} Stop")
                sampled_stopped = True
                stopped_count = int(stopped.get("event_count", 0))
                time.sleep(1.5)
                after_stop = current()
                _require(
                    int(after_stop.get("event_count", 0)) == stopped_count,
                    f"{provider_id} log changed after Stop: before={stopped_count} after={after_stop}",
                )

                rpc("debug.diagnostics.provider", {"id": provider_id, "action": "delete"})
                _wait_for(
                    current,
                    lambda value: (
                        value.get("state") == "stopped"
                        and int(value.get("event_count", -1)) == 0
                        and int(value.get("bytes_written", -1)) == 0
                    ),
                    f"{provider_id} Delete",
                )
            finally:
                if sampled_started and not sampled_stopped:
                    try:
                        rpc("debug.diagnostics.provider", {"id": provider_id, "action": "stop"})
                    except Exception:
                        pass

    _require(
        not any(
            method.startswith(prefix)
            for method in calls
            for prefix in FORBIDDEN_OPERATION_PREFIXES
        ),
        f"forbidden operational socket call recorded: {calls}",
    )
    _require(set(calls).issubset(ALLOWED_SOCKET_METHODS), f"unexpected socket calls: {calls}")
    print(f"PASS: Diagnostics window E2E on tagged socket {socket_path}")
    print(f"PASS: socket mutation audit, allowed calls only ({len(calls)} calls)")


def main(argv: Optional[list[str]] = None) -> int:
    args = list(argv if argv is not None else sys.argv[1:])
    dry_run = args == ["--dry-run"]
    socket_override: Optional[str] = None
    if len(args) == 2 and args[0] == "--socket":
        socket_override = args[1]
    elif args and not dry_run:
        print("Usage: test_diagnostics_window.py [--socket PATH] [--dry-run]", file=sys.stderr)
        return 2

    try:
        if dry_run:
            tag = os.environ.get("TERMMESH_TAG", "<tag>").strip() or "<tag>"
            socket_path = (
                socket_override
                or os.environ.get("TERMMESH_SOCKET_PATH")
                or os.environ.get("TERMMESH_SOCKET")
                or f"/tmp/term-mesh-debug-{_tag_slug(tag)}.sock"
            )
            bundle_id = os.environ.get("TERMMESH_BUNDLE_ID") or (
                f"com.termmesh.app.debug.{_bundle_slug(tag)}"
            )
            print(f"DRY-RUN: tagged mac-sub socket accepted: {socket_path}")
            print(f"DRY-RUN: bundle id: {bundle_id}")
            print("DRY-RUN: socket connection and UI actions were not attempted")
            return 0
        socket_path, bundle_id = preflight(socket_override)
        run(socket_path, bundle_id)
        return 0
    except SkipTest as error:
        print(f"SKIP: {error}")
        return 0
    except (AssertionError, RuntimeError, termmeshError, OSError, subprocess.SubprocessError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
