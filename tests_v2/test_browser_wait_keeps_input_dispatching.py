#!/usr/bin/env python3
"""While a browser.wait or browser.download.wait is pending, the app still
dispatches input events. Regression: both polled inside a nested run loop on
the main thread, which drains the main queue but never dispatches input, so
every click and key waited out the whole wait.

A main-queue socket call cannot see this — it keeps answering during the
nested loop — so the probe is an input event posted to the app's own queue
(`debug.input.dispatch_latency`)."""
from __future__ import annotations

import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

PAGE = b"<!doctype html><title>wait-input</title><p>ready</p>"
WAIT_MS = 4000
PROBE_DELAY_S = 0.8
MAX_INPUT_LATENCY_MS = 500


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(PAGE)))
        self.end_headers()
        self.wfile.write(PAGE)


def input_latency_during(method: str, params: dict) -> tuple[int, str]:
    outcome: dict[str, object] = {}

    sent = threading.Event()

    def pending_wait() -> None:
        with termmesh() as waiter:
            outcome["started"] = time.monotonic()
            sent.set()
            try:
                waiter._call(method, params, timeout_s=WAIT_MS / 1000 + 15)
                outcome["result"] = "returned"
            except termmeshError as error:
                outcome["result"] = str(error)
            outcome["ended"] = time.monotonic()

    worker = threading.Thread(target=pending_wait)
    worker.start()
    if not sent.wait(10):
        raise termmeshError(f"{method}: the wait was never sent")
    time.sleep(PROBE_DELAY_S)
    probe_sent = time.monotonic()
    with termmesh() as probe:
        reply = probe._call("debug.input.dispatch_latency", {"timeout_ms": WAIT_MS + 5000}, timeout_s=WAIT_MS / 1000 + 10)
    worker.join(WAIT_MS / 1000 + 20)
    if not reply.get("dispatched"):
        raise termmeshError(f"{method}: the input probe was never dispatched: {reply}")
    if "timeout" not in str(outcome.get("result", "")):
        raise termmeshError(f"{method}: expected the wait to time out, got {outcome}")
    # A probe that ran after the wait had already returned measures an idle
    # app and proves nothing, so the wait must have outlasted the probe's send.
    ended = outcome.get("ended")
    if not isinstance(ended, float) or ended <= probe_sent:
        raise termmeshError(f"{method}: the wait returned before the probe was sent; nothing was measured")
    elapsed = ended - float(outcome["started"])
    return int(reply["latency_ms"]), f"{elapsed:.1f}s"


def main() -> int:
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        with termmesh() as c:
            original = c.current_workspace()
            c.new_workspace()
            browser = c.open_browser(f"http://127.0.0.1:{server.server_port}/")
            c._call("browser.wait", {"surface_id": browser, "text_contains": "ready", "timeout_ms": 10000})

        failures = []
        for method, params in [
            ("browser.wait", {"surface_id": browser, "function": "false", "timeout_ms": WAIT_MS}),
            ("browser.download.wait", {"surface_id": browser, "path": "/nonexistent/term-mesh-wait-input", "timeout_ms": WAIT_MS}),
        ]:
            latency_ms, waited = input_latency_during(method, params)
            print(f"{method}: input dispatched after {latency_ms} ms while a {WAIT_MS} ms wait was pending (wait took {waited})")
            if latency_ms > MAX_INPUT_LATENCY_MS:
                failures.append(f"{method}: input waited {latency_ms} ms (limit {MAX_INPUT_LATENCY_MS} ms)")

        with termmesh() as c:
            c.select_workspace(original)
    finally:
        server.shutdown()

    if failures:
        raise termmeshError("; ".join(failures))
    print("PASS: input keeps dispatching while browser waits are pending")
    return 0


if __name__ == "__main__":
    sys.exit(main())
