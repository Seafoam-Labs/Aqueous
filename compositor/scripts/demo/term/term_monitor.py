#!/usr/bin/env python3
"""Animated system-monitor TUI for the Aqueous demo."""

import math
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from term_common import (BOLD, CYAN, GREEN, MUTED, PINK, RESET, SKY, SLATE, WHITE,
                         bg_rgb, install_quit_handlers, rgb, ui_loop)

START = time.monotonic()
SPARK = "▁▂▃▄▅▆▇█"


def clamp(value: float, low: float = 0.0, high: float = 1.0) -> float:
    return max(low, min(high, value))


def cpu_at(t: float) -> float:
    return clamp(0.33 + 0.18 * math.sin(t * 0.8) + 0.11 * math.sin(t * 2.1 + 0.4)
                 + 0.06 * math.sin(t * 4.3 + 1.7))


def gpu_at(t: float) -> float:
    return clamp(0.47 + 0.20 * math.sin(t * 0.6 + 2.0) + 0.13 * math.sin(t * 1.7 + 0.9)
                 + 0.05 * math.sin(t * 5.1 + 0.2))


def net_down_at(t: float) -> float:
    return clamp(0.45 + 0.30 * math.sin(t * 1.4 + 0.3) + 0.16 * math.sin(t * 3.2 + 1.1))


def net_up_at(t: float) -> float:
    return clamp(0.24 + 0.14 * math.sin(t * 1.1 + 2.2) + 0.08 * math.sin(t * 2.8 + 0.5))


def hex_colors(hex_color: int) -> tuple[int, int, int]:
    return ((hex_color >> 16) & 0xFF, (hex_color >> 8) & 0xFF, hex_color & 0xFF)


def blend(a: int, b: int, amount: float) -> str:
    ar, ag, ab = hex_colors(a)
    br, bg_, bb = hex_colors(b)
    r = int(ar + (br - ar) * amount)
    g = int(ag + (bg_ - ag) * amount)
    bl = int(ab + (bb - ab) * amount)
    return f"\x1b[38;2;{r};{g};{bl}m"


def sparkline(func, t: float, width: int, start_color: int, end_color: int,
              history_step: float = 0.12) -> str:
    parts = []
    for i in range(width):
        sample_t = t - (width - 1 - i) * history_step
        value = clamp(func(sample_t))
        level = min(len(SPARK) - 1, int(value * len(SPARK)))
        color = blend(start_color, end_color, i / max(1, width - 1))
        parts.append(color + SPARK[level] + RESET)
    return "".join(parts)


def bar(value: float, width: int, start_color: int, end_color: int) -> str:
    filled = int(round(clamp(value) * width))
    parts = []
    for i in range(width):
        if i < filled:
            parts.append(blend(start_color, end_color, i / max(1, width - 1)) + "█")
        else:
            parts.append(rgb(0x263248) + "░")
    parts.append(RESET)
    return "".join(parts)


def render(cols: int, rows: int) -> str:
    t = time.monotonic() - START
    lines: list[str] = []
    live_on = (t % 1.6) < 1.05
    live_color = GREEN if live_on else MUTED
    live = "● live" if live_on else "○ live"
    title = f"{CYAN}◆{RESET} {BOLD}{WHITE}AQUEOUS{RESET} {SLATE}MONITOR{RESET}"
    right = f"{live_color}{live}{RESET} {MUTED}·{RESET} {SLATE}1280×720{RESET}"
    lines.append(f"{title}  {right}")
    lines.append(f"{MUTED}{'─' * max(12, min(cols - 2, 68))}{RESET}")

    bar_width = 10 if cols >= 58 else 0
    graph_width = max(8, min(38, cols - 12 - (bar_width + 1 if bar_width else 0)))

    def metric_row(label: str, func, value: float, color_a: int, color_b: int) -> str:
        pct = f"{int(round(value * 100)):3d}%"
        graph = sparkline(func, t, graph_width, color_a, color_b)
        row = f" {BOLD}{rgb(color_a)}{label:<4}{RESET} {WHITE}{pct}{RESET} {graph}"
        if bar_width:
            row += f" {bar(value, bar_width, color_a, color_b)}"
        return row

    cpu = cpu_at(t)
    gpu = gpu_at(t)
    mem = clamp(0.58 + 0.05 * math.sin(t * 0.35))
    lines.append(metric_row("CPU", cpu_at, cpu, 0x22D3EE, 0x818CF8))
    lines.append(metric_row("GPU", gpu_at, gpu, 0xA78BFA, 0xF472B6))

    mem_bar_width = bar_width * 2 + 2 if bar_width else min(20, max(10, cols - 18))
    lines.append(
        f" {BOLD}{GREEN}MEM {RESET} {WHITE}{int(round(mem * 100)):3d}%{RESET} "
        f"{bar(mem, mem_bar_width, 0x34D399, 0x22D3EE)} {SLATE}{mem * 16:.1f} / 16 GiB{RESET}"
    )

    net_graph = max(6, min(16, (cols - 38) // 2))
    down = sparkline(net_down_at, t, net_graph, 0x38BDF8, 0x22D3EE)
    up = sparkline(net_up_at, t, net_graph, 0xFBBF24, 0xF472B6)
    down_mb = 20 + net_down_at(t) * 60
    up_mb = 4 + net_up_at(t) * 22
    lines.append(
        f" {BOLD}{SKY}NET {RESET} {WHITE}↓{down_mb:5.1f}{RESET}{MUTED}MB/s{RESET} {down} "
        f"{WHITE}↑{up_mb:4.1f}{RESET}{MUTED}MB/s{RESET} {up}"
    )

    if rows >= 11:
        lines.append("")
        lines.append(f" {MUTED}Layout{RESET} {SKY}tile{RESET}   {MUTED}Windows{RESET} {WHITE}4{RESET}   "
                     f"{MUTED}Workspace{RESET} {WHITE}1{RESET}")
        lines.append(f" {MUTED}Output{RESET} {SKY}HEADLESS-1{RESET}   {MUTED}Renderer{RESET} {PINK}Vulkan{RESET}   "
                     f"{MUTED}Frame{RESET} {WHITE}2.4 ms{RESET}")
    if rows >= 14:
        lines.append("")
        lines.append(f" {MUTED}aqueous 1.5.4 · effects on · 10 layouts{RESET}")

    if rows >= 10:
        while len(lines) < rows - 1:
            lines.append("")
        hints = ("Super+T tile   Super+F scrolling   Super+M monocle   Super+G grid"
                 if cols >= 66 else "Super+T tile  ·  Super+F scrolling  ·  Super+G grid")
        lines.append(f" {bg_rgb(0x111A33)}{SKY}{hints}{RESET}")
    return "".join(line + "\n" for line in lines[:rows])


def main():
    state = install_quit_handlers()
    ui_loop(render, 0.45, state)


if __name__ == "__main__":
    main()
