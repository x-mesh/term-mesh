#!/usr/bin/env python3
"""
Regression: the shell integration must put the app's Resources/bin first on PATH
even when GHOSTTY_BIN_DIR is unset.

ghostty exports GHOSTTY_BIN_DIR only when it resolves a `ghostty` executable,
which the term-mesh bundle does not ship, so a fix keyed on it never ran. A
`claude` or `codex` typed into a pane then resolved to ~/.local/bin or Homebrew
ahead of the app's wrappers, and none of the wrappers' hooks or flags applied.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def run(shell: list[str], script: str, env: dict[str, str]) -> str:
    result = subprocess.run(shell + [script], env=env, capture_output=True, text=True, timeout=30)
    if result.returncode != 0:
        raise RuntimeError(f"{shell[0]} exited {result.returncode}: {result.stderr.strip()}")
    return result.stdout.strip().splitlines()[-1]


def main() -> int:
    root = Path(__file__).resolve().parents[1]
    integration = root / "Resources" / "shell-integration"
    failures: list[str] = []

    with tempfile.TemporaryDirectory(prefix="termmesh_path_") as tmp:
        app_bin = Path(tmp) / "term-mesh.app" / "Contents" / "Resources" / "bin"
        user_bin = Path(tmp) / "local-bin"
        app_bin.mkdir(parents=True)
        user_bin.mkdir()

        env = {k: v for k, v in os.environ.items() if k not in ("GHOSTTY_BIN_DIR", "BASH_ENV", "ENV")}
        env["TERMMESH_APP_BIN"] = str(app_bin)
        env["TERMMESH_SOCKET_PATH"] = str(Path(tmp) / "absent.sock")
        env["PATH"] = f"{user_bin}:/usr/bin:/bin:{app_bin}"

        if shutil.which("zsh"):
            zsh_script = (
                f'source "{integration / "term-mesh-zsh-integration.zsh"}"; '
                f'PATH="{user_bin}:$PATH"; '
                'for f in $precmd_functions; do [[ $f == _termmesh_fix_path ]] && $f; done; '
                'print -r -- "$PATH"'
            )
            path = run(["zsh", "-f", "-c"], zsh_script, env).split(":")
            if path[0] != str(app_bin):
                failures.append(f"zsh: first PATH entry is {path[0]}, expected {app_bin}")
            if path.count(str(app_bin)) != 1:
                failures.append(f"zsh: app bin appears {path.count(str(app_bin))} times")

        bash_script = (
            f'PATH="{user_bin}:$PATH"; '
            f'source "{integration / "term-mesh-bash-integration.bash"}"; '
            'printf "%s\\n" "$PATH"'
        )
        path = run(["bash", "--noprofile", "--norc", "-c"], bash_script, env).split(":")
        if path[0] != str(app_bin):
            failures.append(f"bash: first PATH entry is {path[0]}, expected {app_bin}")
        if path.count(str(app_bin)) != 1:
            failures.append(f"bash: app bin appears {path.count(str(app_bin))} times")

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}")
        return 1
    print("PASS: app Resources/bin leads PATH without GHOSTTY_BIN_DIR")
    return 0


if __name__ == "__main__":
    sys.exit(main())
