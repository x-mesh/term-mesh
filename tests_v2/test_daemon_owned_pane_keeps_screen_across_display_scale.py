#!/usr/bin/env python3
"""Daemon-owned panes keep their screen when the display changes scale.

A Mac with a 1x and a 2x display moves its windows between them when the
displays sleep and wake one after another. The pane ends on the grid it had, so
its program is not told, but the app gave the terminal the new scale before the
new pixel size and the grid was half as large in between: the rows moved up and
lost their right half until the pane was really resized.

The test switches the main display between its 2x mode and a 1x mode at least
as large in points, with every pane visible and with one pane zoomed over the
others. The mode belongs to the helper process, so macOS restores it when the
helper ends, however the test ends.
"""

import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import test_daemon_owned_pane_keeps_screen_across_sibling_zoom as zoom
from termmesh import termmesh, termmeshError

SCALE_HELPER = r'''
import CoreGraphics
import Foundation
setvbuf(stdout, nil, _IONBF, 0)
let display = CGMainDisplayID()
guard let high = CGDisplayCopyDisplayMode(display), high.pixelWidth == 2 * high.width else {
    print("SKIP the main display is not at 2x"); exit(0)
}
let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
let modes = CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode] ?? []
// Not smaller than the 2x mode, so the window keeps its size in points.
guard let low = modes.filter({
    $0.width >= high.width && $0.height >= high.height && $0.pixelWidth == $0.width && $0.isUsableForDesktopGUI()
}).min(by: { $0.width < $1.width }) else { print("SKIP no 1x mode the window fits in"); exit(0) }
func use(_ mode: CGDisplayMode) -> CGError {
    var config: CGDisplayConfigRef?
    CGBeginDisplayConfiguration(&config)
    CGConfigureDisplayWithDisplayMode(config, display, mode, nil)
    return CGCompleteDisplayConfiguration(config, .forAppOnly)
}
print("READY \(high.width)x\(high.height)")
while let line = readLine() {
    let error = use(line == "1" ? low : high)
    print(error == .success ? "OK \(CGDisplayCopyDisplayMode(display)!.pixelWidth)" : "ERR \(error.rawValue)")
}
_ = use(high)
'''


class DisplayScale:
    def __init__(self, directory: str):
        source = Path(directory) / "scale.swift"
        binary = Path(directory) / "scale"
        source.write_text(SCALE_HELPER)
        subprocess.run(["xcrun", "swiftc", str(source), "-o", str(binary)], check=True)
        self.proc = subprocess.Popen([str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.greeting = self.proc.stdout.readline().strip()

    def use(self, scale: int) -> None:
        self.proc.stdin.write(f"{scale}\n")
        self.proc.stdin.flush()
        answer = self.proc.stdout.readline().strip()
        if not answer.startswith("OK "):
            zoom.fail(f"the display did not change to {scale}x: {answer!r}")
        print(f"display at {scale}x: {answer}", flush=True)

    def close(self) -> None:
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            self.proc.kill()


def main() -> int:
    old_setting = zoom.defaults_read()
    ws = None
    display = None
    failures = []
    with tempfile.TemporaryDirectory(prefix="scale-e2e-") as scratch:
        try:
            display = DisplayScale(scratch)
            if not display.greeting.startswith("READY"):
                print(f"SKIP: {display.greeting}")
                return 0
            Path(zoom.PAINTER_PATH).write_text(zoom.PAINTER)
            zoom.set_enabled(True)
            with termmesh(zoom.SOCKET_PATH) as c:
                c._call("debug.app.activate")
                ws = c.new_workspace()
                first = c.list_surfaces(ws)[0][1]
                c.wait_for_terminal_text(first, timeout_s=15)

                def split(of: str, direction: str) -> str:
                    res = c._call("surface.split", {"surface_id": of, "direction": direction, "focus": True}) or {}
                    sid = res.get("surface_id")
                    if not sid:
                        zoom.fail(f"surface.split returned no surface: {res}")
                    c.send_surface(sid, "echo SID=$TERMMESH_SURFACE_ID\n")
                    zoom.wait_for(
                        lambda: zoom.DAEMON_ID.search(c.read_terminal_text(sid)), 20, "a daemon-owned shell"
                    )
                    return sid

                right = split(first, "right")
                low_right = split(right, "down")
                panes = [right, low_right]
                for sid in panes:
                    c.send_surface(sid, f"python3 {zoom.PAINTER_PATH}\n")
                for sid in panes:
                    zoom.wait_for(lambda sid=sid: zoom.problem(c, sid) is None, 15, "the box to be drawn")

                def check(label: str) -> None:
                    time.sleep(2.0)
                    deadline = time.time() + 4
                    bad = {}
                    while time.time() < deadline:
                        bad = {i: p for i, sid in enumerate(panes) if (p := zoom.problem(c, sid))}
                        if not bad:
                            break
                        time.sleep(0.3)
                    print(f"{label}: {'ok' if not bad else bad}", flush=True)
                    failures.extend(f"{label}: pane {i} {p}" for i, p in bad.items())
                    for sid in [panes[i] for i in bad]:
                        c.send_surface(sid, "\x03")
                        time.sleep(0.3)
                        c.send_surface(sid, f"clear; python3 {zoom.PAINTER_PATH}\n")
                        zoom.wait_for(lambda sid=sid: zoom.problem(c, sid) is None, 10, "the box to be drawn again")

                def zoom_toggle(sid: str) -> None:
                    c.focus_surface(sid)
                    time.sleep(0.2)
                    c.simulate_shortcut("cmd+shift+enter")
                    time.sleep(1.0)

                for scale in (1, 2, 1, 2):
                    display.use(scale)
                    check(f"all panes visible, display to {scale}x")

                zoom_toggle(right)
                display.use(1)
                time.sleep(2.0)
                zoom_toggle(right)
                check("shown at 1x after the display changed behind a zoomed pane")
                zoom_toggle(right)
                display.use(2)
                time.sleep(2.0)
                zoom_toggle(right)
                check("shown at 2x after the display changed behind a zoomed pane")

                for sid in panes:
                    c.send_surface(sid, "\x03")
                c.close_workspace(ws)
                ws = None
                if failures:
                    zoom.fail("a pane lost part of its screen:\n" + "\n".join(failures))
        finally:
            if display is not None:
                display.close()
            if ws is not None:
                try:
                    with termmesh(zoom.SOCKET_PATH) as c:
                        c.close_workspace(ws)
                except termmeshError:
                    pass
            zoom.defaults_restore(old_setting)
            Path(zoom.PAINTER_PATH).unlink(missing_ok=True)

    print("PASS: daemon-owned panes keep their screen across a display scale change")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
