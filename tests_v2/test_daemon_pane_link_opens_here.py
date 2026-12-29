#!/usr/bin/env python3
"""A link opened in a pane of this Mac's own daemon opens as it did before.

Every shell the daemon starts gets the link opener as `BROWSER`, also the ones
shown on the Mac they run on. There, `localhost` is this Mac: the link opens
unchanged, without a question and without an ssh process.

Also asserted, in a shell the app sets up:
- the opener's path has no space, which gh and others split `BROWSER` on;
- `open <url>` reaches the same opener, through the app's own `open`.

`debug.link_open` records links, so no browser starts.
"""

import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError
from test_daemon_owned_shell_integration import (
    SOCKET_PATH, ask, defaults_read, defaults_restore, fail, pane_state, set_enabled, wait_for,
)


def main() -> int:
    old_setting = defaults_read()
    ws = None
    try:
        set_enabled(True)
        with termmesh(SOCKET_PATH) as c:
            def links(**params) -> dict:
                return dict(c._call("debug.link_open", params) or {})

            links(record=True, accept=False)
            ws = c.new_workspace()
            first = c.list_surfaces(ws)[0][1]
            c.wait_for_terminal_text(first, timeout_s=15)
            before = {s for _i, s, _f in c.list_surfaces(ws)}
            c._call("surface.create", {"surface_id": first, "type": "terminal", "focus": True})
            sid = wait_for(lambda: [s for _i, s, _f in c.list_surfaces(ws) if s not in before], 15, "the new pane")[0]
            wait_for(lambda: pane_state(c, sid).get("pty_delivery"), 30, "the pane to attach to its daemon shell")

            answer = ask(c, ws, sid, (
                "echo BROWSER=$BROWSER; echo BIN=$TERMMESH_APP_BIN; "
                "echo OPEN=$(command -v open); echo TERMPROG=$TERM_PROGRAM"
            ))
            print(answer)
            browser = answer.get("BROWSER", "")
            if not browser.endswith("/link-bin/open") or " " in browser:
                fail(f"BROWSER is not the opener on a path without spaces: {browser!r}")
            if os.path.dirname(answer.get("OPEN", "")) != answer.get("BIN"):
                fail(f"open is not the app's own: {answer}")

            for number, (command, url) in enumerate([
                ("$BROWSER", "http://localhost:4321/a?b=1"),
                ("$BROWSER", "https://example.com/x"),
                ("open", "https://example.com/open"),
            ], start=1):
                result = ask(c, ws, sid, f'{command} "{url}"; echo RC=$?')
                if result.get("RC") != "0":
                    fail(f"{command} {url} failed: {result}")
                wait_for(lambda: len(links()["opened"]) >= number, 10, f"{url} to open")
                if links()["opened"][-1] != url:
                    fail(f"{command} opened {links()['opened'][-1]}, not {url}")
            state = links()
            if state["questions"] or state["forwards"]:
                fail(f"a local link asked or connected: {state}")
            links(record=False, accept=False)
            c.close_workspace(ws)
            ws = None
    finally:
        if ws is not None:
            try:
                with termmesh(SOCKET_PATH) as c:
                    c.close_workspace(ws)
            except termmeshError:
                pass
        defaults_restore(old_setting)
    print("PASS: links in this Mac's own daemon pane open here, without a question")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
