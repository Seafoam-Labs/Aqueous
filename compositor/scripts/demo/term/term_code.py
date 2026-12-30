#!/usr/bin/env python3
"""Syntax-highlighted rules.toml viewer for the Aqueous demo."""

import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from term_common import (BG_PILL, BOLD, CYAN, GREEN, MUTED, PINK, RESET, SKY, SLATE,
                         VIOLET, WHITE, install_quit_handlers, ui_loop)

CODE = [
    ('# Policy in one typed process — no scripts', 'comment'),
    ('[game_mode]', 'section'),
    ('remainder_layout = "rows"', 'kv'),
    ('gaps_inner = 6', 'kv'),
    ('', 'blank'),
    ('[[window]]', 'section'),
    ('app_id = "aqueous.demo.game"', 'kv'),
    ('layout = "game-mode"', 'kv'),
    ('anchor = "center"', 'kv'),
    ('size = "0.56x0.82"', 'kv'),
    ('blur = false', 'kv'),
    ('opacity = 1.0', 'kv'),
    ('', 'blank'),
    ('[[window]]   # floating player', 'section'),
    ('app_id = "aqueous.demo.media"', 'kv'),
    ('layout = "float"', 'kv'),
    ('width = 640', 'kv'),
    ('height = 410', 'kv'),
    ('opacity = 0.97', 'kv'),
    ('blur = true', 'kv'),
    ('', 'blank'),
    ('[accessibility]', 'section'),
    ('color_filter = "tritanopia"', 'kv'),
    ('color_filter_strength = 1.0', 'kv'),
]

TOKEN = re.compile(r'("(?:[^"\\]|\\.)*")|(-?\d+(?:\.\d+)?)|([A-Za-z_][\w.-]*)|(\s+)|(.)')


def highlight_code(text: str) -> str:
    if text.startswith('#'):
        return f"{MUTED}{text}{RESET}"
    comment = ""
    if '#' in text and not text.lstrip().startswith('#'):
        text, comment = text.split('#', 1)
        comment = f"  {MUTED}#{comment}{RESET}"
    out = []
    is_section = text.lstrip().startswith('[')
    for match in TOKEN.finditer(text):
        string, number, word, space, other = match.groups()
        if string is not None:
            out.append(f"{GREEN}{string}{RESET}")
        elif number is not None:
            out.append(f"{PINK}{number}{RESET}")
        elif word is not None:
            if is_section:
                out.append(f"{BOLD}{CYAN}{word}{RESET}")
            else:
                out.append(f"{SKY}{word}{RESET}")
        elif space is not None:
            out.append(space)
        else:
            if other in ('[', ']'):
                out.append(f"{CYAN}{other}{RESET}")
            elif other == '=':
                out.append(f"{VIOLET}={RESET}")
            elif other == ',':
                out.append(f"{MUTED},{RESET}")
            else:
                out.append(f"{SLATE}{other}{RESET}")
    return "".join(out) + comment


def render(cols: int, rows: int) -> str:
    t = time.monotonic()
    blink = "█" if (t % 1.6) < 0.8 else " "
    lines: list[str] = []
    lines.append(f"{BG_PILL}{PINK} ● {RESET}{BG_PILL} {BOLD}{WHITE}rules.toml{RESET}"
                 f"{BG_PILL} {MUTED}·{RESET}{BG_PILL} {SLATE}TOML{RESET}"
                 f"{BG_PILL} {MUTED}·{RESET}{BG_PILL} {SLATE}hot-reloaded{RESET}  ")
    body_rows = max(1, rows - 2)
    max_scroll = max(0, len(CODE) - body_rows)
    # Hold on the top of the file; if it fits, never scroll.
    scroll = 0
    visible = CODE[scroll:scroll + body_rows]
    for index, (text, kind) in enumerate(visible):
        line_no = scroll + index + 1
        if kind == 'blank':
            lines.append("")
            continue
        lines.append(f"{MUTED}{line_no:>2} │{RESET} {highlight_code(text)}")

    while len(lines) < rows - 1:
        lines.append("")
    if cols >= 56:
        status = (f" {BG_PILL}{SKY} NORMAL {RESET} {BG_PILL}{SLATE} utf-8 {RESET} "
                  f"{BG_PILL}{SLATE} TOML {RESET} {BG_PILL}{SLATE} aqueous rules {RESET}")
    else:
        status = f" {BG_PILL}{SKY} rules.toml {RESET} {BG_PILL}{SLATE} TOML {RESET}"
    lines.append(status + f"  {CYAN}❯{RESET} {blink}")
    return "".join(line + "\n" for line in lines[:rows])


def main():
    state = install_quit_handlers()
    ui_loop(render, 0.80, state)


if __name__ == "__main__":
    main()
