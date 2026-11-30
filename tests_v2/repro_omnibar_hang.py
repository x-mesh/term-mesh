#!/usr/bin/env python3
"""Drive clicks and drag-selections into the browser omnibar until the app's
main thread stalls, then sample it.

This is an investigation tool, not a pass/fail test: it is named without the
`test_` prefix so the runner does not collect it. Point it at a tagged Debug
app's socket. A stall is detected by a main-thread socket call that stops
answering; the script then records CPU and a `sample` of the process before
exiting with status 2.

    python3 tests_v2/repro_omnibar_hang.py --socket /tmp/term-mesh-debug-<tag>.sock
"""

import argparse
import json
import os
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from termmesh import termmesh, termmeshError  # noqa: E402

LONG_PATH = "/" + "/".join(f"segment-{i:02d}-한글-path" for i in range(14)) + "?q=" + "x" * 80
HISTORY_URLS = [
    "https://example.com" + LONG_PATH,
    "https://example.org" + LONG_PATH,
    "https://example.net" + LONG_PATH,
]
TYPED_PREFIX = "exa"
# Inline completion only fills in the host, so rounds alternate between a short
# prefix the completion extends and a long address with no completion at all.
ROUND_TEXTS = [TYPED_PREFIX, "https://example.com" + LONG_PATH]
COMPLETION_SETTLE_S = 0.5


def app_pid(client: termmesh) -> int:
    build = client._call("debug.app.build", {})
    executable = build["executable"]
    out = subprocess.run(["pgrep", "-f", executable], capture_output=True, text=True).stdout.split()
    if not out:
        raise SystemExit(f"no process for {executable}")
    return int(out[0])


def cpu_percent(pid: int) -> str:
    return subprocess.run(["ps", "-o", "%cpu=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()


def ensure_editing(client: termmesh) -> None:
    """Editing starts a run-loop turn after the click, so confirm it with a
    one-step gesture rather than trusting the click's own reply."""
    client._call("debug.app.activate", {})
    for _ in range(5):
        client._call("debug.omnibar.drag", {"target": "focus"})
        time.sleep(0.3)
        try:
            client._call("debug.omnibar.drag", {"target": "editor", "drags": 1, "steps": 1})
        except termmeshError as error:
            if "not editing" in str(error):
                continue
            raise
        state = client._call("debug.omnibar.drag", {"target": "set_text", "text": TYPED_PREFIX})
        time.sleep(COMPLETION_SETTLE_S)
        print(f"editing: text_length={len(state.get('text', ''))} selection={state.get('selection')}")
        return
    raise SystemExit(
        "the omnibar never started editing; check that the screen is awake and "
        "unlocked (run under scripts/awake-run.sh)"
    )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--socket", required=True)
    parser.add_argument("--rounds", type=int, default=150)
    parser.add_argument("--drags", type=int, default=20)
    parser.add_argument("--steps", type=int, default=80)
    parser.add_argument("--stall-seconds", type=float, default=8.0)
    parser.add_argument("--out", default="/tmp/omnibar-hang-repro")
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)

    control = termmesh(args.socket)
    control.connect()
    pid = app_pid(control)
    print(f"app pid={pid}")

    control.new_workspace()
    opened = control._call("browser.open_split", {"url": HISTORY_URLS[0]})
    surface = opened["surface_id"]
    for url in HISTORY_URLS[1:]:
        control._call("browser.navigate", {"surface_id": surface, "url": url})
        control._call("browser.wait", {"surface_id": surface, "load_state": "complete", "timeout_ms": 15000})

    ensure_editing(control)

    results = []
    stalled = threading.Event()
    gesture_error = []

    def run_gesture(params):
        worker = termmesh(args.socket)
        worker.connect()
        try:
            results.append(worker._call("debug.omnibar.drag", params, timeout_s=120))
        except termmeshError as error:
            gesture_error.append(str(error))
        finally:
            worker.close()

    plan = []
    for round_index in range(args.rounds):
        target = "field_direct" if round_index % 2 == 0 else "editor"
        plan.append({
            "target": target,
            "drags": args.drags,
            "steps": args.steps,
            "click_count": 1 + round_index % 3,
            "main_timeout_s": 60,
        })

    for index, params in enumerate(plan):
        gesture_error.clear()
        thread = threading.Thread(target=run_gesture, args=(params,), daemon=True)
        thread.start()
        last_answer = time.monotonic()
        while thread.is_alive():
            probe = termmesh(args.socket)
            probe.connect()
            started = time.monotonic()
            try:
                probe._call("workspace.list", {}, timeout_s=args.stall_seconds)
                last_answer = time.monotonic()
            except termmeshError as error:
                if "Timed out" not in str(error):
                    raise
            finally:
                probe.close()
            if time.monotonic() - last_answer > args.stall_seconds:
                stalled.set()
                break
            time.sleep(max(0.0, 0.25 - (time.monotonic() - started)))
        if stalled.is_set():
            stamp = time.strftime("%Y%m%dT%H%M%S")
            sample_path = os.path.join(args.out, f"sample-{stamp}.txt")
            print(f"STALL round={index} params={json.dumps(params)} cpu={cpu_percent(pid)}%")
            subprocess.run(["sample", str(pid), "5", "-file", sample_path], capture_output=True)
            print(f"sample → {sample_path}  cpu_after={cpu_percent(pid)}%")
            return 2
        thread.join()
        if gesture_error:
            if "not editing" in gesture_error[0]:
                print(f"round={index} omnibar left editing; refocusing")
                ensure_editing(control)
                continue
            print(f"round={index} error={gesture_error[0]}")
            continue
        result = results[-1]
        print(
            f"round={index} target={params['target']} clicks={params['click_count']} "
            f"hit={result.get('hit')} tk2={result.get('editor_textkit2')} "
            f"worst={result.get('worst_drag_ms')}ms len={result.get('text_length')} sel={result.get('selection')}"
        )
        wanted = ROUND_TEXTS[((index + 1) // 2) % len(ROUND_TEXTS)]
        state = control._call("debug.omnibar.drag", {"target": "set_text", "text": wanted})
        if not state.get("text", "").startswith(wanted):
            raise SystemExit(f"round={index}: the editor holds {state.get('text')!r}, not {wanted!r}")
        time.sleep(COMPLETION_SETTLE_S)
    exercised = len(results)
    print(f"no stall: {exercised} of {len(plan)} rounds ran a gesture")
    return 0 if exercised == len(plan) else 3


if __name__ == "__main__":
    sys.exit(main())
