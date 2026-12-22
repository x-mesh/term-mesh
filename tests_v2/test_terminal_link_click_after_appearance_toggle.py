#!/usr/bin/env python3
"""Cmd-clicking a terminal link still opens it after dark/light switches.

A config reload that leaves the link patterns alone keeps each surface's
compiled link regexes instead of compiling them again (ghostty fork,
`Surface.DerivedConfig.initReusing`). This switches the appearance three
times, each a full Ghostty config reload, then runs the link click from
`test_terminal_link_click_hang_regression.py`.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from test_terminal_link_click_hang_regression import main

if __name__ == "__main__":
    raise SystemExit(main(toggle_appearance=True))
