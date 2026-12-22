#!/usr/bin/env python3
"""Every terminal draws the new appearance's theme after a dark/light switch.

Ghostty asks for a soft config reload once for the app and once for every
surface whose color scheme changed. `GhosttyApp.requestSoftReload` runs those
requests once and drops one that a later full reload already covered. This
checks that no terminal is left on the old theme: after each switch, the
background pixel of every terminal must match the theme for the new mode.
"""
import struct
import sys
import time
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from termmesh import termmesh, termmeshError

LIGHT_THEME, LIGHT_BG = "Catppuccin Latte", (0xEF, 0xF1, 0xF5)
DARK_THEME, DARK_BG = "Catppuccin Mocha", (0x1E, 0x1E, 0x2E)
TOLERANCE = 12
SETTLE_TIMEOUT_S = 6.0


def png_rgb(path: str):
    """Decode an 8-bit RGB or RGBA PNG into (width, height, rows of bytes, bytes per pixel)."""
    data = Path(path).read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise termmeshError(f"{path} is not a PNG")
    pos, idat, width = 8, b"", 0
    while pos < len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        if kind == b"IHDR":
            width, height, depth, color = struct.unpack(">IIBB", body[:10])
            if depth != 8 or color not in (2, 6):
                raise termmeshError(f"unsupported PNG depth={depth} color={color}")
            bpp = 3 if color == 2 else 4
        elif kind == b"IDAT":
            idat += body
        pos += 12 + length
    raw = zlib.decompress(idat)
    stride = width * bpp
    rows, prev = [], bytearray(stride)
    for y in range(height):
        f, line = raw[y * (stride + 1)], bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = line[i - bpp] if i >= bpp else 0
            b = prev[i]
            c = prev[i - bpp] if i >= bpp else 0
            if f == 1:
                line[i] = (line[i] + a) & 0xFF
            elif f == 2:
                line[i] = (line[i] + b) & 0xFF
            elif f == 3:
                line[i] = (line[i] + (a + b) // 2) & 0xFF
            elif f == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 0xFF
        rows.append(bytes(line))
        prev = line
    return width, height, rows, bpp


def background(c: termmesh, sid: str):
    """The color most of the terminal's bottom row of pixels shows."""
    shot = c.panel_snapshot(sid, label="appearance-toggle")
    width, height, rows, bpp = png_rgb(shot["path"])
    row = rows[max(0, height - 6)]
    counts = {}
    for x in range(8, max(9, width - 8), 4):
        px = tuple(row[x * bpp:x * bpp + 3])
        counts[px] = counts.get(px, 0) + 1
    return max(counts, key=counts.get)


def near(px, want) -> bool:
    return all(abs(a - b) <= TOLERANCE for a, b in zip(px, want))


def main() -> int:
    with termmesh() as c:
        c._call("debug.terminal_theme.set", {"light": LIGHT_THEME, "dark": DARK_THEME})
        workspace_id = c.new_workspace(select=True)
        c.new_split("right")
        c.new_split("down")
        surfaces = [s for _, s, _ in c.list_surfaces(workspace_id)]
        if len(surfaces) != 3:
            raise termmeshError(f"expected three terminals, got {surfaces}")

        for mode in ("dark", "light", "dark"):
            want = DARK_BG if mode == "dark" else LIGHT_BG
            c._call("debug.appearance.set", {"mode": mode})
            deadline = time.time() + SETTLE_TIMEOUT_S
            while True:
                colors = {sid: background(c, sid) for sid in surfaces}
                if all(near(px, want) for px in colors.values()):
                    break
                if time.time() > deadline:
                    raise termmeshError(
                        f"after switching to {mode}, terminals did not all draw {want}: {colors}"
                    )
                time.sleep(0.2)
            print(f"  {mode}: all {len(surfaces)} terminals drew {want}")

        c.close_workspace(workspace_id)
    print("PASS: every terminal draws the new appearance's theme after each dark/light switch")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
