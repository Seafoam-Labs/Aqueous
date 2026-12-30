#!/usr/bin/env python3
"""Aqueous info splash shown in a demo terminal."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from term_common import (BOLD, CYAN, GREEN, MUTED, PINK, RESET, SKY, SLATE, VIOLET,
                         WHITE, install_quit_handlers, ui_loop)

GLYPHS = {
    "A": [" ███ ", "█   █", "█████", "█   █", "█   █"],
    "Q": [" ███ ", "█   █", "█   █", "█  ██", " ████"],
    "U": ["█   █", "█   █", "█   █", "█   █", " ███ "],
    "E": ["█████", "█    ", "████ ", "█    ", "█████"],
    "O": [" ███ ", "█   █", "█   █", "█   █", " ███ "],
    "S": [" ████", "█    ", " ███ ", "    █", "████ "],
}
WORD = "AQUEOUS"
GRADIENT = [0x22D3EE, 0x38BDF8, 0x60A5FA, 0x818CF8, 0xA78BFA, 0xE879F9, 0xF472B6]


def ansi_rgb(hex_color: int) -> str:
    return f"\x1b[38;2;{(hex_color >> 16) & 0xFF};{(hex_color >> 8) & 0xFF};{hex_color & 0xFF}m"


def big_word(indent: int) -> list[str]:
    lines = []
    for row in range(5):
        parts = [" " * indent]
        for index, letter in enumerate(WORD):
            color = ansi_rgb(GRADIENT[index])
            parts.append(color + GLYPHS[letter][row] + " " + RESET)
        lines.append("".join(parts).rstrip())
    return lines


def render(cols: int, rows: int) -> str:
    lines: list[str] = []
    compact = cols < 46 or rows < 9
    if compact:
        lines.append(f"  {CYAN}◆{RESET} {BOLD}{WHITE}AQUEOUS{RESET} {MUTED}1.5.4{RESET}")
        lines.append("")
        lines.extend([
            f"  {MUTED}Layouts{RESET}  {SKY}10 in-process engines{RESET}",
            f"  {MUTED}Effects{RESET}  {PINK}blur · rounding · opacity{RESET}",
            f"  {MUTED}Motion{RESET}   {VIOLET}compositor-owned{RESET}",
            f"  {MUTED}Config{RESET}   {GREEN}TOML · hot reload{RESET}",
        ])
        return "".join(line + "\n" for line in lines[:rows])

    wide = cols >= 72
    lines.extend(["  " + line for line in big_word(2)])
    if cols >= 52 and len(lines) + 6 <= rows:
        lines.append(f"  {CYAN}◆{RESET} {BOLD}{WHITE}Wayland compositor{RESET} {MUTED}·{RESET} {SLATE}built in Zig{RESET}")
    lines.append("")

    if wide:
        info = [
            ("Version", "1.5.4 · native Wayland session", WHITE),
            ("Layouts", "tile · scrolling · grid · dwindle · composable", SKY),
            ("Effects", "Vulkan blur · rounded corners · focus opacity", PINK),
            ("Motion", "compositor-owned placement + workspace slides", VIOLET),
            ("Config", "wm.toml · layout.toml · rules.toml · hot reload", GREEN),
            ("IPC", "aqueousctl windows · layout · outputs · overview", SLATE),
        ]
    else:
        info = [
            ("Version", "1.5.4 · Wayland-native", WHITE),
            ("Layouts", "10 in-process engines", SKY),
            ("Effects", "Vulkan blur · round · opacity", PINK),
            ("Motion", "placement + workspace slides", VIOLET),
            ("Config", "TOML · hot reload", GREEN),
        ]

    reserve_footer = 2 if rows >= 14 else 1
    while len(lines) + len(info) + reserve_footer > rows:
        info.pop()
    for label, value, color in info:
        lines.append(f"  {MUTED}{label:<8}{RESET} {color}{value}{RESET}")

    if len(lines) + 2 <= rows:
        lines.append("")
    if len(lines) + 1 <= rows:
        lines.append(f"  {CYAN}❯{RESET} {WHITE}aqueousctl --version{RESET} {MUTED}→ aqueous 1.5.4{RESET}")
    return "".join(line + "\n" for line in lines[:rows])


def main():
    state = install_quit_handlers()
    ui_loop(render, 1.2, state)


if __name__ == "__main__":
    main()
