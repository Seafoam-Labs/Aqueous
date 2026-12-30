#!/usr/bin/env python3
"""Animated build/test log stream for the Aqueous demo."""

import math
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from term_common import (AMBER, BOLD, CYAN, GREEN, MUTED, PINK, RESET, SKY, SLATE,
                         WHITE, install_quit_handlers, ui_loop)

START = time.monotonic()

LOG_LINES = [
    (GREEN, "✓", "config snapshot validated · wm.toml"),
    (GREEN, "✓", "layout engine loaded · tile + grid + scrolling"),
    (CYAN, "◆", "manage cycle · 4 windows · 1 output"),
    (GREEN, "✓", "rule matched · Stardrift → game-mode"),
    (GREEN, "✓", "blur synced · 60 fps damage-driven frames"),
    (SKY, "›", "reload · color_filter = tritanopia"),
    (GREEN, "✓", "rounded corners 16px · border 2px"),
    (GREEN, "✓", "focus opacity · 1.00 focused / 0.80 rest"),
    (CYAN, "◆", "workspace slide · horizontal · rate 10"),
    (GREEN, "✓", "overview · 4 frozen thumbnails"),
    (AMBER, "◐", "focus → right · column 2 of 4"),
    (GREEN, "✓", "scrolling viewport settled · 218 ms"),
    (SKY, "›", "aqueousctl layout --set composable"),
    (GREEN, "✓", "regions · a tile · b rows · c scrolling"),
    (PINK, "◆", "Vulkan effects · blur passes 10 · radius 16"),
    (GREEN, "✓", "input binding · Super+W toggle_overview"),
    (GREEN, "✓", "output HEADLESS-1 · 1280×720 · scale 1.0"),
    (CYAN, "◆", "aqueous demo session · Wayland-native"),
]


def render(cols: int, rows: int) -> str:
    t = time.monotonic() - START
    progress = 0.42 + 0.5 * (0.5 + 0.5 * math.sin(t * 0.38 - 0.6))
    bar_width = 14 if cols < 64 else 20
    filled = int(progress * bar_width)
    bar = "█" * filled + "░" * (bar_width - filled)

    lines: list[str] = []
    lines.append(f"{CYAN}◇{RESET} {BOLD}{WHITE}AQUEOUS{RESET} {SLATE}log{RESET}  "
                 f"{GREEN}{bar}{RESET} {WHITE}{int(progress * 100):3d}%{RESET}")
    lines.append(f"{MUTED}{'─' * max(12, min(cols - 2, 68))}{RESET}")

    footer = 2 if rows >= 8 else 0
    visible = max(1, rows - 2 - footer)
    tick = int(t * 1.7)
    total = len(LOG_LINES)
    for offset in range(visible):
        index = (tick - (visible - 1 - offset)) % total
        color, glyph, text = LOG_LINES[index]
        age = visible - 1 - offset
        dim = "\x1b[2m" if age > 2 else ""
        timestamp = f"{12 + (index // 6):02d}:{(index * 7) % 60:02d}"
        lines.append(f" {dim}{MUTED}{timestamp}{RESET} {color}{glyph}{RESET} "
                     f"{dim}{WHITE if age <= 1 else SLATE}{text}{RESET}")

    if footer:
        lines.append("")
        lines.append(f" {AMBER}◐{RESET} {SLATE}watching {WHITE}wm.toml · layout.toml · rules.toml{RESET}")
    if rows >= 11:
        while len(lines) < rows - 1:
            lines.append("")
        lines.append(f" {GREEN}●{RESET} {MUTED}hot reload ready · no compositor restart{RESET}")
    return "".join(line + "\n" for line in lines[:rows])


def main():
    state = install_quit_handlers()
    ui_loop(render, 0.60, state)


if __name__ == "__main__":
    main()
