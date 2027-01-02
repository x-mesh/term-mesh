#!/usr/bin/env python3
"""Send from the real mobile page to an exposed native mesh recipient."""
from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
import uuid
from contextlib import ExitStack
from pathlib import Path

from termmesh import termmesh, termmeshError
from test_mesh_send_no_pane_input import start_raw_recorder
from test_mobile_compact_composer_browser import click_send, wait, value
from test_mobile_relay_chat import daemon_rpc
from test_mobile_remote_control import targets_by_id, wait_for
from test_mobile_show_all_panes import set_show_all
from test_team_send_native_return_skip import FAKE_CODEX
from test_team_send_terminal_still_requires_return import _read_default, _restore_default, _write_default


def wait_for_pane(app, team):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        for agent in app.team_status(team)["agents"]:
            if agent["name"] == "receiver" and agent.get("panel_id"):
                return agent["panel_id"]
        time.sleep(0.1)
    raise AssertionError("native receiver pane did not start")


def wait_for_mobile_page(url):
    deadline = time.monotonic() + 10
    last = None
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=2) as response:
                page = response.read()
                if response.status == 200 and b'id="session-name"' in page:
                    return
                last = f"HTTP {response.status}, body prefix: {page[:350]!r}"
        except urllib.error.HTTPError as error:
            with error:
                last = f"HTTP {error.code}, body prefix: {error.read(350)!r}"
        except (OSError, urllib.error.URLError) as error:
            last = str(error)
        time.sleep(0.1)
    raise termmeshError(f"mobile page unavailable at {url}: {last}")


def wait_for_mobile_target(app, browser, pane, timeout=20):
    deadline = time.monotonic() + timeout
    snapshot = None
    last_error = None
    while time.monotonic() < deadline:
        try:
            snapshot = value(app._call("browser.eval", {
                "surface_id": browser,
                "script": """({
                    url: document.URL, title: document.title, ready: document.readyState,
                    target: document.querySelector('#session-title')?.hidden === false
                        ? location.pathname.replace('/t/', '') : null,
                    body: (document.body?.innerText ?? '').slice(0, 350)
                })""",
            }))
            if isinstance(snapshot, dict) and snapshot.get("target") == pane:
                return
        except termmeshError as error:
            if error.code != "js_error":
                raise
            last_error = str(error)
        time.sleep(0.1)
    raise termmeshError(
        f"mobile browser did not select {pane}; last page={snapshot!r}; last eval error={last_error!r}"
    )


