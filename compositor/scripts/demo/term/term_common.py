#!/usr/bin/env python3
"""Shared ANSI helpers for the Aqueous demo terminal windows."""

import fcntl
import os
import re
import signal
import struct
import sys
import termios
import time

_RESET = "\x1b[0m"
_HIDE_CURSOR = "\x1b[?25l"


def fg(r: int, g: int, b: int) -> str:
    return f"\x1b[38;2;{r};{g};{b}m"


def bg(r: int, g: int, b: int) -> str:
    return f"\x1b[48;2;{r};{g};{b}m"


def rgb(hex_color: int) -> str:
    return fg((hex_color >> 16) & 0xFF, (hex_color >> 8) & 0xFF, hex_color & 0xFF)


def bg_rgb(hex_color: int) -> str:
    return bg((hex_color >> 16) & 0xFF, (hex_color >> 8) & 0xFF, hex_color & 0xFF)


RESET = _RESET
BOLD = "\x1b[1m"
DIM = "\x1b[2m"

# Palette
CYAN = rgb(0x22D3EE)
SKY = rgb(0x7DD3FC)
BLUE = rgb(0x60A5FA)
VIOLET = rgb(0xA78BFA)
PINK = rgb(0xF472B6)
GREEN = rgb(0x34D399)
AMBER = rgb(0xFBBF24)
ORANGE = rgb(0xFB923C)
WHITE = rgb(0xF8FAFC)
MUTED = rgb(0x64748B)
SLATE = rgb(0x94A3B8)
RED = rgb(0xF87171)
BG_DARK = bg_rgb(0x0B1020)
BG_PILL = bg_rgb(0x1E293B)


def term_size(default_cols: int = 80, default_rows: int = 24):
    try:
        size = os.get_terminal_size(sys.stdout.fileno())
        return size.columns, size.lines
    except OSError:
        try:
            packed = fcntl.ioctl(sys.stdout.fileno(), termios.TIOCGWINSZ, b"\0" * 8)
            rows, cols, _, _ = struct.unpack("HHHH", packed)
            return max(cols, 1), max(rows, 1)
        except OSError:
            return default_cols, default_rows


def install_quit_handlers():
    state = {"quit": False}

    def handler(_signum, _frame):
        state["quit"] = True

    signal.signal(signal.SIGINT, handler)
    signal.signal(signal.SIGTERM, handler)
    return state


def enter_alt_screen():
    sys.stdout.write("\x1b[?1049h" + _HIDE_CURSOR + "\x1b[2J\x1b[H")
    sys.stdout.flush()


def leave_alt_screen():
    sys.stdout.write(_RESET + "\x1b[?25h\x1b[?1049l")
    sys.stdout.flush()


ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")


def clip_ansi(text: str, width: int) -> str:
    """Clip a single line to a visible cell width, preserving SGR escapes."""
    out: list[str] = []
    cells = 0
    index = 0
    while index < len(text):
        match = ANSI_RE.match(text, index)
        if match:
            out.append(match.group(0))
            index = match.end()
            continue
        if cells >= width:
            break
        out.append(text[index])
        cells += 1
        index += 1
    return "".join(out) + _RESET


def normalize_frame(frame: str, cols: int, rows: int) -> str:
    """Turn rendered text into a full-screen frame that never wraps or scrolls."""
    raw_lines = frame.replace("\x1b[K", "").split("\n")
    if raw_lines and raw_lines[-1] == "":
        raw_lines.pop()
    lines = [line.rstrip("\r") for line in raw_lines[:max(1, rows)]]
    width = max(1, cols - 1)
    clipped = [clip_ansi(line, width) for line in lines]
    while len(clipped) < rows:
        clipped.append("")
    sys.stdout.write("\x1b[H" + "\x1b[K\r\n".join(clipped) + "\x1b[K")
    sys.stdout.flush()


def ui_loop(render, interval: float, state):
    enter_alt_screen()
    try:
        while not state["quit"]:
            cols, rows = term_size()
            frame = render(cols, rows)
            normalize_frame(frame, cols, rows)
            deadline = time.monotonic() + interval
            while time.monotonic() < deadline and not state["quit"]:
                time.sleep(min(0.05, max(0.0, deadline - time.monotonic())))
    finally:
        leave_alt_screen()
