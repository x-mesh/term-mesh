#!/usr/bin/env python3
"""peer.surface_memory answers over the daemon socket with one row per PTY surface.

daemon-only: the RPC targets term-meshd. The runner starts the daemon with a
peer socket, so the peer host is up and holds at least its default surface.
"""

import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from termmesh import daemon_call, termmeshError

ENGINES = ("vt100", "ghostty")
FIELDS = {
    "surface_id",
    "title",
    "engine",
    "scrollback_rows",
    "resident_bytes",
    "compressed_bytes",
    "replay_bytes",
}


def surfaces() -> list:
    # The control socket accepts calls a moment before the peer host is
    # registered; until then the RPC reports that the host is not running.
    deadline = time.time() + 10.0
    last_error = None
    while time.time() < deadline:
        try:
            result = daemon_call("peer.surface_memory", {})
        except termmeshError as error:
            last_error = error
            time.sleep(0.2)
            continue
        if not isinstance(result, dict) or not isinstance(result.get("surfaces"), list):
            raise termmeshError(f"expected {{'surfaces': [...]}}, got {result!r}")
        if result["surfaces"]:
            return result["surfaces"]
        last_error = "the peer host reported no PTY surface"
        time.sleep(0.2)
    raise termmeshError(f"peer.surface_memory never listed a surface: {last_error}")


def main() -> int:
    expected_engine = os.environ.get("TERMMESH_PEER_SCREEN_ENGINE", "").strip() or "ghostty"
    if expected_engine not in ENGINES:
        raise termmeshError(f"TERMMESH_PEER_SCREEN_ENGINE={expected_engine!r} is not an engine")

    rows = surfaces()
    for row in rows:
        if set(row) != FIELDS:
            raise termmeshError(f"expected fields {sorted(FIELDS)}, got {sorted(row)}")
        if row["engine"] != expected_engine:
            raise termmeshError(f"expected engine {expected_engine}, got {row['engine']!r}")
        if len(row["surface_id"]) != 32 or not isinstance(row["title"], str):
            raise termmeshError(f"unexpected surface identity: {row!r}")
        for name in ("scrollback_rows", "replay_bytes"):
            if not isinstance(row[name], int) or row[name] < 0:
                raise termmeshError(f"{name} must be a non-negative integer: {row!r}")
        screen_model = (row["resident_bytes"], row["compressed_bytes"])
        if expected_engine == "vt100":
            if screen_model != (None, None):
                raise termmeshError(f"vt100 reports no screen model bytes, got {screen_model}")
        else:
            resident, compressed = screen_model
            if not isinstance(resident, int) or not isinstance(compressed, int):
                raise termmeshError(f"ghostty reports screen model bytes, got {screen_model}")
            if not 0 <= compressed <= resident or resident == 0:
                raise termmeshError(f"compressed bytes are part of resident bytes: {row!r}")

    print(f"PASS: peer.surface_memory lists {len(rows)} PTY surface(s) on the {expected_engine} engine")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