def main() -> int:
    team = f"mobile-mesh-{uuid.uuid4().hex[:8]}"
    mobile = os.environ.get("TERMMESH_E2E_MOBILE_ADDR", "").strip()
    if not mobile:
        raise termmeshError("TERMMESH_E2E_MOBILE_ADDR is unset; run through scripts/run-tests-v2.sh")
    cli = Path(__file__).resolve().parents[1] / "daemon/target/release/tm-agent"
    with ExitStack() as cleanup:
        temp = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="mobile-mesh-")))
        transcript = temp / "turns.jsonl"
        fake = temp / "codex"
        hook = '    elif method == "turn/start":\n'
        assert FAKE_CODEX.count(hook) == 1
        fake.write_text(FAKE_CODEX.replace(hook, hook +
            f"        with open({str(transcript)!r}, 'a', encoding='utf-8') as out:\n"
            "            out.write(json.dumps(request['params']['input']) + '\\n')\n", 1))
        fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
        for key, setting in (
            ("cliPath.codex", str(fake)),
            ("agentPipeTransport.enabled", "true"),
            ("agentPipeTransport.nativePanel", "true"),
        ):
            saved = _read_default(key)
            cleanup.callback(_restore_default, key, *saved)
            _write_default(key, setting)

        app = cleanup.enter_context(termmesh())
        app.team_create(team, [])
        cleanup.callback(app.team_destroy, team)
        env = {key: value for key, value in os.environ.items() if not key.startswith("TERMMESH_LEADER_")}
        env["TERMMESH_SOCKET"] = app.socket_path
        add = subprocess.run(
            [str(cli), "--team", team, "add", "reviewer", "--name", "receiver",
             "--cli", "codex", "--warmup", "--warmup-timeout", "20"],
            env=env, text=True, capture_output=True, timeout=30, check=False,
        )
        assert add.returncode == 0, (add.stdout, add.stderr)
        pane = wait_for_pane(app, team)
        # Show All Panes lists the same pane as an agent, not as a terminal.
        cleanup.callback(set_show_all, False)
        set_show_all(True)
        listed = wait_for(lambda: targets_by_id().get(pane), 20, "the native agent pane on the page")
        assert listed["auto"] and listed["kind"] == "agent" and listed["agent_name"] == "receiver", listed
        set_show_all(False)
        wait_for(lambda: pane not in targets_by_id(), 20, "the automatic entry to go")
        exposure = {
            "surface_id": pane, "kind": "agent", "team_name": team, "agent_name": "receiver",
            "agent_cli": "codex", "app_socket": app.socket_path, "ttl_secs": 120,
        }
        daemon_rpc("remote.on", exposure)
        cleanup.callback(daemon_rpc, "remote.off", {"surface_id": pane})

        pane_input = temp / "pane-input"
        observer = start_raw_recorder(app, cleanup, pane_input)
        assert pane_input.read_bytes() == b""
        url = f"http://{mobile}/t/{pane}"
        wait_for_mobile_page(url)
        browser = app.open_browser(url)
        cleanup.callback(app.close_surface, browser)
        wait_for_mobile_target(app, browser, pane)
        wait(app, browser, "document.querySelector('#relay-origin')?.textContent.startsWith('Recipient host: ')",
             True, "exact address available")
        app._call("browser.eval", {"surface_id": browser, "script": "performance.clearResourceTimings(); true"})
        app.focus_surface(observer)

        baseline = transcript.read_bytes() if transcript.exists() else b""
        message = f"mobile mesh {uuid.uuid4().hex}"
        click_send(app, browser, message)
        wait(app, browser, "document.querySelector('#send-status')?.textContent", "submitted", "mesh receipt")
        wait(app, browser, "document.querySelector('#text')?.value", "", "submitted draft cleared")

        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            current = transcript.read_bytes() if transcript.exists() else b""
            if len(current) > len(baseline) and current.endswith(b"\n"):
                break
            time.sleep(0.1)
        else:
            raise AssertionError("native recipient did not record a mesh turn")
        [turn] = [json.loads(line) for line in current[len(baseline):].splitlines()]
        assert [item["text"] for item in turn if item["type"] == "text"] == [message], turn

        # The app itself makes each send once: a daemon that was replaced asks
        # again with the same id.
        [member] = [a for a in app._call("team.status", {"team_name": team})["agents"] if a["name"] == "receiver"]
        address = {"team_name": team, "agent_id": member["agent_instance_id"], "host_key": None,
                   "request_id": str(uuid.uuid4())}
        for method, recipient in (
            ("team.send", {"team_name": team, "agent_name": "receiver"}),
            ("team.mesh.send", address),
        ):
            text = f"{method} {uuid.uuid4().hex}"
            send = recipient | {"text": text, "once_id": uuid.uuid4().hex}
            assert "already_done" not in app._call(method, send)
            wait_for(lambda: text in transcript.read_text(), 10, f"the {method} turn")
            assert app._call(method, send)["already_done"] is True
            time.sleep(1)
            assert transcript.read_text().count(text) == 1, f"{method} ran twice"
        current = transcript.read_bytes()

        # Keep the same exposed surface, but invalidate its address association
        # so the real broker rejects the next draft before dispatch.
        daemon_rpc("remote.on", exposure | {"agent_name": "missing-recipient"})
        draft = "retain my failed draft"
        click_send(app, browser, draft)
        wait(app, browser, "document.querySelector('#send-status')?.textContent.includes('mesh_recipient_unavailable')",
             True, "mesh refusal")
        wait(app, browser, "document.querySelector('#text')?.value", draft, "failed draft retained")

        time.sleep(2)
        assert transcript.read_bytes() == current, "unexpected additional turn reached the receiver"
        assert pane_input.read_bytes() == b"", "a mesh operation typed into the terminal"
        routes = value(app._call("browser.eval", {
            "surface_id": browser,
            "script": r"""performance.getEntriesByType('resource').map(e => new URL(e.name).pathname)
                         .filter(path => /\/(mesh-send|text|key)$/.test(path))""",
        }))
        assert routes == [f"/api/targets/{pane}/mesh-send"] * 2, routes
    print("PASS: mobile mesh submission reached the native recipient once, pane input stayed empty, and refusal kept the draft")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
