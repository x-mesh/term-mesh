#!/usr/bin/env python3
"""Live daemon QA for `peer.surfaces.activity` and the `peer_surfaces` GC category.

Runs an isolated term-meshd (own HOME and sockets) and checks:
- the activity row of an ensured shell: lifetime, ensure key, viewers, and
  the detach time once the last viewer leaves;
- a GC plan without categories leaves peer surfaces out;
- a plan that names the category lists the shell with the reasons it stays;
- `gc.sweep --apply` on that category does not end a shell it must keep.
"""

from __future__ import annotations

import shutil
import sys
import tempfile
import time
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import peer_client as pc
from peer_client import PeerClient, PeerClientError, TermMeshDaemon
from termmesh import daemon_call


def require(condition: bool, message: str) -> None:
    if not condition:
        raise PeerClientError(message)


def activity(daemon: TermMeshDaemon, surface_hex: str) -> dict:
    rows = daemon_call(
        "peer.surfaces.activity", {}, daemon_socket=str(daemon.daemon_socket_path)
    )["surfaces"]
    matches = [row for row in rows if row["surface_id"] == surface_hex]
    require(len(matches) == 1, f"surface {surface_hex} not listed once: {rows}")
    return matches[0]


def peer_category(plan: dict) -> dict:
    found = [c for c in plan["categories"] if c["category"] == "peer_surfaces"]
    require(len(found) == 1, f"peer_surfaces missing: {[c['category'] for c in plan['categories']]}")
    return found[0]


def main() -> int:
    fixture = Path(tempfile.mkdtemp(prefix="tm-peer-gc-fixture-"))
    daemon = TermMeshDaemon()
    try:
        daemon.start()
        sock = str(daemon.daemon_socket_path)
        with closing(PeerClient(str(daemon.peer_socket_path), display_name="peer-gc-e2e")) as client:
            client.connect()
            client.handshake()
            ensured = client.ensure_surface(
                key="runner-gc-e2e",
                cwd=str(fixture),
                executable="/bin/sh",
                args=["-c", "while :; do sleep 60; done"],
            )
            surface_hex = ensured.surface_id.hex()

            row = activity(daemon, surface_hex)
            require(row["kind"] == "terminal", f"kind: {row}")
            require(row["ensured_key"] == "runner-gc-e2e", f"ensured_key: {row}")
            # An ensured surface records no lifetime; the field is still reported.
            require("lifetime" in row, f"lifetime field missing: {row}")
            require(row["live"] is True, f"live: {row}")
            require(row["observed_since_ms"] > 0, f"observed_since_ms: {row}")

            client.attach_surface(ensured.surface_id)
            row = activity(daemon, surface_hex)
            require(row["attachers"] == 1, f"attachers while attached: {row}")
            require(row["detached_at_ms"] is None, f"detached_at while attached: {row}")

            before_detach = int(time.time() * 1000)
            client.detach_surface(ensured.surface_id)
            deadline = time.time() + 5
            while time.time() < deadline:
                row = activity(daemon, surface_hex)
                if row["attachers"] == 0 and row["detached_at_ms"] is not None:
                    break
                time.sleep(0.1)
            require(row["attachers"] == 0, f"attachers after detach: {row}")
            require(
                row["detached_at_ms"] is not None and row["detached_at_ms"] >= before_detach - 1000,
                f"detached_at after detach: {row}",
            )

            everything = daemon_call("gc.plan", {}, timeout=120, daemon_socket=sock)
            require(
                all(c["category"] != "peer_surfaces" for c in everything["categories"]),
                "a plan without categories must leave peer surfaces out",
            )

            named = daemon_call(
                "gc.plan", {"categories": ["peer_surfaces"]}, timeout=120, daemon_socket=sock
            )
            candidates = {c["path"]: c for c in peer_category(named)["candidates"]}
            candidate = candidates.get(f"peer-surface:{surface_hex}")
            require(candidate is not None, f"shell not in plan: {list(candidates)}")
            require("ensured" in candidate["blockers"], f"blockers: {candidate}")
            require("recently_active" in candidate["blockers"], f"blockers: {candidate}")

            swept = daemon_call(
                "gc.sweep",
                {"categories": ["peer_surfaces"], "apply": True},
                timeout=120,
                daemon_socket=sock,
            )
            outcome = [o for o in swept["outcomes"] if o["path"] == f"peer-surface:{surface_hex}"]
            require(outcome and outcome[0]["action"] == "skipped", f"sweep outcome: {swept}")
            require(activity(daemon, surface_hex)["live"] is True, "a kept shell must still run")

        print("PASS peer.surfaces.activity and peer_surfaces GC")
        return 0
    finally:
        daemon.stop()
        shutil.rmtree(fixture, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
