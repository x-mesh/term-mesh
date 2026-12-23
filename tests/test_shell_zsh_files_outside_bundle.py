#!/usr/bin/env python3
"""
Regression: a zsh started through term-mesh's ZDOTDIR wrapper must not create
files in the wrapper directory.

The wrapper lives inside the signed app bundle. /etc/zshrc puts HISTFILE under
$ZDOTDIR, and completion setups write their dump there, so a wrapper that keeps
ZDOTDIR while the user's files run collects both. That breaks the bundle's code
signature, and the next update deletes the user's command history.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "Resources" / "shell-integration"

ZSHRC = """
autoload -Uz compinit && compinit -u -d "${ZDOTDIR:-$HOME}/.zcompdump"
print -r -- "zshrc ZDOTDIR=${ZDOTDIR-unset}"
"""
REPORT = 'print -r -- "HISTFILE=$HISTFILE"; print -r -- "end ZDOTDIR=${ZDOTDIR-unset}"; print -rs -- marker-command; fc -W'


def run_case(name: str, flags: str, user_dir: str, how: str) -> list[str]:
    base = Path(tempfile.mkdtemp(prefix="termmesh_zsh_files_"))
    try:
        wrapper = base / "bundle"
        shutil.copytree(WRAPPER, wrapper)
        shipped = {p.name for p in wrapper.iterdir()}
        home = base / "home"
        home.mkdir()
        user = home / user_dir if user_dir else home
        user.mkdir(exist_ok=True)
        (user / ".zshrc").write_text(ZSHRC, encoding="utf-8")
        for login_file in (".zprofile", ".zlogin"):
            (user / login_file).write_text(
                f'print -r -- "{login_file} ran"\n', encoding="utf-8"
            )

        env = {
            "HOME": str(home),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "xterm-256color",
            "ZDOTDIR": str(wrapper),
        }
        if how == "inherited":
            env["TERMMESH_ZSH_ZDOTDIR"] = str(user)
        elif how == "zshenv":
            (home / ".zshenv").write_text(
                f'export ZDOTDIR="{user}"\n', encoding="utf-8"
            )
        elif how == "other-bundle":
            other = base / "other-bundle"
            shutil.copytree(WRAPPER, other)
            env["TERMMESH_ZSH_ZDOTDIR"] = str(other)

        result = subprocess.run(
            ["/bin/zsh", flags, REPORT],
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        lines = result.stdout.splitlines()
        zdotdir = str(user) if user_dir else "unset"
        expected = [
            f"zshrc ZDOTDIR={zdotdir}",
            f"HISTFILE={user}/.zsh_history",
            f"end ZDOTDIR={zdotdir}",
        ]
        if "l" in flags:
            expected += [".zprofile ran", ".zlogin ran"]

        problems = [
            f"{name}: missing {line!r} in {lines} (stderr {result.stderr[-300:]!r})"
            for line in expected
            if lines.count(line) != 1
        ]
        added = {p.name for p in wrapper.iterdir()} - shipped
        if added:
            problems.append(f"{name}: files created in the bundle: {sorted(added)}")
        history = user / ".zsh_history"
        if not history.exists() or "marker-command" not in history.read_text():
            problems.append(f"{name}: the command is not in {history}")
        if not (user / ".zcompdump").exists():
            problems.append(f"{name}: no completion dump in {user}")
        return problems
    finally:
        shutil.rmtree(base, ignore_errors=True)


def main() -> int:
    if not os.path.exists("/etc/zshrc") or "HISTFILE" not in Path("/etc/zshrc").read_text():
        print("SKIP: /etc/zshrc does not set HISTFILE on this host")
        return 0
    problems = []
    for flags in ("-ic", "-lic"):
        for user_dir, how in (
            ("", "home"),
            (".config-zsh", "inherited"),
            (".config-zsh", "zshenv"),
            ("", "other-bundle"),
        ):
            problems += run_case(f"zsh {flags} / {how}", flags, user_dir, how)
    for problem in problems:
        print(f"FAIL: {problem}")
    if problems:
        return 1
    print("PASS: zsh keeps its history and completion dump out of the app bundle")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
