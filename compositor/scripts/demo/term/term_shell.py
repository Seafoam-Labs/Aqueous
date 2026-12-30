#!/usr/bin/env python3
"""Small command-prompt terminal for the Aqueous demo."""

import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from term_common import (CYAN, GREEN, MUTED, RESET, SLATE, WHITE,
                         install_quit_handlers, ui_loop)

PROMPTS = [
    ("aqueousctl layout --set scrolling", [
        (GREEN, "✓", "HEADLESS-1 layout → scrolling"),
    ]),
    ("aqueousctl overview show --output HEADLESS-1", [
        (GREEN, "✓", "4 frozen thumbnails"),
    ]),
    ("aqueousctl shell snapshot --json | jq .", [
        (CYAN, "›", "4 windows · 1 output · workspace 1"),
    ]),
    ("wlrctl keyboard type w modifiers SUPER", [
        (GREEN, "✓", "toggle_overview · Super+W"),
    ]),
]


def render(cols: int, rows: int) -> str:
    t = time.monotonic()
    blink = "█" if (t % 1.6) < 0.8 else " "
    lines: list[str] = [f" {MUTED}aqueous{RESET} {CYAN}~{RESET} {MUTED}· Wayland session{RESET}", ""]
    budget = max(1, rows - 1)
    for command, result in PROMPTS:
        if len(lines) + 1 + len(result) > budget:
            break
        lines.append(f" {GREEN}❯{RESET} {WHITE}{command}{RESET}")
        for color, glyph, text in result:
            lines.append(f"   {color}{glyph}{RESET} {SLATE}{text}{RESET}")
    lines.append(f" {GREEN}❯{RESET} {blink}")
    return "".join(line + "\n" for line in lines[:rows])


def main():
    state = install_quit_handlers()
    ui_loop(render, 0.8, state)


if __name__ == "__main__":
    main()
