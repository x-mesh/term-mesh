#!/usr/bin/env python3
"""Test failed Open cleanup without a running app or remote fixture."""
import base64
from contextlib import contextmanager, ExitStack, nullcontext
from types import SimpleNamespace
import json
import unittest
from unittest.mock import Mock, patch

import test_remote_pane_end_vs_detach_linux as relay


class FailedOpenCleanupTests(unittest.TestCase):
    def check_failed_open(self, *, late: bool) -> None:
        baseline = bytes.fromhex("01" * 16)
        created = bytes.fromhex("02" * 16)
        running = {baseline: 101}
        now = 0.0
        pending = True
        terminated = []

        def host_roster(*, timeout_s):
            nonlocal pending
            if late and pending and now >= 7:
                running[created] = 202
                pending = False
            return [SimpleNamespace(surface_id=surface) for surface in running]

        def end(surface, *, timeout_s):
            terminated.append(surface)
            del running[surface]

        def sleep(seconds):
            nonlocal now
            now += seconds

        @contextmanager
        def host_peer(target, socket):
            yield SimpleNamespace(list_surfaces=host_roster, terminate_surface=end)

        app = Mock()
        app.read_terminal_text.return_value = "prompt"
        def press(method, params):
            self.assertEqual(method, "debug.ssh_relay_suggestion")
            self.assertEqual(params["action"], "open")
            if late:
                raise ConnectionError("lost Open reply")
            running[created] = 202
            return {"pressed": True}

        app._call.side_effect = press
        with ExitStack() as stack:
            replacements = {
                "termmesh": lambda: nullcontext(app),
                "_host_roster": lambda *_: {baseline.hex()},
                "_host_peer": host_peer,
                "_showing": lambda *_: True,
                "_panes": Mock(side_effect=[[], ["viewer"]]),
                "_sessions": Mock(side_effect=[[], [{
                    "surface_id": base64.b64encode(created).decode(), "healthy": True,
                }]]),
                "_shell_identity": Mock(side_effect=ValueError("shell validation failed")),
                "time": SimpleNamespace(time=lambda: now, monotonic=lambda: now, sleep=sleep),
            }
            for name, value in replacements.items():
                stack.enter_context(patch.object(relay, name, value))
            stack.enter_context(patch.dict(relay.os.environ, {
                relay.PROFILE_ENV: json.dumps([{"sshTarget": "fixture", "remoteSocket": "/peer.sock"}]),
            }))
            error = ConnectionError if late else ValueError
            with self.assertRaises(error):
                relay.main()

        self.assertEqual(terminated, [created])
        self.assertEqual(running, {baseline: 101})
        self.assertFalse(late and pending, "cleanup stopped before the delayed Open created a shell")

    def test_validation_failure_cleans_shell_without_returned_identity(self):
        self.check_failed_open(late=False)

    def test_lost_open_reply_cleans_shell_arriving_after_an_empty_roster(self):
        self.check_failed_open(late=True)


if __name__ == "__main__":
    unittest.main()
